require "file_utils"
require "./c_archives"
require "./cache"
require "./compiler"
require "./compiler_release"
require "./errors"
require "./git"
require "./home"
require "./layout"
require "./manifest"
require "./package_url"
require "./progress"
require "./reached"
require "./sha256"
require "./remap"
require "./target"
require "./warnings"
require "./workspace"

module Zane
  # Every package a project depends on, directly or not, read from the
  # manifests of the pinned commits (spec dependencies.md §9, §13). Each
  # version of a package is a package of its own, so versions are linked side
  # by side (§11) unless the project remaps them onto one (§15).
  class Graph
    # Where a package's code comes from (§2.1). Only the project's own
    # manifest chooses; every package reached only through another is
    # `Release`.
    enum From
      Release
      Source
      Path
    end

    # One version of one package, a project whose library packages are
    # linked. *key* is the key it was first reached by, and *entry* its
    # place in the cache, which a path dependency has none of.
    record Package, key : String, url : PackageUrl, tag : String, commit : String,
      from : From, manifest : Manifest, entry : CacheEntry?, layout : Layout do
      # The text its symbols carry in place of the `!` placeholder (§6.1).
      def stamp : String
        url.stamp(tag)
      end

      # The name the compiler gives one of its library packages: the stamp,
      # then the package's path (compiler docs/design/separate-compilation.md
      # C10).
      def id(library : Layout::Lib) : String
        "#{stamp}#{library.path}"
      end

      # The URL and tag that identify this version of the package.
      def node : String
        Graph.node(url, tag)
      end
    end

    # A dependency as a package's manifest records it: the key it names the
    # package by, and the version it pins. The key is also the first part of
    # the import path of each of the dependency's public shelves (spec
    # dependencies.md §8).
    record Edge, key : String, package : Package do
      # The import path of *shelf*, one of the dependency's public shelves,
      # in the sources of the project whose manifest holds the key: `std.core`.
      def import_path(shelf : Layout::Lib) : String
        "#{key}.#{shelf.name}"
      end
    end

    def self.node(url : PackageUrl, tag : String) : String
      "#{url.normalized} #{tag}"
    end

    # Where the project's `test-deps` edges are kept, beside its own
    # dependencies under "".
    TEST_EDGES = "#test"

    # Every version the manifests pin, each after every package it depends
    # on.
    getter packages = [] of Package

    # The URLs in the project's `remaps` that name no package of the graph,
    # which are likely stale (§2.1).
    getter stale_remaps = [] of String

    # Informational notes from resolving the graph, such as versions whose
    # patterns differ and so are not all collapsed (§15.4).
    getter notes = [] of String

    @nodes = {} of String => Package
    # Which URL each identity hash belongs to, so no two URLs share an identity hash (§6.1).
    @hashes = {} of String => String
    # What each version depends on, as its manifest pins it; the project's
    # own dependencies are under "".
    @edges = {} of String => Array(Edge)
    # The project's own dependencies, whose `from` fields set where their
    # code comes from (§2.1), by version.
    @top = {} of String => Dependency
    # Each version remapping displaced, and the version chosen in its place.
    @chosen = {} of String => Package
    # The targets whose objects from the cache the progress display named.
    @noted = Set(String).new
    # Each release's prebuilt objects for a target, as `CacheEntry#objects`
    # gave them, nil for one compiled from source instead, by node and
    # target, so they are fetched once and the fallback is noted once.
    @prebuilt = {} of {String, String} => {Array(Path), Bool}?

    # Reads the graph of *workspace*, whose packages *layout* lays out.
    # *packages* is the cache. When *test*, it is the graph of a test build,
    # which the project's `test-deps` join (spec dependencies.md §13); a
    # dependency's own `test-deps` never do. *archives* provides the C archives
    # that a dependency compiled here names by URL.
    def initialize(@workspace : Workspace, @layout : Layout, @packages_dir : Path = Home.packages, @test : Bool = false,
                   @archives : CArchives = CArchives.new, @reached : Reached = Reached.new)
      manifest = @workspace.manifest
      top = @test ? manifest.all_deps : manifest.deps
      top.each do |dep|
        node = Graph.node(PackageUrl.parse(manifest.resolutions[dep.key].url), dep.version)
        if (other = @top[node]?) && other.from != dep.from
          raise UserError.new("`#{other.key}` and `#{dep.key}` are one version, #{node}, but come from `#{other.from}` and `#{dep.from}`; " \
                              "a program links one copy of a version, so give both keys one `from`")
        end
        @top[node] = dep
      end
      visit(manifest, "", [] of String, manifest.deps)
      visit(manifest, TEST_EDGES, [] of String, manifest.test_deps) if @test
      check_compilers
      @stale_remaps = manifest.remaps.reject do |url|
        normalized = PackageUrl.parse(url).normalized
        @packages.any? { |p| p.url.normalized == normalized }
      end
      remap
    end

    # The directories of the path dependencies, the only packages of the graph
    # whose files may change.
    def path_roots : Array(Path)
      @packages.select(&.from.path?).map(&.manifest.root)
    end

    # *warnings*, leaving out a warning in the C of a dependency, which is for
    # the dependency's author to fix. The compiler gives none for a package that
    # has a stamp, and a build made as one unit has no stamps.
    def without_dependency_warnings(warnings : Warnings) : Warnings
      warnings.leave_out(linked.map(&.layout.root.to_s))
    end

    # The dependencies the project's manifest pins, in its order.
    def direct : Array(Edge)
      @edges[""]? || [] of Edge
    end

    # The project's `test-deps`, in its order, in the graph of a test build.
    def test_direct : Array(Edge)
      @edges[TEST_EDGES]? || [] of Edge
    end

    # The dependencies *package*'s manifest pins, in its order.
    def dependencies(package : Package) : Array(Edge)
      @edges[package.node]? || [] of Edge
    end

    # The version remapping links in place of *package*, if it displaced it.
    def chosen(package : Package) : Package?
      @chosen[package.node]?
    end

    # *package*, or the version chosen in its place.
    def resolved(package : Package) : Package
      chosen(package) || package
    end

    # True when the graph holds some version of the package at *url*.
    def package?(url : PackageUrl) : Bool
      @packages.any? { |p| p.url.normalized == url.normalized }
    end

    # The versions a program links: those the project reaches once each
    # displaced version is replaced by its chosen one, each after every
    # package it depends on.
    def linked : Array(Package)
      @linked ||= begin
        order = [] of Package
        link(direct + test_direct, order, Set(String).new)
        order
      end
    end

    private def link(edges : Array(Edge), order : Array(Package), seen : Set(String)) : Nil
      edges.each do |edge|
        package = resolved(edge.package)
        next if seen.includes?(package.node)
        seen << package.node
        link(dependencies(package), order, seen)
        order << package
      end
    end

    @linked : Array(Package)?

    private def visit(manifest : Manifest, parent : String, chain : Array(String),
                      deps : Array(Dependency) = manifest.deps) : Nil
      edges = @edges[parent] = [] of Edge
      deps.each do |dep|
        resolution = manifest.resolutions[dep.key]
        url = PackageUrl.parse(resolution.url)
        if chain.includes?(url.normalized)
          cycle = (chain + [url.normalized]).skip_while { |u| u != url.normalized }
          raise UserError.new("the packages depend on each other in a cycle: #{cycle.join(" -> ")}")
        end
        node = Graph.node(url, dep.version)
        if seen = @nodes[node]?
          unless seen.commit.starts_with?(resolution.commit) || resolution.commit.starts_with?(seen.commit)
            raise UserError.new("#{url} #{dep.version} is pinned to both #{seen.commit} and #{resolution.commit} " \
                                "(by #{manifest.root}); one tag is one commit")
          end
          edges << Edge.new(dep.key, seen)
          next
        end
        top = @top[node]?
        package = load(top || dep, resolution, url, from(top), manifest)
        check(package)
        @nodes[node] = package
        edges << Edge.new(dep.key, package)
        visit(package.manifest, node, chain + [url.normalized])
        @packages << package
      end
    end

    # Where a version's code comes from: the project's choice for one of its
    # own dependencies, and the release for any other (§2.1).
    private def from(top : Dependency?) : From
      if top.nil? || top.release?
        From::Release
      elsif top.source?
        From::Source
      else
        From::Path
      end
    end

    private def load(dep : Dependency, resolution : Resolution, url : PackageUrl, from : From, parent : Manifest) : Package
      if from.path?
        dir = Path[dep.from].expand(@workspace.root)
        unless File.file?(dir / Manifest::FILE)
          raise UserError.new("`#{dep.key}` comes from #{dep.from}, which holds no #{Manifest::FILE}")
        end
        manifest = Manifest.load(dir)
        return Package.new(dep.key, url, dep.version, resolution.commit, from, manifest, nil, Layout.new(dir))
      end
      entry = CacheEntry.new(url, dep.version, @packages_dir)
      source = entry.source(resolution.commit)
      manifest = Manifest.load(source)
      Package.new(dep.key, url, dep.version, resolution.commit, from, manifest, entry, Layout.new(source))
    rescue error : UserError
      raise error if error.message.try(&.starts_with?("security error"))
      raise UserError.new("#{dep.key} (#{resolution.url} #{dep.version}, required by #{parent.root}): #{error.message}")
    end

    # The rules a package must keep to be part of the graph.
    private def check(package : Package) : Nil
      if package.layout.public_libs.empty?
        raise UserError.new("`#{package.key}` (#{package.url}) has no public shelf, so a project has nothing to import from it")
      end
      hash = package.url.identity_hash
      if (other = @hashes[hash]?) && other != package.url.normalized
        raise UserError.new("#{other} and #{package.url} have the same identity hash, so their symbols would collide")
      end
      @hashes[hash] = package.url.normalized
    end

    # The project's compiler builds every package of the graph, so each
    # package's `zane-version`, the oldest compiler that builds it, must be
    # of the same major and no newer (spec dependencies.md §14).
    private def check_compilers : Nil
      tag = @workspace.zane_version
      major, minor = CompilerRelease.version(tag).not_nil!
      # Each problem, and the minor that would solve it when a newer compiler
      # of the project's major would.
      problems = @packages.compact_map do |p|
        needed = p.manifest.zane_version
        what = "`#{p.key}` (#{p.url} #{p.tag})"
        unless needed
          next({"#{what} has no `zane-version`", nil})
        end
        version = CompilerRelease.version(needed)
        if version.nil?
          {"#{what} names `#{needed}` as its compiler, which is not a compiler release", nil}
        elsif version[0] != major
          {"#{what} is built by compiler major #{version[0]} (#{needed}), and the project by major #{major}", nil}
        elsif version[1] > minor
          {"#{what} needs compiler #{needed} or later", version[1]}
        end
      end
      return if problems.empty?
      fixes = problems.compact_map(&.[1])
      hint = fixes.size == problems.size ? "; `zane toolchain update v#{major}.#{fixes.max}` moves the project to a compiler that builds them" : ""
      raise UserError.new("the project is built by compiler #{tag}, which builds every package it depends on: " \
                          "#{problems.map(&.[0]).join("; ")}. A program is built by one compiler, so every package must share " \
                          "the project compiler's major and need a compiler no newer than it#{hint}")
    end

    # Collapses the versions of each package the project lists in `remaps`
    # whose patterns make them interchangeable (§15.3).
    private def remap : Nil
      listed = @workspace.manifest.remaps.map { |u| PackageUrl.parse(u).normalized }
      @packages.group_by(&.url.normalized).each do |url, versions|
        next unless listed.includes?(url) && versions.size > 1
        result = Remap.select(versions.map { |p| {p.tag, p.manifest.version_pattern} })
        result.chosen.each do |displaced, chosen|
          @chosen[Graph.node(versions[0].url, displaced)] = versions.find! { |p| p.tag == chosen }
        end
        if divergent = result.divergent
          patterns = divergent.map { |tag, pattern| "#{tag} declares #{pattern}" }.join(", ")
          @notes << "the versions of #{versions[0].url} declare different version-patterns (#{patterns}), " \
                    "so only those that share one are linked as one"
        end
      end
    end

    # The compiler's flags for the packages the project depends on: for each
    # version linked, `--package` for each of its library packages, and
    # `--import` for each package it may import, among its own project's
    # packages and its dependencies' public shelves (packages.md §4.3). A key
    # that named a displaced version names its chosen one.
    def package_flags : Array(String)
      flags = [] of String
      linked.reverse_each do |p|
        p.layout.libs.each { |l| flags.push("--package", "#{p.id(l)}=#{l.dir}") }
      end
      linked.reverse_each { |p| flags.concat(project_imports(p, dependencies(p), remapped: true)) }
      flags
    end

    # The imports of *package*'s library packages: the packages of its own
    # project each may import, and the public shelves of *edges*.
    private def project_imports(package : Package, edges : Array(Edge), remapped : Bool) : Array(String)
      package.layout.libs.flat_map do |l|
        own = package.layout.imports(l).map { |path, target| {path, package.id(target)} }
        import_flags(package.id(l), own + shelf_imports(edges, remapped))
      end
    end

    # Each public shelf of *edges*' packages: its import path, `std.core`,
    # and the name the compiler knows it by. A remapped edge keeps the
    # shelves of the version it pins, each found in the version chosen in its
    # place.
    def shelf_imports(edges : Array(Edge), remapped : Bool = true) : Array({String, String})
      edges.flat_map do |e|
        target = remapped ? resolved(e.package) : e.package
        e.package.layout.public_libs.map do |l|
          found = target.layout.public_libs.find { |t| t.name == l.name }
          unless found
            raise UserError.new("#{e.package.url} #{target.tag}, linked in place of #{e.package.tag}, has no public shelf `#{l.name}`, " \
                                "which #{e.package.tag} has; `zane unremap #{e.package.url}` links each version as it is")
          end
          {e.import_path(l), target.id(found)}
        end
      end
    end

    # `--import` flags giving the package *from* each of *imports*, an
    # import path and the package it names.
    def import_flags(from : String, imports : Array({String, String})) : Array(String)
      imports.flat_map { |path, target| ["--import", "#{from}:#{path}=#{target}"] }
    end

    # The name the compiler gives the file of an object's C modules'
    # hashes (compiler docs/design/ffi.md F15).
    HASHES = ".c.hashes"

    # Whether *file* is a file of C module hashes, not an object.
    def self.hashes?(file : Path) : Bool
      file.basename.ends_with?(HASHES)
    end

    # Whether `objects` compiles a dependency for the program it links into,
    # for *target*: one comes from source or a path, or is a release that has
    # no prebuilt objects the project can link (`prebuilt`), and no remapping
    # moves what its object names. *packages* are those the build reaches.
    def compiled_for_build?(target : String, compiler : Compiler, packages : Set(String)) : Bool
      @chosen.empty? && linked.any? do |p|
        !reached(p, packages).empty? && (!p.from.release? || prebuilt(p, target, compiler).nil?)
      end
    end

    # The releases that publish no objects for *target*, of those a build that
    # reaches *packages* links.
    def without_objects(target : String, packages : Set(String)) : Array(Package)
      linked.select do |p|
        next false if !p.from.release? || reached(p, packages).empty?
        p.entry.not_nil!.artifact(p.layout.root, target)
        false
      rescue CacheEntry::NoTarget
        true
      end
    end

    # The library packages of *package* that are among *packages*.
    private def reached(package : Package, packages : Set(String)) : Array(Layout::Lib)
      package.layout.libs.select { |l| packages.includes?(package.id(l)) }
    end

    # *package*'s prebuilt objects for *target*, fetched once, or nil when
    # another compiler than the project's built them and the project cannot
    # link its objects (`links_objects_of?`), or when they read the arguments
    # of the build that made them. The package is then compiled from source,
    # which the progress display notes once. A release that publishes no
    # objects for *target* is refused whichever compiler built it, so a
    # compiler pin that differs never hides that.
    private def prebuilt(package : Package, target : String, compiler : Compiler) : {Array(Path), Bool}?
      @prebuilt.fetch({package.node, target}) do
        entry = package.entry.not_nil!
        entry.artifact(package.layout.root, target)
        found = nil
        if links_objects_of?(package)
          found = entry.objects(package.commit, target, compiler, @workspace.toolchain)
          reason = "read the arguments of the build that made them"
        else
          built, project = package.manifest.toolchain, @workspace.toolchain
          same_tag = built[0] == project[0]
          named = {built, project}.map { |tag, commit| same_tag ? "#{tag} (commit #{commit[0, 12]})" : tag }
          reason = "were built by compiler #{named[0]}, and the project is built by #{named[1]}"
        end
        unless found
          Progress.current.note("#{package.key} #{package.tag}'s prebuilt objects for #{target} #{reason}, so it is compiled from source")
        end
        @prebuilt[{package.node, target}] = found
      end
    end

    # Whether the project's compiler links the prebuilt objects of *package*,
    # which the compiler its own manifest and lock file pin built. A compiler
    # links the objects of an earlier one of its major, but compilers of major
    # `0` make no such promise (spec dependencies.md §14), and a program that
    # links the objects of another one may fail with no error from the
    # linker. So at major `0` both have to pin one compiler, by tag and commit.
    # `check_compilers` has refused a package of another major, or one that
    # needs a newer compiler.
    private def links_objects_of?(package : Package) : Bool
      tag, commit = @workspace.toolchain
      return true unless CompilerRelease.version(tag).not_nil![0] == 0
      built_tag, built_commit = package.manifest.toolchain
      built_tag == tag && Git.same_commit?(built_commit, commit)
    end

    # The compiler's flags for *target*'s objects: `--link` for each. The file
    # of C module hashes beside them is left out, since only an optimized
    # build that links objects reads it (F13), and `zane` makes none.
    # *packages*, *write_backs* and *arguments* are what `objects` takes.
    def link_flags(target : String, compiler : Compiler, packages : Set(String), write_backs : Path? = nil,
                   arguments : Array(String) = [] of String) : Array(String)
      objects(target, compiler, packages, write_backs, arguments).reject { |o| Graph.hashes?(o) }.flat_map { |o| ["--link", o.to_s] }
    end

    # The objects for *target* that a program links in `run` and `test`: each release's
    # objects, fetched, verified and rewritten (§13 steps 6 to 8), and each
    # `source` and path dependency compiled on its own with its stamp (§12).
    # When remapping displaced a version, each object's references to it
    # are moved to its chosen one (§15.6). Beside a package's objects is
    # the file of its C modules' hashes, when its C has any, which the
    # compiler compares before it inlines the package's C (compiler
    # docs/design/ffi.md F13, F15); it carries no symbols to remap. Beside
    # it may be the compiler's marker that the package's `comptime` calls
    # read the build's arguments, which the cache keys on and which is
    # neither linked nor remapped.
    #
    # A dependency compiled for one program, *write_backs* naming the file
    # of the places it writes back into, reads every other place plainly
    # rather than as a snapshot (compiler docs/design/lowering.md §9,
    # "Snapshots"); its object is cached by that file's hash. Without one,
    # or while remapping moves what an object names, which those places do
    # not follow, it is compiled for any program.
    #
    # Each dependency is compiled with the build's *arguments*, the values
    # of `--build-argument`, since an exported lambda has the rights of
    # root-package code wherever it is declared (spec packages.md §6.1,
    # §8.4), and its `comptime` calls may read them. A cached object whose
    # calls read them is reused only for the same arguments, and a release
    # whose prebuilt objects read them, which are the publisher's, is
    # compiled from source instead. So is a release whose objects another
    # compiler built (`links_objects_of?`). The compiler's marker of such a read is
    # not among the objects returned.
    #
    # *packages* are those the build reaches, as `--package` names them. A
    # dependency compiled here is compiled with those of its packages alone,
    # and one the build reaches no package of is neither fetched nor
    # compiled. A release's objects hold all of its packages, and the
    # compiler links those of the packages the build reaches.
    #
    # The progress display shows each step that does work, and the versions
    # whose objects the cache already held, prebuilt or compiled, in one line.
    def objects(target : String, compiler : Compiler, packages : Set(String), write_backs : Path? = nil,
                arguments : Array(String) = [] of String) : Array(Path)
      progress = Progress.current
      cached = [] of Package
      write_backs = nil unless @chosen.empty?
      places = write_backs.try { |f| SHA256.hexdigest(File.read(f)) }
      objects = linked.flat_map do |p|
        libs = reached(p, packages)
        next [] of Path if libs.empty?
        case p.from
        in .release?
          if found = prebuilt(p, target, compiler)
            files, hit = found
          else
            files, hit = from_source(p, libs, target, compiler, places, write_backs, arguments)
          end
          cached << p if hit
          files
        in .source?
          files, hit = from_source(p, libs, target, compiler, places, write_backs, arguments)
          cached << p if hit
          files
        in .path?
          dest = @workspace.out_dir / "deps" / target / p.url.identity_hash / p.tag / "package.o"
          # The directory holds only this build's files, which are all
          # linked but the marker of a read of the build's arguments.
          FileUtils.rm_rf(dest.parent)
          Dir.mkdir_p(dest.parent)
          progress.step("Compiling #{p.key} from #{p.layout.root} for #{target}")
          compile(p, libs, target, compiler, dest, write_backs, arguments)
          progress.done("Compiled #{p.key} from #{p.layout.root} for #{target}")
          Dir.children(dest.parent).sort.map { |n| dest.parent / n }.select { |f| File.file?(f) }
        end
      end
      # A command that builds several packages, such as `test`, notes the cached versions only once.
      if !cached.empty? && @noted.add?(target)
        progress.note(Graph.from_cache(cached.map { |p| {p.key, p.tag} }, target))
      end
      objects.reject! { |f| CacheEntry.arguments?(f) }
      @chosen.empty? ? objects : remapped(objects, target, compiler)
    end

    # The object of *package*'s library packages *libs* compiled from its
    # checkout, optimized, and whether the cache already held it.
    private def from_source(package : Package, libs : Array(Layout::Lib), target : String, compiler : Compiler, places : String?,
                            write_backs : Path?, arguments : Array(String)) : {Array(Path), Bool}
      only = libs.map(&.path) unless libs.size == package.layout.libs.size
      package.entry.not_nil!.compiled(package.commit, target, @workspace.toolchain, places, arguments, only) do |dest|
        compile(package, libs, target, compiler, dest, write_backs, arguments, optimize: true)
      end
    end

    # The line that names the versions whose objects for *target* came from
    # the cache: up to three by key and tag, then how many more.
    def self.from_cache(packages : Array({String, String}), target : String) : String
      shown = packages.first(3).map { |key, tag| "#{key} #{tag}" }
      shown << "#{packages.size - 3} more" if packages.size > 3
      objects = packages.size == 1 ? "1 dependency's objects" : "#{packages.size} dependencies' objects"
      "#{objects} for #{target} from the cache: #{shown.join(", ")}"
    end

    # Compiles *package*'s library packages *libs* on their own into the
    # object *dest*, named with its stamp, against the versions its own manifest
    # pins (compiler docs/design/separate-compilation.md C1, C6), for the
    # program that writes back into the places of *write_backs*, when given,
    # and started with the build's *arguments*.
    # With *optimize*, as for a `source` dependency, whose object the cache
    # keeps, the object is optimized: the code a program runs wherever it
    # calls the dependency without inlining it. A path dependency, compiled
    # again on every build, is not, so a build stays quick while it changes.
    private def compile(package : Package, libs : Array(Layout::Lib), target : String, compiler : Compiler, dest : Path, write_backs : Path?,
                        arguments : Array(String), optimize : Bool = false) : Nil
      closure = [] of Package
      gather(package, closure)
      args = compiler.root_flags(false) + ["--object", dest.to_s]
      arguments.each { |a| args.push("--build-argument", a) }
      args << "--optimize" if optimize
      args.push("--program-write-backs", write_backs.to_s) if write_backs
      args.push("--target", target) unless target == Target::HOST
      libs.each { |l| args.push("--package", "#{package.id(l)}=#{l.dir}") }
      closure.each do |p|
        p.layout.libs.each { |l| args.push("--package", "#{p.id(l)}=#{l.dir}") }
      end
      ([package] + closure).each { |p| args.concat(project_imports(p, dependencies(p), remapped: false)) }
      # `only` drops the imports of the packages left out of *libs*. The
      # closure is listed again here, since the program's list names the
      # chosen versions, and this command the versions the manifest pins.
      args = @reached.narrow(Reached.only(args, Reached.packages(args))) { compiler }
      args.concat(@archives.flags(args, target) { compiler })
      error = IO::Memory.new
      unless compiler.run(args, error, error) == 0
        lines = [error.to_s.strip] + @archives.remove_changed
        raise UserError.new("the compiler could not build #{package.key} #{package.tag} (#{package.url}):\n#{lines.join("\n")}")
      end
    end

    # Every version *package* depends on, directly or not, as the manifests
    # pin them.
    private def gather(package : Package, closure : Array(Package)) : Nil
      dependencies(package).each do |e|
        next if closure.includes?(e.package)
        closure << e.package
        gather(e.package, closure)
      end
    end

    # *objects* with every reference to a displaced version moved to its
    # chosen one, written to the project's `out/`, since which versions are
    # displaced is the project's choice.
    private def remapped(objects : Array(Path), target : String, compiler : Compiler) : Array(Path)
      dir = @workspace.out_dir / "remapped" / target
      FileUtils.rm_rf(dir)
      Dir.mkdir_p(dir)
      pairs = @chosen.map { |node, chosen| {@nodes[node].stamp, chosen.stamp} }
      progress = Progress.current
      done = Atomic(Int64).new(0)
      progress.step("Remapping displaced versions in the objects", objects.size.to_i64, "files") { done.get }
      result = objects.map_with_index do |object, i|
        done.add(1)
        next object if Graph.hashes?(object)
        dest = dir / "#{i}-#{object.basename}"
        input = object
        # Each pass writes a file of its own, so no pass reads what it writes.
        pairs.each_with_index do |(from, to), j|
          output = j == pairs.size - 1 ? dest : dir / ".#{i}-#{j}-#{object.basename}"
          error = IO::Memory.new
          unless compiler.run(["--remap", from, to, input.to_s, output.to_s], error, error) == 0
            raise UserError.new("the compiler could not remap #{object}:\n#{error.to_s.strip}")
          end
          File.delete(input) unless input == object
          input = output
        end
        dest
      end
      progress.done("Remapped #{@chosen.size} displaced #{@chosen.size == 1 ? "version" : "versions"} in the objects")
      result
    end
  end
end
