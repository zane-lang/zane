require "./spec_helper"

ASSET = "zane-test-asset"

# Published CLI releases, served through Archive.download, and an installed
# `zane` for them to replace.
private class CliRegistry
  getter dir : Path
  getter downloads = {} of String => Bytes
  getter fetched = [] of String
  # The tag that the repository's `releases/latest` redirects to.
  property latest : String? = nil
  # The repository's tags.
  property tags = [] of String

  def initialize
    @dir = Path[Dir.tempdir] / "zane-self-#{Random::Secure.hex(8)}"
    Dir.mkdir_p(@dir / "bin")
  end

  def executable : Path
    @dir / "bin" / "zane"
  end

  def base(tag : String) : String
    "#{Zane::SelfUpdate::URL}/releases/download/#{tag}"
  end

  def publish(tag : String, binary : String = "new zane #{tag}", sums : String? = nil,
              latest : Bool = true) : Nil
    @downloads["#{base(tag)}/#{ASSET}"] = binary.to_slice
    @downloads["#{base(tag)}/SHA256SUMS"] = (sums || "#{Zane::SHA256.hexdigest(binary)}  #{ASSET}\n").to_slice
    @latest = tag if latest
  end
end

private def with_cli_releases(current : String = "v0.1", &)
  registry = CliRegistry.new
  File.write(registry.executable, "old zane")
  download = Zane::Archive.download
  executable, installed, check = Zane::SelfUpdate.executable, Zane::SelfUpdate.current, Zane::SelfUpdate.check
  Zane::Archive.download = ->(url : String, path : Path) {
    registry.fetched << url
    File.write(path, registry.downloads[url]? || raise Zane::UserError.new("404 #{url}"))
    nil
  }
  redirect, size = Zane::Archive.redirect, Zane::Archive.size
  Zane::Archive.redirect = ->(url : String) {
    registry.fetched << url
    "#{Zane::SelfUpdate::URL}/releases#{registry.latest.try { |tag| "/tag/#{tag}" }}"
  }
  Zane::Archive.size = ->(url : String) { registry.downloads[url]?.try(&.size.to_i64) }
  Zane::SelfUpdate.executable = -> { registry.executable }
  Zane::SelfUpdate.current = current
  releases = Zane::SelfUpdate.releases
  Zane::SelfUpdate.releases = -> { registry.tags }
  Zane::SelfUpdate.check = ->(binary : Path, tag : String) {
    raise Zane::UserError.new("does not run") unless File.read(binary) == "new zane #{tag}"
    nil
  }
  begin
    yield registry
  ensure
    Zane::Archive.download, Zane::Archive.redirect, Zane::Archive.size = download, redirect, size
    Zane::SelfUpdate.executable, Zane::SelfUpdate.current, Zane::SelfUpdate.check = executable, installed, check
    Zane::SelfUpdate.releases = releases
    FileUtils.rm_rf(registry.dir)
  end
end

private def self_update(tag : String? = nil) : {Int32, String, String}
  output, error = IO::Memory.new, IO::Memory.new
  status = begin
    result = Zane::SelfUpdate.run(tag, asset: ASSET)
    Zane::Commands::SelfCommand.describe(result, output)
    0
  rescue e : Zane::UserError
    error.puts e.message
    1
  end
  {status, output.to_s, error.to_s}
end

# What the update directory holds besides the binary itself.
private def leftovers(registry : CliRegistry) : Array(String)
  Dir.children(registry.dir / "bin").reject("zane").sort
end

describe Zane::SelfUpdate do
  # `self update` takes the asset of this host, which some hosts do not have.
  if Zane::SelfUpdate.asset
    it "succeeds with a warning when std cannot be put in the package cache" do
      with_cli_releases("v0.2") do |registry|
        registry.publish("v0.2")
        output, error = IO::Memory.new, IO::Memory.new
        # Nothing serves a repository there, so git fails without the network.
        command = Zane::Commands::SelfCommand.new(["update"], output, error, "https://localhost/std", registry.dir / "packages")
        command.run.should eq 0
        output.to_s.should contain "zane v0.2 is already installed"
        error.to_s.should contain "zane: warning: cannot put the newest std in the package cache"
        error.to_s.should contain "No std is in the package cache"
      end
    end
  end

  it "replaces the binary with the latest release, verified, and leaves nothing beside it" do
    with_cli_releases do |registry|
      registry.publish("v0.2")
      status, output, error = self_update
      {status, error}.should eq({0, ""})
      output.should eq "Updated zane v0.1 -> v0.2 at #{registry.executable}.\n"
      File.read(registry.executable).should eq "new zane v0.2"
      leftovers(registry).should be_empty
      {% unless flag?(:win32) %}
        File::Info.executable?(registry.executable).should be_true
      {% end %}
    end
  end

  it "installs the version named, older ones included" do
    with_cli_releases("v0.3") do |registry|
      registry.publish("v0.3")
      registry.publish("v0.2", latest: false)
      status, output, _ = self_update("v0.2")
      status.should eq 0
      output.should eq "Updated zane v0.3 -> v0.2 at #{registry.executable}.\n"
      File.read(registry.executable).should eq "new zane v0.2"
      registry.fetched.should eq ["#{registry.base("v0.2")}/SHA256SUMS", "#{registry.base("v0.2")}/#{ASSET}"]
    end
  end

  it "changes nothing when this binary is already the release" do
    with_cli_releases("v0.2") do |registry|
      registry.publish("v0.2")
      status, output, _ = self_update
      status.should eq 0
      output.should eq "zane v0.2 is already installed at #{registry.executable}; nothing changed.\n"
      File.read(registry.executable).should eq "old zane"
      registry.fetched.should eq ["#{Zane::SelfUpdate::URL}/releases/latest"]
    end
  end

  it "refuses a version with a patch number" do
    with_cli_releases("v0.3") do |registry|
      status, _, error = self_update("v0.2.1")
      status.should eq 1
      error.should contain "`v0.2.1` is not a zane version; use vMAJOR.MINOR, such as v0.1"
      registry.fetched.should be_empty
    end
  end

  it "names the binary this host's releases publish" do
    workflow = File.read(Path[__DIR__].parent / ".github" / "workflows" / "release.yml")
    if asset = Zane::SelfUpdate.asset
      workflow.should contain " dist/#{asset}\n"
      # The macOS binary's checksum is added with it, after the release.
      workflow.should match(/(sha256sum .*|attach-assets\.sh dist\/)\b#{Regex.escape(asset)}\b/)
    end
  end

  it "knows the files Nix and Homebrew own" do
    Zane::SelfUpdate.package_manager("/nix/store/abc-zane-0.2/bin/zane").should eq "Nix"
    Zane::SelfUpdate.package_manager("/opt/homebrew/Cellar/zane/0.2/bin/zane").should eq "Homebrew"
    Zane::SelfUpdate.package_manager("/home/me/.local/bin/zane").should be_nil
  end

  it "does not move to an older latest release unless it is named" do
    with_cli_releases("v0.3") do |registry|
      registry.publish("v0.2")
      status, output, _ = self_update
      status.should eq 0
      output.should contain "newer than v0.2, the latest release with a binary for this system; nothing changed"
      File.read(registry.executable).should eq "old zane"
    end
  end

  it "takes the newest release that has this platform's binary" do
    with_cli_releases do |registry|
      # v0.9 has a tag and no release.
      registry.publish("v0.2")
      registry.publish("v0.8")
      registry.publish("v0.10", sums: "#{"0" * 64}  other\n")
      registry.publish("v0.11", sums: "#{"0" * 64}  other\n")
      registry.tags = ["v0.10", "v0.11", "v0.12", "v0.2", "v0.8", "v0.9"]
      self_update[1].should contain "Updated zane v0.1 -> v0.8"
      File.read(registry.executable).should eq "new zane v0.8"
      leftovers(registry).should be_empty
      registry.fetched.count(&.ends_with?("SHA256SUMS")).should eq 5
      # A release named is never swapped for another.
      self_update("v0.11")[2].should contain "zane v0.11 has no #{ASSET}; choose another release"
    end
    {"v0.8" => "already installed", "v0.9" => "newer than v0.8, the latest release with a binary for this system"}.each do |current, message|
      with_cli_releases(current) do |registry|
        registry.publish("v0.8")
        registry.publish("v0.10", sums: "#{"0" * 64}  other\n")
        registry.tags = ["v0.8", "v0.10"]
        self_update[1].should contain message
        File.read(registry.executable).should eq "old zane"
      end
    end
  end

  it "refuses a binary whose checksum does not match, and keeps the old one" do
    with_cli_releases do |registry|
      registry.publish("v0.2", sums: "#{"0" * 64}  #{ASSET}\n")
      status, _, error = self_update
      status.should eq 1
      error.should contain "checksum mismatch for zane v0.2; nothing was installed"
      File.read(registry.executable).should eq "old zane"
      leftovers(registry).should be_empty
    end
  end

  it "refuses checksums that do not name the binary exactly once" do
    with_cli_releases do |registry|
      listed = "#{"0" * 64}  #{ASSET}\n"
      registry.publish("v0.2", sums: listed * 2)
      status, _, error = self_update
      status.should eq 1
      error.should contain "SHA256SUMS must contain exactly one valid checksum for #{ASSET}"
    end
  end

  it "refuses a binary that does not run, and keeps the old one" do
    with_cli_releases do |registry|
      registry.publish("v0.2", binary: "broken")
      status, _, error = self_update
      status.should eq 1
      error.should contain "does not run"
      File.read(registry.executable).should eq "old zane"
      leftovers(registry).should be_empty
    end
  end

  it "refuses an invalid version, a missing latest release, and a release without this platform's binary" do
    with_cli_releases do |registry|
      self_update("latest")[2].should contain "`latest` is not a zane version"
      self_update[2].should contain "#{Zane::SelfUpdate::URL} has no published release"
      registry.publish("v0.4", sums: "#{"0" * 64}  other\n")
      self_update[2].should contain "zane v0.4 has no #{ASSET}; choose another release"
      File.read(registry.executable).should eq "old zane"
    end
  end

  it "refuses to replace a development build" do
    with_cli_releases("v0.0-dev") do |registry|
      registry.publish("v0.2")
      status, _, error = self_update
      status.should eq 1
      error.should contain "was built from source"
      registry.fetched.should be_empty
    end
  end

  {% unless flag?(:win32) %}
    it "leaves a binary a package manager installed to that package manager" do
      with_cli_releases do |registry|
        cellar = registry.dir / "Cellar" / "zane" / "bin"
        Dir.mkdir_p(cellar)
        File.write(cellar / "zane", "brewed zane")
        File.delete(registry.executable)
        File.symlink(cellar / "zane", registry.executable)
        registry.publish("v0.2")
        status, _, error = self_update
        status.should eq 1
        error.should contain "was installed by Homebrew; update zane with Homebrew instead"
        File.read(cellar / "zane").should eq "brewed zane"
      end
    end

    it "checks that the new binary reports the release it was downloaded as" do
      dir = Path[Dir.tempdir] / "zane-check-#{Random::Secure.hex(8)}"
      Dir.mkdir(dir)
      begin
        File.write(dir / "zane", "#!/bin/sh\necho zane v0.2\n")
        File.chmod(dir / "zane", 0o755)
        Zane::SelfUpdate.check_runs(dir / "zane", "v0.2")
        expect_raises(Zane::UserError, "reports `zane v0.2`") { Zane::SelfUpdate.check_runs(dir / "zane", "v0.3") }
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  {% end %}

  it "deletes only the binaries an update set aside" do
    with_cli_releases do |registry|
      bin = registry.dir / "bin"
      File.write(bin / "#{Zane::SelfUpdate::OLD_PREFIX}0123.exe", "old")
      File.write(bin / "other", "kept")
      Zane::SelfUpdate.clean_old(bin)
      Dir.children(bin).sort.should eq ["other", "zane"]
    end
  end

  it "is reached through `zane self update`, which takes at most a version" do
    output, error = IO::Memory.new, IO::Memory.new
    Zane::CLI.run(["self"], output, error).should eq 1
    error.to_s.should contain Zane::Commands::SelfCommand::USAGE
    Zane::CLI.run(["self", "update", "v0.1", "v0.2"], output, error).should eq 1
    Zane::CLI.run(["help"], output, error)
    output.to_s.should contain "self update [version]"
  end
end
