require "file_utils"
require "./cache"
require "./coda"
require "./compiler_release"
require "./errors"
require "./layout"
require "./manifest"
require "./package_release"
require "./project"
require "./project_files"
require "./source_rename"
require "./target"

module Zane
  # A project that a repository offers as the start of new ones: the directory
  # `templates/<name>/` of its checkout, which is a project of its own (spec
  # dependencies.md §3.3). One of the template's packages has the template's
  # name, and is named after the new project.
  class Template
    # Where a repository keeps its templates.
    DIR = "templates"

    getter name : String
    getter release : PackageRelease
    getter manifest : Manifest
    # The compiler release the template names, which the new project's compiler
    # has to be compatible with.
    getter zane_version : String

    # The names of the templates of *release*, sorted.
    def self.names(release : PackageRelease) : Array(String)
      dir = release.source / DIR
      return [] of String unless directory?(dir)
      Dir.children(dir).select { |e| directory?(dir / e) && File.file?(dir / e / Manifest::FILE) }.sort!
    end

    def initialize(@release : PackageRelease, @name : String)
      @root = @release.source / DIR / @name
      refuse("its name is not a package name, which is camelCase, like `myTool`") unless Project.valid_name?(@name)
      @manifest = Manifest.load(@root)
      @zane_version = @manifest.zane_version || refuse("its #{Manifest::FILE} has no `zane-version` field")
      refuse("its `zane-version`, `#{@zane_version}`, is not a compiler release") unless CompilerRelease.version(@zane_version)
      check(Layout.new(@root))
    end

    # The template's own package under the new name *name*, as a message shows
    # it: `the package bin/app/`.
    def describe(name : String) : String
      @library ? "the package lib/#{name}/" : "the package bin/#{name}/"
    end

    # Writes the project *name* to *dir*, which must not exist: the template's
    # files, with its own package renamed, its dependency on its repository
    # pinned to the release it comes from, and the project's version pattern
    # and compiler.
    def write(dir : Path, name : String, pattern : String, compiler : CompilerRelease) : Nil
      copy(@root, dir)
      rename(dir, name)
      {"lib", "bin", Project::TEST_PACKAGE}.each { |kind| rewrite(dir / kind, name) }
      pin(dir, pattern, compiler)
      # What was written has to be a project: the new name may be the name of
      # another of the template's packages.
      Layout.new(dir)
      Manifest.load(dir)
    end

    @library = false

    private def check(layout : Layout) : Nil
      @library = !layout.lib?(@name).nil?
      unless @library || layout.programs.any? { |p| p.name == @name }
        refuse("it has no package of its own name to name after the project: no lib/#{@name}/ and no bin/#{@name}/")
      end
      @manifest.all_deps.each do |dep|
        refuse("its dependency `#{dep.key}` has the name of the package to rename") if dep.key == @name
        next unless dep.path?
        next if own?(dep)
        refuse("its dependency `#{dep.key}` comes from #{dep.from}, which is not the repository's own project")
      end
      unless @manifest.all_deps.any? { |dep| own?(dep) }
        refuse("it does not depend on its own repository, with `../..` as the row's `from`")
      end
    end

    # Whether *dep* is the template's dependency on the project of its own
    # repository.
    private def own?(dep : Dependency) : Bool
      dep.path? && Path[dep.from].expand(@root) == @release.source.expand
    end

    private def refuse(why : String) : NoReturn
      raise UserError.new("the template #{@name} of #{@release.url} #{@release.tag} cannot be used: #{why}")
    end

    # Copies the directory *from* to *to*. A symbolic link is refused, since
    # it could lead out of the template.
    private def copy(from : Path, to : Path) : Nil
      Dir.mkdir_p(to)
      Dir.each_child(from) do |entry|
        info = File.info(from / entry, follow_symlinks: false)
        if info.directory?
          copy(from / entry, to / entry)
        elsif info.file?
          File.copy(from / entry, to / entry)
        else
          refuse("#{(from / entry).relative_to(@root)} is not a file or a directory")
        end
      end
    end

    # Renames the directories of the template's own package and of its test
    # package, and the source file in either that has the package's name.
    private def rename(dir : Path, name : String) : Nil
      return if name == @name
      {"lib", "bin", Project::TEST_PACKAGE}.each do |kind|
        from, to = dir / kind / @name, dir / kind / name
        next unless Dir.exists?(from)
        if File.exists?(to)
          raise UserError.new("the template #{@name} already has a package #{kind}/#{name}/; choose another name with --name")
        end
        File.rename(from, to)
        next unless File.file?(to / "#{@name}.zn") && !File.exists?(to / "#{name}.zn")
        File.rename(to / "#{@name}.zn", to / "#{name}.zn")
      end
    end

    # Renames the template's own package in every source file under *dir*. Only
    # the files directly in its directories, *own*, declare it, and other files
    # import it only when it is a shelf. A template whose package is in `bin/`
    # may have a subpackage of the same name, which keeps its name.
    private def rewrite(dir : Path, name : String, own : Path = dir / name) : Nil
      return unless Dir.exists?(dir)
      Dir.children(dir).each do |entry|
        path = dir / entry
        if File.directory?(path)
          rewrite(path, name, own)
        elsif entry.ends_with?(".zn")
          source = File.read(path)
          renamed = SourceRename.apply(source, @name, name, declared: dir == own, imported: @library)
          File.write(path, renamed) unless renamed == source
        end
      end
    end

    # Fills in both of the project's files.
    private def pin(dir : Path, pattern : String, compiler : CompilerRelease) : Nil
      own = @manifest.all_deps.select { |d| own?(d) }
      from = own_from
      ProjectFiles.change(dir,
        ->(doc : Coda::Doc) {
          doc.root["zane-version"] = compiler.tag
          doc.root["version-pattern"] = pattern
          own.each do |dep|
            row = ProjectFiles.deps(doc, dep.test)[dep.key]
            row["version"] = @release.tag
            row["from"] = from
          end
          nil
        },
        ->(doc : Coda::Doc) {
          doc.root[Manifest::COMPILER_COMMIT] = compiler.commit
          own.each do |dep|
            row = ProjectFiles.resolutions(doc)[dep.key]
            row["url"] = @release.url.url
            row["commit"] = @release.commit
          end
          nil
        })
    end

    # Where the project takes the template's repository from: its release, when
    # that publishes prebuilt objects for this machine, and otherwise its
    # source.
    private def own_from : String
      return "source" unless File.file?(@release.source / CacheEntry::ARTIFACTS)
      CacheEntry.new(@release.url, @release.tag).artifact(@release.source, Target::HOST)
      "release"
    rescue CacheEntry::NoTarget
      "source"
    end

    private def self.directory?(path : Path) : Bool
      File.info?(path, follow_symlinks: false).try(&.directory?) || false
    end
  end
end
