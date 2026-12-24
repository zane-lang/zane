require "digest/sha256"
require "json"
require "./project"

module Zane
  # Experimental (compiler docs/experiments/fast-run): the record beside a
  # program that `zane run` built, of the files it was built from. While none
  # of them has changed, the next `zane run` starts the program at once,
  # without running the compiler.
  #
  # The files are those the compiler lists (`zanec --inputs`), the project's
  # manifest and lock file, and every source of the project's own packages. A
  # file is unchanged when its size and modification time are. A file added or
  # removed changes the entries of a directory on record: each directory that
  # holds one of the sources, and each of the project's package directories.
  class KeptBuild
    include JSON::Serializable

    # The extensions of the files a person writes. What else a build reads,
    # such as an object in a cache, is found by its path alone, so another
    # file beside it changes nothing.
    SOURCES = {".zn", ".c", ".h", ".coda"}

    record Stamp, size : Int64, seconds : Int64, nanoseconds : Int32 do
      include JSON::Serializable
    end

    # What the build was asked for: the project's setting outside its files.
    getter key : String
    # The flags of the build, which tier 1 is built with.
    getter flags : Array(String)
    @files : Hash(String, Stamp)
    @directories : Hash(String, String)

    def initialize(@key, @flags, @files, @directories)
    end

    # The key of a build by *compiler* with *arguments*, the build's own.
    def self.key(compiler : String, arguments : Array(String)) : String
      switches = ENV.to_h.select { |name, _| name.starts_with?("ZANE_") || name == "ZIG" }.to_a.sort!
      Digest::SHA256.hexdigest({compiler, arguments, switches, VERSION}.to_json)
    end

    def self.path(program : Path) : Path
      Path["#{program}.inputs"]
    end

    # The record of the build of *program* when it was asked for *key* and
    # nothing it was built from has changed.
    def self.unchanged(program : Path, key : String) : KeptBuild?
      kept = from_json(File.read(path(program)))
      kept if kept.key == key && kept.unchanged?
    rescue File::Error | JSON::ParseException
      nil
    end

    def unchanged? : Bool
      @files.all? { |path, stamp| KeptBuild.stamp(path) == stamp } &&
        @directories.all? { |path, entries| KeptBuild.entries(path) == entries }
    end

    # Records the build of *program* from *inputs* and the project at *root*,
    # started at *started*. Nothing is recorded when a source changed since,
    # as the build may have read it before the change.
    def self.keep(program : Path, key : String, flags : Array(String), inputs : Array(String), root : Path, started : Time) : Nil
      packages = {"bin", "lib", Project::TEST_PACKAGE}.flat_map { |dir| tree(root / dir) }
      own = packages.flat_map { |dir| Dir.children(dir).select(&.ends_with?(".zn")).map { |e| (dir / e).to_s } }
      paths = inputs + own + [(root / Manifest::FILE).to_s, (root / Manifest::LOCK).to_s, program.to_s]
      files = {} of String => Stamp
      paths.each do |path|
        stamp = stamp(path)
        return unless stamp
        return if SOURCES.includes?(File.extname(path)) && Time.unix(stamp.seconds) + stamp.nanoseconds.nanoseconds >= started
        files[path] = stamp
      end
      read = (inputs + own).select { |p| SOURCES.includes?(File.extname(p)) }
      directories = read.map { |p| File.dirname(p) } + packages.map(&.to_s) + [root.to_s]
      kept = new(key, flags, files, directories.uniq.to_h { |d| {d, entries(d) || return} })
      File.write(path(program), kept.to_json)
    rescue File::Error
      # The next run builds again.
    end

    def self.stamp(path : String) : Stamp?
      info = File.info?(path)
      return unless info
      time = info.modification_time
      Stamp.new(info.size, time.to_unix, time.nanosecond)
    end

    # The names in the directory *path*, but the hidden ones, such as an
    # editor's swap file.
    def self.entries(path : String) : String?
      Digest::SHA256.hexdigest(Dir.children(path).reject(&.starts_with?('.')).sort!.join('\0'))
    rescue File::Error
      nil
    end

    # *dir*, when it is a directory, and each directory below it.
    private def self.tree(dir : Path) : Array(Path)
      return [] of Path unless File.info?(dir, follow_symlinks: false).try(&.directory?)
      [dir] + Dir.children(dir).flat_map { |e| tree(dir / e) }
    end
  end
end
