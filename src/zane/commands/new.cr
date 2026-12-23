require "file_utils"
require "option_parser"
require "../compiler_release"
require "../errors"
require "../home"
require "../package_release"
require "../package_url"
require "../progress"
require "../project"
require "../std"
require "../template"

module Zane::Commands
  # `zane new <url> <dir>`: creates a project from a template of the
  # repository at *url* (docs/design/cli.md §2.1).
  class New
    # What a newly created repository holds, which may already be in the
    # target directory.
    ALLOWED = [/\A\.git\z/, /\A\.github\z/, /\AREADME/, /\ALICENSE/, /\ACOPYING/, /\A\.gitignore\z/, /\A\.gitattributes\z/]

    # What every project's `.gitignore` lists, each with the spellings that
    # list it already: where builds go, and what `zane check` writes for an
    # editor (§2.2).
    IGNORED = {
      "out/"                  => {"out/", "out", "/out", "/out/"},
      "compile_commands.json" => {"compile_commands.json", "/compile_commands.json"},
    }

    USAGE = "usage: zane new <url> <dir> [--template NAME] [--tag TAG] [--name NAME] [--version-pattern PATTERN] [--zane-version TAG] [--no-git] [--yes]"

    @args = [] of String
    @template : String? = nil
    @tag : String? = nil
    @name : String? = nil
    @version_pattern : String? = nil
    @zane_version : String? = nil
    @git = true
    @yes = false

    # *interactive* is true when questions may be asked, and false when
    # standard input is not a terminal. *compiler_url* is where releases are
    # looked up, *toolchains* where they are installed, and *packages* the
    # package cache; tests change all three.
    def initialize(args : Array(String), @input : IO, @output : IO, @interactive : Bool,
                   @compiler_url : String = CompilerRelease::URL, @toolchains : Path = Home.toolchains,
                   @packages : Path = Home.packages)
      parse(args)
    end

    private def parse(args : Array(String)) : Nil
      OptionParser.parse(args.dup) do |p|
        p.banner = USAGE
        p.on("--template NAME", "Which of the repository's templates to start from") { |v| @template = v }
        p.on("--tag TAG", "The repository's release to take the template from, instead of the newest") { |v| @tag = v }
        p.on("--name NAME", "The name of the template's package in the new project") { |v| @name = v }
        p.on("--version-pattern PATTERN", "Which of the project's versions are interchangeable") { |v| @version_pattern = v }
        p.on("--zane-version TAG", "The compiler release to pin, instead of the newest installed") { |v| @zane_version = v }
        p.on("--no-git", "Do not create a Git repository") { @git = false }
        p.on("-y", "--yes", "Accept every default") { @yes = true }
        p.unknown_args { |before, after| @args.concat(before).concat(after) }
        p.invalid_option { |flag| raise UserError.new("unknown option #{flag}\n#{USAGE}") }
        p.missing_option { |flag| raise UserError.new("#{flag} needs a value\n#{USAGE}") }
      end
      return if @args.size == 2
      raise UserError.new(<<-MSG.chomp)
        new takes the URL of a repository with templates, and the directory to create the project in
        #{USAGE}
        To start from the standard library's templates, run `#{Std::NEW}`.
        MSG
    end

    def run : Nil
      url = PackageUrl.parse(@args[0])
      root = Path[@args[1]].expand
      check_target(root)

      ask = @interactive && !@yes
      if ask && !confirm("Create the project in #{root}?", true)
        raise UserError.new("cancelled; nothing was written")
      end

      release = PackageRelease.pin(url, @tag, @packages)
      template = Template.new(release, choose_template(release, ask))
      compiler = choose_compiler(template)
      name = choose_name(root, ask)
      pattern = choose_version_pattern(template.manifest.version_pattern, ask)
      git = choose_git(root, ask)

      # The project is made whole elsewhere first, so a template that cannot
      # be used leaves the directory untouched.
      staged = Path[Dir.tempdir] / "zane-new-#{Random::Secure.hex(8)}"
      begin
        template.write(staged, name, pattern, compiler)
        # Checked again, since the directory may have changed while the
        # questions were answered.
        check_target(root)
        kept = install(staged, root)
      ensure
        FileUtils.rm_rf(staged)
      end
      ignore(root)
      init_git(root) if git

      cached = release.cached ? ", taken from the package cache, since #{url} could not be reached" : ""
      @output.puts "Created a project in #{root} with #{template.describe(name)}, from the template #{template.name} of #{url.basename} #{release.tag}#{cached}."
      @output.puts "It is built by the compiler #{compiler.tag}#{compiler_reason(compiler)}"
      unless kept.empty?
        @output.puts "The template also has #{kept.join(", ")}, which the directory already held; yours #{kept.size == 1 ? "was" : "were"} kept."
      end
    end

    # The template that `--template` names, or the repository's only template.
    # With several and no name, `new` asks a person, and otherwise fails and
    # lists their names.
    private def choose_template(release : PackageRelease, ask : Bool) : String
      names = Template.names(release)
      at = "#{release.url} #{release.tag}"
      if names.empty?
        raise UserError.new("#{at} has no templates: a template is a project in the repository's #{Template::DIR}/<name>/")
      end
      if name = @template
        return name if names.includes?(name)
        raise UserError.new("#{at} has no template `#{name}`; its templates are #{names.join(", ")}")
      end
      return names.first if names.size == 1
      raise UserError.new("#{at} has several templates; choose one with --template: #{names.join(", ")}") unless ask
      loop do
        answer = question("Template (#{names.join(", ")})", nil)
        return answer if names.includes?(answer)
        @output.puts "Answer with one of #{names.join(", ")}."
      end
    end

    # The compiler the project pins. It has to share the major of the
    # template's `zane-version` and be no older (spec dependencies.md §14).
    # The newest such compiler installed is taken, or the template's own when
    # there is none, whose commit the template's lock file holds.
    private def choose_compiler(template : Template) : CompilerRelease
      needed = template.zane_version
      if tag = @zane_version
        unless fits?(tag, needed)
          raise UserError.new("the template #{template.name} needs compiler #{needed}, or a later release of the same major; #{tag} is not one")
        end
        return CompilerRelease.resolve(tag, @compiler_url, @toolchains)
      end
      installed = CompilerRelease.installed(@toolchains, @compiler_url).select { |tag, _| fits?(tag, needed) }
      if newest = installed.keys.max_by? { |tag| CompilerRelease.version(tag).not_nil! }
        return CompilerRelease.new(newest, installed[newest], true)
      end
      CompilerRelease.new(needed, template.manifest.zane_commit)
    end

    private def fits?(tag : String, needed : String) : Bool
      version = CompilerRelease.version(tag) || return false
      major, minor = CompilerRelease.version(needed).not_nil!
      version[0] == major && version[1] >= minor
    end

    # Why the project pins *compiler*, and how to install it when it is not
    # installed, for the closing message.
    private def compiler_reason(compiler : CompilerRelease) : String
      why = if @zane_version
              ""
            elsif compiler.installed
              ", the newest one installed"
            else
              ", which the template names"
            end
      compiler.installed ? "#{why}." : "#{why}. Install it with `zane toolchain install #{compiler.tag}`."
    end

    # Copies the project in *staged* into *root*, and returns the files it
    # left out because *root* already holds them. A symbolic link counts as
    # held, wherever it leads, so nothing is written outside *root*. The lines of the template's
    # `.gitignore` are added to one that exists.
    private def install(staged : Path, root : Path) : Array(String)
      Dir.mkdir_p(root)
      kept = [] of String
      copy_missing(staged, root, "", kept)
      kept
    end

    private def copy_missing(from : Path, to : Path, prefix : String, kept : Array(String)) : Nil
      Dir.children(from).sort.each do |entry|
        source, target, shown = from / entry, to / entry, "#{prefix}#{entry}"
        if File.symlink?(target)
          kept << shown
        elsif File.directory?(source)
          if File.exists?(target) && !File.directory?(target)
            kept << "#{shown}/"
          else
            Dir.mkdir_p(target)
            copy_missing(source, target, "#{shown}/", kept)
          end
        elsif !File.exists?(target)
          File.copy(source, target)
        elsif shown == ".gitignore"
          present = File.read_lines(target).map(&.strip)
          append(target, File.read_lines(source).reject { |l| present.includes?(l.strip) })
        else
          kept << shown
        end
      end
    end

    # Adds the entries of IGNORED that *root*'s `.gitignore` lacks.
    private def ignore(root : Path) : Nil
      file = root / ".gitignore"
      present = File.exists?(file) ? File.read_lines(file).map(&.strip) : [] of String
      append(file, IGNORED.compact_map { |line, spellings| line if (spellings.to_a & present).empty? })
    end

    private def append(file : Path, lines : Array(String)) : Nil
      return if lines.empty?
      existing = File.exists?(file) ? File.read(file) : ""
      separator = existing.empty? || existing.ends_with?('\n') ? "" : "\n"
      File.write(file, "#{existing}#{separator}#{lines.join('\n')}\n")
    end

    # The directory must hold nothing but what a new repository holds, so that
    # `zane new` run by mistake in a folder of projects writes nothing there.
    private def check_target(root : Path) : Nil
      return unless File.exists?(root)
      raise UserError.new("#{root} exists and is not a directory") unless File.directory?(root)
      if File.symlink?(root / ".gitignore")
        raise UserError.new("#{root / ".gitignore"} is a symbolic link, which git does not follow; replace it with a file")
      end
      others = Dir.children(root).reject { |e| ALLOWED.any?(&.matches?(e)) }.sort
      return if others.empty?
      raise UserError.new(<<-MSG.chomp)
        #{root} is not empty: it holds #{others.first(5).join(", ")}#{others.size > 5 ? " and #{others.size - 5} more" : ""}.
        Name a new directory to create the project in.
        MSG
    end

    private def choose_name(root : Path, ask : Bool) : String
      if name = @name
        return name if Project.valid_name?(name)
        raise UserError.new(invalid_name(name))
      end
      default = Project.name_from(root.basename)
      unless ask
        return default if default
        raise UserError.new("cannot make a package name from `#{root.basename}`; name it with --name")
      end
      loop do
        answer = question("Package name", default)
        return answer if Project.valid_name?(answer)
        @output.puts invalid_name(answer)
      end
    end

    private def invalid_name(name : String) : String
      "`#{name}` is not a package name: it starts with a lowercase letter and holds only letters and digits, like `myTool`"
    end

    private def choose_version_pattern(default : String, ask : Bool) : String
      if pattern = @version_pattern
        if error = Project.version_pattern_error(pattern)
          raise UserError.new("`#{pattern}` is not a version pattern: #{error}")
        end
        return pattern
      end
      return default unless ask
      @output.puts "The version pattern says which of this project's versions can replace each other:"
      @output.puts "`*` must match, `+` prefers a higher number and `++` breaks ties. It cannot change later."
      loop do
        answer = question("Version pattern", default)
        error = Project.version_pattern_error(answer)
        return answer unless error
        @output.puts "`#{answer}` is not a version pattern: #{error}"
      end
    end

    private def choose_git(root : Path, ask : Bool) : Bool
      return false if !@git || inside_git?(root)
      ask ? confirm("Initialise a Git repository?", true) : true
    end

    private def inside_git?(root : Path) : Bool
      dir = root
      until File.directory?(dir)
        return false if dir.parent == dir
        dir = dir.parent
      end
      Process.run("git", ["-C", dir.to_s, "rev-parse", "--is-inside-work-tree"]).success?
    rescue File::NotFoundError
      false
    end

    private def init_git(root : Path) : Nil
      status = Process.run("git", ["init", "-q", root.to_s], error: Process::Redirect::Inherit)
      raise UserError.new("git init failed in #{root}") unless status.success?
    rescue File::NotFoundError
      raise UserError.new("git is not installed; run again with --no-git")
    end

    private def question(text : String, default : String?) : String
      @output.print default ? "#{text} [#{default}]: " : "#{text}: "
      @output.flush
      line = @input.gets || raise UserError.new("cancelled; nothing was written")
      answer = line.strip
      answer.empty? && default ? default : answer
    end

    private def confirm(text : String, default : Bool) : Bool
      loop do
        answer = question("#{text} #{default ? "[Y/n]" : "[y/N]"}", nil).downcase
        return default if answer.empty?
        return true if {"y", "yes"}.includes?(answer)
        return false if {"n", "no"}.includes?(answer)
      end
    end
  end
end
