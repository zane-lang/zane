require "file_utils"
require "option_parser"
require "../archive"
require "../compiler"
require "../compiler_release"
require "../errors"
require "../git"
require "../home"
require "../progress"
require "../sha256"
require "../target"
require "../workspace"
require "./build"

module Zane::Commands
  # `zane pack [--target T]` (docs/design/cli.md §4.3): builds the objects of
  # the project's library packages for one target and packs them into the
  # archive a release publishes for it (spec dependencies.md §3.1). Recording
  # the archive, tagging and uploading are left to whoever publishes, such as
  # the workflow `library-release.yml` of this repository.
  class Pack < ProjectCommand
    @target : String = Target::HOST

    def usage : String
      "usage: zane pack [--target TRIPLE]"
    end

    private def options(p : OptionParser) : Nil
      p.on("--target TRIPLE", "The target to build for, instead of the host") { |v| @target = triple(v) }
    end

    def run : Int32
      check(workspace)
      compiler
      # A project's `remaps` apply to its own programs, and a library's
      # objects name the versions its manifest pins (§15).
      @workspace = Workspace.new(workspace.manifest.without_remaps)
      dir = workspace.out_dir / "pack"
      archive = dir / "#{@target}.tar.gz"
      work = dir / ".#{@target}"
      Home.make(dir)
      # An archive of an earlier run must not pass for this one's.
      File.delete?(archive)
      FileUtils.rm_rf(work)
      begin
        status = compile(work)
        return status unless status == 0
        partial = work / archive.basename
        Archive.pack(work / "build", partial)
        File.rename(partial, archive)
      ensure
        FileUtils.rm_rf(work)
      end
      # The format of `sha256sum`, whose `--check` reads it beside the archive.
      @output.puts "#{SHA256.file(archive)}  #{archive.basename}"
      @error.puts "Packed the objects for #{@target} into #{archive}"
      0
    end

    # Refuses a project whose objects no other project could use, before
    # anything is built.
    private def check(project : Workspace) : Nil
      if layout.public_libs.empty?
        raise UserError.new("#{project.title} has no public library package, so an archive of it would hold nothing another project can import")
      end
      paths = project.manifest.deps.select(&.path?)
      return if paths.empty?
      named = paths.map { |d| "`#{d.key}` (#{d.from})" }.join(", ")
      raise UserError.new("no other machine can fetch a dependency that comes from a path: #{named}; " \
                          "`zane dev off <key>` links a dependency's release again")
    end

    # The compiler the project pins, by its tag and commit. A project that
    # depends on the release takes the pin as the compiler that built the
    # objects (`Graph`), so neither `ZANE_COMPILER` nor a `zanec` on `PATH`
    # may stand in for it here.
    private def compiler : Compiler
      if ENV["ZANE_COMPILER"]?.presence
        raise UserError.new("ZANE_COMPILER is set, but the compiler the project pins has to build a release; unset it")
      end
      tag, commit = workspace.toolchain
      path = @toolchains / tag / "bin" / Compiler::EXECUTABLE
      installed = CompilerRelease.installed(@toolchains)[tag]?
      unless installed && File.file?(path)
        raise UserError.new("the compiler #{tag}, which has to build the release, is not installed; `zane toolchain install #{tag}` installs it")
      end
      unless Git.same_commit?(installed, commit)
        raise UserError.new("the compiler #{tag} installed is commit #{installed}, but the lock file pins #{commit}")
      end
      Compiler.new(path.to_s)
    end

    # *flags*, the build of the library packages, without those that do not run
    # on the archive's target, which are noted.
    private def packed(flags : Array(String)) : Array(String)
      return flags unless Supported.asked?(flags)
      builds = Supported.builds(flags, @target, compiler)
      return flags unless builds
      own = builds.select { |b| own?(b.packages.first) }
      kept, left = own.partition(&.supported)
      raise UserError.new("no library package of #{workspace.title} runs on #{@target}") if kept.empty?
      return flags if left.empty?
      @error.puts "zane: note: left out #{left.map { |b| "`#{b.packages.first}`" }.join(", ")}, which " \
                  "#{left.size == 1 ? "does" : "do"} not run on #{@target}"
      with_packages(flags, kept.flat_map(&.packages))
    end

    # Compiles the project's library packages into *dir*`/build`, and returns
    # the compiler's exit status. Without a stamp, the names they define begin
    # with the `!` placeholder (spec dependencies.md §6.1).
    private def compile(dir : Path) : Int32
      flags = narrow(packed(library_build))
      status = check_unlisted(LIBRARIES, flags)
      return status unless status == 0
      Home.make(dir / "build")
      args = ["--object", (dir / "build" / "package.o").to_s, "--optimize"]
      args.push("--target", @target) unless @target == Target::HOST
      flags = with_archives(flags, @target)
      Progress.current.run("Compiling #{LIBRARIES} for #{@target}", "Compiled #{LIBRARIES} for #{@target}", @output, diagnostics) do |output, error|
        compiler.run(args + flags, output, error)
      end.tap { |status| finished(status) }
    end
  end
end
