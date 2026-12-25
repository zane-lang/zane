require "json"
require "./project"
require "./sha256"

module Zane
  # The record beside a program that `run` or `test` built, of the files it was
  # built from. While none of them has changed, the next `run` or `test` starts
  # the program at once, without running the compiler (docs/design/cli.md
  # §2.4).
  #
  # The files are those the compiler lists (`zanec --inputs`), some of them
  # paths where a header would be read if it were there, and, in the project
  # and in each path dependency, the manifest, the lock file and every source.
  # A file is unchanged when its size and modification time are. A source
  # added or removed changes the entries of a directory on record: each one
  # that holds a source, and each package directory.
  class KeptBuild
    include JSON::Serializable

    # The extensions of the files a person writes.
    SOURCES = {".zn", ".c", ".h", ".coda"}

    # Those whose directory is on record. Where another header would be read
    # instead of one the build read, the compiler lists its path.
    LISTED = {".zn", ".c", ".coda"}

    record Stamp, size : Int64, seconds : Int64, nanoseconds : Int32 do
      include JSON::Serializable

      # Whether the file was last modified so long before *started* that a
      # change since would show. A system stamps a file with the time of its
      # last clock tick, and some file systems keep whole seconds, or every
      # other one.
      def settled?(started : Time) : Bool
        grain = nanoseconds == 0 ? 2.seconds : 10.milliseconds
        Time.unix(seconds) + nanoseconds.nanoseconds < started - grain
      end
    end

    # The project the build is of, and what it was asked for: its setting
    # outside its files.
    getter key : String
    # The flags of the build, which tier 1 is built with.
    getter flags : Array(String)
    # What the build warned of.
    getter warnings : String
    # Each path, with nil for one where there was no file or directory.
    @files : Hash(String, Stamp?)
    @directories : Hash(String, String?)

    def initialize(@key, @flags, @warnings, @files, @directories)
    end

    # The key of a build of the project at *root* by *compiler* with
    # *arguments*, the build's own.
    #
    # A record names its files by absolute path, so one copied with its project
    # would check the original's files: *root* keeps it to the directory it was
    # written for. *root* is as the user reached it, symbolic links and all,
    # which is how the recorded paths are spelled.
    def self.key(root : Path, compiler : String, arguments : Array(String)) : String
      switches = ENV.to_h.select { |name, _| name.starts_with?("ZANE_") || name == "ZIG" }.to_a.sort!
      SHA256.hexdigest({root.to_s, compiler, arguments, switches, VERSION}.to_json)
    end

    def self.path(program : Path) : Path
      Path["#{program}.kept"]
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

    # Records the build of *program* from *inputs* and the projects in *roots*,
    # the program's own and its path dependencies'. The command began at
    # *began* and the build at *built*. Nothing is recorded when a file of the
    # projects changed since *began*, or another source since *built*, as the
    # command may have read it before the change, nor when a Zane source
    # of the build is gone. A dependency fetched by this command is written after
    # *began*, and before *built*.
    def self.keep(program : Path, key : String, flags : Array(String), warnings : String,
                  inputs : Array(String), roots : Array(Path), began : Time, built : Time) : Nil
      kinds = roots.flat_map { |root| {"bin", "lib", Project::TEST_PACKAGE}.map { |dir| root / dir }.to_a }
      packages = kinds.flat_map { |dir| tree(dir) }
      own = packages.flat_map { |dir| Dir.children(dir).select(&.ends_with?(".zn")).map { |e| (dir / e).to_s } }
      manifests = roots.flat_map { |root| [(root / Manifest::FILE).to_s, (root / Manifest::LOCK).to_s] }
      files = {} of String => Stamp?
      edited = (own + manifests).to_set
      (inputs + own + manifests + [program.to_s]).each do |path|
        stamp = files[path] = stamp(path)
        extension = File.extname(path)
        return if stamp.nil? && extension == ".zn"
        return if stamp && SOURCES.includes?(extension) && !stamp.settled?(edited.includes?(path) ? began : built)
      end
      read = (inputs + own).select { |p| files[p] && LISTED.includes?(File.extname(p)) }
      directories = read.map { |p| File.dirname(p) } + (kinds + packages).map(&.to_s)
      kept = new(key, flags, warnings, files, directories.uniq.to_h { |d| {d, entries(d)} })
      # Renamed into place whole, since another `zane` may be reading it.
      partial = "#{path(program)}.#{Random::Secure.hex(4)}"
      File.write(partial, kept.to_json)
      File.rename(partial, path(program))
    rescue File::Error
      # The next run builds again.
      File.delete?(partial) if partial
    end

    def self.stamp(path : String) : Stamp?
      info = File.info?(path)
      return unless info
      time = info.modification_time
      Stamp.new(info.size, time.to_unix, time.nanosecond)
    end

    # The names in the directory *path*, but hidden names, such as an
    # editor's swap file. The compiler reads a hidden `.zn` file, so its name
    # is included.
    def self.entries(path : String) : String?
      SHA256.hexdigest(Dir.children(path).reject { |e| e.starts_with?('.') && !e.ends_with?(".zn") }.sort!.join('\0'))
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
