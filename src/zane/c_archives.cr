require "./answers"
require "./archive"
require "./cache"
require "./compiler"
require "./errors"
require "./home"
require "./sha256"
require "./target"

module Zane
  # The prebuilt C archives that packages' `package.coda` files name by URL (spec
  # ffi.md §2.4), each kept as `~/.zane/archives/<sha256>` and shared by every
  # project. The compiler reads `package.coda` and matches a row's target pattern,
  # so it lists the archives a build needs; `zane` downloads them and passes
  # the compiler their directory (docs/design/cli.md §3.1, §5).
  #
  # One object serves a whole command, so each package is listed once for
  # each target.
  class CArchives
    # What a row that names an archive by URL always holds. A package whose
    # `package.coda` lacks it is never listed, so a project without such a row runs
    # no extra compiler and builds with a compiler that has no `--archives`.
    MARK = "#sha256="

    @listed = Set({String, String}).new
    # The archives this command gave the compiler.
    @used = Set(String).new

    def initialize(@dir : Path = Home.archives, @answers : Answers = Answers.new)
    end

    # Downloads each archive that the packages of a build's *flags* need for
    # *target* and the cache lacks, and returns the flags that name the
    # cache to the compiler, or none when no package names an archive by URL.
    # The block gives the project's compiler, and is called only when one does.
    #
    # When the compiler cannot read a `package.coda`, the build that follows
    # reports the error, unless *strict*, for a command that runs no build.
    def flags(flags : Array(String), target : String, strict : Bool = false, & : -> Compiler) : Array(String)
      packages = packages(flags)
      return [] of String if packages.empty?
      compiler = yield
      ready(flags, target, compiler).try { |ready| return ready }
      unlisted = packages.reject { |_, dir| @listed.includes?({dir, target}) }
      unless unlisted.empty?
        asked = unlisted.transform_values { |dir| question(dir, compiler) }
        if list = list(unlisted, target, compiler, strict)
          list.uniq(&.[0]).each { |sha256, url, id| provide(sha256, url, id, unlisted[id]? || id) }
          keep(unlisted, target, compiler, asked, list)
          unlisted.each_value { |dir| @listed << {dir, target} }
        end
      end
      ["--archives", @dir.to_s]
    end

    # What `flags` returns, when an earlier command listed the archives of
    # every package of *flags* that names one, as its `package.coda` stands, and the
    # cache holds them all; nil otherwise. No compiler runs.
    def ready(flags : Array(String), target : String, compiler : Compiler) : Array(String)?
      packages = packages(flags)
      return [] of String if packages.empty?
      hashes = packages.flat_map do |_, dir|
        answer = @answers.find("archives", dir, target, question(dir, compiler))
        answer ? answer.split : return
      end
      return unless hashes.all? { |sha256| File.file?(@dir / sha256) }
      hashes.each { |sha256| @used << sha256 }
      ["--archives", @dir.to_s]
    end

    private def question(dir : String, compiler : Compiler) : String
      Answers.question(compiler, File.read(Path[dir] / "package.coda"))
    end

    private def keep(packages : Hash(String, String), target : String, compiler : Compiler, asked : Hash(String, String),
                     list : Array({String, String, String})) : Nil
      packages.each do |id, dir|
        answer = list.select { |_, _, of| of == id }.map(&.[0]).join('\n')
        @answers.keep("archives", dir, target, asked[id], answer) { question(dir, compiler) }
      end
    end

    # Removes each archive this command gave the compiler whose bytes no
    # longer have the SHA-256 it is named by, and returns a message for each.
    # The packages are then listed again, so a later build of the same command
    # downloads it again.
    # The compiler refuses such an archive, and a command calls this once a
    # compiler run has failed, so a build that succeeds hashes nothing here.
    def remove_changed : Array(String)
      changed = @used.map { |sha256| @dir / sha256 }.select { |path| File.file?(path) && SHA256.file(path) != path.basename }
      @listed.clear unless changed.empty?
      changed.map do |path|
        File.delete?(path)
        "removed the C archive #{path}, which had changed since it was downloaded; run the command again to download it"
      end
    end

    # The directory of each package of *flags* whose `package.coda` names an
    # archive by URL, by the name `--package` gives the package.
    private def packages(flags : Array(String)) : Hash(String, String)
      found = {} of String => String
      Compiler.values(flags, "--package").each do |value|
        id, _, dir = value.partition('=')
        settings = Path[dir] / "package.coda"
        found[id] = dir if File.file?(settings) && File.read(settings).includes?(MARK)
      end
      found
    end

    # The SHA-256, the URL and the package of each archive *packages* need for
    # *target*, or nil when the compiler cannot read a `package.coda`.
    private def list(packages : Hash(String, String), target : String, compiler : Compiler,
                     strict : Bool) : Array({String, String, String})?
      file = File.tempname("zane-archives", ".txt")
      args = ["--url-archives", file, "--no-root"]
      args.push("--target", target) unless target == Target::HOST
      packages.each { |id, dir| args.push("--package", "#{id}=#{dir}") }
      error = IO::Memory.new
      unless compiler.run(args, error, error) == 0
        text = error.to_s.strip
        if text.starts_with?("usage: zanec") && !text.includes?("--url-archives")
          raise UserError.new("the compiler at #{compiler.path} cannot link a C archive named by URL, as #{settings(packages.first_value)} names one; " \
                              "`zane toolchain update` moves the project to the newest compiler release")
        end
        return nil unless strict
        raise UserError.new("the compiler could not list the C archives the project needs:\n#{text}")
      end
      File.read_lines(file).map do |line|
        sha256, url, id = line.split(' ', 3) + ["", "", ""]
        unless CacheEntry::HASH.matches?(sha256) && url.starts_with?("https://") && !id.empty?
          raise UserError.new("the compiler at #{compiler.path} listed a C archive in a form zane cannot read: #{line}")
        end
        {sha256, url.partition('#')[0], id}
      end
    ensure
      File.delete?(file) if file
    end

    # Downloads the archive at *url*, which the package *id* in *dir* names,
    # unless the cache holds it.
    private def provide(sha256 : String, url : String, id : String, dir : String) : Nil
      path = @dir / sha256
      @used << sha256
      return if File.file?(path)
      what = "#{url.partition('?')[0].rpartition('/')[2]} for #{id.rpartition('%')[2]}"
      begin
        Archive.fetch(url, sha256, path, what, settings(dir))
      rescue error : File::Error
        # Windows refuses to replace an archive that another `zane` put there
        # meanwhile and is reading. Its name is its SHA-256, so it serves.
        raise error unless File.file?(path)
      rescue error : UserError
        raise error if error.message.try(&.starts_with?("security error"))
        raise UserError.new("#{settings(dir)} names a C archive by URL: #{error.message}")
      end
    end

    private def settings(dir : String) : String
      (Path[dir] / "package.coda").to_s
    end
  end
end
