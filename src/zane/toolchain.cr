require "./archive"
require "./compiler"
require "./compiler_release"
require "./home"
require "./progress"

module Zane::Toolchain
  # Specs replace the Git lookup, just as they replace Archive.download.
  class_property resolve : Proc(String, CompilerRelease) = ->(tag : String) { CompilerRelease.resolve(tag) }
  # Specs also replace the listing of the release tags.
  class_property releases : Proc(Array(String)) = -> { CompilerRelease.listed.keys }

  # The platform a compiler release names its archive for, as
  # zane-lang/compiler's dev/release/ packagers do: AArch64 is `aarch64`
  # there, where this CLI's own binaries are named `arm64` (SelfUpdate).
  def self.host : String
    {% if flag?(:win32) %}
      "windows-x86_64"
    {% elsif flag?(:darwin) %}
      "macos-{{ (flag?(:aarch64) ? "aarch64" : "x86_64").id }}"
    {% elsif flag?(:linux) %}
      "linux-{{ (flag?(:aarch64) ? "aarch64" : "x86_64").id }}"
    {% else %}
      raise UserError.new("compiler toolchain installation is not supported on this operating system")
    {% end %}
  end

  # Whether *destination* holds the complete release *compiler*. Raises when
  # another file or directory has that path.
  private def self.installed?(destination : Path, compiler : CompilerRelease) : Bool
    return false unless File.exists?(destination) || File.symlink?(destination)
    unless File.symlink?(destination) || !executable?(destination / "bin" / Compiler::EXECUTABLE) ||
           !File.file?(destination / CompilerRelease::RECORD)
      from, commit = CompilerRelease.read_record(destination / CompilerRelease::RECORD)
      return true if from == CompilerRelease::URL && commit == compiler.commit
    end
    raise UserError.new("#{destination} already exists but is not this complete compiler release; " \
                        "move it aside before installing #{compiler.tag}")
  end

  # Uses the latest published release by default, even when an older compiler
  # is installed or the current project pins another version. *vet* receives the
  # release and the commit its tag points to before anything is downloaded,
  # and rejects the release by raising. When the latest release has no archive
  # for *platform*, `zane` installs the newest older release that has one. *progress*
  # receives each step as it happens.
  def self.install(tag : String? = nil, dir : Path = Home.toolchains,
                   platform : String = host, vet : (CompilerRelease -> Nil)? = nil,
                   progress : Progress = Progress.current) : CompilerRelease
    staging_created = false
    validate_tag(tag) if tag
    Home.make(dir)
    staging = dir / ".install-#{Random::Secure.hex(8)}"
    Dir.mkdir(staging)
    staging_created = true
    published_tag = tag
    unless published_tag
      progress.step("Looking up the latest compiler release")
      published_tag = Archive.latest_release(CompilerRelease::URL)
      validate_tag(published_tag)
      progress.done("The latest compiler release is #{published_tag}")
    end
    asset = asset(published_tag, platform)
    progress.step("Resolving the commit of #{published_tag}")
    compiler = resolve.call(published_tag)
    progress.done("Compiler #{published_tag} is commit #{compiler.commit[0, 12]}")
    vet.try &.call(compiler)
    destination = dir / published_tag
    if installed?(destination, compiler)
      progress.note("Compiler #{published_tag} is already installed in #{destination}")
      return CompilerRelease.new(published_tag, compiler.commit, true)
    end
    base = "#{CompilerRelease::URL}/releases/download/#{published_tag}"
    sums = staging / "SHA256SUMS"
    progress.step("Downloading checksums")
    Archive.download.call("#{base}/SHA256SUMS", sums)
    listed = File.read(sums)
    unless listed.includes?(asset)
      if !tag && (older = newest_with_archive(CompilerRelease.newest_first(releases.call), published_tag, platform))
        progress.done("Downloaded checksums")
        progress.note("Compiler #{published_tag} has no archive for #{platform}; installing #{older}")
        return install(older, dir, platform, vet, progress)
      end
      raise UserError.new("compiler #{published_tag} has no toolchain archive for #{platform}; " \
                          "choose a release with that host platform, or build zanec from source")
    end
    digest = SHA256.listed(listed, asset)
    progress.done("Downloaded checksums")
    archive = staging / asset
    progress.step("Downloading compiler #{published_tag}", progress.enabled? ? Archive.size.call("#{base}/#{asset}") : nil) { File.info?(archive).try(&.size) || 0_i64 }
    Archive.download.call("#{base}/#{asset}", archive)
    progress.done("Downloaded #{asset}")
    # The counters are read by the thread that draws the progress.
    hashed = Atomic(Int64).new(0)
    progress.step("Verifying SHA-256", File.size(archive)) { hashed.get }
    unless SHA256.file(archive, ->(n : Int32) { hashed.add(n.to_i64); nil }) == digest
      raise UserError.new("checksum mismatch for compiler #{published_tag}; the toolchain was not installed")
    end
    progress.done("Archive matches its SHA-256 #{digest[0, 12]}", amount: false)
    extracted = staging / "toolchain"
    unpacked = Atomic(Int64).new(0)
    progress.step("Extracting the archive", File.size(archive)) { unpacked.get }
    files = Archive.extract(archive, extracted, root: asset.rchop(".tar.gz"), strip_root: true,
      executable_modes: true, read: ->(n : Int32) { unpacked.add(n.to_i64); nil })
    progress.done("Extracted #{files} files", amount: false)
    progress.step("Checking the toolchain")
    unless executable?(extracted / "bin" / Compiler::EXECUTABLE) &&
           File.file?(extracted / "VERSION") && File.read(extracted / "VERSION").strip == published_tag
      raise UserError.new("compiler #{published_tag} archive is missing its executable or has the wrong version")
    end
    from, commit = CompilerRelease.read_record(extracted / CompilerRelease::RECORD)
    unless from == CompilerRelease::URL && commit == compiler.commit
      raise UserError.new("compiler #{published_tag} archive's toolchain record does not match its release tag")
    end
    progress.done("Toolchain is #{published_tag} at commit #{compiler.commit[0, 12]}")
    # The complete directory becomes visible at once, on the same filesystem.
    progress.step("Installing compiler #{published_tag}")
    unless installed?(destination, compiler)
      begin
        File.rename(extracted, destination)
      rescue error : File::Error
        # Another `zane` may have installed the release since the check.
        raise error unless installed?(destination, compiler)
      end
    end
    progress.done("Installed compiler #{published_tag}")
    CompilerRelease.new(published_tag, compiler.commit, true)
  rescue error : File::Error
    raise UserError.new("cannot install the compiler toolchain: #{error.message}")
  ensure
    FileUtils.rm_rf(staging) if staging_created && staging && Dir.exists?(staging)
  end

  # The archive that the release *tag* names for *platform*.
  def self.asset(tag : String, platform : String = host) : String
    "zane-compiler-#{tag}-#{platform}.tar.gz"
  end

  # The newest of *tags*, given newest first, that is older than *latest* and
  # whose release has an archive for *platform*, or nil when none is found.
  private def self.newest_with_archive(tags : Array(String), latest : String, platform : String) : String?
    top = CompilerRelease.version(latest).not_nil!
    older = tags.select { |t| CompilerRelease.version(t).not_nil! < top }
    Archive.newest_with(CompilerRelease::URL, older, ->(t : String) { asset(t, platform) })
  end

  private def self.validate_tag(tag : String) : Nil
    unless /\Av(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\z/.matches?(tag)
      raise UserError.new("`#{tag}` is not a compiler version; use vMAJOR.MINOR, such as v3.0")
    end
  end

  private def self.executable?(path : Path) : Bool
    {% if flag?(:win32) %}
      File.file?(path)
    {% else %}
      File.file?(path) && File::Info.executable?(path)
    {% end %}
  end
end
