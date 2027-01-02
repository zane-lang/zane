require "option_parser"
require "../coda"
require "../compiler"
require "../errors"
require "../git"
require "../graph"
require "../home"
require "../layout"
require "../manifest"
require "../cache"
require "../package_url"
require "../progress"
require "../project_files"
require "../target"
require "../workspace"
require "./build"

module Zane::Commands
  # What the commands that change a project's two files share
  # (docs/design/cli.md §3): their arguments, the project, and checking a
  # change resolves before it is written.
  abstract class EditCommand
    @args = [] of String
    @workspace : Workspace? = nil

    # *dir* is where the command runs from, and *toolchains* where compilers
    # are installed; tests change both.
    def initialize(args : Array(String), @output : IO, @error : IO,
                   @dir : Path = Path[Dir.current], @toolchains : Path = Home.toolchains)
      OptionParser.parse(args.dup) do |p|
        p.banner = usage
        options(p)
        p.unknown_args { |before, after| @args.concat(before).concat(after) }
        p.invalid_option { |flag| raise UserError.new("unknown option #{flag}\n#{usage}") }
        p.missing_option { |flag| raise UserError.new("#{flag} needs a value\n#{usage}") }
      end
      raise UserError.new("wrong number of arguments\n#{usage}") unless arity.includes?(@args.size)
    end

    abstract def usage : String

    # How many arguments the command takes.
    abstract def arity : Range(Int32, Int32)

    abstract def run : Int32

    private def options(p : OptionParser) : Nil
    end

    private def workspace : Workspace
      @workspace ||= Workspace.find(@dir)
    end

    # Resolves the whole graph of *manifest*, its `test-deps` included, so
    # that a change which leaves it unable to resolve is refused before
    # either file is written. Nothing is downloaded or compiled: `build`,
    # `run`, `test` and `fetch` do that, once, for the pins they find.
    private def resolve(manifest : Manifest) : Graph
      graph = Graph.new(Workspace.new(manifest), workspace.layout, test: true)
      Commands.report(graph, @error)
      graph
    end

    # Whether every package *graph* links as a release can be linked: a
    # release is linked from the objects its artifact manifest lists (spec
    # dependencies.md §3.1), so one that publishes none is refused, before
    # either file is written, since no build could link it. One that lists
    # none for the host is warned of, since the project may build for the
    # targets it lists. The keys of the project's own dependencies warned
    # of are returned.
    private def check_releases(graph : Graph) : Array(String)
      direct = (graph.direct + graph.test_direct).to_h { |e| {graph.resolved(e.package).node, e.key} }
      tests = graph.test_direct.map(&.key)
      warned = [] of String
      graph.linked.each do |package|
        next unless package.from.release?
        entry = package.entry || next
        root = package.layout.root
        key = direct[package.node]?
        unless File.file?(root / CacheEntry::ARTIFACTS)
          remedy = if key
                     "To compile it here, run `zane add #{package.url} --from-source --as #{key}#{tests.includes?(key) ? " --test" : ""}`"
                   else
                     "It is a dependency of a dependency, linked as its release, so its publisher has to publish prebuilt objects for it"
                   end
          raise UserError.new("#{package.url} #{package.tag} publishes no prebuilt objects: it has no " \
                              "#{CacheEntry::ARTIFACTS}, so no program could link it. #{remedy}")
        end
        begin
          entry.artifact(root, Target::HOST)
        rescue CacheEntry::NoTarget
          @error.puts "zane: warning: #{package.url} #{package.tag} has no prebuilt objects for #{Target::HOST}; " \
                      "only a build for a target its #{CacheEntry::ARTIFACTS} lists links it"
          warned << key if key
        end
      end
      warned
    end

    # The dependency *key*, which the project must have.
    private def dependency(key : String) : Dependency
      workspace.manifest.dependency?(key) ||
        raise UserError.new("the project does not depend on `#{key}`#{known_keys}")
    end

    private def known_keys : String
      keys = workspace.manifest.all_deps.map(&.key)
      keys.empty? ? "; it has no dependencies" : "; its dependencies are #{keys.join(", ")}"
    end

    # The tags of the repository at *url*, listed as a step of its own,
    # since git fetches them from the host.
    private def list_tags(url : PackageUrl) : Hash(String, String)
      progress = Progress.current
      progress.step("Listing the tags of #{url}")
      tags = Git.tags(url.url)
      progress.done("Found #{tags.size} #{tags.size == 1 ? "tag" : "tags"} at #{url}")
      tags
    end

    # The highest version tag of *tags* (`Git.newest_version`).
    private def newest(tags : Hash(String, String), url : PackageUrl) : String
      Git.newest_version(tags) || raise UserError.new("#{url} has no version tags; name the tag")
    end

    # *tag* and the commit it points to now in *tags*, refused when the tag
    # cannot name a cache directory.
    private def pin(tags : Hash(String, String), url : PackageUrl, tag : String) : {String, String}
      commit = tags[tag]? || raise UserError.new("#{url} has no tag #{tag}")
      if error = PackageUrl.tag_error(tag)
        raise UserError.new(error)
      end
      {tag, commit}
    end
  end

  # `zane add <url> [tag] [--as key] [--from-source] [--test]` (§3): pins a
  # project, fetches it, and records it in both of the project's files, in
  # `test-deps` when *--test* is given, because only the test packages import
  # the dependency.
  class Add < EditCommand
    @key : String? = nil
    @from_source = false
    @test = false

    def usage : String
      "usage: zane add <url> [tag] [--as KEY] [--from-source] [--test]"
    end

    def arity : Range(Int32, Int32)
      1..2
    end

    private def options(p : OptionParser) : Nil
      p.on("--as KEY", "The key to import the library by, instead of the last part of its URL") { |v| @key = v }
      p.on("--from-source", "Compile the library here rather than link its prebuilt objects") { @from_source = true }
      p.on("--test", "Record it in `test-deps`, for the test packages alone") { @test = true }
    end

    def run : Int32
      ws = workspace
      url = PackageUrl.parse(@args[0])
      if existing = switch_to_source(ws, url)
        return existing
      end
      key = choose_key(ws, url)
      tags = list_tags(url)
      tag, commit = pin(tags, url, @args[1]? || newest(tags, url))

      dep = Dependency.new(key, tag, @from_source ? "source" : "release", @test)
      manifest = ws.manifest.with_dependency(dep, Resolution.new(url.url, commit))
      # The whole graph is resolved before anything is written, so a library
      # that cannot be resolved is never recorded.
      graph = resolve(manifest)
      edge = (@test ? graph.test_direct : graph.direct).find! { |e| e.key == key }
      warned = check_releases(graph).includes?(key)
      ProjectFiles.change(ws.root,
        ->(doc : Coda::Doc) {
          ProjectFiles.deps(doc, @test)[key] = Coda::Row.new.insert("version", tag).insert("from", dep.from)
          nil
        },
        ->(doc : Coda::Doc) { ProjectFiles.resolutions(doc)[key] = Coda::Row.new.insert("url", url.url).insert("commit", commit); nil })

      how = if @from_source
              "compiled from source"
            elsif warned
              "linked from its prebuilt objects, which it publishes for other targets than this one"
            else
              "linked from its prebuilt objects"
            end
      @output.puts "Added #{key} #{tag} (#{url}, commit #{commit[0, 12]}), #{how}#{@test ? ", for the tests" : ""}."
      imports = edge.package.layout.public_libs.map { |l| "import #{edge.import_path(l)}" }
      @output.puts "Import its shelves#{@test ? " in test/" : ""} with: #{imports.join(", ")}"
      0
    end

    # `zane add <url> --from-source` for a library the project already
    # depends on, at that URL, compiles it from source from then on, at the
    # version it pins (spec dependencies.md §12.1); `zane dev off` links its
    # release again. Nil when the project does not depend on it yet.
    private def switch_to_source(ws : Workspace, url : PackageUrl) : Int32?
      return nil unless @from_source
      key = @key || url.basename
      return nil unless ws.manifest.dependency?(key)
      dep = dependency(key)
      locked = ws.manifest.resolutions[key]
      unless PackageUrl.parse(locked.url).normalized == url.normalized
        raise UserError.new("the project already depends on `#{key}`, at #{locked.url}; choose another key with --as")
      end
      if dep.test != @test
        raise UserError.new("`#{key}` is in `#{dep.test ? "test-deps" : "deps"}`; " \
                            "#{dep.test ? "add --test to switch it" : "switch it without --test"}")
      end
      if Manifest.path?(dep.from)
        raise UserError.new("`#{key}` compiles from the local project #{dep.from}; " \
                            "`zane dev off #{key}` links its release first")
      end
      if (tag = @args[1]?) && tag != dep.version
        raise UserError.new("`#{key}` is pinned to #{dep.version}; change its version with `zane update`")
      end
      if dep.from == "source"
        @output.puts "#{key} already compiles from source; nothing changed."
        return 0
      end
      updated = dep.copy_with(from: "source")
      check_releases(resolve(ws.manifest.with_dependency(updated, locked)))
      ProjectFiles.change(ws.root, ->(doc : Coda::Doc) { ProjectFiles.deps(doc, dep.test)[key]["from"] = "source"; nil })
      @output.puts "#{key} now compiles from source, at #{dep.version}; `zane dev off #{key}` links its release again."
      0
    end

    private def choose_key(ws : Workspace, url : PackageUrl) : String
      key = @key || url.basename
      unless Project.valid_name?(key)
        raise UserError.new("`#{key}` cannot be the key: a key is camelCase, like `std`; choose one with --as")
      end
      if ws.manifest.dependency?(key)
        raise UserError.new("the project already depends on `#{key}`; change its version with `zane update`")
      end
      key
    end
  end

  # `zane remove <key>` (§3): drops a dependency from both files, and points
  # out the source files that still import one of its shelves.
  class Remove < EditCommand
    def usage : String
      "usage: zane remove <key>"
    end

    def arity : Range(Int32, Int32)
      1..1
    end

    def run : Int32
      ws = workspace
      dep = dependency(@args[0])
      key = dep.key
      ProjectFiles.change(ws.root,
        ->(doc : Coda::Doc) { ProjectFiles.deps(doc, dep.test).delete(key); nil },
        ->(doc : Coda::Doc) { ProjectFiles.resolutions(doc).delete(key); nil })
      @output.puts "Removed #{key}."
      ws.importers(key).each do |file, line|
        @error.puts "zane: warning: #{file}:#{line} still names a shelf of #{key}"
      end
      0
    end
  end

  # `zane update [key [tag]] [--accept-tag-move]` (§3): moves one dependency,
  # or every one, to the tag named or the newest, and pins its commit.
  class Update < EditCommand
    @accept_tag_move = false

    def usage : String
      "usage: zane update [key [tag]] [--accept-tag-move]"
    end

    def arity : Range(Int32, Int32)
      0..2
    end

    private def options(p : OptionParser) : Nil
      p.on("--accept-tag-move", "Trust the commit a tag points to now, though the lock file pins another") { @accept_tag_move = true }
    end

    def run : Int32
      ws = workspace
      deps = @args.empty? ? ws.manifest.all_deps : [dependency(@args[0])]
      manifest = ws.manifest
      updates = [] of {Dependency, Dependency, Resolution}
      deps.each do |dep|
        locked = manifest.resolutions[dep.key]
        url = PackageUrl.parse(locked.url)
        tags = list_tags(url)
        tag, commit = pin(tags, url, @args[1]? || newest(tags, url))
        if tag == dep.version
          next if Git.same_commit?(commit, locked.commit)
          check_tag_move(dep, url, commit, locked)
        end
        updated = dep.copy_with(version: tag)
        resolution = Resolution.new(url.url, commit)
        updates << {dep, updated, resolution}
        manifest = manifest.with_dependency(updated, resolution)
      end
      if updates.empty?
        what = deps.size == 1 ? "#{deps[0].key} is" : "every dependency is"
        @output.puts "#{what} already at #{@args[1]? ? "that tag" : "its newest tag"}; nothing changed."
        return 0
      end

      check_releases(resolve(manifest))
      ProjectFiles.change(ws.root,
        ->(doc : Coda::Doc) {
          updates.each { |_, d, _| ProjectFiles.deps(doc, d.test)[d.key]["version"] = d.version }
          nil
        },
        ->(doc : Coda::Doc) {
          table = ProjectFiles.resolutions(doc)
          updates.each { |_, d, r| table[d.key]["url"] = r.url; table[d.key]["commit"] = r.commit }
          nil
        })
      updates.each do |old, new, resolution|
        @output.puts "Updated #{new.key} #{old.version} -> #{new.version} (commit #{resolution.commit[0, 12]})."
      end
      0
    end

    # A tag that now points to another commit than the lock pins has moved,
    # which `zane` accepts only with `--accept-tag-move` (spec dependencies.md
    # §2.3, §4).
    private def check_tag_move(dep : Dependency, url : PackageUrl, commit : String, locked : Resolution) : Nil
      return if @accept_tag_move
      raise UserError.new("security error: #{url} tag #{dep.version} is commit #{commit}, but the lock file pins " \
                          "#{locked.commit}. The tag has moved; to trust the new commit, run " \
                          "`zane update #{dep.key} #{dep.version} --accept-tag-move`")
    end
  end

  # `zane dev <key> <path>` and `zane dev off <key>` (§3): compiles a
  # dependency from a local project, or links its release again.
  class Dev < EditCommand
    def usage : String
      "usage: zane dev <key> <path> | zane dev off <key>"
    end

    def arity : Range(Int32, Int32)
      2..2
    end

    def run : Int32
      ws = workspace
      off = @args[0] == "off" && Project.valid_name?(@args[1])
      dep = dependency(off ? @args[1] : @args[0])
      from = off ? "release" : relative(Path[@args[1]])
      if dep.from == from
        @output.puts "#{dep.key} already comes from #{from}; nothing changed."
        return 0
      end

      same_package(dep, Path[from].expand(ws.root)) unless off
      updated = dep.copy_with(from: from)
      check_releases(resolve(ws.manifest.with_dependency(updated, ws.manifest.resolutions[dep.key])))
      ProjectFiles.change(ws.root, ->(doc : Coda::Doc) { ProjectFiles.deps(doc, dep.test)[dep.key]["from"] = from; nil })
      if off
        @output.puts "#{dep.key} now links its release, #{dep.version}."
      else
        @output.puts "#{dep.key} now compiles from #{from}; `zane dev off #{dep.key}` returns to #{dep.version}."
      end
      0
    end

    # A local project stands in for the release it replaces, and is named
    # with that release's stamp (spec dependencies.md §12.2), so it has to
    # be the same package: it must provide the public shelves the pinned
    # commit provides.
    private def same_package(dep : Dependency, dir : Path) : Nil
      local = Layout.new(dir).public_libs.map(&.name).sort
      resolution = workspace.manifest.resolutions[dep.key]
      source = CacheEntry.new(PackageUrl.parse(resolution.url), dep.version).source(resolution.commit)
      pinned = Layout.new(source).public_libs.map(&.name).sort
      return if local == pinned
      raise UserError.new("#{dir} gives the shelves #{local.join(", ")}, but #{dep.key} #{dep.version} gives " \
                          "#{pinned.join(", ")}; a local project stands in for the same package")
    end

    # *path*, given from where the command runs, as the manifest writes it:
    # from the project's root, starting with `./` or `../`, or absolute when
    # it was given so (spec dependencies.md §12.2).
    private def relative(path : Path) : String
      dir = path.expand(@dir)
      unless File.file?(dir / Manifest::FILE)
        raise UserError.new("#{path} holds no #{Manifest::FILE}, so it is not a project")
      end
      return dir.to_posix.to_s if path.absolute? && dir.to_posix.to_s.starts_with?('/')
      from = dir.relative_to(workspace.root).to_posix.to_s
      from.starts_with?("../") || from == ".." ? from : "./#{from}"
    end
  end

  # `zane remap <url>` and `zane unremap <url>` (§3): adds a package to the
  # project's `remaps` list, or takes it out (spec dependencies.md §15).
  class Remap < EditCommand
    def initialize(@on : Bool, args : Array(String), output : IO, error : IO,
                   dir : Path = Path[Dir.current], toolchains : Path = Home.toolchains)
      super(args, output, error, dir, toolchains)
    end

    def usage : String
      "usage: zane #{@on ? "remap" : "unremap"} <url>"
    end

    def arity : Range(Int32, Int32)
      1..1
    end

    def run : Int32
      ws = workspace
      url = PackageUrl.parse(@args[0])
      listed = ws.manifest.remaps.index { |u| PackageUrl.parse(u).normalized == url.normalized }
      if @on == !listed.nil?
        @output.puts "#{url} is #{@on ? "already" : "not"} in `remaps`; nothing changed."
        return 0
      end

      # The graph is read first, so a project that cannot resolve is left as
      # it was.
      known = !@on || Graph.new(ws, ws.layout, test: true).package?(url)
      ProjectFiles.change(ws.root, ->(doc : Coda::Doc) {
        if index = listed
          list = doc.root["remaps"].as_array
          list.delete_at(index)
          doc.root.delete("remaps") if list.empty?
        else
          doc.root["remaps"] = Coda::Array.new unless doc.root.has_key?("remaps")
          doc.root["remaps"].as_array << url.url
        end
        nil
      })
      @output.puts "#{@on ? "Added" : "Removed"} #{url} #{@on ? "to" : "from"} `remaps`."
      unless known
        @error.puts "zane: warning: no package the project depends on is #{url}"
      end
      0
    end
  end

  # `zane fetch [--target T ...] [--build-argument A ...]` (§3): everything
  # the project's builds need before they compile, for each target, so that builds can
  # then run offline. Only `run` and `test` link dependencies' objects. For the
  # host, the objects that any program or test package links are fetched, or
  # compiled. For another target, only those that programs link are, since
  # `test` builds for the host. A dependency whose `comptime` calls read the
  # build's arguments is compiled with those given here, and a build reuses it
  # only when the build is given the same `--build-argument` values.
  class Fetch < ProjectCommand
    @targets = [] of String

    def usage : String
      "usage: zane fetch [--target TRIPLE ...] [--build-argument ARGUMENT ...]"
    end

    private def options(p : OptionParser) : Nil
      p.on("--target TRIPLE", "A target to fetch for, instead of the host; may be repeated") { |v| @targets << triple(v) }
      build_argument_option(p)
    end

    # The packages that any of the project's builds reaches are fetched: its
    # library packages', each `bin/` package's and each test's, so its tests too can
    # then be built offline. So are the C archives those packages name by URL.
    # A build whose packages the compiler cannot list is checked instead, so
    # the user sees the error, and nothing is fetched. A plugin is built only by
    # `zane build`, from source, so the packages it reaches need no
    # objects. The check of the library packages links nothing, so the objects of
    # a package it reaches are fetched only when no plugin reaches it.
    def run : Int32
      targets = @targets.empty? ? [Target::HOST] : @targets
      plugins = layout.programs.select { |p| plugin?(p) }.map { |p| "bin/#{p.name}/" }
      # What the builds of programs, those of plugins and the check of the
      # library packages reach.
      program, plugin, library = Set(String).new, Set(String).new, Set(String).new
      # What the programs that `run` can build reach.
      runnable = Set(String).new
      builds = checked_flags.map do |what, flags, own|
        narrow(flags).tap do |narrowed|
          status = check_unlisted(what, narrowed)
          return status unless status == 0
          # Only `zane build` builds for another target than the host unasked,
          # so such a build needs no objects either.
          reached = what == LIBRARIES ? library : own || plugins.includes?(what) ? plugin : program
          reached.concat(Reached.packages(narrowed))
          runnable.concat(Reached.packages(narrowed)) if what.starts_with?("bin/") && !plugins.includes?(what)
        end.try { |narrowed| {narrowed, own} }
      end
      program.concat(library - plugin)
      packages = program | plugin
      targets.each do |target|
        if target == Target::HOST
          test_graph.objects(target, compiler, program, arguments: @build_arguments)
        else
          objects_for(target, runnable)
        end
        builds.each do |flags, own|
          @archives.flags(flags, @targets.empty? ? own || target : target, strict: true) { compiler }
        end
        # A library package that does not run on this machine is in no build above.
        unless @targets.empty?
          library_build_on(target).try { |flags| @archives.flags(narrow(flags), target, strict: true) { compiler } }
        end
        count = test_graph.linked.count { |p| p.layout.libs.any? { |l| packages.includes?(p.id(l)) } }
        @output.puts "Fetched #{count} #{count == 1 ? "package" : "packages"} for #{target}."
      end
      0
    end

    # Fetches or compiles the objects that `run --target` links into programs
    # that reach *packages*. A release that publishes none for *target* is
    # noted rather than refused, since `build` compiles it from source.
    private def objects_for(target : String, packages : Set(String)) : Nil
      missing = graph.without_objects(target, packages)
      missing.each do |p|
        @error.puts "zane: note: #{p.url} #{p.tag} has no prebuilt objects for #{target}, so `zane build --target #{target}` " \
                    "can use it, and `zane run --target #{target}` cannot"
      end
      left = packages - missing.flat_map { |p| p.layout.libs.map { |l| p.id(l) } }.to_set
      graph.objects(target, compiler, left, arguments: @build_arguments)
    end
  end

  # `zane tree [--test]` (§3): the resolved graph, each package under what
  # depends on it, with its version and where its code comes from, then the
  # versions linked side by side and those remapping collapsed. With
  # *--test*, the graph of the test build, its `test-deps` marked.
  class Tree < ProjectCommand
    @test = false

    def usage : String
      "usage: zane tree [--test]"
    end

    private def options(p : OptionParser) : Nil
      p.on("--test", "Show the graph of the test build, with the test-deps") { @test = true }
    end

    def run : Int32
      ws = workspace
      graph = @test ? test_graph : self.graph
      @output.puts ws.title
      edges = graph.direct + graph.test_direct
      tests = graph.test_direct.map(&.key).to_set
      print(graph, edges, "", Set(String).new, tests)
      graph.linked.group_by(&.url.normalized).each_value do |versions|
        next if versions.size < 2
        @output.puts "Side by side: #{versions[0].url} #{versions.map(&.tag).join(", ")}"
      end
      graph.packages.each do |p|
        if chosen = graph.chosen(p)
          @output.puts "Remapped: #{p.url} #{p.tag} onto #{chosen.tag}"
        end
      end
      0
    end

    private def print(graph : Graph, edges : Array(Graph::Edge), indent : String, shown : Set(String),
                      tests = Set(String).new) : Nil
      edges.each_with_index do |edge, i|
        last = i == edges.size - 1
        package = edge.package
        chosen = graph.chosen(package)
        resolved = chosen || package
        again = shown.includes?(resolved.node)
        notes = [] of String
        notes << "test" if tests.includes?(edge.key)
        notes << "remapped onto #{resolved.tag}" if chosen
        notes << "see above" if again
        note = notes.empty? ? "" : " (#{notes.join(", ")})"
        @output.puts "#{indent}#{last ? "└── " : "├── "}#{line(edge, package)}#{note}"
        next if again
        shown << resolved.node
        print(graph, graph.dependencies(resolved), indent + (last ? "    " : "│   "), shown)
      end
    end

    private def line(edge : Graph::Edge, package : Graph::Package) : String
      from = case package.from
             in .release? then "prebuilt"
             in .source?  then "from source"
             in .path?    then "from #{package.manifest.root}"
             end
      names = package.layout.public_libs.map(&.name)
      "#{edge.key} #{package.tag} (#{names.join(", ")}), #{package.url}, #{from}"
    end
  end
end
