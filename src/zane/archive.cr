require "compress/gzip"
require "file_utils"
require "./errors"
require "./home"
require "./sha256"
require "./progress"

module Zane
  # A library's release archive: downloading it, checking it against the hash
  # its library committed, and unpacking its objects (spec dependencies.md
  # §3.1, §5). A C archive named by URL is downloaded and checked the same
  # way (spec ffi.md §2.4).
  module Archive
    # The error of a download whose server has no such file.
    class Missing < UserError
    end

    # Downloads *url* to *path*. Specs replace this method; every other caller uses curl.
    class_property download : Proc(String, Path, Nil) = ->(url : String, path : Path) { curl(url, path) }

    # The URL that *url* redirects to, or an empty string when it redirects
    # nowhere. Specs replace this method, and the next, as they do `download`.
    class_property redirect : Proc(String, String) = ->(url : String) {
      request(url, ["--output", File::NULL, "--write-out", "%{redirect_url}"])
    }

    # The size in bytes of the file at *url*, or nil when its server does not
    # give one. GitHub's file server refuses a HEAD request for a release's
    # file, so `zane` requests the first byte, and the `Content-Range` header
    # of the response holds the size.
    class_property size : Proc(String, Int64?) = ->(url : String) {
      begin
        headers = request(url, ["--location", "--range", "0-0", "--max-filesize", "1", "--output", File::NULL, "--dump-header", "-"])
        headers.scan(/^content-range: *bytes 0-0\/(\d+)/im).last?.try(&.[1].to_i64?)
      rescue UserError
        nil
      end
    }

    def self.curl(url : String, path : Path) : Nil
      request(url, ["--location", "--output", path.to_s])
    end

    # Runs curl on *url* with *options* and returns what it prints. curl ships
    # with every supported system. `zane` tells curl to speak only HTTPS,
    # redirects included, and to fail on an error status rather than save the
    # error page.
    private def self.request(url : String, options : Array(String)) : String
      output, error = IO::Memory.new, IO::Memory.new
      args = ["--fail", "--silent", "--show-error", "--proto", "=https", "--proto-redir", "=https"] + options + [url]
      status = begin
        Process.run("curl", args, output: output, error: error)
      rescue File::NotFoundError
        raise UserError.new("curl is not installed; zane needs it to download packages")
      end
      unless status.success?
        message = error.to_s.strip
        kind = message.ends_with?("error: 404") ? Missing : UserError
        raise kind.new("cannot download #{url}:\n#{message}")
      end
      output.to_s
    end

    # The tag of the latest release published in the GitHub repository at
    # *repository*, which `releases/latest` redirects to. GitHub limits the
    # calls one address makes to its API, and CI machines share addresses, so
    # `zane` finds and downloads releases without the API.
    def self.latest_release(repository : String) : String
      tag = redirect.call("#{repository}/releases/latest").lchop?("#{repository}/releases/tag/")
      tag || raise UserError.new("#{repository} has no published release")
    end

    # The number of releases before the latest that `zane` checks for a file, so
    # that the search ends soon when no release has it.
    TRIED = 9

    # The first of the release *tags*, newest first, whose `SHA256SUMS` lists the
    # file that *asset* names for a tag, or nil when none of the first *limit*
    # does. A release is published before its macOS files are built, and can stay
    # without them. A tag without a release is passed over. Any other failed
    # download raises, since the release may have the file.
    def self.newest_with(repository : String, tags : Enumerable(String), asset : String -> String,
                         limit : Int32 = TRIED) : String?
      tags.first(limit).find do |tag|
        sums = Path[Dir.tempdir] / "zane-sums-#{Random::Secure.hex(8)}"
        begin
          download.call("#{repository}/releases/download/#{tag}/SHA256SUMS", sums)
          SHA256.listed?(File.read(sums), asset.call(tag))
        rescue Missing
          false
        ensure
          File.delete?(sums)
        end
      end
    end

    # Downloads *url* to *path* and checks it is the archive whose SHA-256 is
    # *sha256*. Nothing is left at *path* unless it is. The progress display
    # shows the download and the check as two steps, naming the archive *what*.
    # *record* names the file that records *sha256*.
    def self.fetch(url : String, sha256 : String, path : Path, what : String = url,
                   record : String = "the library's zane-artifacts.coda") : Nil
      Home.make(path.parent)
      partial = path.parent / ".#{path.basename}.#{Random::Secure.hex(4)}"
      progress = Progress.current
      # The counters are read by the thread that draws the progress.
      progress.step("Downloading #{what}") { File.info?(partial).try(&.size) || 0_i64 }
      download.call(url, partial)
      progress.done("Downloaded #{what}")
      hashed = Atomic(Int64).new(0)
      progress.step("Verifying SHA-256", File.size(partial)) { hashed.get }
      verify(partial, sha256, url, record, ->(n : Int32) { hashed.add(n.to_i64); nil })
      progress.done("Archive matches its SHA-256 #{sha256[0, 12]}", amount: false)
      File.rename(partial, path)
    ensure
      File.delete?(partial) if partial
    end

    # Refuses the file at *path* unless its SHA-256 is *sha256*, which the file
    # *record* records. *read*, when given, receives the size of each piece
    # hashed.
    def self.verify(path : Path, sha256 : String, url : String, record : String, read : (Int32 -> Nil)? = nil) : Nil
      actual = SHA256.file(path, read)
      return if actual == sha256
      raise UserError.new("security error: #{url} has SHA-256 #{actual}, " \
                          "but #{record} records #{sha256}")
    end

    # Unpacks the gzip-compressed tar archive at *path* into *dir*, which must
    # not exist, and returns how many files it held. Only directories and
    # regular files under `build/` are allowed, so nothing can land outside
    # *dir* (§3.1). Toolchains specify their own root, strip it and preserve
    # executable bits. The tar format is read here, rather than by `tar`, so that
    # every entry is checked before anything is written. Nothing is left at
    # *dir* unless it succeeds. *read*, when given, receives the size of each
    # piece of *path* read, so a caller can show how far it has got.
    def self.extract(path : Path, dir : Path, root : String = "build",
                     strip_root : Bool = false, executable_modes : Bool = false,
                     read : (Int32 -> Nil)? = nil) : Int32
      partial_created = false
      Home.make(dir.parent)
      partial = dir.parent / ".#{dir.basename}.#{Random::Secure.hex(4)}"
      Dir.mkdir(partial)
      partial_created = true
      files = File.open(path) do |file|
        source = read ? Counting.new(file, read) : file
        Compress::Gzip::Reader.open(source) do |gzip|
          count = Tar.new(gzip, path, root, strip_root, executable_modes).extract(partial)
          # The rest is the tar's padding and gzip's trailer, whose checksum
          # reading to the end verifies.
          gzip.skip_to_end
          count
        end
      end
      raise UserError.new("#{path} holds no files under #{root}/") if files == 0
      File.rename(partial, dir)
      files
    rescue error : Compress::Gzip::Error
      raise UserError.new("#{path} is not a gzip-compressed archive: #{error.message}")
    rescue error : File::Error
      raise UserError.new("cannot unpack #{path}: #{error.message}")
    ensure
      FileUtils.rm_rf(partial) if partial_created && partial && Dir.exists?(partial)
    end

    # Packs the files of the directory *dir*, which holds no directories, into
    # the gzip-compressed tar archive *path*, under `build/`, as `extract`
    # reads them (§3.1). The archive holds no owner and no time, and its files
    # are sorted by name, so equal files give equal bytes.
    def self.pack(dir : Path, path : Path) : Nil
      File.open(path, "wb") do |file|
        Compress::Gzip::Writer.open(file) do |gzip|
          gzip.header.modification_time = Time.unix(0)
          write_entry(gzip, "build/", '5', 0_i64)
          Dir.children(dir).sort!.each do |name|
            info = File.info(dir / name, follow_symlinks: false)
            raise UserError.new("#{dir / name} is not a regular file, which is all an archive holds") unless info.file?
            write_entry(gzip, "build/#{name}", '0', info.size)
            copied = File.open(dir / name, "rb") { |source| IO.copy(source, gzip) }
            raise UserError.new("#{dir / name} changed while it was packed") unless copied == info.size
            gzip.write(Bytes.new((-copied % 512).to_i))
          end
          gzip.write(Bytes.new(1024))
        end
      end
    end

    # Writes the tar header of an entry of *size* bytes. The path of an entry
    # whose name is too long for the header goes in a pax header before it.
    private def self.write_entry(io : IO, name : String, type : Char, size : Int64) : Nil
      if name.bytesize > 100
        record = " path=#{name}\n"
        length = record.bytesize
        # The length counts its own digits.
        while length != (counted = record.bytesize + length.to_s.size)
          length = counted
        end
        data = "#{length}#{record}"
        write_entry(io, "pax", 'x', data.bytesize.to_i64)
        io.write(data.to_slice)
        io.write(Bytes.new((-data.bytesize % 512).to_i))
        name = name.byte_slice(0, 100).scrub("_")
      end
      header = Bytes.new(512)
      put = ->(at : Int32, text : String) { text.to_slice.copy_to(header[at, text.bytesize]) }
      put.call(0, name.byte_slice(0, 100))
      put.call(100, type == '5' ? "0000755" : "0000644")
      put.call(108, "0000000")
      put.call(116, "0000000")
      put.call(124, size.to_s(8).rjust(11, '0'))
      put.call(136, "0" * 11)
      header[156] = type.ord.to_u8
      put.call(257, "ustar")
      put.call(263, "00")
      put.call(148, " " * 8)
      put.call(148, header.sum(0, &.to_i).to_s(8).rjust(6, '0') + "\0 ")
      io.write(header)
    end

    # Reads through *io*, passing *count* the number of bytes each read returned.
    private class Counting < IO
      def initialize(@io : IO, @count : Int32 -> Nil)
      end

      def read(slice : Bytes) : Int32
        n = @io.read(slice)
        @count.call(n)
        n
      end

      def write(slice : Bytes) : NoReturn
        raise IO::Error.new("cannot write to an archive being read")
      end
    end

    # A tar stream, in the ustar layout with the pax and GNU long-name
    # extensions that common `tar` programs write.
    private class Tar
      BLOCK = 512

      def initialize(@io : IO, @archive : Path, @root : String, @strip_root : Bool,
                     @executable_modes : Bool)
      end

      def extract(dir : Path) : Int32
        files = 0
        long_name = nil
        header = Bytes.new(BLOCK)
        loop do
          break unless read_block(header)
          break if header.all?(&.zero?)
          check_sum(header)
          name = long_name || ustar_name(header)
          long_name = nil
          size = octal(header[124, 12], "size")
          case type = header[156].unsafe_chr
          when 'x'
            long_name = pax_path(read_data(size)) || long_name
          when 'g'
            skip(size)
          when 'L'
            long_name = String.new(read_data(size)).rstrip('\0')
          when '0', '\0', '7'
            files += 1 if write(dir, name, size, octal(header[100, 8], "mode"))
          when '5'
            make_dir(dir, name)
            skip(size)
          else
            what = {'1' => "a hard link", '2' => "a symbolic link"}[type]? || "a special file"
            refuse("#{name} is #{what}; an archive holds only directories and files")
          end
        end
        files
      end

      # The path a pax header gives the next entry, if it gives one. Each
      # record is `LENGTH KEY=VALUE\n`.
      private def pax_path(data : Bytes) : String?
        text = String.new(data)
        found = nil
        at = 0
        while at < text.bytesize
          space = text.byte_index(' '.ord, at) || refuse("a pax header is malformed")
          length = text.byte_slice(at, space - at).to_i? || refuse("a pax header is malformed")
          refuse("a pax header is malformed") if length <= 0 || at + length > text.bytesize
          record = text.byte_slice(space + 1, length - (space - at) - 2)
          key, _, value = record.partition('=')
          found = value if key == "path"
          at += length
        end
        found
      end

      private def ustar_name(header : Bytes) : String
        name = field(header[0, 100])
        if String.new(header[257, 5]) == "ustar" && !(prefix = field(header[345, 155])).empty?
          "#{prefix}/#{name}"
        else
          name
        end
      end

      private def field(bytes : Bytes) : String
        String.new(bytes[0, bytes.index(0_u8) || bytes.size])
      end

      private def octal(bytes : Bytes, what : String) : Int64
        refuse("an entry's #{what} is too large") if bytes[0] & 0x80 != 0
        text = field(bytes).strip
        return 0_i64 if text.empty?
        value = text.to_i64?(8) || refuse("an entry's #{what} is not a number")
        refuse("an entry's #{what} is negative") if value < 0
        value
      end

      private def check_sum(header : Bytes) : Nil
        expected = octal(header[148, 8], "checksum")
        sum = 0_i64
        header.each_with_index { |b, i| sum += (148 <= i < 156) ? 32 : b }
        refuse("an entry's header is corrupt") unless sum == expected
      end

      # *name* as a path under *dir*. The method refuses a path that is outside
      # the allowed root or can leave it. Nil for the archive's top directory itself.
      private def target(dir : Path, name : String) : Path?
        refuse("#{name} is an absolute path") if name.starts_with?('/')
        parts = name.split('/').reject { |p| p.empty? || p == "." }
        if parts.any? { |p| p == ".." || p.includes?('\\') || p.includes?(':') }
          refuse("#{name} leaves the directory it is unpacked into")
        end
        return nil if parts.empty?
        refuse("#{name} is outside #{@root}/") unless parts.first == @root
        parts.shift if @strip_root
        return nil if parts.empty?
        dir.join(parts)
      end

      private def make_dir(dir : Path, name : String) : Nil
        if path = target(dir, name)
          Dir.mkdir_p(path)
        end
      end

      private def write(dir : Path, name : String, size : Int64, mode : Int64) : Bool
        path = target(dir, name) || refuse("#{name} is a file outside #{@root}/")
        refuse("#{name} is not under #{@root}/") if !@strip_root && path.parent == dir
        refuse("#{name} is in the archive twice") if File.exists?(path)
        Dir.mkdir_p(path.parent)
        File.open(path, "wb") do |file|
          copied = IO.copy(@io, file, size)
          refuse("the archive ends inside #{name}") if copied < size
        end
        # Toolchains need executable wrappers and binaries. Discard ownership,
        # setuid and other special bits; package objects keep their old modes.
        File.chmod(path, mode & 0o111 == 0 ? 0o644 : 0o755) if @executable_modes
        skip_padding(size)
        true
      end

      private def read_block(block : Bytes) : Bool
        read = @io.read_fully?(block)
        !read.nil?
      end

      private def read_data(size : Int64) : Bytes
        refuse("an extended header is too large") if size > 1 << 20
        data = Bytes.new(size)
        @io.read_fully?(data) || refuse("the archive ends inside an extended header")
        skip_padding(size)
        data
      end

      private def skip(size : Int64) : Nil
        @io.skip(size + padding(size))
      rescue IO::EOFError
        refuse("the archive ends inside an entry")
      end

      private def skip_padding(size : Int64) : Nil
        @io.skip(padding(size))
      rescue IO::EOFError
        refuse("the archive ends inside an entry")
      end

      private def padding(size : Int64) : Int64
        (BLOCK.to_i64 - size % BLOCK) % BLOCK
      end

      private def refuse(why : String) : NoReturn
        raise UserError.new("#{@archive} is not a usable archive: #{why}")
      end
    end
  end
end
