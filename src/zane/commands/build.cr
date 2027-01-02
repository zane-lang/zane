require "file_utils"
require "json"
require "option_parser"
require "../answers"
require "../c_archives"
require "../compiler"
require "../kept_build"
require "../warnings"
require "../errors"
require "../graph"
require "../progress"
require "../home"
require "../layout"
require "../one_unit"
require "../package_url"
require "../project"
require "../reached"
require "../supported"
require "../target"
require "../workspace"
require "../wsl"

module Zane::Commands
  # The warnings resolving the graph produces. A URL in `remaps` that names no
  # package of the graph is likely a typo or left from a removed dependency,
  # so it is pointed out, but changes nothing (spec dependencies.md §2.1).
  def self.report(graph : Graph, error : IO) : Nil
    graph.stale_remaps.each do |url|
      error.puts "zane: warning: `remaps` lists #{url}, which is no package the project depends on; `zane unremap #{url}` removes it"
    end
    graph.notes.each { |note| error.puts "zane: note: #{note}" }
  end

  # What `check`, `build`, `run` and `test` share: finding the project, its
  # packages and its compiler, and handing the compiler a build
  # (docs/design/cli.md §5).
  abstract class ProjectCommand
    @workspace : Workspace? = nil
    @layout : Layout? = nil
    @graph : Graph? = nil
    @test_graph : Graph? = nil
    @diagnostics : Warnings? = nil
    @answers = Answers.new
    @archives = CArchives.new
    @reached = Reached.new
    @build_arguments = [] of String
    # When the command started, before it read any of the project's files.
    @started : Time = Time.utc
    # Which packages of `bin/` are plugins, as the compiler answered.
    @plugins = {} of Layout::Program => Bool

    # *dir* is where the command runs from, and *toolchains* where compilers
    # are installed; tests change both.
    def initialize(args : Array(String), @output : IO, @error : IO,
                   @dir : Path = Path[Dir.current], @toolchains : Path = Home.toolchains)
      parse(args)
    end

    abstract def usage : String

    private def parse(args : Array(String)) : Nil
      rest = [] of String
      OptionParser.parse(args.dup) do |p|
        p.banner = usage
        options(p)
        p.unknown_args { |before, after| rest.concat(before); arguments(after) }
        p.invalid_option { |flag| raise UserError.new("unknown option #{flag}\n#{usage}") }
        p.missing_option { |flag| raise UserError.new("#{flag} needs a value\n#{usage}") }
      end
      positional(rest)
    end

    private def options(p : OptionParser) : Nil
    end

    # `--build-argument ARGUMENT`, which `build`, `run`, `test`, `inspect`
    # and `fetch` take, any number of times: the arguments the build is started
    # with, which the runtime's `arguments` gives inside a call marked
    # `comptime` (spec effects.md §5.6, §6.6).
    private def build_argument_option(p : OptionParser) : Nil
      p.on("--build-argument ARGUMENT", "An argument the build is started with, which `comptime` calls read; repeatable") { |v| @build_arguments << v }
    end

    # *name* when it can be a target triple, which names a file and is an
    # argument of the compiler.
    private def triple(name : String) : String
      raise UserError.new("`#{name}` is not a target triple") if !PackageUrl.safe?(name) || name.starts_with?('-')
      name
    end

    # The build's arguments as the compiler takes them, in the order given.
    # Nothing is passed when none is given, so a compiler released before
    # `comptime` still builds the project.
    private def build_argument_flags : Array(String)
      @build_arguments.flat_map { |a| ["--build-argument", a] }
    end

    # The arguments before `--`. Only `build`, `run` and `test` take one.
    private def positional(rest : Array(String)) : Nil
      raise UserError.new("unexpected argument #{rest.first}\n#{usage}") unless rest.empty?
    end

    # What follows `--`. Only `run` and `test` take anything there.
    private def arguments(after : Array(String)) : Nil
      raise UserError.new("unexpected argument #{after.first}\n#{usage}") unless after.empty?
    end

    private def workspace : Workspace
      @workspace ||= Workspace.find(@dir)
    end

    # The project's packages (spec packages.md §2).
    private def layout : Layout
      @layout ||= workspace.layout
    end

    # Whether *program* is a plugin package, one that declares no `main`, which
    # builds into a dynamic library that a host loads (spec packages.md §8.1).
    # `zane` builds a package as a program when the compiler cannot parse one of
    # its files, or was released before `--root-kind`, and that build reports
    # any error.
    private def plugin?(program : Layout::Program) : Bool
      @plugins.put_if_absent(program) { root_kind(program) == "plugin" }
    end

    # What the compiler answers `--root-kind` for *program*, `program` or
    # `plugin`, or answered an earlier command for the same files; nil when it
    # cannot answer.
    private def root_kind(program : Layout::Program) : String?
      dir = program.dir.to_s
      asked = root_kind_question(program)
      kept = @answers.find("root-kind", dir, Target::HOST, asked)
      return kept if kept
      file = File.tempname("zane-root-kind", ".txt")
      begin
        quiet = IO::Memory.new
        flags = ["--root-kind", file, "--root", "--package", "#{program.name}=#{dir}"]
        return unless compiler.run(flags, quiet, quiet) == 0
        File.read(file).strip.tap do |kind|
          @answers.keep("root-kind", dir, Target::HOST, asked, kind) { root_kind_question(program) }
        end
      ensure
        File.delete?(file)
      end
    end

    private def root_kind_question(program : Layout::Program) : String
      names = Dir.children(program.dir).select { |name| name.ends_with?(".zn") && File.file?(program.dir / name) }
      Answers.question(compiler, names.sort!.map { |name| {name, File.read(program.dir / name)} }.to_json)
    end

    # The packages the project depends on, their sources fetched.
    private def graph : Graph
      @graph ||= Graph.new(workspace, layout, archives: @archives, reached: @reached).tap { |g| Commands.report(g, @error) }
    end

    # The packages a test build depends on: the project's `deps` and
    # `test-deps` together (spec dependencies.md §13).
    private def test_graph : Graph
      @test_graph ||= Graph.new(workspace, layout, test: true, archives: @archives, reached: @reached).tap { |g| Commands.report(g, @error) unless @graph }
    end

    private def compiler : Compiler
      Compiler.locate(workspace.zane_version, @toolchains)
    end

    # Where a compiler run writes its diagnostics: the error stream, with a
    # warning an earlier run of this command showed left out.
    private def diagnostics : Warnings
      @diagnostics ||= Warnings.new(@error)
    end

    # The flags for the project's library packages, after the build's own
    # first package: each by its path, and the import paths each may use, of
    # its own project's packages and its dependencies' public shelves
    # (packages.md §4.3).
    private def library_flags(g : Graph) : Array(String)
      flags = layout.libs.flat_map { |l| ["--package", "#{l.path}=#{l.dir}"] }
      flags.concat(g.package_flags)
      layout.libs.each do |l|
        own = layout.imports(l).map { |path, target| {path, target.path} }
        flags.concat(g.import_flags(l.path, own + g.shelf_imports(g.direct)))
      end
      flags
    end

    # A library build, with no root, which checks every library package.
    private def library_build : Array(String)
      first = layout.libs.first
      import_limited(Compiler.root_flags(false) + library_flags(graph), first.path, first.name)
    end

    # How much memory each thread of execution's nested scopes may take, as
    # the project's own manifest sets it, for the programs it builds (spec
    # memory.md §3.7). Only a field the manifest gives is passed; the
    # compiler's default stands for one it omits.
    private def region_flags : Array(String)
      flags = [] of String
      m = workspace.manifest
      m.fixed_region.try { |bytes| flags.push("--fixed-region", bytes.to_s) }
      m.spawned_fixed_region.try { |bytes| flags.push("--spawned-fixed-region", bytes.to_s) }
      flags
    end

    # The label of each check of the library packages, its flags and its target, the
    # host when nil. The packages that run on the host are checked for it
    # together, and each other one for its own target, with the packages it
    # reaches. A package with no target of its own that `zane` could choose
    # is left out, with a note.
    private def library_builds : Array({String, Array(String), String?})
      return [] of {String, Array(String), String?} if layout.libs.empty?
      flags = library_build
      builds = Supported.builds(flags, nil, compiler) if Supported.asked?(flags)
      return [{LIBRARIES, flags, nil.as(String?)}] unless builds
      own = builds.select { |b| own?(b.packages.first) }
      here, elsewhere = own.partition { |b| b.supported && b.target.nil? }
      checks = [] of {String, Array(String), String?}
      checks << {LIBRARIES, with_packages(flags, here.flat_map(&.packages)), nil} unless here.empty?
      elsewhere.each do |b|
        if b.supported
          checks << {"lib/#{b.packages.first} for #{b.target}", with_packages(flags, b.packages), b.target}
        else
          @error.puts "zane: note: `#{b.packages.first}` does not run on this machine, so it is not checked"
        end
      end
      checks
    end

    # The flags of the library packages that run on *target*, or nil when none does.
    private def library_build_on(target : String) : Array(String)?
      return if layout.libs.empty?
      flags = library_build
      builds = Supported.builds(flags, target, compiler) if Supported.asked?(flags)
      return flags unless builds
      kept = builds.select { |b| b.supported && own?(b.packages.first) }
      with_packages(flags, kept.flat_map(&.packages)) unless kept.empty?
    end

    # Whether the package *id* belongs to the project, not to a dependency.
    private def own?(id : String) : Bool
      !id.includes?('%')
    end

    # A build's *flags* with *packages* alone, which hold each package that
    # one of them imports.
    private def with_packages(flags : Array(String), packages : Enumerable(String)) : Array(String)
      only = Reached.only(flags, packages.to_set)
      id = Compiler.values(only, "--package").first.partition('=')[0]
      import_limited(only, id, id.rpartition('.')[2])
    end

    # The target that the root of *flags* is built for, the host when nil, and
    # its dynamic library's extension, for a build asked to be for *target*.
    private def built_for(flags : Array(String), target : String?) : {String?, String}
      built = Supported.builds(flags, target, compiler).try(&.first?) if Supported.asked?(flags)
      chosen = built ? built.target : target
      {chosen, built.try(&.extension) || Target.library_extension(chosen || Target::HOST)}
    end

    # A program's or plugin's build: its package first, the root, with the
    # project's top-level library packages and its dependencies' public
    # shelves to import, started with the build's arguments. The
    # dependencies are compiled with them too, since an exported lambda has
    # the rights of root-package code wherever it is declared (spec
    # packages.md §6.1, §8.4); `Graph#objects` says how the cache keeps them.
    private def program_build(program : Layout::Program) : Array(String)
      g = graph
      id = layout.program_id(program)
      own = layout.program_imports.map { |path, target| {path, target.path} }
      flags = Compiler.root_flags(true) + region_flags + build_argument_flags + ["--package", "#{id}=#{program.dir}"] + library_flags(g) +
              g.import_flags(id, own + g.shelf_imports(g.direct))
      import_limited(flags, id, program.name)
    end

    # A test build: the test package first, the root, importing what a user
    # of the packages it tests imports, and the public shelves of `deps`
    # and `test-deps` (packages.md §7.3).
    private def test_build(test : Layout::Test) : Array(String)
      g = test_graph
      own = layout.test_imports(test).map { |path, target| {path, target.path} }
      flags = Compiler.root_flags(true) + region_flags + build_argument_flags + ["--package", "#{Project::TEST_PACKAGE}=#{test.dir}"] + library_flags(g) +
              g.import_flags(Project::TEST_PACKAGE, own + g.shelf_imports(g.direct + g.test_direct))
      import_limited(flags, Project::TEST_PACKAGE, Project::TEST_PACKAGE)
    end

    # A build's *flags* for *target*, the host when nil, with the flags for the
    # C archives its packages name by URL, which are downloaded first when the
    # cache lacks them (spec ffi.md §2.4). Every compiler run that reads a
    # package's C needs them, a check included. A build that is bound to fail
    # gets none.
    private def with_archives(flags : Array(String), target : String? = nil) : Array(String)
      return flags if @reached.failed?(flags)
      flags + @archives.flags(flags, target || Target::HOST) { compiler }
    end

    # Writes what is held of the compiler's diagnostics once a run ends with
    # *status*. After a failed run, each C archive that had changed in the
    # cache, which the compiler refuses, is removed and reported.
    private def finished(status : Int32) : Nil
      diagnostics.flush
      @archives.remove_changed.each { |text| @error.puts "zane: note: #{text}" } unless status == 0
    end

    # The name of the check of the library packages.
    LIBRARIES = "the library packages"

    # The builds `zane check` checks, each named as its progress line names
    # it: the library packages, each program and each test package. Each has
    # the target `zane build` builds it for.
    private def checked_builds : Array({String, Array(String)})
      checked_flags.map { |what, flags, target| {what, target_flags(target) + with_archives(narrow(flags), target)} }
    end

    # The same builds with every package each may import, reached or not, and
    # the target of each, the host when nil.
    private def checked_flags : Array({String, Array(String), String?})
      here, elsewhere = library_builds.partition(&.[2].nil?)
      builds = here
      layout.programs.each do |p|
        flags = program_build(p)
        builds << {"bin/#{p.name}/", flags, built_for(flags, nil)[0]}
      end
      layout.tests.each { |t| builds << {"test/#{t.label}/", test_build(t), nil} }
      # Last, since this machine may lack the tools of another target.
      builds + elsewhere
    end

    # A build's *flags* with only the packages it reaches (spec ffi.md §2.4).
    private def narrow(flags : Array(String)) : Array(String)
      narrowed = @reached.narrow(flags) { compiler }
      id = Compiler.values(flags, "--package").first.partition('=')[0]
      import_limited(narrowed, id, id.rpartition('.')[2])
    end

    # Once any `--import` is given, each package imports only what its own
    # `--import` flags give it (compiler docs/design/separate-compilation.md
    # C10). *flags*, or, when no package of the build imports anything, *flags*
    # with the package *id* given its own name *name* to import, so the rule
    # still holds.
    private def import_limited(flags : Array(String), id : String, name : String) : Array(String)
      Compiler.values(flags, "--import").any? ? flags : flags + ["--import", "#{id}:#{name}=#{id}"]
    end

    # Builds *flags* optimized for *target*, the host when nil, into *path*,
    # a dynamic library when *plugin*, and returns the compiler's exit status.
    # *what* names the package built, such as `bin/app/`. Every package the
    # build reaches, a dependency's included, is compiled from its source with
    # it as one unit (spec dependencies.md §12.1), so the build takes no
    # objects, from a release or from the cache.
    private def build(what : String, flags : Array(String), g : Graph, target : String?, path : Path, plugin : Bool) : Int32
      flags = narrow(flags)
      status = check_unlisted(what, flags)
      return status unless status == 0
      Dir.mkdir_p(path.parent)
      args = [plugin ? "--library" : "--build", path.to_s]
      args.concat(target_flags(target))
      args << "--optimize"
      flags = with_archives(flags, target)
      summary = "Compiled #{what}, optimized"
      summary += ", with its dependencies from source" if Reached.packages(flags).any?(&.includes?('%'))
      Progress.current.run("Compiling #{what}, optimized", summary, @output, g.without_dependency_warnings(diagnostics)) do |output, error|
        run_as_one_unit(args, flags, output, error)
      end.tap { |status| finished(status) }
    end

    # Runs the compiler on *args* and the build *flags*, made as one unit, with
    # each dependency's package shown in its diagnostics by the package's own
    # name.
    private def run_as_one_unit(args : Array(String), flags : Array(String), output : IO, error : IO) : Int32
      said = IO::Memory.new
      status = compiler.run(args + OneUnit.flags(flags), output, said)
      error << OneUnit.shown(said.to_s, flags)
      status
    end

    # Checks *flags* when the compiler could not list the packages they
    # reach, and returns its exit status. The check reports why, such as a
    # syntax error, before a dependency is fetched or compiled for the build.
    private def check_unlisted(what : String, flags : Array(String)) : Int32
      return 0 unless @reached.failed?(flags)
      Progress.current.run("Checking #{what}", "Checked #{what}", @output, diagnostics) do |output, error|
        compiler.run(["--check"] + flags, output, error)
      end.tap { |status| finished(status) }
    end

    # Builds *flags* for *target*, the host when nil, into *path* and runs it
    # with *args*, as `run` and `test` do (docs/design/cli.md §2.4), returning its exit
    # status, or the compiler's when the build failed. The program starts as
    # the faster build, tier 0, while tier 1, the program optimized, is built
    # beside it into a library tier 0 loads once it is there.
    #
    # The tier-0 build finds the packages it reaches itself. The compiler is
    # asked for them beforehand only when the cache may lack a C archive a
    # package names, so that `zane` downloads none that the build does not
    # reach.
    private def build_and_run(what : String, flags : Array(String), g : Graph, target : String?, path : Path, args : Array(String)) : Int32
      started = Time.utc
      File.delete?(KeptBuild.path(path))
      if archives = @archives.ready(flags, target || Target::HOST, compiler)
        flags += archives
      else
        flags = narrow(flags)
        status = check_unlisted(what, flags)
        return status unless status == 0
        flags = with_archives(flags, target)
      end
      Dir.mkdir_p(path.parent)
      tier_library(path, target)
      summary = "Compiled #{what}; its optimized build starts in the background"
      status = Progress.current.run("Compiling #{what}", summary, @output, diagnostics) do |output, error|
        status, flags = build_choosing_objects(flags, target, path, g, output, error, started)
        status
      end
      finished(status)
      status == 0 ? launch_beside_tier1(target, path, flags, args) : status
    end

    # Runs the program at *path*, built for *target*, with *args* while tier 1
    # of *flags* is built. A tier-1 build still going when the program ends is stopped.
    private def launch_beside_tier1(target : String?, path : Path, flags : Array(String), args : Array(String)) : Int32
      library = tier_library(path, target)
      compiler.run_beside(["--tier-up", library.to_s] + target_flags(target) + flags) { launch(target, path, library, args) }
    end

    # Runs the program at *path*, built for *target*, with *args*. The program
    # loads tier 1 from *library* once it is there. Whether this machine can
    # start a program for another target, as Wine or Rosetta lets it, shows
    # only when the system is asked to.
    private def launch(target : String?, path : Path, library : Path, args : Array(String)) : Int32
      env = Wsl.environment("ZANE_TIER_UP", library) if target && Target.windows?(target)
      Compiler.launch(path.to_s, args, env: env || {"ZANE_TIER_UP" => library.to_s},
        input: Process::Redirect::Inherit, output: @output, error: @error)
    rescue error : UserError
      raise error unless target
      raise UserError.new("#{error.message}\nthe program is built for #{target}, which this machine may be unable to run; " \
                          "`zane build --target #{target}` builds it to run on another")
    end

    # The compiler's flags for a build for *target*, none for the host.
    private def target_flags(target : String?) : Array(String)
      target ? ["--target", target] : [] of String
    end

    # Runs the program that an earlier `run` or `test` built for *target* and
    # left at *path* with *args*, or returns nil when a file it was built from has changed
    # (`KeptBuild`). Its tier 1 is the earlier command's, and is built in the
    # background when that command ended before it was done. It shows the
    # build's warnings again.
    private def run_unchanged(target : String?, path : Path, args : Array(String)) : Int32?
      return unless kept = KeptBuild.unchanged(path, kept_key)
      diagnostics << kept.warnings
      diagnostics.flush
      library = library_beside(path, target)
      return launch(target, path, library, args) if File.exists?(library)
      launch_beside_tier1(target, path, kept.flags, args)
    end

    private def kept_key : String
      KeptBuild.key(workspace.root, compiler.path, build_argument_flags)
    end

    # Runs the tier-0 build of *flags* for *target* into *path*. Once it has checked the
    # program, it writes the packages the program reaches and the places it
    # writes back into, and the dependencies' objects are picked from them while
    # the build goes on. Returns the compiler's exit status and *flags* with
    # only the packages reached.
    private def build_choosing_objects(flags : Array(String), target : String?, path : Path, g : Graph, output : IO, error : IO, started : Time) : {Int32, Array(String)}
      dir = workspace.out_dir / "write-backs"
      Dir.mkdir_p(dir)
      file = dir / "#{path.parent.basename}-#{path.basename}-#{Random::Secure.hex(8)}"
      inputs, reached = Path["#{file}.inputs"], Path["#{file}.reached"]
      narrowed = flags
      args = ["--build", path.to_s, "--tiered"] + target_flags(target) + flags + ["--link-after", file.to_s, "--inputs", inputs.to_s]
      said = IO::Memory.new
      status = compiler.run_linking_after(file, args, output, said) do
        packages = File.read_lines(reached).reject(&.empty?).to_set
        id = Compiler.values(flags, "--package").first.partition('=')[0]
        narrowed = import_limited(Reached.only(flags, packages), id, id.rpartition('.')[2])
        places = file if g.compiled_for_build?(target || Target::HOST, compiler, packages)
        links = Progress.current.during do
          g.link_flags(target || Target::HOST, compiler, packages, write_backs: places, arguments: @build_arguments)
        end
        links.each_slice(2).map(&.[1]).to_a
      end
      text = said.to_s
      if status != 0 && text.starts_with?("usage: zanec") && !text.includes?("--link-after")
        raise UserError.new("the compiler at #{compiler.path} is too old for this `zane` to run a program with; " \
                            "`zane toolchain update` moves the project to the newest compiler release")
      end
      error << text
      if status == 0 && File.exists?(inputs)
        warnings = String.build { |all| Commands.report(g, all); all << text }
        roots = [workspace.root] + g.path_roots
        KeptBuild.keep(path, kept_key, narrowed, warnings, File.read_lines(inputs) + [compiler.path], roots, @started, started)
      end
      {status, narrowed}
    ensure
      {file, inputs, reached}.each { |f| File.delete?(f) if f }
    end

    # Where tier 1 of the program at *path* goes: a library beside it, named
    # as *target* names one. What an earlier build left there is removed
    # first, so the program never loads a library of another build, or
    # one a stopped build left half made.
    private def tier_library(path : Path, target : String?) : Path
      library = library_beside(path, target)
      [library, Path["#{library}.partial"]].each { |f| File.delete?(f) }
      FileUtils.rm_rf(Path["#{library}.work"])
      library
    end

    private def library_beside(path : Path, target : String?) : Path
      path.parent / "#{path.basename(".exe")}.tier1#{Target.library_extension(target || Target::HOST)}"
    end

    # The program's file in `out/<dir>/`, named *name*, with `.exe` when
    # *target* (the host when nil) is Windows.
    private def output_in(dir : String, name : String, target : String?) : Path
      windows = Target.windows?(target || Target::HOST)
      workspace.out_dir / dir / (windows ? "#{name}.exe" : name)
    end

    # The program packages *name* picks: the program it names, or every program.
    private def programs(name : String?) : Array(Layout::Program)
      all = layout.programs
      if all.empty?
        raise UserError.new("#{workspace.title} has no program to build: a program package is a directory of bin/; check library packages with `zane check`")
      end
      return all unless name
      [all.find { |p| p.name == name } || raise UserError.new("bin/#{name}/ is no program; the programs are #{all.map(&.name).join(", ")}")]
    end

    abstract def run : Int32
  end

  # `zane check` (§2.2): semantics and nothing after it, for the library
  # packages, each program and each test package.
  class Check < ProjectCommand
    def usage : String
      "usage: zane check"
    end

    def run : Int32
      builds = checked_builds
      compile_commands(builds.map(&.[1])) if c_code?
      builds.each do |what, flags|
        status = Progress.current.run("Checking #{what}", "Checked #{what}", @output, diagnostics) do |output, error|
          compiler.run(["--check"] + flags, output, error)
        end.tap { |status| finished(status) }
        return status unless status == 0
      end
      0
    end
  end

  class Check
    # Whether any of the project's packages holds C: a `.c` file or a
    # `package.coda` in its directory.
    private def c_code? : Bool
      dirs = layout.libs.map(&.dir) + layout.programs.map(&.dir) + layout.tests.map(&.dir)
      dirs.any? { |d| Dir.children(d).any? { |f| f.ends_with?(".c") || f == "package.coda" } }
    end

    # The project's `compile_commands.json` (§2.2): the compilation database
    # of its packages' C sources, which an editor's C language server reads,
    # merged from each build's, each source once. What a build cannot list,
    # as a `package.coda` the build refuses, is the check's to report, so it is not
    # reported here too. `zane_ffi.h` is copied to `include/` of zane's
    # home, a place that does not move, for an editor set up by hand.
    private def compile_commands(builds : Array(Array(String))) : Nil
      entries = {} of String => JSON::Any
      builds.each do |flags|
        file = File.tempname("zane-commands", ".json")
        begin
          next unless compiler.run(["--compile-commands", file] + flags, IO::Memory.new, IO::Memory.new) == 0
          JSON.parse(File.read(file)).as_a.each { |e| entries[e["file"].as_s] ||= e }
        rescue JSON::ParseException | File::Error
        ensure
          File.delete?(file)
        end
      end
      return if entries.empty?
      # Written whole beside it and renamed over it, so an editor never
      # reads half a database.
      database = workspace.root / "compile_commands.json"
      partial = Path["#{database}.partial"]
      File.write(partial, "#{entries.values.to_pretty_json}\n")
      File.rename(partial, database)
      stable_header(entries.values.first)
    rescue error : File::Error
      @error.puts "zane: warning: compile_commands.json could not be written: #{error.message}"
    end

    # `zane_ffi.h` from the directory an entry's `-isystem` names, copied to
    # `include/` of zane's home when it differs.
    private def stable_header(entry : JSON::Any) : Nil
      arguments = entry["arguments"].as_a.map(&.as_s)
      arguments.each_cons_pair do |flag, dir|
        next unless flag == "-isystem"
        header = Path[dir] / "zane_ffi.h"
        next unless File.file?(header)
        target = Home.dir / "include" / "zane_ffi.h"
        text = File.read(header)
        return if File.file?(target) && File.read(target) == text
        Home.make(target.parent)
        # Renamed into place whole, since a compiler that another `zane` runs
        # may be reading the header.
        partial = target.parent / ".#{target.basename}.#{Random::Secure.hex(4)}"
        begin
          File.write(partial, text)
          File.rename(partial, target)
        ensure
          File.delete?(partial)
        end
        return
      end
    end
  end

  # `zane build [PROGRAM] [--target T] [-o OUT] [--build-argument A ...]` (§2.3): every package
  # of `bin/`, or only the package you name, a program into an executable and a
  # plugin into a dynamic library.
  class Build < ProjectCommand
    @target : String? = nil
    @path : Path? = nil
    @program : String? = nil

    def usage : String
      "usage: zane build [PROGRAM] [--target TRIPLE] [-o OUT] [--build-argument ARGUMENT ...]"
    end

    private def options(p : OptionParser) : Nil
      p.on("--target TRIPLE", "The target to build for, such as wasm32 or x86_64-windows-gnu, instead of the host or the one target the packages run on") { |v| @target = v }
      p.on("-o OUT", "Where to write the program, instead of out/<target>/<name>") { |v| @path = Path[v].expand }
      build_argument_option(p)
    end

    private def positional(rest : Array(String)) : Nil
      raise UserError.new("build takes one program\n#{usage}") if rest.size > 1
      @program = rest.first?
    end

    def run : Int32
      chosen = programs(@program)
      if @path && chosen.size > 1
        raise UserError.new("-o names one file, and the project has #{chosen.size} programs; name the one to build")
      end
      chosen.each do |program|
        plugin = plugin?(program)
        flags = program_build(program)
        target, extension = built_for(flags, @target)
        dir = target || "host"
        path = @path || (plugin ? workspace.out_dir / dir / "#{program.name}#{extension}" : output_in(dir, program.name, target))
        status = build("bin/#{program.name}/", flags, graph, target, path, plugin)
        return status unless status == 0
        @output.puts "Built #{shown(path)}"
      end
      0
    end

    private def shown(path : Path) : String
      path.relative_to?(Path[Dir.current]).try(&.to_s) || path.to_s
    end
  end

  # `zane run [PROGRAM] [--target T] [--build-argument A ...] [-- ARGS]` (§2.4): builds a program
  # and runs it with *ARGS*, starting it as soon as the faster build is
  # made (`build_and_run`), or at once when nothing it is built from has
  # changed (`run_unchanged`), and exits with its status. It builds into
  # `out/run/`, or `out/run/<target>/` for another target than the host, so it
  # never replaces the programs `zane build` made.
  class Run < ProjectCommand
    # The target when it is not the host.
    @target : String? = nil
    @program_args = [] of String
    @program : String? = nil

    def usage : String
      "usage: zane run [PROGRAM] [--target TRIPLE] [--build-argument ARGUMENT ...] [-- ARGS]"
    end

    private def options(p : OptionParser) : Nil
      p.on("--target TRIPLE", "The target to build for, instead of the host") do |v|
        target = triple(v)
        @target = target == Target::HOST ? nil : target
      end
      build_argument_option(p)
    end

    private def positional(rest : Array(String)) : Nil
      raise UserError.new("run takes one program\n#{usage}") if rest.size > 1
      @program = rest.first?
    end

    private def arguments(after : Array(String)) : Nil
      @program_args = after
    end

    def run : Int32
      # `zane` never runs a plugin, so only a program has a record, and `zane`
      # reads it before asking the compiler whether the package is a plugin.
      if (named = programs(@program)).size == 1
        status = run_unchanged(@target, output(named.first), @program_args)
        return status if status
      end
      chosen = runnable
      if chosen.size > 1
        raise UserError.new("the project has #{chosen.size} programs, #{chosen.map(&.name).join(", ")}; name the one to run")
      end
      program = chosen.first
      path = output(program)
      run_unchanged(@target, path, @program_args) ||
        build_and_run("bin/#{program.name}/", program_build(program), graph, @target, path, @program_args)
    end

    private def output(program : Layout::Program) : Path
      dir = "run"
      @target.try { |target| dir = File.join(dir, target) }
      output_in(dir, program.name, @target)
    end

    # The packages the command could run: the package named, or every package of
    # `bin/`, without the plugin packages, which only a host runs.
    private def runnable : Array(Layout::Program)
      plugins, runnable = programs(@program).partition { |p| plugin?(p) }
      return runnable unless runnable.empty?
      raise UserError.new("#{plugins.map { |p| "bin/#{p.name}/" }.join(", ")} #{plugins.size == 1 ? "is a plugin package, which has" : "are plugin packages, which have"} no `main` to run; `zane build` makes the dynamic library a host loads")
    end
  end

  # `zane test [TEST] [-- ARGS]` (§2.5): runs each test package, or only the
  # test package named by its directory under `test/`, as `run` runs a
  # program (`build_and_run`), into `out/test/`, with *ARGS*. Each test package is
  # the root of its own build (spec packages.md §7.2). It exits with the
  # status of the test package it ran, or 1 when any of several failed.
  class Test < ProjectCommand
    @program_args = [] of String
    @test : String? = nil

    def usage : String
      "usage: zane test [TEST] [--build-argument ARGUMENT ...] [-- ARGS]"
    end

    private def options(p : OptionParser) : Nil
      build_argument_option(p)
    end

    private def positional(rest : Array(String)) : Nil
      raise UserError.new("test takes one test package\n#{usage}") if rest.size > 1
      @test = rest.first?.try(&.rchop('/'))
    end

    private def arguments(after : Array(String)) : Nil
      @program_args = after
    end

    def run : Int32
      all = layout.tests
      if all.empty?
        raise UserError.new("#{workspace.title} has no test package: a test package is a directory of test/ holding .zn files that declare `package #{Project::TEST_PACKAGE}` and a `main`")
      end
      if name = @test
        test = all.find { |t| t.label == name } ||
               raise UserError.new("test/#{name}/ is no test package; the test packages are #{all.map(&.label).join(", ")}")
        return run_test(test)
      end
      failed = [] of String
      all.each do |test|
        @output.puts "Testing test/#{test.label}/"
        failed << test.label unless run_test(test) == 0
      end
      if failed.empty?
        @output.puts "#{count(all.size)} passed."
        0
      else
        @output.puts "#{failed.size} of #{count(all.size)} failed: #{failed.join(", ")}"
        1
      end
    end

    private def run_test(test : Layout::Test) : Int32
      path = output_in("test", test.label.tr("/", "."), nil)
      run_unchanged(nil, path, @program_args) ||
        build_and_run("test/#{test.label}/", test_build(test), test_graph, nil, path, @program_args)
    end

    private def count(n : Int32) : String
      n == 1 ? "1 test package" : "#{n} test packages"
    end
  end

  # `zane clean` (§2.6).
  class Clean < ProjectCommand
    def usage : String
      "usage: zane clean"
    end

    def run : Int32
      built = Workspace.find(@dir).out_dir
      FileUtils.rm_r(built) if Dir.exists?(built)
      0
    rescue error : File::Error
      raise UserError.new("cannot remove #{error.file}: #{error.os_error.try(&.message) || error.message}")
    end
  end
end

module Zane::Commands
  # `zane builds` (§2.7): the builds `zane check` checks, as JSON on
  # standard output, for an editor's language server to check the project
  # as `zane check` does. Each build has the label `zane check` shows and the
  # compiler flags it passes, without `--check`.
  class Builds < ProjectCommand
    def usage : String
      "usage: zane builds"
    end

    def run : Int32
      # An editor offers the packages a build does not import yet, so each
      # build keeps every package. Only the archives of the packages it
      # reaches are downloaded.
      # A package that does not run on a build's target is no part of it.
      builds = checked_flags.map do |label, flags, target|
        archives = with_archives(narrow(flags), target).last(2)
        flags = target_flags(target) + running_on(flags, target)
        flags += archives if archives.first? == "--archives"
        {"label" => label, "flags" => flags}
      end
      @output.puts({"builds" => builds}.to_json)
      0
    end

    # A build's *flags* without the packages that do not run on *target*, the
    # host when nil.
    private def running_on(flags : Array(String), target : String?) : Array(String)
      return flags unless Supported.asked?(flags)
      every = flags.map { |flag| flag == "--root" ? "--no-root" : flag }
      builds = Supported.builds(every, target || Target::HOST, compiler)
      # A root that does not run on it is the check's to report.
      return flags unless builds && builds.first.supported
      with_packages(flags, builds.select(&.supported).map(&.packages.first))
    end
  end
end
