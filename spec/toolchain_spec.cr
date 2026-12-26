require "./spec_helper"
require "./support/terminal"

private def toolchain_archive(entries : Array({String, Char, String, Int32})) : Bytes
  tar = IO::Memory.new
  entries.each do |name, type, text, mode|
    header = Bytes.new(512)
    name.to_slice.copy_to(header)
    (mode.to_s(8).rjust(7, '0') + "\0").to_slice.copy_to(header[100, 8])
    (text.bytesize.to_s(8).rjust(11, '0') + "\0").to_slice.copy_to(header[124, 12])
    header[156] = type.ord.to_u8
    "ustar\0".to_slice.copy_to(header[257, 6])
    "        ".to_slice.copy_to(header[148, 8])
    (header.sum(0) { |b| b.to_i }.to_s(8).rjust(6, '0') + "\0 ").to_slice.copy_to(header[148, 8])
    tar.write(header)
    tar.write(text.to_slice)
    tar.write(Bytes.new((512 - text.bytesize % 512) % 512))
  end
  tar.write(Bytes.new(1024))
  gzip = IO::Memory.new
  Compress::Gzip::Writer.open(gzip) { |writer| writer.write(tar.to_slice) }
  gzip.to_slice
end

private class ToolchainRegistry
  getter dir : Path
  getter downloads = {} of String => Bytes
  getter commits = {} of String => String
  getter fetched = [] of String
  # The tag that the repository's `releases/latest` redirects to.
  property latest : String? = nil

  def initialize
    @dir = Path[Dir.tempdir] / "zane-toolchains-#{Random::Secure.hex(8)}"
    Dir.mkdir(@dir)
  end

  def asset(tag : String, platform : String = Zane::Toolchain.host) : String
    "zane-compiler-#{tag}-#{platform}.tar.gz"
  end

  def base(tag : String) : String
    "#{Zane::CompilerRelease::URL}/releases/download/#{tag}"
  end

  def entries(tag : String, commit : String = "a" * 40) : Array({String, Char, String, Int32})
    root = asset(tag).rchop(".tar.gz")
    [
      {"#{root}/", '5', "", 0o755},
      {"#{root}/bin/#{Zane::Compiler::EXECUTABLE}", '0', "compiler", 0o4755},
      {"#{root}/VERSION", '0', "#{tag}\n", 0o644},
      {"#{root}/toolchain.coda", '0', "url #{Zane::CompilerRelease::URL}\ncommit #{commit}\n", 0o644},
      {"#{root}/zig/zig", '0', "zig", 0o755},
    ]
  end

  def publish(tag : String, commit : String = "a" * 40, archive : Bytes? = nil) : Nil
    @commits[tag] = commit
    name = asset(tag)
    bytes = archive || toolchain_archive(entries(tag, commit))
    @downloads["#{base(tag)}/#{name}"] = bytes
    @downloads["#{base(tag)}/SHA256SUMS"] = "#{Zane::SHA256.hexdigest(bytes)}  #{name}\n".to_slice
    @latest = tag
  end

  # Leaves the release *tag* with an archive for another host alone.
  def withhold(tag : String) : Nil
    @downloads["#{base(tag)}/SHA256SUMS"] = "#{"0" * 64}  #{asset(tag, "another-host")}\n".to_slice
  end
end

private def with_toolchains(&)
  registry = ToolchainRegistry.new
  home = ENV["ZANE_HOME"]?
  ENV["ZANE_HOME"] = registry.dir.to_s
  download, resolve = Zane::Archive.download, Zane::Toolchain.resolve
  Zane::Archive.download = ->(url : String, path : Path) {
    registry.fetched << url
    File.write(path, registry.downloads[url]? || raise Zane::Archive::Missing.new("404 #{url}"))
    nil
  }
  redirect, size = Zane::Archive.redirect, Zane::Archive.size
  Zane::Archive.redirect = ->(url : String) {
    registry.fetched << url
    "#{Zane::CompilerRelease::URL}/releases#{registry.latest.try { |tag| "/tag/#{tag}" }}"
  }
  Zane::Archive.size = ->(url : String) { registry.downloads[url]?.try(&.size.to_i64) }
  Zane::Toolchain.resolve = ->(tag : String) { Zane::CompilerRelease.new(tag, registry.commits[tag]) }
  releases = Zane::Toolchain.releases
  Zane::Toolchain.releases = -> { registry.commits.keys }
  begin
    yield registry
  ensure
    Zane::Archive.download, Zane::Toolchain.resolve = download, resolve
    Zane::Archive.redirect, Zane::Archive.size = redirect, size
    Zane::Toolchain.releases = releases
    home ? (ENV["ZANE_HOME"] = home) : ENV.delete("ZANE_HOME")
    FileUtils.rm_rf(registry.dir)
  end
end

private def toolchain_command(*args : String) : {Int32, String, String}
  toolchain_command(args.to_a)
end

private def toolchain_command(args : Array(String)) : {Int32, String, String}
  output, error = IO::Memory.new, IO::Memory.new
  status = Zane::CLI.run(["toolchain"] + args, output, error)
  {status, output.to_s, error.to_s}
end

# A project in *registry*'s directory pinned to the compiler *tag* at
# *commit*, with the `deps` rows and `resolutions` rows given.
private def toolchain_project(registry : ToolchainRegistry, tag : String, commit : String,
                              deps = "", rows = "") : Path
  project = registry.dir / "project"
  Dir.mkdir_p(project / "bin" / "app")
  File.write(project / "bin" / "app" / "main.zn", "package app;\n")
  File.write(project / "zane.coda", "zane-version #{tag}\nversion-pattern v*.+.++\n\ndeps [\n    key version from\n#{deps}]\n")
  File.write(project / "zane-lock.coda", "zane-commit #{commit}\n\nresolutions [\n    key url commit\n#{rows}]\n")
  project
end

private def toolchain_update(project : Path, *args, compiler : String? = nil) : {Int32, String, String}
  list = [] of String
  args.each { |a| list << a }
  output, error = IO::Memory.new, IO::Memory.new
  saved = ENV["ZANE_COMPILER"]?
  compiler ? (ENV["ZANE_COMPILER"] = compiler) : ENV.delete("ZANE_COMPILER")
  status = begin
    Zane::Commands::ToolchainUpdate.new(list, output, error, project).run
  rescue e : Zane::UserError
    error.puts e.message
    1
  ensure
    saved ? (ENV["ZANE_COMPILER"] = saved) : ENV.delete("ZANE_COMPILER")
  end
  {status, output.to_s, error.to_s}
end

describe Zane::Toolchain do
  it "names the host as compiler release archives do" do
    expected =
      {% if flag?(:win32) %}
        "windows-x86_64"
      {% elsif flag?(:darwin) && flag?(:aarch64) %}
        "macos-aarch64"
      {% elsif flag?(:darwin) %}
        "macos-x86_64"
      {% elsif flag?(:aarch64) %}
        "linux-aarch64"
      {% else %}
        "linux-x86_64"
      {% end %}
    Zane::Toolchain.host.should eq(expected)
  end

  it "lists each installation step on a terminal and keeps the success message on stdout" do
    with_toolchains do |registry|
      registry.publish("v1.0")
      with_terminal do |terminal|
        output = IO::Memory.new
        Zane::CLI.run(["toolchain", "install"], output, terminal).should eq 0
        done = Regex.escape(Zane::Progress::DONE)
        steps = terminal.to_s.gsub(/\e\[[0-9;]*[mK]/, "").lines.map(&.split('\r').last)
        [/\A#{done} The latest compiler release is v1\.0 \(\d+\.\ds\)$/,
         /\A#{done} Compiler v1\.0 is commit #{"a" * 12} /,
         /\A#{done} Downloaded checksums /,
         /\A#{done} Downloaded #{registry.asset("v1.0")} \(\d+ B in /,
         /\A#{done} Archive matches its SHA-256 [0-9a-f]{12} /,
         /\A#{done} Extracted 4 files /,
         /\A#{done} Toolchain is v1\.0 at commit #{"a" * 12} /,
         /\A#{done} Installed compiler v1\.0 /].zip(steps) do |expected, step|
          step.should match expected
        end
        steps.size.should eq 8
        terminal.to_s.should end_with "\n"
        output.to_s.should eq "Zane toolchain v1.0 is installed in #{Zane::Home.toolchains / "v1.0"}.\n"
      end
    end
  end

  it "clears terminal progress before reporting a failed download" do
    with_toolchains do |registry|
      registry.publish("v1.0")
      registry.downloads.delete("#{registry.base("v1.0")}/#{registry.asset("v1.0")}")
      with_terminal do |terminal|
        output = IO::Memory.new
        Zane::CLI.run(["toolchain", "install"], output, terminal).should eq 1
        terminal.to_s.gsub(/\e\[[0-9;]*m/, "").should contain "#{Zane::Progress::FAILED} Downloading compiler v1.0\nzane: 404"
        output.to_s.should eq ""
        Dir.children(Zane::Home.toolchains).should be_empty
      end
    end
  end

  it "installs latest outside a project and makes it discoverable by the compiler locator" do
    with_toolchains do |registry|
      registry.publish("v1.0")
      toolchain_command("install")[0].should eq 0
      dir = Zane::Home.toolchains / "v1.0"
      File.read(dir / "VERSION").should eq "v1.0\n"
      Zane::CompilerRelease.installed(Zane::Home.toolchains)["v1.0"].should eq "a" * 40
      {% unless flag?(:win32) %}
        File.info(dir / "bin/zanec").permissions.value.should eq 0o755
        File.info(dir / "zig/zig").permissions.value.should eq 0o755
      {% end %}
      saved = ENV["ZANE_COMPILER"]?
      ENV.delete("ZANE_COMPILER")
      begin
        Zane::Compiler.locate("v1.0").path.should eq((dir / "bin" / Zane::Compiler::EXECUTABLE).to_s)
      ensure
        saved ? (ENV["ZANE_COMPILER"] = saved) : ENV.delete("ZANE_COMPILER")
      end
      registry.fetched.should eq ["#{Zane::CompilerRelease::URL}/releases/latest", "#{registry.base("v1.0")}/SHA256SUMS",
                                  "#{registry.base("v1.0")}/#{registry.asset("v1.0")}"]
      Dir.children(Zane::Home.toolchains).should eq ["v1.0"]
    end
  end

  it "installs a specified older version alongside latest, and reuses a matching installation" do
    with_toolchains do |registry|
      registry.publish("v1.0")
      registry.publish("v3.0", "b" * 40)
      toolchain_command("install")[0].should eq 0
      toolchain_command("install", "v1.0")[0].should eq 0
      before = registry.fetched.size
      toolchain_command("install", "v1.0")[0].should eq 0
      registry.fetched.size.should eq before
      Zane::CompilerRelease.installed(Zane::Home.toolchains).keys.sort.should eq ["v1.0", "v3.0"]
    end
  end

  it "checks published latest even when an older version is already installed" do
    with_toolchains do |registry|
      registry.publish("v1.0")
      toolchain_command("install")[0].should eq 0
      registry.publish("v3.0")
      toolchain_command("install")[1].should contain "v3.0"
    end
  end

  it "rejects bad arguments and versions before contacting a release server" do
    with_toolchains do |registry|
      [[] of String, ["use", "v1.0"], ["install", "v1.0", "extra"], ["install", "../v1.0"],
       ["install", "v1.0.0"], ["install", "v01.0"]].each do |args|
        toolchain_command(args)[0].should eq 1
      end
      registry.fetched.should be_empty
    end
  end

  it "reports releases without assets for the current host" do
    with_toolchains do |registry|
      registry.publish("v1.0")
      registry.withhold("v1.0")
      status, _, error = toolchain_command("install")
      status.should eq 1
      error.should contain "no toolchain archive"
      Dir.children(Zane::Home.toolchains).should be_empty
    end
  end

  it "installs the newest release that has an archive for the current host" do
    with_toolchains do |registry|
      registry.publish("v0.9")
      registry.publish("v1.0")
      registry.publish("v1.1")
      registry.withhold("v1.1")
      status, output, _ = toolchain_command("install")
      status.should eq 0
      output.should contain "Zane toolchain v1.0 is installed"
      Dir.children(Zane::Home.toolchains).should eq ["v1.0"]
      # A release named is never swapped for another.
      toolchain_command("install", "v1.1")[2].should contain "no toolchain archive"
    end
  end

  it "rejects checksum mismatches, missing and duplicate entries, and download failures" do
    with_toolchains do |registry|
      ["corrupt", "missing", "duplicate", "download"].each do |failure|
        registry.publish("v1.0")
        url = "#{registry.base("v1.0")}/#{registry.asset("v1.0")}"
        sums = "#{registry.base("v1.0")}/SHA256SUMS"
        case failure
        when "corrupt"   then registry.downloads[url] = "corrupt".to_slice
        when "missing"   then registry.downloads[sums] = "bad checksum\n".to_slice
        when "duplicate" then registry.downloads[sums] = (String.new(registry.downloads[sums]) * 2).to_slice
        when "download"  then registry.downloads.delete(url)
        end
        toolchain_command("install")[0].should eq 1
        Dir.children(Zane::Home.toolchains).should be_empty
      end
    end
  end

  it "rejects archives whose record or version disagrees with the published tag" do
    with_toolchains do |registry|
      registry.publish("v1.0", "a" * 40, toolchain_archive(registry.entries("v1.0", "b" * 40)))
      toolchain_command("install")[2].should contain "record does not match"
      entries = registry.entries("v1.0").map do |name, type, text, mode|
        {name, type, name.ends_with?("/VERSION") ? "v3.0\n" : text, mode}
      end
      registry.publish("v1.0", archive: toolchain_archive(entries))
      toolchain_command("install")[2].should contain "wrong version"
      registry.publish("v1.0", "a" * 40, toolchain_archive(registry.entries("v3.0")))
      toolchain_command("install")[0].should eq 1
      Dir.children(Zane::Home.toolchains).should be_empty
    end
  end

  it "reads the pax long paths used by the compiler release packager" do
    with_toolchains do |registry|
      root = registry.asset("v1.0").rchop(".tar.gz")
      # Exceed tar's 100-byte name field while keeping the extraction path
      # below Windows' legacy filesystem path limit in its longer temp dir.
      name = "#{root}/zig/lib/" + "long/" * 15 + "source.h"
      name.bytesize.should be > 100
      data = "path=#{name}\n"
      length = data.bytesize + 4
      loop do
        actual = data.bytesize + length.to_s.bytesize + 1
        break if actual == length
        length = actual
      end
      entries = registry.entries("v1.0") + [
        {"PaxHeaders/source.h", 'x', "#{length} #{data}", 0o644},
        {"placeholder", '0', "long path", 0o644},
      ]
      registry.publish("v1.0", archive: toolchain_archive(entries))
      status, _, error = toolchain_command("install")
      error.should eq ""
      status.should eq 0
      File.read(Zane::Home.toolchains / "v1.0" / name.lchop("#{root}/")).should eq "long path"
    end
  end

  it "uses the release another installation put in place while this one downloaded it" do
    with_toolchains do |registry|
      registry.publish("v1.0")
      download = Zane::Archive.download
      other = nil
      Zane::Archive.download = ->(url : String, path : Path) {
        if url.ends_with?(".tar.gz") && other.nil?
          other = -1
          other = toolchain_command("install")[0]
        end
        download.call(url, path)
      }
      status, _, error = toolchain_command("install")
      error.should eq ""
      {status, other}.should eq({0, 0})
      Dir.children(Zane::Home.toolchains).should eq ["v1.0"]
    end
  end

  it "rejects a latest release that is missing or whose tag is no compiler version" do
    with_toolchains do |registry|
      {nil => "has no published release", "../../escape" => "is not a compiler version"}.each do |latest, message|
        registry.latest = latest
        status, _, error = toolchain_command("install")
        status.should eq 1
        error.should contain message
        Dir.children(Zane::Home.toolchains).should be_empty
      end
    end
  end

  it "refuses unsafe paths and links without leaving a partially installed toolchain" do
    with_toolchains do |registry|
      root = registry.asset("v1.0").rchop(".tar.gz")
      [{"#{root}/../outside", '0'}, {"/outside", '0'}, {"#{root}/bin/link", '2'},
       {"#{root}/bin/hard", '1'}, {"#{root}/bin/..\\evil", '0'}].each do |name, type|
        entries = registry.entries("v1.0") + [{name, type, "unsafe", 0o755}]
        registry.publish("v1.0", archive: toolchain_archive(entries))
        toolchain_command("install")[0].should eq 1
        Dir.children(Zane::Home.toolchains).should be_empty
        File.exists?(registry.dir / "outside").should be_false
      end
    end
  end

  it "preserves an existing incomplete or conflicting directory" do
    with_toolchains do |registry|
      registry.publish("v1.0")
      dir = Zane::Home.toolchains / "v1.0"
      Dir.mkdir_p(dir)
      File.write(dir / "keep", "untouched")
      toolchain_command("install")[2].should contain "already exists"
      File.read(dir / "keep").should eq "untouched"
      Dir.children(Zane::Home.toolchains).should eq ["v1.0"]
    end
  end

  it "preserves an installed release if the repository tag now names a different commit" do
    with_toolchains do |registry|
      registry.publish("v1.0")
      toolchain_command("install")[0].should eq 0
      registry.publish("v1.0", "b" * 40)
      toolchain_command("install")[0].should eq 1
      Zane::CompilerRelease.installed(Zane::Home.toolchains)["v1.0"].should eq "a" * 40
    end
  end

  {% unless flag?(:win32) %}
    it "refuses an archive whose compiler has no executable bits" do
      with_toolchains do |registry|
        entries = registry.entries("v1.0").map do |name, type, text, mode|
          {name, type, text, name.ends_with?("/bin/zanec") ? 0o644 : mode}
        end
        registry.publish("v1.0", archive: toolchain_archive(entries))
        toolchain_command("install")[0].should eq 1
        Dir.children(Zane::Home.toolchains).should be_empty
      end
    end
  {% end %}

  describe "update" do
    it "shows terminal progress while installing the project's new compiler" do
      with_toolchains do |registry|
        registry.publish("v1.3", "b" * 40)
        project = toolchain_project(registry, "v1.0", "a" * 40)
        with_terminal do |terminal|
          output = IO::Memory.new
          Zane::Commands::ToolchainUpdate.new([] of String, output, terminal, project).run.should eq 0
          terminal.to_s.should contain "Downloading compiler v1.3"
          terminal.to_s.should end_with "\n"
          output.to_s.should contain "Updated zane v1.0 -> v1.3"
        end
      end
    end

    it "installs the newest release of the project's major and pins the project to it in both files" do
      with_toolchains do |registry|
        registry.publish("v1.0")
        registry.publish("v1.10", "b" * 40)
        registry.publish("v1.9", "c" * 40)
        registry.publish("v3.0", "d" * 40)
        project = toolchain_project(registry, "v1.0", "a" * 40)
        status, output, _ = toolchain_update(project)
        status.should eq 0
        output.should eq "Updated zane v1.0 -> v1.10 (commit #{"b" * 12}).\n"
        File.read(project / "zane.coda").should start_with "zane-version v1.10\nversion-pattern v*.+.++\n"
        File.read(project / "zane-lock.coda").should eq "zane-commit #{"b" * 40}\n\nresolutions [\n    key url commit\n]\n"
        Zane::CompilerRelease.installed(Zane::Home.toolchains).should eq({"v1.10" => "b" * 40})
      end
    end

    it "passes over a newer release without an archive for this host, and never moves back" do
      with_toolchains do |registry|
        registry.publish("v1.0")
        registry.publish("v1.1", "b" * 40)
        registry.publish("v1.2", "c" * 40)
        registry.withhold("v1.2")
        project = toolchain_project(registry, "v1.0", "a" * 40)
        toolchain_update(project)[1].should contain "Updated zane v1.0 -> v1.1"
        registry.withhold("v1.1")
        FileUtils.rm_rf(Zane::Home.toolchains)
        status, _, error = toolchain_update(project)
        status.should eq 1
        error.should contain "compiler v1.2 has no toolchain archive"
        Zane::Manifest.load(project).zane_version.should eq "v1.1"
      end
    end

    it "keeps the installed compiler when no newer release has an archive for this host" do
      with_toolchains do |registry|
        registry.publish("v1.0")
        project = toolchain_project(registry, "v1.0", "a" * 40)
        toolchain_update(project)[0].should eq 0
        (1..10).each do |minor|
          registry.publish("v1.#{minor}", "b" * 40)
          registry.withhold("v1.#{minor}")
        end
        status, output, error = toolchain_update(project)
        {status, error}.should eq({0, ""})
        output.should contain "nothing changed"
      end
    end

    it "finds the release nine before the newest" do
      with_toolchains do |registry|
        registry.publish("v1.0")
        project = toolchain_project(registry, "v1.0", "a" * 40)
        toolchain_update(project)[0].should eq 0
        (1..10).each { |minor| registry.publish("v1.#{minor}", "b" * 40) }
        (2..10).each { |minor| registry.withhold("v1.#{minor}") }
        toolchain_update(project)[1].should contain "v1.1"
        Zane::Manifest.load(project).zane_version.should eq "v1.1"
      end
    end

    it "does not take a release whose checksums fail to download for one without an archive" do
      with_toolchains do |registry|
        registry.publish("v1.0")
        registry.publish("v1.1", "b" * 40)
        registry.publish("v1.2", "c" * 40)
        registry.withhold("v1.2")
        project = toolchain_project(registry, "v1.0", "a" * 40)
        download = Zane::Archive.download
        Zane::Archive.download = ->(url : String, path : Path) {
          raise Zane::UserError.new("cannot download #{url}") if url.ends_with?("v1.1/SHA256SUMS")
          download.call(url, path)
        }
        status, _, error = toolchain_update(project)
        status.should eq 1
        error.should contain "v1.1/SHA256SUMS"
        Zane::Manifest.load(project).zane_version.should eq "v1.0"
      end
    end

    it "refuses to move back when the project's release is newer than every published one" do
      with_toolchains do |registry|
        registry.publish("v1.0")
        project = toolchain_project(registry, "v1.5", "b" * 40)
        status, _, error = toolchain_update(project)
        status.should eq 1
        error.should contain "has no release of major 1 from v1.5 on"
        Zane::Manifest.load(project).zane_version.should eq "v1.5"
      end
    end

    it "moves to another major only when the release is named" do
      with_toolchains do |registry|
        registry.publish("v1.0")
        registry.publish("v3.0", "b" * 40)
        project = toolchain_project(registry, "v1.0", "a" * 40)
        toolchain_update(project)[1].should contain "nothing changed"
        toolchain_update(project, "v3.0")[0].should eq 0
        Zane::Manifest.load(project).zane_version.should eq "v3.0"
      end
    end

    it "refuses a versionless update when the project's major has no release" do
      with_toolchains do |registry|
        registry.publish("v3.0", "b" * 40)
        project = toolchain_project(registry, "v1.0", "a" * 40)
        status, _, error = toolchain_update(project)
        status.should eq 1
        error.should contain "has no release of major 1"
        registry.fetched.should be_empty
      end
    end

    it "moves to the version named, older ones included" do
      with_toolchains do |registry|
        registry.publish("v1.0")
        registry.publish("v3.0", "b" * 40)
        project = toolchain_project(registry, "v3.0", "b" * 40)
        toolchain_update(project, "v1.0")[0].should eq 0
        Zane::Manifest.load(project).zane_version.should eq "v1.0"
        Zane::Manifest.load(project).zane_commit.should eq "a" * 40
        Zane::CompilerRelease.installed(Zane::Home.toolchains).keys.should eq ["v1.0"]
      end
    end

    it "installs the pinned release and writes nothing when the project already uses it" do
      with_toolchains do |registry|
        registry.publish("v1.0")
        project = toolchain_project(registry, "v1.0", "a" * 12)
        before = {File.read(project / "zane.coda"), File.read(project / "zane-lock.coda")}
        status, output, _ = toolchain_update(project)
        status.should eq 0
        output.should contain "nothing changed"
        {File.read(project / "zane.coda"), File.read(project / "zane-lock.coda")}.should eq before
        Zane::CompilerRelease.installed(Zane::Home.toolchains).keys.should eq ["v1.0"]
      end
    end

    it "refuses a moved compiler tag before downloading it, unless told to trust it" do
      with_toolchains do |registry|
        registry.publish("v1.0")
        project = toolchain_project(registry, "v1.0", "c" * 40)
        before = {File.read(project / "zane.coda"), File.read(project / "zane-lock.coda")}
        status, _, error = toolchain_update(project, "v1.0")
        status.should eq 1
        error.should contain "security error"
        error.should contain "--accept-tag-move"
        registry.fetched.should be_empty
        Dir.children(Zane::Home.toolchains).should be_empty
        {File.read(project / "zane.coda"), File.read(project / "zane-lock.coda")}.should eq before

        toolchain_update(project, "v1.0", "--accept-tag-move")[0].should eq 0
        Zane::Manifest.load(project).zane_commit.should eq "a" * 40
      end
    end

    it "moves the pin without building the dependencies, which the next build does" do
      with_toolchains do |registry|
        registry.publish("v1.3", "b" * 40)
        library = registry.dir / "library"
        Dir.mkdir_p(library / "lib" / "library")
        File.write(library / "lib" / "library" / "library.zn", "package library;\n")
        File.write(library / "zane.coda", "zane-version v1.0\nversion-pattern v*.+.++\n")
        File.write(library / "zane-lock.coda", "zane-commit #{"a" * 40}\n\nresolutions [\n    key url commit\n]\n")
        project = toolchain_project(registry, "v1.0", "a" * 40, "    library v0.1 ../library\n",
          "    library https://example.com/library #{"d" * 40}\n")
        # The release installed holds no compiler that runs, so the update
        # succeeds only because it runs none.
        status, output, error = toolchain_update(project)
        {status, error}.should eq({0, ""})
        output.should eq "Updated zane v1.0 -> v1.3 (commit #{"b" * 12}).\n"
        Zane::Manifest.load(project).zane_version.should eq "v1.3"
      end
    end

    it "refuses a compiler that cannot build a dependency, and writes nothing" do
      with_toolchains do |registry|
        registry.publish("v1.0")
        registry.publish("v3.0", "b" * 40)
        library = registry.dir / "library"
        Dir.mkdir_p(library / "lib" / "library")
        File.write(library / "lib" / "library" / "library.zn", "package library;\n")
        File.write(library / "zane.coda", "zane-version v1.0\nversion-pattern v*.+.++\n")
        File.write(library / "zane-lock.coda", "zane-commit #{"a" * 40}\n\nresolutions [\n    key url commit\n]\n")
        project = toolchain_project(registry, "v1.0", "a" * 40, "    library v0.1 ../library\n",
          "    library https://example.com/library #{"d" * 40}\n")
        before = {File.read(project / "zane.coda"), File.read(project / "zane-lock.coda")}
        status, _, error = toolchain_update(project, "v3.0")
        status.should eq 1
        error.should contain "is built by compiler major 1 (v1.0), and the project by major 3"
        {File.read(project / "zane.coda"), File.read(project / "zane-lock.coda")}.should eq before
      end
    end

    it "needs a project, and takes one version at most" do
      with_toolchains do |registry|
        registry.publish("v1.0")
        toolchain_update(registry.dir)[2].should contain "no zane.coda"
        project = toolchain_project(registry, "v1.0", "a" * 40)
        toolchain_update(project, "v1.0", "v3.0")[0].should eq 1
        toolchain_update(project, "v1.0.0")[0].should eq 1
        registry.fetched.should be_empty
      end
    end
  end
end
