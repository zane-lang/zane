require "file_utils"
require "option_parser"
require "../archive"
require "../cache"
require "../coda"
require "../compiler"
require "../compiler_release"
require "../errors"
require "../git"
require "../home"
require "../package_url"
require "../progress"
require "../project_files"
require "../remap"
require "../sha256"
require "../target"
require "../workspace"
require "./build"

module Zane::Commands
  # `zane release <tag> [--targets T ...]` (docs/design/cli.md §4.3): builds
  # the objects of the project's library packages for each target, packs one
  # archive for each, records the archives in `zane-artifacts.coda`, commits
  # that file and tags the commit (spec dependencies.md §3.1, §3.2). It sends
  # nothing anywhere: the author pushes the tag and uploads the archives.
  class Release < ProjectCommand
    @tag = ""
    @targets = [] of String

    # Where the release's sources and objects are while it is made, in
    # `out/release/`. No tag begins with a `.` and fits a version pattern.
    WORK = ".work"

    def usage : String
      "usage: zane release TAG [--targets TRIPLE ...]"
    end

    private def options(p : OptionParser) : Nil
      p.on("--targets TRIPLE", "The targets to build for, instead of the host") { |v| @targets << v }
    end

    # The tag, then the targets that follow the first of `--targets`, which
    # the option parser hands over with the tag.
    private def positional(rest : Array(String)) : Nil
      raise UserError.new("release takes the tag to release\n#{usage}") if rest.empty?
      if rest.first == "upload"
        raise UserError.new("`zane release upload` is not built yet; upload the archives in out/release/<tag>/ to the release by hand")
      end
      raise UserError.new("unexpected argument #{rest[1]}\n#{usage}") if rest.size > 1 && @targets.empty?
      @tag = rest.first
      @targets.concat(rest[1..]).uniq!
      if unusable = @targets.find { |t| !PackageUrl.safe?(t) || t.starts_with?('-') }
        raise UserError.new("`#{unusable}` is not a target triple")
      end
      @targets << Target::HOST if @targets.empty?
    end

    def run : Int32
      project = workspace
      check(project)
      downloads = "#{repository(project.root)}/releases/download/#{@tag}"
      compiler
      commit = Git.head(project.root)
      release = project.out_dir / "release" / @tag
      work = project.out_dir / "release" / WORK
      FileUtils.rm_rf(work)
      Home.make(work)
      begin
        read_commit(project, commit, work / "source")
        Dir.mkdir(work / "archives")
        rows = [] of {String, String, String}
        @targets.each do |target|
          objects = work / "objects" / target
          status = compile(target, objects)
          return status unless status == 0
          name = "#{downloads.split('/')[4]}-#{target}.tar.gz"
          archive = work / "archives" / name
          Archive.pack(objects, archive)
          rows << {target, "#{downloads}/#{name}", SHA256.file(archive)}
        end
        # The objects must be those of the commit that is tagged.
        unless Git.head(project.root) == commit
          raise UserError.new("the project moved to another commit while its objects were built from #{commit[0, 12]}; run the command again")
        end
        FileUtils.rm_rf(release)
        File.rename(work / "archives", release)
      ensure
        FileUtils.rm_rf(work)
      end
      begin
        record(project.root, rows)
      rescue error
        FileUtils.rm_rf(release)
        raise error
      end
      report(project.root, downloads, release, rows)
      0
    end

    # Refuses a project or tag that cannot be released, before anything is
    # built.
    private def check(project : Workspace) : Nil
      root = project.root
      unless Git.root?(root)
        raise UserError.new("#{root} is not the root of a git repository; a project that depends on a library reads the library's " \
                            "#{Manifest::FILE} and #{CacheEntry::ARTIFACTS} there")
      end
      if error = PackageUrl.tag_error(@tag)
        raise UserError.new(error)
      end
      pattern = project.manifest.version_pattern
      unless @tag.starts_with?('v') == pattern.starts_with?('v') && Zane::Remap.shape(@tag, Zane::Remap.parse(pattern))
        raise UserError.new("the tag `#{@tag}` does not fit the project's `version-pattern`, #{pattern}")
      end
      raise UserError.new("the tag #{@tag} already exists; a release is never changed, so choose a new tag") if Git.tag?(root, @tag)
      if layout.public_libs.empty?
        raise UserError.new("#{project.title} has no public library package, so a release of it would hold nothing another project can import")
      end
      paths = project.manifest.deps.select(&.path?)
      unless paths.empty?
        named = paths.map { |d| "`#{d.key}` (#{d.from})" }.join(", ")
        raise UserError.new("no other machine can fetch a dependency that comes from a path: #{named}; " \
                            "`zane dev off <key>` links a dependency's release again")
      end
      changes = Git.changes(root)
      unless changes.empty?
        shown = changes.first(10)
        shown << "and #{changes.size - shown.size} more" if changes.size > shown.size
        raise UserError.new("the working tree has changes that are not committed, and a release is built from a commit:\n#{shown.join('\n')}")
      end
    end

    # The page of the project's repository on GitHub, which hosts the
    # release's archives, from the address of its remote `origin`. An address
    # may hold a password, so no error shows it.
    private def repository(root : Path) : String
      parts = begin
        Git.origin(root).try { |url| PackageUrl.parse(url).normalized.split('/') }
      rescue UserError
        nil
      end
      unless parts && parts.size == 3 && parts[0].downcase == "github.com"
        raise UserError.new("the remote `origin` is not a repository on github.com, whose releases hold the archives " \
                            "that #{CacheEntry::ARTIFACTS} names")
      end
      "https://github.com/#{parts[1]}/#{parts[2].rchop(".git")}"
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

    # Makes a checkout of *commit* in *source* the project the command
    # builds. A project that depends on the release gets the same files, so a
    # file git ignores, or one edited during the build, reaches no object. The
    # project's `remaps` are left out: they apply to its own programs, and a
    # library's objects name the versions its manifest pins (§15).
    private def read_commit(project : Workspace, commit : String, source : Path) : Nil
      Git.copy(project.root, commit, source)
      @workspace = Workspace.new(Workspace.load(source).manifest.without_remaps)
      @layout = nil
    end

    # Compiles the project's library packages for *target* into *objects*,
    # and returns the compiler's exit status. Without a stamp, the names they
    # define begin with the `!` placeholder (spec dependencies.md §6.1).
    private def compile(target : String, objects : Path) : Int32
      flags = narrow(library_build)
      status = check_unlisted(LIBRARIES, flags)
      return status unless status == 0
      Home.make(objects)
      args = ["--object", (objects / "package.o").to_s, "--optimize"]
      args.push("--target", target) unless target == Target::HOST
      flags = with_archives(flags, target)
      Progress.current.run("Compiling #{LIBRARIES} for #{target}", "Compiled #{LIBRARIES} for #{target}", @output, diagnostics) do |output, error|
        compiler.run(args + flags, output, error)
      end.tap { |status| finished(status) }
    end

    # Writes the release's *rows*, each a target, URL and SHA-256, to the
    # artifact manifest in *root*, commits it alone and tags the commit. A
    # commit that fails leaves the file as it was.
    private def record(root : Path, rows : Array({String, String, String})) : Nil
      path = root / CacheEntry::ARTIFACTS
      before = File.file?(path) ? File.read(path) : nil
      begin
        ProjectFiles.artifacts(root, rows)
        Git.commit(root, CacheEntry::ARTIFACTS, "Release #{@tag}")
      rescue error
        before ? File.write(path, before) : File.delete?(path)
        Git.unstage(root, CacheEntry::ARTIFACTS)
        raise error
      end
      begin
        Git.tag(root, @tag, "Release #{@tag}")
      rescue error : UserError
        raise UserError.new("#{error.message}\nThe commit `Release #{@tag}` was made; `git reset --keep HEAD~` takes it back")
      end
    end

    private def report(root : Path, downloads : String, release : Path, rows : Array({String, String, String})) : Nil
      @output.puts "Released #{@tag} for #{rows.map(&.[0]).join(", ")}: committed #{CacheEntry::ARTIFACTS} and tagged commit #{Git.head(root)[0, 12]}."
      @output.puts "Push the commit and the tag, then upload these files to #{downloads.sub("/download/", "/tag/")}, since no build can link the release before:"
      rows.each { |_, url, _| @output.puts "  #{release / url.rpartition('/')[2]}" }
    end
  end
end
