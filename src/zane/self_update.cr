require "./archive"
require "./compiler_release"
require "./errors"
require "./progress"
require "./sha256"
require "./version"

module Zane
  # Replaces the running `zane` with a published release of the CLI, as the
  # installers do (docs/design/cli.md §4.2).
  module SelfUpdate
    URL = "https://github.com/zane-lang/zane"
    TAG = /\Av(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\z/

    # Where Windows leaves the binary it replaced, until the next run deletes it.
    OLD_PREFIX = ".zane-old-"

    # Specs replace the binary being updated, the version it reports, and the
    # check that a downloaded binary runs.
    class_property executable : Proc(Path) = -> {
      Path[Process.executable_path || raise UserError.new("cannot find the zane executable to update")]
    }
    class_property current : String = VERSION
    class_property releases : Proc(Array(String)) = -> { CompilerRelease.listed(URL).keys }
    class_property check : Proc(Path, String, Nil) = ->(binary : Path, tag : String) { check_runs(binary, tag) }

    # The release asset built for this host, or nil where none is published.
    def self.asset : String?
      {% if flag?(:win32) && flag?(:x86_64) %}
        "zane-windows-x86_64.exe"
      {% elsif flag?(:darwin) && flag?(:aarch64) %}
        "zane-macos-arm64"
      {% elsif flag?(:linux) && flag?(:x86_64) %}
        "zane-linux-x86_64"
      {% else %}
        nil
      {% end %}
    end

    # The components of a CLI tag, or nil when *tag* is not one.
    def self.version(tag : String) : Array(Int32)?
      return unless match = TAG.match(tag)
      [match[1].to_i, match[2].to_i]
    end

    # The outcome of an update to the binary at *path*: installed *tag*, found the
    # binary already at *tag*, or found the binary newer than the latest release, *tag*. The
    # path is found before the update, since afterwards the running process's
    # own file is gone.
    record Result, tag : String, outcome : Outcome, path : Path
    enum Outcome
      Installed
      Current
      Newer
    end

    # Installs the release *tag*, or else the latest release that has the binary
    # *asset* when it is newer than this binary, over the running executable.
    def self.run(tag : String? = nil, asset : String? = self.asset,
                 progress : Progress = Progress.current) : Result
      if tag && !version(tag)
        raise UserError.new("`#{tag}` is not a zane version; use vMAJOR.MINOR, such as v0.1")
      end
      raise UserError.new("no zane release is built for this platform; build zane from source") unless asset
      target = executable.call
      check_installed_by_installer(target)
      installed = version(@@current)
      raise UserError.new("this zane (#{@@current}) was built from source, not installed from a release; " \
                          "rebuild it, or install a release with install.sh or install.ps1") unless installed

      staging = target.parent / ".zane-update-#{Random::Secure.hex(8)}"
      begin
        # Private, so no other user can swap the binary after it is verified.
        Dir.mkdir(staging, 0o700)
      rescue File::AccessDeniedError
        staging = nil
        raise UserError.new("cannot write to #{target.parent}, where zane is installed; " \
                            "run the update as the user that installed it")
      end
      published = tag
      unless published
        progress.step("Looking up the latest zane release")
        published = Archive.latest_release(URL)
        raise UserError.new("the zane release has the invalid tag `#{published}`") unless version(published)
        progress.done("The latest zane release is #{published}")
      end
      # Versions compare as numbers, since v0.10 is newer than v0.9.
      latest = version(published).not_nil!
      return Result.new(published, Outcome::Current, target) if latest == installed
      return Result.new(published, Outcome::Newer, target) if !tag && latest < installed

      base = "#{URL}/releases/download/#{published}"
      sums = staging / "SHA256SUMS"
      progress.step("Downloading checksums")
      Archive.download.call("#{base}/SHA256SUMS", sums)
      listed = File.read(sums)
      unless listed.includes?(asset)
        # A release is published before its macOS binary is built.
        unless tag
          older = CompilerRelease.newest_first(releases.call).select { |t| version(t).not_nil! < latest }
          found = Archive.newest_with(URL, older, ->(_t : String) { asset })
        end
        raise UserError.new("zane #{published} has no #{asset}; choose another release") unless found
        progress.done("Downloaded checksums")
        return Result.new(found, Outcome::Current, target) if version(found) == installed
        return Result.new(found, Outcome::Newer, target) if version(found).not_nil! < installed
        progress.note("zane #{published} has no #{asset}; installing #{found}")
        return run(found, asset, progress)
      end
      digest = SHA256.listed(listed, asset)
      progress.done("Downloaded checksums")
      binary = staging / target.basename
      progress.step("Downloading zane #{published}", progress.enabled? ? Archive.size.call("#{base}/#{asset}") : nil) { File.info?(binary).try(&.size) || 0_i64 }
      Archive.download.call("#{base}/#{asset}", binary)
      progress.done("Downloaded #{asset}")
      hashed = Atomic(Int64).new(0)
      progress.step("Verifying SHA-256", File.size(binary)) { hashed.get }
      unless SHA256.file(binary, ->(n : Int32) { hashed.add(n.to_i64); nil }) == digest
        raise UserError.new("checksum mismatch for zane #{published}; nothing was installed")
      end
      progress.done("Binary matches its SHA-256 #{digest[0, 12]}", amount: false)
      File.chmod(binary, 0o755)
      progress.step("Checking the new binary")
      check.call(binary, published)
      progress.done("The new binary is zane #{published}")
      progress.step("Installing zane #{published}")
      replace(binary, target)
      progress.done("Installed zane #{published}")
      Result.new(published, Outcome::Installed, target)
    rescue error : File::Error
      raise UserError.new("cannot update zane: #{error.message}")
    ensure
      FileUtils.rm_rf(staging) if staging && Dir.exists?(staging)
    end

    # Deletes the binaries an update on Windows set aside, which can only go
    # once they no longer run. Elsewhere there are none.
    def self.clean_old(dir : Path) : Nil
      Dir.each_child(dir) do |name|
        next unless name.starts_with?(OLD_PREFIX)
        begin
          File.delete?(dir / name)
        rescue File::Error
        end
      end
    rescue File::Error
    end

    # A package manager owns the files it installs and replaces them itself,
    # so an update that overwrote them would be undone or break its records.
    private def self.check_installed_by_installer(target : Path) : Nil
      path = (File.realpath(target) rescue target.to_s).gsub('\\', '/')
      return unless manager = package_manager(path)
      raise UserError.new("#{path} was installed by #{manager}; update zane with #{manager} instead")
    end

    # The package manager that owns the file at the real path *path*, if any.
    def self.package_manager(path : String) : String?
      if path.starts_with?("/nix/store/")
        "Nix"
      elsif path.includes?("/Cellar/")
        "Homebrew"
      end
    end

    # The binary must start on this machine and report the release *tag*.
    def self.check_runs(binary : Path, tag : String) : Nil
      output = IO::Memory.new
      status = begin
        Process.run(binary.to_s, ["--version"], output: output, error: IO::Memory.new)
      rescue error : IO::Error | File::Error
        raise UserError.new("the downloaded zane #{tag} does not run here: #{error.message}; nothing was installed")
      end
      unless status.success? && output.to_s.strip == "zane #{tag}"
        raise UserError.new("the downloaded zane #{tag} reports `#{output.to_s.strip}`; nothing was installed")
      end
    end

    # Puts *binary* at *target* in one rename on the same filesystem, so an
    # interrupted update leaves the old binary or the new, never part of one.
    # Windows will not replace a running executable but will rename it, so it
    # is moved aside first and deleted by a later run.
    private def self.replace(binary : Path, target : Path) : Nil
      {% if flag?(:win32) %}
        old = target.parent / "#{OLD_PREFIX}#{Random::Secure.hex(8)}.exe"
        File.rename(target, old)
        begin
          File.rename(binary, target)
        rescue error
          File.rename(old, target)
          raise error
        end
        begin
          File.delete?(old)
        rescue File::Error
          # It is this process's own executable; clean_old deletes it later.
        end
      {% else %}
        File.rename(binary, target)
      {% end %}
    end
  end
end
