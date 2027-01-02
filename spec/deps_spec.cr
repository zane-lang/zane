require "./spec_helper"
require "./support/terminal"
require "compress/gzip"

# Builds a tar archive of *entries*, each a path, a type flag and contents,
# gzip-compressed, the way `tar czf` writes one.
private def tar_gz(entries : Array({String, Char, String})) : Bytes
  tar = IO::Memory.new
  entries.each do |name, type, contents|
    header = Bytes.new(512)
    name.to_slice.copy_to(header)
    "0000644\0".to_slice.copy_to(header[100, 8])
    (contents.bytesize.to_s(8).rjust(11, '0') + "\0").to_slice.copy_to(header[124, 12])
    header[156] = type.ord.to_u8
    "ustar\0".to_slice.copy_to(header[257, 6])
    "00".to_slice.copy_to(header[263, 2])
    "        ".to_slice.copy_to(header[148, 8])
    sum = header.sum(0) { |b| b.to_i }
    (sum.to_s(8).rjust(6, '0') + "\0 ").to_slice.copy_to(header[148, 8])
    tar.write(header)
    tar.write(contents.to_slice)
    tar.write(Bytes.new((512 - contents.bytesize % 512) % 512))
  end
  tar.write(Bytes.new(1024))
  gz = IO::Memory.new
  Compress::Gzip::Writer.open(gz) { |w| w.write(tar.to_slice) }
  gz.to_slice
end

private def git(dir : Path, *args : String) : String
  output = IO::Memory.new
  status = Process.run("git", ["-C", dir.to_s, "-c", "user.name=spec", "-c", "user.email=spec@example.com"] + args.to_a,
    output: output, error: Process::Redirect::Inherit)
  raise "git #{args.join(" ")} failed" unless status.success?
  output.to_s.strip
end

# Libraries published as git repositories in a temporary directory. git
# reaches each at `https://example.com/<name>` through `insteadOf`, and its
# archive is downloaded from the files this keeps, so nothing goes online.
private class Registry
  getter dir : Path
  getter downloads = {} of String => Path
  getter fetched = [] of String

  def initialize(@dir : Path)
  end

  def url(name : String) : String
    "https://example.com/#{name}"
  end

  def stamp(name : String, tag : String) : String
    Zane::PackageUrl.parse(url(name)).stamp(tag)
  end

  # The stamp and name by which the compiler knows the version.
  def id(name : String, tag : String) : String
    "#{stamp(name, tag)}#{name}"
  end

  # Serves a C archive holding *text* and returns the `archive` row that
  # names it by URL for the targets *pattern* matches.
  def c_archive(name : String, text : String, pattern = "*") : String
    file = @dir / "#{name}.served"
    File.write(file, text)
    url = "https://c.example.com/#{name}.a"
    @downloads[url] = file
    %(archive "#{url}#sha256=#{Zane::SHA256.hexdigest(text)}" #{pattern})
  end

  # Publishes *name* at *tag*, depending on *deps* (each a name and tag
  # published before), and returns the tag's commit.
  def publish(name : String, tag : String, deps = [] of {String, String}, program = false,
              archive : Bytes? = nil, artifacts = true, package_name = name, pattern = "v*.+.++",
              zane_version = "v0.1", target = Zane::Target::HOST, also = [] of String,
              legacy_lock = false, renames = false, c : String? = nil) : String
    repo = @dir / name
    unless Dir.exists?(repo)
      Dir.mkdir_p(repo)
      git(repo, "init", "-q")
    end
    FileUtils.rm_rf(repo / "lib")
    FileUtils.rm_rf(repo / "bin")
    File.delete?(repo / "zane-artifacts.coda")
    dir = program ? repo / "bin" / package_name : repo / "lib" / package_name
    Dir.mkdir_p(dir)
    File.write(dir / "#{name}.zn", "package #{package_name};\n")
    c.try { |settings| File.write(dir / "package.coda", settings) }
    also.each do |extra|
      Dir.mkdir_p(repo / "lib" / extra)
      File.write(repo / "lib" / extra / "#{extra}.zn", "package #{extra};\n")
    end
    renamed = renames ? "\nrenames [\n    dependency package name\n    math math m\n]\n" : ""
    File.write(repo / "zane.coda", <<-CODA)
      zane-version #{zane_version}
      version-pattern #{pattern}

      deps [
          key version from
      #{deps.map { |d, t| "    #{d} #{t} release\n" }.join}]
      #{renamed}
      CODA
    rows = deps.map { |d, t| "    #{d} #{url(d)} #{git(@dir / d, "rev-parse", "#{t}^{commit}")}\n" }.join
    if legacy_lock
      # How a lock pinned the compiler before `zane-commit`: a `zane` row.
      File.write(repo / "zane-lock.coda", <<-CODA)
        resolutions [
            key url commit
            zane https://github.com/zane-lang/compiler 0123456789abcdef0123456789abcdef01234567
        #{rows}]
        CODA
    else
      File.write(repo / "zane-lock.coda", <<-CODA)
      zane-commit 0123456789abcdef0123456789abcdef01234567

      resolutions [
          key url commit
      #{rows}]
      CODA
    end
    if artifacts
      bytes = archive || tar_gz([{"build/", '5', ""}, {"build/#{name}.o", '0', "object #{name} #{tag}"}])
      file = @dir / "#{name}-#{tag}.tar.gz"
      File.write(file, bytes)
      download = "https://downloads.example.com/#{name}-#{tag}.tar.gz"
      @downloads[download] = file
      File.write(repo / "zane-artifacts.coda", <<-CODA)
        artifacts [
            target url sha256
            #{target} #{download} #{Zane::SHA256.hexdigest(bytes)}
        ]
        CODA
    end
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", "#{name} #{tag}")
    git(repo, "tag", tag)
    git(repo, "rev-parse", "HEAD")
  end
end

DEPS_ENV = %w(FAKE_WARNING FAKE_REACHED FAKE_ROOT_KIND ZANE_COMPILER FAKE_ZANEC_LOG FAKE_ZANEC_STATUS FAKE_ZANEC_C GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 FAKE_WRITE_BACKS FAKE_ZANEC_ARGUMENTS FAKE_NO_URL_ARCHIVES)

private def with_registry(&)
  base = Path[File.join(Dir.tempdir, "zane-spec-deps-#{Random::Secure.hex(6)}")]
  registry = Registry.new(base / "repos")
  project = base / "project"
  Dir.mkdir_p(registry.dir)
  Dir.mkdir_p(project / "bin" / "app")
  File.write(project / "zane.coda", "zane-version v0.1\nversion-pattern v*.+.++\n\ndeps [\n    key version from\n]\n")
  File.write(project / "zane-lock.coda", "zane-commit 0123456789abcdef0123456789abcdef01234567\n\nresolutions [\n    key url commit\n]\n")
  File.write(project / "bin" / "app" / "main.zn", "package app;\n")
  saved = DEPS_ENV.to_h { |v| {v, ENV[v]?} }
  ENV["ZANE_COMPILER"] = DEPS_ZANEC
  ENV["FAKE_ZANEC_LOG"] = (base / "zanec.log").to_s
  ENV["GIT_CONFIG_COUNT"] = "1"
  ENV["GIT_CONFIG_KEY_0"] = "url.#{registry.dir.to_posix}/.insteadOf"
  ENV["GIT_CONFIG_VALUE_0"] = "https://example.com/"
  downloader = Zane::Archive.download
  Zane::Archive.download = ->(url : String, path : Path) {
    registry.fetched << url
    File.copy(registry.downloads[url]? || raise(Zane::UserError.new("404 #{url}")), path)
    nil
  }
  begin
    yield registry, project, base / "zanec.log"
  ensure
    Zane::Archive.download = downloader
    saved.each { |v, value| value ? (ENV[v] = value) : ENV.delete(v) }
    FileUtils.rm_rf(base)
    FileUtils.rm_rf(Zane::Home.packages)
    FileUtils.rm_rf(Zane::Home.archives)
    FileUtils.rm_rf(Zane::Home.answers)
  end
end

private def zane(args : Array(String), dir : Path, output : IO = IO::Memory.new, error : IO = IO::Memory.new) : {Int32, String, String}
  command = args.first
  rest = args[1..]
  status = case command
           when "add"     then Zane::Commands::Add.new(rest, output, error, dir).run
           when "fetch"   then Zane::Commands::Fetch.new(rest, output, error, dir).run
           when "build"   then Zane::Commands::Build.new(rest, output, error, dir).run
           when "check"   then Zane::Commands::Check.new(rest, output, error, dir).run
           when "run"     then Zane::Commands::Run.new(rest, output, error, dir).run
           when "inspect" then Zane::Commands::Inspect.new(rest, output, error, dir).run
           when "builds"  then Zane::Commands::Builds.new(rest, output, error, dir).run
           when "test"    then Zane::Commands::Test.new(rest, output, error, dir).run
           when "remove"  then Zane::Commands::Remove.new(rest, output, error, dir).run
           when "update"  then Zane::Commands::Update.new(rest, output, error, dir).run
           when "dev"     then Zane::Commands::Dev.new(rest, output, error, dir).run
           when "remap"   then Zane::Commands::Remap.new(true, rest, output, error, dir).run
           when "unremap" then Zane::Commands::Remap.new(false, rest, output, error, dir).run
           when "tree"    then Zane::Commands::Tree.new(rest, output, error, dir).run
           when "cache"   then Zane::Commands::Cache.new(rest, output, error).run
           else                raise "no command #{command}"
           end
  {status, output.to_s, error.to_s}
end

DEPS_ZANEC = begin
  path = File.join(Dir.tempdir, "zane-spec-deps-zanec-#{Process.pid}#{{{ flag?(:win32) ? ".exe" : "" }}}")
  status = Process.run("crystal", ["build", "spec/support/fake_zanec.cr", "-o", path], error: Process::Redirect::Inherit)
  raise "cannot build the fake compiler" unless status.success?
  path
end

# Installs the fake compiler as the compiler release *tag*, which `zane
# toolchain update` then finds installed rather than downloading it, and runs
# that command in *project*.
# Runs *args* as `zane` does on a terminal, and returns its status and the
# lines of the progress display it left, without their colours.
private def zane_on_terminal(args : Array(String), dir : Path) : {Int32, Array(String)}
  with_terminal do |terminal|
    status = Zane::Progress.run(terminal) { zane(args, dir, IO::Memory.new, terminal)[0] }
    lines = terminal.to_s.gsub(/\e\[[0-9;]*[mK]/, "").lines.map(&.split('\r').last.chomp).reject(&.empty?)
    return {status, lines}
  end
  raise "unreachable"
end

private def toolchain_update(registry : Registry, project : Path, tag : String) : {Int32, String, String}
  dir = Zane::Home.toolchains / tag
  Dir.mkdir_p(dir / "bin")
  File.copy(DEPS_ZANEC, dir / "bin" / Zane::Compiler::EXECUTABLE)
  File.write(dir / Zane::CompilerRelease::RECORD, "url #{Zane::CompilerRelease::URL}\ncommit #{"c" * 40}\n")
  resolve = Zane::Toolchain.resolve
  Zane::Toolchain.resolve = ->(t : String) { Zane::CompilerRelease.new(t, "c" * 40) }
  output, error = IO::Memory.new, IO::Memory.new
  begin
    status = Zane::Commands::ToolchainUpdate.new([tag], output, error, project).run
  rescue e : Zane::UserError
    error.puts e.message
    status = 1
  ensure
    Zane::Toolchain.resolve = resolve
    FileUtils.rm_rf(Zane::Home.toolchains)
  end
  {status, output.to_s, error.to_s}
end

# Pins *project*'s compiler to the release *tag* and, when given, *commit*.
private def pin_compiler(project : Path, tag : String, commit : String? = nil) : Nil
  manifest, lock = project / "zane.coda", project / "zane-lock.coda"
  File.write(manifest, File.read(manifest).sub(/^zane-version [^\n]*/, "zane-version #{tag}"))
  commit.try { |c| File.write(lock, File.read(lock).sub(/^zane-commit [^\n]*/, "zane-commit #{c}")) }
end

private def entry(name : String, tag : String) : Path
  Zane::Home.packages / "example.com" / name / tag
end

# The file the fake compiler writes for a program's write-backs when
# `FAKE_WRITE_BACKS` is unset, and the directory of `build-from-source/` an
# object compiled for such a program is kept in.
NO_PLACES = "zanec write-backs 1\n"

# The suffix the host's executables carry in their file names.
private def program_suffix : String
  {{ flag?(:win32) ? ".exe" : "" }}
end

private def for_program(places : String = NO_PLACES, target : String = Zane::Target::HOST) : String
  "#{target}.#{Zane::SHA256.hexdigest(places)[0, 16]}"
end

# Runs the program again, with nothing left of an earlier `run` that would
# start it without a build.
private def run_anew(project : Path, arguments : Array(String) = [] of String) : {Int32, String, String}
  FileUtils.rm_rf(project / "out" / "run")
  zane(["run"] + arguments, project)
end

# The name `zane build` gives the package *path* of the version *tag* of *name*:
# its path after a part that spells its stamp.
private def unit_id(registry : Registry, name : String, tag : String, path : String = name) : String
  Zane::OneUnit.part(registry.stamp(name, tag)) + path
end

# The last build of a program that `run` or `test` made, which links the
# dependencies' objects. The tier-1 build beside it may be logged after it.
private def tiered(log : Path) : String
  File.read_lines(log).select(&.includes?(" --tiered ")).last
end

describe Zane::PackageUrl do
  it "gives every spelling of one repository one identity" do
    https = Zane::PackageUrl.parse("https://github.com/zane-lang/math")
    https.normalized.should eq "github.com/zane-lang/math"
    Zane::PackageUrl.parse("git@github.com:zane-lang/math").normalized.should eq https.normalized
    Zane::PackageUrl.parse("ssh://git@github.com/zane-lang/math/").normalized.should eq https.normalized
    https.identity_hash.should eq Zane::SHA256.hexdigest("github.com/zane-lang/math")[0, 16]
    https.stamp("v1.0.1").should eq "v1.0.1%#{https.identity_hash}%"
    https.basename.should eq "math"
  end

  it "refuses a URL that cannot name directories as it is" do
    expect_raises(Zane::UserError, "is not a package URL") { Zane::PackageUrl.parse("https://example.com:8080/math") }
    expect_raises(Zane::UserError, "is not a package URL") { Zane::PackageUrl.parse("https://example.com/a/../math") }
    expect_raises(Zane::UserError, "is not a package URL") { Zane::PackageUrl.parse("https://example.com/m%41th") }
    Zane::PackageUrl.tag_error("v1.0%x").should_not be_nil
    Zane::PackageUrl.tag_error("v1.0.1").should be_nil
  end
end

describe Zane::Archive do
  it "tells a caller how much of the archive it has read while unpacking, up to the whole archive" do
    dir = Path[File.join(Dir.tempdir, "zane-spec-extract-#{Random::Secure.hex(6)}")]
    Dir.mkdir_p(dir)
    archive = dir / "a.tar.gz"
    File.write(archive, tar_gz([{"build/", '5', ""}, {"build/a.o", '0', "a" * 300_000}]))
    read = 0_i64
    begin
      Zane::Archive.extract(archive, dir / "out", read: ->(n : Int32) { read += n; nil }).should eq 1
      read.should eq File.size(archive)
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "unpacks the files under build/" do
    with_registry do |registry|
      archive = registry.dir / "a.tar.gz"
      File.write(archive, tar_gz([{"build/", '5', ""}, {"build/sub/a.o", '0', "aaa"}, {"build/b.o", '0', "b" * 600}]))
      dest = registry.dir / "out"
      Zane::Archive.extract(archive, dest).should eq 2
      File.read(dest / "build" / "sub" / "a.o").should eq "aaa"
      File.read(dest / "build" / "b.o").should eq "b" * 600
    end
  end

  it "refuses an entry that is not a file or directory under build/, and leaves nothing" do
    with_registry do |registry|
      {
        {"build/../evil", '0', "x"}  => "leaves the directory",
        {"/etc/evil", '0', "x"}      => "is an absolute path",
        {"build/link", '2', ""}      => "is a symbolic link",
        {"build/hard", '1', ""}      => "is a hard link",
        {"elsewhere/a.o", '0', "x"}  => "is outside build/",
        {"build/..\\evil", '0', "x"} => "leaves the directory",
        {"build/fifo", '6', ""}      => "is a special file",
      }.each do |bad, why|
        archive = registry.dir / "bad.tar.gz"
        File.write(archive, tar_gz([{"build/ok.o", '0', "fine"}, bad]))
        expect_raises(Zane::UserError, why) { Zane::Archive.extract(archive, registry.dir / "out") }
        Dir.exists?(registry.dir / "out").should be_false
        Dir.children(registry.dir).select(&.starts_with?(".out")).should be_empty
      end
    end
  end

  it "refuses an archive with no files" do
    with_registry do |registry|
      archive = registry.dir / "empty.tar.gz"
      File.write(archive, tar_gz([{"build/", '5', ""}]))
      expect_raises(Zane::UserError, "holds no files under build/") { Zane::Archive.extract(archive, registry.dir / "out") }
    end
  end
end

describe Zane::Commands::Add do
  it "pins the newest tag and records it in both files, leaving its objects to the build" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0")
      commit = registry.publish("math", "v1.2")
      status, output, _ = zane(["add", registry.url("math")], project)
      status.should eq 0
      output.should contain "Added math v1.2"
      output.should contain "Import its shelves with: import math.math"

      manifest = read_coda(project / "zane.coda")["deps"].as(Hash)
      manifest["rows"].should eq({"math" => {"version" => "v1.2", "from" => "release"}})
      lock = read_coda(project / "zane-lock.coda")["resolutions"].as(Hash)["rows"].as(Hash)
      lock["math"].should eq({"url" => registry.url("math"), "commit" => commit})

      File.file?(entry("math", "v1.2") / "src" / "lib" / "math" / "math.zn").should be_true
      registry.fetched.should be_empty
      File.exists?(log).should be_false

      run_anew(project)[0].should eq 0
      stamp = registry.stamp("math", "v1.2")
      rewritten = entry("math", "v1.2") / "build" / Zane::Target::HOST / "math.o"
      File.read(rewritten).should eq "rewritten #{stamp}\nobject math v1.2"
      File.read(entry("math", "v1.2") / "artifacts" / Zane::Target::HOST / "build" / "math.o").should eq "object math v1.2"
    end
  end

  it "links the dependency into the program `run` builds, stamped, without fetching it again" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0")
      zane(["add", registry.url("math"), "v1.0"], project)[0].should eq 0
      run_anew(project)[0].should eq 0
      math = entry("math", "v1.0")
      id = registry.id("math", "v1.0")
      tiered(log).should end_with(
        "--package app=#{project / "bin" / "app"} --package #{id}=#{math / "src" / "lib" / "math"} " \
        "--import app:math.math=#{id} --link #{math / "build" / Zane::Target::HOST / "math.o"}")
      registry.fetched.size.should eq 1
      File.read_lines(log).count(&.starts_with?("--rewrite")).should eq 1
    end
  end

  it "links the objects of a release's C, and leaves out its C module hashes" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0", archive: tar_gz([
        {"build/", '5', ""}, {"build/math.o", '0', "object"}, {"build/math.c.0.o", '0', "assembled"},
        {"build/math.c.hashes", '0', "hashes"},
      ]))
      zane(["add", registry.url("math"), "v1.0"], project)[0].should eq 0
      Dir.mkdir_p(project / "test" / "t")
      File.write(project / "test" / "t" / "t.zn", "package test;\n")
      zane(["test"], project)
      built = entry("math", "v1.0") / "build" / Zane::Target::HOST
      File.read(built / "math.c.hashes").should eq "rewritten #{registry.stamp("math", "v1.0")}\nhashes"
      File.read_lines(log).count(&.starts_with?("--rewrite")).should eq 3
      tiered(log).should end_with "--link #{built / "math.c.0.o"} --link #{built / "math.o"}"
    end
  end

  it "links what the compiler writes beside a dependency compiled from source or a path" do
    with_registry do |registry, project, log|
      ENV["FAKE_ZANEC_C"] = "1"
      registry.publish("math", "v1.0", artifacts: false)
      commit = registry.publish("shapes", "v2.0")
      zane(["add", registry.url("math"), "--from-source"], project)[0].should eq 0
      local = registry.dir / "shapes"
      File.write(project / "zane.coda", File.read(project / "zane.coda").sub("]", "    shapes v2.0 #{local.relative_to(project).to_posix}\n]"))
      File.write(project / "zane-lock.coda", File.read(project / "zane-lock.coda").sub(/\]\n\z/, "    shapes #{registry.url("shapes")} #{commit}\n]\n"))
      run_anew(project)[0].should eq 0
      run_anew(project)[0].should eq 0
      source = entry("math", "v1.0") / "build-from-source" / for_program
      path = project / "out" / "deps" / Zane::Target::HOST / Zane::PackageUrl.parse(registry.url("shapes")).identity_hash / "v2.0"
      [source, path].each do |dir|
        tiered(log).should contain(
          "--link #{dir / "package.c.0.o"} --link #{dir / "package.o"}")
      end
    end
  end

  it "compiles a dependency from source with the build's arguments, and reuses it for other ones while it reads none" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0", artifacts: false)
      zane(["add", registry.url("math"), "--from-source"], project)[0].should eq 0
      run_anew(project, ["--build-argument", "a"])[0].should eq 0
      compiled = File.read_lines(log).select(&.starts_with?("--no-root --object"))
      compiled.size.should eq 1
      compiled[0].should contain "--build-argument a"
      run_anew(project, ["--build-argument", "b"])[0].should eq 0
      File.read_lines(log).count(&.starts_with?("--no-root --object")).should eq 1
    end
  end

  it "compiles a dependency from source again for other arguments when its `comptime` calls read them" do
    with_registry do |registry, project, log|
      ENV["FAKE_ZANEC_ARGUMENTS"] = "1"
      registry.publish("math", "v1.0", artifacts: false)
      zane(["add", registry.url("math"), "--from-source"], project)[0].should eq 0
      run_anew(project, ["--build-argument", "a"])[0].should eq 0
      dir = entry("math", "v1.0") / "build-from-source"
      File.file?(dir / for_program / "package.arguments").should be_true
      File.read(dir / "#{for_program}.coda").should contain Zane::CacheEntry.arguments_hash(["a"])
      tiered(log).should_not contain ".arguments"
      run_anew(project, ["--build-argument", "a"])[0].should eq 0
      File.read_lines(log).count(&.starts_with?("--no-root --object")).should eq 1
      run_anew(project, ["--build-argument", "b"])[0].should eq 0
      compiled = File.read_lines(log).select(&.starts_with?("--no-root --object"))
      compiled.size.should eq 2
      compiled.last.should contain "--build-argument b"
      File.read(dir / "#{for_program}.coda").should contain Zane::CacheEntry.arguments_hash(["b"])
    end
  end

  it "compiles a path dependency with the build's arguments and links no marker of their read" do
    with_registry do |registry, project, log|
      ENV["FAKE_ZANEC_ARGUMENTS"] = "1"
      commit = registry.publish("shapes", "v2.0")
      local = registry.dir / "shapes"
      File.write(project / "zane.coda", File.read(project / "zane.coda").sub("]", "    shapes v2.0 #{local.relative_to(project).to_posix}\n]"))
      File.write(project / "zane-lock.coda", File.read(project / "zane-lock.coda").sub(/\]\n\z/, "    shapes #{registry.url("shapes")} #{commit}\n]\n"))
      run_anew(project, ["--build-argument", "a"])[0].should eq 0
      File.read_lines(log).select(&.starts_with?("--no-root --object")).last.should contain "--build-argument a"
      tiered(log).should_not contain ".arguments"
    end
  end

  it "compiles a release from source when its prebuilt objects read the arguments of the build that made them" do
    with_registry do |registry, project, log|
      archive = tar_gz([{"build/", '5', ""}, {"build/math.o", '0', "object math v1.0"}, {"build/math.arguments", '0', ""}])
      registry.publish("math", "v1.0", archive: archive)
      zane(["add", registry.url("math")], project)[0].should eq 0
      status, lines = zane_on_terminal(["run", "--build-argument", "a"], project)
      status.should eq 0
      note = "#{Zane::Progress::DONE} math v1.0's prebuilt objects for #{Zane::Target::HOST} read the arguments of the build that made them, so it is compiled from source"
      lines.map(&.sub(/ \([^()]*\)\z/, "")).count(note).should eq 1
      File.read_lines(log).none?(&.starts_with?("--rewrite")).should be_true
      compiled = File.read_lines(log).select(&.starts_with?("--no-root --object"))
      compiled.size.should eq 1
      compiled[0].should contain "--build-argument a"
      compiled[0].should contain "--program-write-backs #{project / "out" / "write-backs" / "run-app#{program_suffix}-"}"
      tiered(log).should contain "--link #{entry("math", "v1.0") / "build-from-source" / for_program / "package.o"}"
      File.read(entry("math", "v1.0") / "build" / "#{Zane::Target::HOST}.coda").should contain "arguments"
      run_anew(project, ["--build-argument", "a"])[0].should eq 0
      File.read_lines(log).count(&.starts_with?("--no-root --object")).should eq 1
    end
  end

  it "compiles a release from source when another compiler of major 0 built its prebuilt objects, and links them once the project has that compiler" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0", zane_version: "v0.1")
      zane(["add", registry.url("math")], project)[0].should eq 0
      host = Zane::Target::HOST
      {
        {"v0.2", "0123456789abcdef0123456789abcdef01234567", "compiler v0.1, and the project is built by v0.2"},
        {"v0.1", "fedcba9876543210fedcba9876543210fedcba98", "compiler v0.1 (commit 0123456789ab), and the project is built by v0.1 (commit fedcba987654)"},
      }.each do |tag, commit, named|
        pin_compiler(project, tag, commit)
        File.delete?(log)
        status, lines = zane_on_terminal(["run"], project)
        status.should eq 0
        note = "#{Zane::Progress::DONE} math v1.0's prebuilt objects for #{host} were built by #{named}, so it is compiled from source"
        lines.count(note).should eq 1
        run = File.read_lines(log)
        run.none?(&.starts_with?("--rewrite")).should be_true
        run.count(&.starts_with?("--no-root --object")).should eq 1
        tiered(log).should contain "--link #{entry("math", "v1.0") / "build-from-source" / for_program / "package.o"}"
      end
      registry.fetched.should be_empty

      # An abbreviated commit names the same compiler.
      pin_compiler(project, "v0.1", "0123456789ab")
      File.delete(log)
      run_anew(project)[0].should eq 0
      registry.fetched.size.should eq 1
      File.read_lines(log).none?(&.starts_with?("--no-root --object")).should be_true
      tiered(log).should contain "--link #{entry("math", "v1.0") / "build" / host / "math.o"}"

      # The cache holds those objects now, but another compiler links none.
      pin_compiler(project, "v0.2")
      zane(["run"], project)[0].should eq 0
      File.read_lines(log).select(&.starts_with?("--build")).last.should_not contain "#{entry("math", "v1.0") / "build" / host}"
    end
  end

  it "compiles from source only the releases of the graph that another compiler built" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0", zane_version: "v0.0")
      registry.publish("shapes", "v2.0", deps: [{"math", "v1.0"}])
      zane(["add", registry.url("shapes")], project)[0].should eq 0
      run_anew(project)[0].should eq 0
      registry.fetched.should eq ["https://downloads.example.com/shapes-v2.0.tar.gz"]
      last = tiered(log)
      last.should contain "--link #{entry("math", "v1.0") / "build-from-source"}"
      last.should contain "--link #{entry("shapes", "v2.0") / "build" / Zane::Target::HOST / "shapes.o"}"
    end
  end

  it "links a release's objects built by an earlier compiler of the project's major from major 1 on" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0", zane_version: "v1.0")
      pin_compiler(project, "v1.1", "fedcba9876543210fedcba9876543210fedcba98")
      zane(["add", registry.url("math")], project)[0].should eq 0
      run_anew(project)[0].should eq 0
      registry.fetched.size.should eq 1
      File.read_lines(log).none?(&.starts_with?("--no-root --object")).should be_true
    end
  end

  it "refuses a release with no objects for the target, whichever compiler built it" do
    with_registry do |registry, project|
      registry.publish("math", "v1.0", zane_version: "v0.0", target: "riscv64-linux-gnu")
      zane(["add", registry.url("math")], project)[0].should eq 0
      expect_raises(Zane::UserError, "has no prebuilt objects for #{Zane::Target::HOST}") { run_anew(project) }
    end
  end

  it "fetches a dependency compiled with the build's arguments, once for each list of them" do
    with_registry do |registry, project, log|
      ENV["FAKE_ZANEC_ARGUMENTS"] = "1"
      registry.publish("math", "v1.0", artifacts: false)
      zane(["add", registry.url("math"), "--from-source"], project)[0].should eq 0
      zane(["fetch", "--build-argument", "a"], project)[0].should eq 0
      File.read_lines(log).select(&.starts_with?("--no-root --object")).last.should contain "--build-argument a"
      zane(["fetch", "--build-argument", "a"], project)[0].should eq 0
      File.read_lines(log).count(&.starts_with?("--no-root --object")).should eq 1
      zane(["fetch", "--build-argument", "b"], project)[0].should eq 0
      File.read_lines(log).count(&.starts_with?("--no-root --object")).should eq 2
    end
  end

  it "links only what the last build of a path dependency wrote" do
    with_registry do |registry, project, log|
      ENV["FAKE_ZANEC_C"] = "1"
      commit = registry.publish("shapes", "v2.0")
      local = registry.dir / "shapes"
      File.write(project / "zane.coda", File.read(project / "zane.coda").sub("]", "    shapes v2.0 #{local.relative_to(project).to_posix}\n]"))
      File.write(project / "zane-lock.coda", File.read(project / "zane-lock.coda").sub(/\]\n\z/, "    shapes #{registry.url("shapes")} #{commit}\n]\n"))
      run_anew(project)[0].should eq 0
      tiered(log).should contain("package.c.0.o")
      ENV.delete("FAKE_ZANEC_C")
      run_anew(project)[0].should eq 0
      tiered(log).should_not contain("package.c.")
    end
  end

  it "takes `zane` as a dependency key like any other, apart from the compiler pin" do
    with_registry do |registry, project, _|
      commit = registry.publish("zane", "v1.0")
      zane(["add", registry.url("zane")], project)[0].should eq 0
      lock_rows(project).should eq({"zane" => {"url" => registry.url("zane"), "commit" => commit}})
      read_coda(project / "zane-lock.coda")["zane-commit"].should eq "0123456789abcdef0123456789abcdef01234567"
      Zane::Workspace.load(project).toolchain.should eq({"v0.1", "0123456789abcdef0123456789abcdef01234567"})
      zane(["build"], project)[0].should eq 0
      zane(["remove", "zane"], project)[0].should eq 0
      lock_rows(project).should be_empty
      read_coda(project / "zane-lock.coda")["zane-commit"].should eq "0123456789abcdef0123456789abcdef01234567"
    end
  end

  it "refuses a library whose lock pins the compiler with a `zane` row instead of `zane-commit`" do
    with_registry do |registry, project, _|
      registry.publish("math", "v1.0", legacy_lock: true)
      expect_raises(Zane::UserError, "zane-lock.coda has no `zane-commit` field") { zane(["add", registry.url("math")], project) }
      lock_rows(project).should be_empty
    end
  end

  it "resolves what a library depends on, which is linked too" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0")
      registry.publish("shapes", "v2.0", deps: [{"math", "v1.0"}])
      zane(["add", registry.url("shapes")], project)[0].should eq 0
      zane(["check"], project)[0].should eq 0
      registry.fetched.should be_empty
      shapes, math = registry.id("shapes", "v2.0"), registry.id("math", "v1.0")
      File.read_lines(log).last.should eq(
        "--check --root --package app=#{project / "bin" / "app"} " \
        "--package #{shapes}=#{entry("shapes", "v2.0") / "src" / "lib" / "shapes"} --package #{math}=#{entry("math", "v1.0") / "src" / "lib" / "math"} " \
        "--import #{shapes}:math.math=#{math} --import app:shapes.shapes=#{shapes}")
      run_anew(project)[0].should eq 0
      registry.fetched.size.should eq 2
    end
  end

  it "compiles a library from source when asked, fetching no archive for it" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0", artifacts: false)
      zane(["add", registry.url("math"), "--from-source"], project)[0].should eq 0
      read_coda(project / "zane.coda")["deps"].as(Hash)["rows"].should eq({"math" => {"version" => "v1.0", "from" => "source"}})
      run_anew(project)[0].should eq 0
      run_anew(project)[0].should eq 0
      id = registry.id("math", "v1.0")
      compiled = File.read_lines(log).select(&.starts_with?("--no-root --object"))
      compiled.size.should eq 1
      places = project / "out" / "write-backs" / "run-app#{program_suffix}-"
      compiled[0].should match /--program-write-backs #{Regex.escape(places.to_s)}[0-9a-f]{16} --package #{Regex.escape(id)}=/
      Dir.children(project / "out" / "write-backs").should be_empty
      object = entry("math", "v1.0") / "build-from-source" / for_program / "package.o"
      File.read(object).should contain "--package #{id}="
      compiled[0].should match /^--no-root --object \S+ --optimize /
      tiered(log).should end_with "--import app:math.math=#{id} --link #{object}"
      registry.fetched.should be_empty
    end
  end

  it "compiles a library from source again when the cache holds it unoptimized" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0", artifacts: false)
      zane(["add", registry.url("math"), "--from-source"], project)[0].should eq 0
      run_anew(project)[0].should eq 0
      record = entry("math", "v1.0") / "build-from-source" / "#{for_program}.coda"
      File.read(record).should contain "optimized"
      File.write(record, File.read_lines(record).reject(&.includes?("optimized")).join("\n") + "\n")
      run_anew(project)[0].should eq 0
      File.read_lines(log).count(&.starts_with?("--no-root --object")).should eq 2
    end
  end

  it "compiles a library from source for the places a program writes back into, and shares it between programs that write the same" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0", artifacts: false)
      zane(["add", registry.url("math"), "--from-source"], project)[0].should eq 0
      run_anew(project)[0].should eq 0
      Dir.mkdir_p(project / "bin" / "other")
      File.write(project / "bin" / "other" / "main.zn", "package other;\n")
      run_anew(project, ["other"])[0].should eq 0
      File.read_lines(log).count(&.starts_with?("--no-root --object")).should eq 1
      written = "zanec write-backs 1\napp$Tally\t.n\t@primitives$I64\n"
      ENV["FAKE_WRITE_BACKS"] = written
      run_anew(project, ["app"])[0].should eq 0
      compiled = File.read_lines(log).select(&.starts_with?("--no-root --object"))
      compiled.size.should eq 2
      dir = entry("math", "v1.0") / "build-from-source"
      compiled.last.should start_with "--no-root --object #{dir / ".#{for_program(written)}."}"
      compiled.last.should contain "--program-write-backs #{project / "out" / "write-backs" / "run-app#{program_suffix}-"}"
      tiered(log).should end_with "--link #{dir / for_program(written) / "package.o"}"
      record = File.read(dir / "#{for_program(written)}.coda")
      record.should contain Zane::SHA256.hexdigest(written)
      Dir.exists?(dir / for_program).should be_true
    end
  end

  it "compiles a path dependency with the project, and fetches what it depends on" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0")
      commit = registry.publish("shapes", "v2.0", deps: [{"math", "v1.0"}])
      local = registry.dir / "shapes"
      File.write(project / "zane.coda", File.read(project / "zane.coda").sub("]", "    shapes v2.0 #{local.relative_to(project).to_posix}\n]"))
      File.write(project / "zane-lock.coda", File.read(project / "zane-lock.coda").sub(/\]\n\z/, "    shapes #{registry.url("shapes")} #{commit}\n]\n"))
      run_anew(project)[0].should eq 0
      shapes, math = registry.id("shapes", "v2.0"), registry.id("math", "v1.0")
      object = project / "out" / "deps" / Zane::Target::HOST / Zane::PackageUrl.parse(registry.url("shapes")).identity_hash / "v2.0" / "package.o"
      places = project / "out" / "write-backs" / "run-app#{program_suffix}-"
      compiled = File.read_lines(log).select(&.includes?("--object")).last.sub(/(--program-write-backs #{Regex.escape(places.to_s)})[0-9a-f]{16}/, "\\1*")
      compiled.should eq(
        "--no-root --object #{object} --program-write-backs #{places}* --package #{shapes}=#{local / "lib" / "shapes"} " \
        "--package #{math}=#{entry("math", "v1.0") / "src" / "lib" / "math"} --import #{shapes}:math.math=#{math}")
      tiered(log).should end_with(
        "--package #{shapes}=#{local / "lib" / "shapes"} --package #{math}=#{entry("math", "v1.0") / "src" / "lib" / "math"} " \
        "--import #{shapes}:math.math=#{math} --import app:shapes.shapes=#{shapes} " \
        "--link #{entry("math", "v1.0") / "build" / Zane::Target::HOST / "math.o"} --link #{object}")
      Dir.exists?(entry("shapes", "v2.0")).should be_false
    end
  end

  it "refuses to build with an archive whose hash is not the committed one" do
    with_registry do |registry, project|
      registry.publish("math", "v1.0")
      File.write(registry.downloads.values.first, "tampered")
      zane(["add", registry.url("math")], project)[0].should eq 0
      expect_raises(Zane::UserError, "security error") { run_anew(project) }
      Dir.exists?(entry("math", "v1.0") / "build").should be_false
    end
  end

  it "refuses a project with no public shelf" do
    with_registry do |registry, project|
      registry.publish("tool", "v1.0", program: true)
      expect_raises(Zane::UserError, "has no public shelf") { zane(["add", registry.url("tool")], project) }
    end
  end

  it "refuses to record a release that publishes no prebuilt objects, and writes nothing" do
    with_registry do |registry, project|
      registry.publish("bare", "v1.0", artifacts: false)
      before = File.read(project / "zane.coda")
      expect_raises(Zane::UserError, "publishes no prebuilt objects: it has no zane-artifacts.coda, so no program could link it. To compile it here, run `zane add #{registry.url("bare")} --from-source --as bare`") do
        zane(["add", registry.url("bare")], project)
      end
      expect_raises(Zane::UserError, "--from-source --as tools --test`") { zane(["add", registry.url("bare"), "--test", "--as", "tools"], project) }
      File.read(project / "zane.coda").should eq before
      zane(["add", registry.url("bare"), "--from-source"], project)[0].should eq 0
      expect_raises(Zane::UserError, "publishes no prebuilt objects") { zane(["dev", "off", "bare"], project) }
      read_coda(project / "zane.coda")["deps"].as(Hash)["rows"].should eq({"bare" => {"version" => "v1.0", "from" => "source"}})
    end
  end

  it "refuses a release whose zane-artifacts.coda is malformed, rather than warning of it" do
    with_registry do |registry, project|
      registry.publish("math", "v1.0")
      repo = registry.dir / "math"
      File.write(repo / "zane-artifacts.coda", "artifacts [\n    target url\n")
      git(repo, "commit", "-q", "-am", "broken")
      git(repo, "tag", "v1.1")
      expect_raises(Zane::UserError, "zane-artifacts.coda") { zane(["add", registry.url("math"), "v1.1"], project) }
      File.read(project / "zane.coda").should_not contain "math"
    end
  end

  it "refuses a library one of whose own dependencies publishes no prebuilt objects" do
    with_registry do |registry, project|
      registry.publish("bare", "v1.0", artifacts: false)
      registry.publish("app2", "v1.0", deps: [{"bare", "v1.0"}])
      expect_raises(Zane::UserError, "It is a dependency of a dependency") { zane(["add", registry.url("app2")], project) }
      expect_raises(Zane::UserError, "It is a dependency of a dependency") { zane(["add", registry.url("app2"), "--from-source"], project) }
    end
  end

  it "refuses to update a release to a tag that publishes no prebuilt objects" do
    with_registry do |registry, project|
      registry.publish("math", "v1.0")
      zane(["add", registry.url("math")], project)[0].should eq 0
      registry.publish("math", "v1.1", artifacts: false)
      expect_raises(Zane::UserError, "publishes no prebuilt objects") { zane(["update", "math"], project) }
      read_coda(project / "zane.coda")["deps"].as(Hash)["rows"].should eq({"math" => {"version" => "v1.0", "from" => "release"}})
    end
  end

  it "records a release with no objects for the host, warning that it has none" do
    with_registry do |registry, project|
      registry.publish("math", "v1.0", target: "riscv64-linux-gnu")
      status, _, error = zane(["add", registry.url("math")], project)
      status.should eq 0
      error.should contain "warning: #{registry.url("math")} v1.0 has no prebuilt objects for #{Zane::Target::HOST}"
      zane(["remove", "math"], project)
      status, output, _ = zane(["add", registry.url("math")], project)
      output.should contain "which it publishes for other targets than this one"
      read_coda(project / "zane.coda")["deps"].as(Hash)["rows"].should eq({"math" => {"version" => "v1.0", "from" => "release"}})
    end
  end

  it "switches a library the project depends on to compile from source, and `dev off` links its release again" do
    with_registry do |registry, project|
      registry.publish("math", "v1.0")
      registry.publish("other", "v1.0")
      zane(["add", registry.url("math")], project)[0].should eq 0
      status, output, _ = zane(["add", registry.url("math"), "--from-source"], project)
      status.should eq 0
      output.should contain "math now compiles from source, at v1.0"
      read_coda(project / "zane.coda")["deps"].as(Hash)["rows"].should eq({"math" => {"version" => "v1.0", "from" => "source"}})
      zane(["add", registry.url("math"), "--from-source"], project)[1].should contain "already compiles from source"
      expect_raises(Zane::UserError, "change its version with `zane update`") do
        zane(["add", registry.url("math"), "v2.0", "--from-source"], project)
      end
      expect_raises(Zane::UserError, "choose another key with --as") do
        zane(["add", registry.url("other"), "--as", "math", "--from-source"], project)
      end
      expect_raises(Zane::UserError, "is in `deps`; switch it without --test") do
        zane(["add", registry.url("math"), "--from-source", "--test"], project)
      end
      zane(["dev", "off", "math"], project)[0].should eq 0
      read_coda(project / "zane.coda")["deps"].as(Hash)["rows"].should eq({"math" => {"version" => "v1.0", "from" => "release"}})
    end
  end

  it "builds a program again once a path dependency's source, manifest or lock file changed" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0")
      zane(["add", registry.url("math")], project)[0].should eq 0
      local = registry.dir / "math"
      zane(["dev", "math", local.to_s], project)[0].should eq 0
      builds = -> do
        backdate(project)
        backdate(local)
        File.delete?(log)
        zane(["run"], project)[0].should eq 0
        File.exists?(log) && File.read_lines(log).any?(&.starts_with?("--build "))
      end
      builds.call.should be_true
      source = Dir.glob((local / "lib" / "**" / "*.zn").to_posix.to_s).first
      [source, local / "zane.coda", local / "zane-lock.coda"].each do |file|
        builds.call.should be_false
        File.open(file, "a", &.puts)
        builds.call.should be_true
      end
    end
  end

  it "keeps a path dependency rather than switching it to source" do
    with_registry do |registry, project|
      registry.publish("math", "v1.0")
      zane(["add", registry.url("math")], project)[0].should eq 0
      local = registry.dir / "math"
      zane(["dev", "math", local.to_s], project)[0].should eq 0
      expect_raises(Zane::UserError, "`zane dev off math` links its release first") do
        zane(["add", registry.url("math"), "--from-source"], project)
      end
    end
  end

  it "builds a library with the project's compiler when its zane-version is no newer and of the same major" do
    with_registry do |registry, project|
      registry.publish("math", "v1.0", zane_version: "v0.0")
      zane(["add", registry.url("math")], project)[0].should eq 0
      zane(["build"], project)[0].should eq 0
    end
  end

  it "refuses a library that needs a newer compiler, or one of another major, before fetching its objects" do
    with_registry do |registry, project|
      registry.publish("math", "v1.0", zane_version: "v0.3")
      registry.publish("shapes", "v2.0", deps: [{"math", "v1.0"}])
      registry.publish("geometry", "v1.0", zane_version: "v1.0")
      expect_raises(Zane::UserError, "`math` (#{registry.url("math")} v1.0) needs compiler v0.3 or later") do
        zane(["add", registry.url("shapes")], project)
      end
      expect_raises(Zane::UserError, "`zane toolchain update v0.3` moves the project") do
        zane(["add", registry.url("shapes")], project)
      end
      expect_raises(Zane::UserError, "is built by compiler major 1 (v1.0), and the project by major 0") do
        zane(["add", registry.url("geometry")], project)
      end
      registry.fetched.should be_empty
      read_coda(project / "zane.coda")["deps"].as(Hash)["rows"].should eq({} of String => Hash(String, String))
    end
  end

  it "suggests a newer compiler only when it would build every package refused" do
    with_registry do |registry, project|
      registry.publish("math", "v1.0", zane_version: "v0.3")
      registry.publish("geometry", "v1.0", zane_version: "v1.0")
      registry.publish("shapes", "v2.0", deps: [{"math", "v1.0"}, {"geometry", "v1.0"}])
      error = expect_raises(Zane::UserError, "needs compiler v0.3 or later") do
        zane(["add", registry.url("shapes")], project)
      end
      error.message.not_nil!.should contain "is built by compiler major 1"
      error.message.not_nil!.should_not contain "zane toolchain update"
    end
  end

  it "labels a dependency with a key, which is the first part of its shelves' import paths" do
    with_registry do |registry, project, log|
      registry.publish("math-lib", "v1.0", package_name: "math")
      expect_raises(Zane::UserError, "`math-lib` cannot be the key") { zane(["add", registry.url("math-lib")], project) }
      zane(["add", registry.url("math-lib"), "--as", "maths"], project)[0].should eq 0
      expect_raises(Zane::UserError, "already depends on `maths`") { zane(["add", registry.url("math-lib"), "--as", "maths"], project) }
      zane(["check"], project)[0].should eq 0
      id = "#{registry.stamp("math-lib", "v1.0")}math"
      File.read_lines(log).last.should end_with "--package #{id}=#{entry("math-lib", "v1.0") / "src" / "lib" / "math"} --import app:maths.math=#{id}"
    end
  end
end

describe Zane::OneUnit do
  it "spells a stamp as the first part of a path, and no two tags alike" do
    hash = "3f9a1c02b7e4d6a8"
    Zane::OneUnit.part("v0.27%#{hash}%").should eq "depv0Zd27Zi#{hash}."
    tags = ["v1.0", "v1Zd0", "v1_0", "v1+0", "v1-0", "V1.0", "1.0", "v1Zu0", "v1ZZd0"]
    parts = tags.map { |tag| Zane::OneUnit.part("#{tag}%#{hash}%") }
    parts.uniq.size.should eq tags.size
    parts.each(&.should(match(/\Adep[A-Za-z0-9]+\.\z/)))
  end

  it "names each dependency's package without a stamp, and leaves the project's and the build's arguments alone" do
    flags = ["--root", "--build-argument", "--package", "--package", "app=/a%b%c", "--package", "v1.0%3f9a1c02b7e4d6a8%gui.opengl=/x=y",
             "--import", "app:gui.opengl=v1.0%3f9a1c02b7e4d6a8%gui.opengl"]
    id = "depv1Zd0Zi3f9a1c02b7e4d6a8.gui.opengl"
    Zane::OneUnit.flags(flags).should eq ["--root", "--build-argument", "--package", "--package", "app=/a%b%c", "--package", "#{id}=/x=y",
                                          "--import", "app:gui.opengl=#{id}"]
  end

  it "refuses a package of the project that has the name of a dependency's" do
    id = "depv1Zd0Zi3f9a1c02b7e4d6a8.math"
    flags = ["--package", "app=/a", "--package", "#{id}=/b", "--package", "v1.0%3f9a1c02b7e4d6a8%math=/m"]
    expect_raises(Zane::UserError, "the project's package `#{id}`") { Zane::OneUnit.flags(flags) }
  end

  it "shows a dependency's package by its name, and two versions of it with their stamps" do
    flags = ["v1.0", "v2.0"].flat_map { |tag| ["--package", "#{tag}%3f9a1c02b7e4d6a8%math=/m"] }
    one, two = "depv1Zd0Zi3f9a1c02b7e4d6a8.math", "depv2Zd0Zi3f9a1c02b7e4d6a8.math"
    Zane::OneUnit.shown("Error: no `#{one}$Vec`, `#{one}$Mat`\nError: `#{one}$Vec` is not `#{two}$Vec`\n", flags).should eq(
      "Error: no `math$Vec`, `math$Mat`\nError: `v1.0%3f9a1c02b7e4d6a8%math$Vec` is not `v2.0%3f9a1c02b7e4d6a8%math$Vec`\n")
  end
end

describe "zane build" do
  it "compiles the dependencies with the program as one unit, reading no release's objects and keeping none" do
    with_registry do |registry, project, log|
      ENV["FAKE_ROOT_KIND"] = "1"
      registry.publish("math", "v1.0")
      registry.publish("util", "v1.0", artifacts: false)
      commit = registry.publish("shapes", "v2.0", deps: [{"math", "v1.0"}])
      zane(["add", registry.url("util"), "--from-source"], project)[0].should eq 0
      local = registry.dir / "shapes"
      File.write(project / "zane.coda", File.read(project / "zane.coda").sub("]", "    shapes v2.0 #{local.relative_to(project).to_posix}\n]"))
      File.write(project / "zane-lock.coda", File.read(project / "zane-lock.coda").sub(/\]\n\z/, "    shapes #{registry.url("shapes")} #{commit}\n]\n"))
      File.write(project / "bin" / "app" / "main.zn", "package app;\n\nUnit main() {}\n")
      Dir.mkdir_p(project / "bin" / "plug")
      File.write(project / "bin" / "plug" / "plug.zn", "package plug;\n")
      zane(["build", "--build-argument", "a"], project)[0].should eq 0

      math, util, shapes = unit_id(registry, "math", "v1.0"), unit_id(registry, "util", "v1.0"), unit_id(registry, "shapes", "v2.0")
      program, plugin = File.read_lines(log)
      program.should start_with "--build #{project / "out" / "host" / "app#{program_suffix}"} --optimize --root --build-argument a --package app="
      plugin.should start_with "--library "
      {program, plugin}.each do |line|
        line.should contain "--package #{shapes}=#{local / "lib" / "shapes"} --package #{math}=#{entry("math", "v1.0") / "src" / "lib" / "math"}"
        line.should contain "--package #{util}=#{entry("util", "v1.0") / "src" / "lib" / "util"}"
        line.should contain "--import #{shapes}:math.math=#{math}"
        line.should_not contain "%"
        line.should_not match /--link|--c-hashes/
      end
      program.should contain "--import app:shapes.shapes=#{shapes}"
      registry.fetched.should be_empty
      {"math", "util"}.each { |name| Dir.children(entry(name, "v1.0")).sort!.should eq [".lock", "src"] }
      Dir.exists?(project / "out" / "deps").should be_false
    end
  end

  it "builds for a target no release lists, which `run` refuses" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0")
      zane(["add", registry.url("math")], project)[0].should eq 0
      zane(["fetch", "--target", "riscv64-linux-gnu"], project)[0].should eq 0
      zane(["build", "--target", "riscv64-linux-gnu"], project)[0].should eq 0
      registry.fetched.should be_empty
      File.read_lines(log).last.should contain "--target riscv64-linux-gnu --optimize"
      expect_raises(Zane::UserError, "`x86_64/linux-gnu` is not a target triple") do
        zane(["fetch", "--target", "x86_64/linux-gnu"], project)
      end
    end
  end

  it "fetches the objects a program links for each target, and notes a release that has none" do
    with_registry do |registry, project, log|
      target = {{ flag?(:win32) ? "x86_64-windows-msvc" : "riscv64-linux-gnu" }}
      registry.publish("math", "v1.0", target: target)
      registry.publish("shapes", "v1.0")
      registry.publish("checks", "v1.0", target: target)
      registry.publish("util", "v1.0", artifacts: false)
      zane(["add", registry.url("math")], project)[0].should eq 0
      zane(["add", registry.url("util"), "--from-source"], project)[0].should eq 0
      zane(["add", registry.url("checks"), "--test"], project)[0].should eq 0
      Dir.mkdir_p(project / "test" / "app")
      File.write(project / "test" / "app" / "main.zn", "package test;\n")
      zane(["fetch", "--target", target], project).should eq({0, "Fetched 3 packages for #{target}.\n", ""})
      # `test` builds for the host alone, so what only it links is left out.
      registry.fetched.should eq ["https://downloads.example.com/math-v1.0.tar.gz"]
      File.read_lines(log).count { |l| l.starts_with?("--no-root --object ") && l.includes?(" --target #{target} ") }.should eq 1
      registry.downloads.clear
      zane(["run", "--target", target], project)[0].should eq 0

      zane(["add", registry.url("shapes")], project)[0].should eq 0
      status, _, error = zane(["fetch", "--target", target], project)
      status.should eq 0
      error.should contain "zane: note: #{registry.url("shapes")} v1.0 has no prebuilt objects for #{target}"
      registry.fetched.size.should eq 1
    end
  end

  it "leaves out of another target's objects what only a plugin reaches, and a release with no artifact manifest" do
    with_registry do |registry, project, log|
      target = "riscv64-linux-gnu"
      ENV["FAKE_REACHED"] = ENV["FAKE_ROOT_KIND"] = "1"
      registry.publish("math", "v1.0")
      registry.publish("util", "v1.0", artifacts: false)
      zane(["add", registry.url("math")], project)[0].should eq 0
      zane(["add", registry.url("util"), "--from-source"], project)[0].should eq 0
      File.write(project / "zane.coda", File.read(project / "zane.coda").sub("source", "release"))
      File.write(project / "bin" / "app" / "main.zn", "package app;\nimport util.util$;\nUnit main() {}\n")
      Dir.mkdir_p(project / "bin" / "plug")
      File.write(project / "bin" / "plug" / "plug.zn", "package plug;\nimport math.math$;\n")
      status, _, error = zane(["fetch", "--target", target], project)
      status.should eq 0
      error.scan(/zane: note: (\S+) /).map(&.[1]).should eq [registry.url("util")]
      registry.fetched.should be_empty
    end
  end

  it "links a dependency's objects for the target `run` names" do
    with_registry do |registry, project, log|
      target = {{ flag?(:win32) ? "x86_64-windows-msvc" : "riscv64-linux-gnu" }}
      registry.publish("math", "v1.0", target: target)
      registry.publish("util", "v1.0", artifacts: false)
      zane(["add", registry.url("math")], project)[0].should eq 0
      zane(["add", registry.url("util"), "--from-source"], project)[0].should eq 0
      zane(["run", "--target", target], project)[0].should eq 0
      lines = File.read_lines(log)
      lines.find!(&.starts_with?("--no-root --object ")).should contain " --target #{target} "
      program = lines.find!(&.starts_with?("--build "))
      program.should start_with "--build #{project / "out" / "run" / target / "app#{program_suffix}"} --tiered --target #{target} --root "
      program.should contain "--link #{entry("math", "v1.0") / "build" / target}"
      expect_raises(Zane::UserError, "has no prebuilt objects for loongarch64-linux-gnu") do
        zane(["run", "--target", "loongarch64-linux-gnu"], project)
      end
    end
  end

  it "keeps two versions of one package apart, and compiles against the version remapping chose" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0.0")
      registry.publish("math", "v1.2.0")
      registry.publish("shapes", "v1.0", deps: [{"math", "v1.0.0"}])
      zane(["add", registry.url("shapes")], project)[0].should eq 0
      zane(["add", registry.url("math"), "v1.2.0"], project)[0].should eq 0
      old, new = unit_id(registry, "math", "v1.0.0"), unit_id(registry, "math", "v1.2.0")
      shapes = unit_id(registry, "shapes", "v1.0")
      zane(["build"], project)[0].should eq 0
      line = File.read_lines(log).last
      {old, new}.each { |id| line.should contain "--package #{id}=" }
      line.should contain "--import #{shapes}:math.math=#{old}"
      line.should contain "--import app:math.math=#{new}"

      zane(["remap", registry.url("math")], project)[0].should eq 0
      zane(["build"], project)[0].should eq 0
      line = File.read_lines(log).last
      line.should_not contain old
      line.should contain "--import #{shapes}:math.math=#{new}"
      File.read_lines(log).none?(&.starts_with?("--remap")).should be_true
    end
  end

  it "reports what it compiled, and not the warnings in a dependency's C" do
    with_registry do |registry, project, _|
      registry.publish("math", "v1.0")
      zane(["add", registry.url("math")], project)[0].should eq 0
      id = unit_id(registry, "math", "v1.0")
      ours = "File \"#{project / "bin" / "app" / "a.c"}\", line 1\nWarning: `#{id}$f` is unused\n"
      theirs = "File \"#{entry("math", "v1.0") / "src" / "lib" / "math" / "m.c"}\", line 1\nWarning: unused\n"
      ENV["FAKE_WARNING"] = "#{theirs}#{ours}".chomp
      zane(["build"], project)[2].should eq ours.sub(id, "math")
      zane(["inspect", "cgt", "--optimize"], project)[2].should eq ours.sub(id, "math")
      _, lines = zane_on_terminal(["build"], project)
      lines[0].sub(/ \([^()]*\)\z/, "").should eq "#{Zane::Progress::DONE} Compiled bin/app/, optimized, with its dependencies from source"
    end
  end

  it "inspects an optimized build as the one unit it is" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0")
      zane(["add", registry.url("math")], project)[0].should eq 0
      zane(["inspect", "cgt", "--optimize"], project)[0].should eq 0
      File.read_lines(log).last.should contain "--import app:math.math=#{unit_id(registry, "math", "v1.0")}"
      zane(["inspect", "cgt"], project)[0].should eq 0
      File.read_lines(log).last.should contain "--import app:math.math=#{registry.id("math", "v1.0")}"
    end
  end

  it "needs no objects of a package that only a plugin reaches" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0")
      zane(["add", registry.url("math")], project)[0].should eq 0
      ENV["FAKE_ROOT_KIND"] = "1"
      FileUtils.rm_rf(project / "bin")
      # The check of the project's library packages reaches `math` as well.
      Dir.mkdir_p(project / "lib" / "adapter")
      File.write(project / "lib" / "adapter" / "adapter.zn", "package adapter;\n")
      Dir.mkdir_p(project / "bin" / "plug")
      File.write(project / "bin" / "plug" / "plug.zn", "package plug;\n")
      zane(["fetch"], project)[1].should contain "Fetched 1 package for"
      registry.fetched.should be_empty
      zane(["build", "plug"], project)[0].should eq 0
      File.read_lines(log).none?(&.includes?("--object")).should be_true
    end
  end
end

describe "the progress display" do
  done = Zane::Progress::DONE

  it "shows each step of preparing a release's objects, then only the cache on the next build" do
    with_registry do |registry, project, _|
      registry.publish("math", "v1.0")
      status, lines = zane_on_terminal(["add", registry.url("math")], project)
      status.should eq 0
      lines[0].should match /\A#{Regex.escape(done)} Found 1 tag at #{Regex.escape(registry.url("math"))} \(\d+\.\ds\)\z/
      lines[1].should start_with "#{done} Fetched math v1.0 from #{registry.url("math")} (commit "

      host = Zane::Target::HOST
      status, lines = zane_on_terminal(["run"], project)
      status.should eq 0
      lines.map(&.sub(/ \([^()]*\)\z/, "")).should eq [
        "#{done} Compiling bin/app/",
        "#{done} Downloaded math v1.0 objects for #{host}",
        "#{done} Archive matches its SHA-256 #{File.read(registry.dir / "math" / "zane-artifacts.coda")[/[0-9a-f]{64}/][0, 12]}",
        "#{done} Unpacked math v1.0 (1 file)",
        "#{done} Rewrote math v1.0's objects with its stamp",
      ]
      lines[4].should match /\(1 file in \d+\.\ds\)\z/

      FileUtils.rm_rf(project / "out" / "run")
      status, lines = zane_on_terminal(["run"], project)
      status.should eq 0
      lines.map(&.sub(/ \([^()]*\)\z/, "")).should eq [
        "#{done} 1 dependency's objects for #{host} from the cache: math v1.0",
        "#{done} Compiled bin/app/; its optimized build starts in the background",
      ]
      lines[0].should_not contain "s)"
    end
  end

  it "says a dependency was compiled from source, and only the next time that it came from the cache" do
    with_registry do |registry, project, _|
      registry.publish("math", "v1.0", artifacts: false)
      zane(["add", registry.url("math"), "--from-source"], project)[0].should eq 0
      host = Zane::Target::HOST
      _, lines = zane_on_terminal(["fetch"], project)
      lines.any?(&.starts_with?("#{done} Compiled math v1.0 from source for #{host} (")).should be_true
      lines.none?(&.includes?("from the cache")).should be_true
      _, lines = zane_on_terminal(["fetch"], project)
      lines.should eq ["#{done} 1 dependency's objects for #{host} from the cache: math v1.0"]
    end
  end

  it "checks a kept archive again before rewriting its objects for another compiler pin" do
    with_registry do |registry, project, _|
      registry.publish("math", "v1.0", zane_version: "v1.0")
      pin_compiler(project, "v1.1")
      zane(["add", registry.url("math")], project)[0].should eq 0
      zane(["fetch"], project)[0].should eq 0
      lock = project / "zane-lock.coda"
      File.write(lock, File.read(lock).sub("0123456789abcdef0123456789abcdef01234567", "fedcba9876543210fedcba9876543210fedcba98"))
      _, lines = zane_on_terminal(["fetch"], project)
      lines.map(&.sub(/ \([^()]*\)\z/, "")).should eq [
        "#{done} Kept archive of math v1.0 matches its SHA-256",
        "#{done} Rewrote math v1.0's objects with its stamp",
      ]
    end
  end

  it "marks a failed compile and shows the compiler's output after it" do
    with_registry do |_, project, _|
      ENV["FAKE_ZANEC_STATUS"] = "1"
      with_terminal do |terminal|
        status = Zane::Progress.run(terminal) { zane(["build"], project, IO::Memory.new, terminal)[0] }
        status.should eq 1
        terminal.to_s.gsub(/\e\[[0-9;]*m/, "").should contain(
          "#{Zane::Progress::FAILED} Compiling bin/app/, optimized\nfake compiler error\n")
      end
    end
  end

  it "marks a failed fetch, though what asked for it carries on" do
    with_registry do |registry, project, _|
      registry.publish("math", "v1.0")
      zane(["add", registry.url("math")], project)[0].should eq 0
      FileUtils.rm_rf(Zane::Home.packages)
      FileUtils.mv(registry.dir / "math", registry.dir / "gone")
      with_terminal do |terminal|
        Zane::Progress.run(terminal) { expect_raises(Zane::UserError) { zane(["fetch"], project, IO::Memory.new, terminal) } }
        terminal.to_s.gsub(/\e\[[0-9;]*m/, "").should contain "#{Zane::Progress::FAILED} Fetching math v1.0 from #{registry.url("math")}"
      end
    end
  end

  it "shows no step for `zane remove`, which needs no checkout of the library" do
    with_registry do |registry, project, _|
      registry.publish("math", "v1.0")
      zane(["add", registry.url("math")], project)[0].should eq 0
      FileUtils.rm_rf(Zane::Home.packages)
      FileUtils.mv(registry.dir / "math", registry.dir / "gone")
      zane_on_terminal(["remove", "math"], project).should eq({0, [] of String})
    end
  end

  it "names up to three versions from the cache, then how many more" do
    one = [{"math", "v1.0"}]
    Zane::Graph.from_cache(one, "t").should eq "1 dependency's objects for t from the cache: math v1.0"
    five = [{"a", "v1"}, {"b", "v2"}, {"c", "v3"}, {"d", "v4"}, {"e", "v5"}]
    Zane::Graph.from_cache(five, "t").should eq "5 dependencies' objects for t from the cache: a v1, b v2, c v3, 2 more"
  end

  it "names the objects from the cache once, though several test packages link them" do
    with_registry do |registry, project, _|
      registry.publish("math", "v1.0")
      zane(["add", registry.url("math")], project)[0].should eq 0
      zane(["fetch"], project)[0].should eq 0
      %w(one two).each do |name|
        Dir.mkdir_p(project / "test" / name)
        File.write(project / "test" / name / "main.zn", "package test;\n")
      end
      _, lines = zane_on_terminal(["test"], project)
      lines.count(&.includes?("from the cache")).should eq 1
      lines.count(&.starts_with?("#{done} Compiled test/")).should eq 2
    end
  end

  it "goes on with the build's step after the steps of the dependencies compiled during it" do
    with_registry do |registry, project, _|
      registry.publish("math", "v1.0")
      zane(["add", registry.url("math"), "--from-source"], project)[0].should eq 0
      FileUtils.rm_rf(Zane::Home.packages)
      zane(["check"], project)[0].should eq 0
      _, lines = zane_on_terminal(["run"], project)
      lines.last.should start_with "#{done} Compiled bin/app/; its optimized build starts in the background"
      lines.count(&.includes?("ompil")).should be > 1
      lines.none?(&.includes?("Compiling")).should be_true
    end
  end

  it "shows a check of each package as a step" do
    with_registry do |_, project, _|
      _, lines = zane_on_terminal(["check"], project)
      lines.map(&.sub(/ \([^()]*\)\z/, "")).should eq ["#{done} Checked bin/app/"]
    end
  end
end

describe Zane::Commands::Fetch do
  it "refuses a tag that no longer points to the locked commit" do
    with_registry do |registry, project|
      registry.publish("math", "v1.0")
      zane(["add", registry.url("math")], project)[0].should eq 0
      FileUtils.rm_rf(Zane::Home.packages)
      repo = registry.dir / "math"
      File.write(repo / "lib" / "math" / "math.zn", "package math; // moved\n")
      git(repo, "commit", "-q", "-am", "moved")
      git(repo, "tag", "-f", "v1.0")
      expect_raises(Zane::UserError, "security error") { zane(["fetch"], project) }
      Dir.exists?(entry("math", "v1.0") / "src").should be_false
    end
  end

  it "rewrites again for another compiler pin, from the archive it kept" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0", zane_version: "v1.0")
      pin_compiler(project, "v1.1")
      zane(["add", registry.url("math")], project)[0].should eq 0
      zane(["fetch"], project)[0].should eq 0
      lock = project / "zane-lock.coda"
      File.write(lock, File.read(lock).sub("0123456789abcdef0123456789abcdef01234567", "fedcba9876543210fedcba9876543210fedcba98"))
      zane(["fetch"], project).should eq({0, "Fetched 1 package for #{Zane::Target::HOST}.\n", ""})
      registry.fetched.size.should eq 1
      File.read_lines(log).count(&.starts_with?("--rewrite")).should eq 2
    end
  end
end

private def deps_rows(project : Path)
  read_coda(project / "zane.coda")["deps"].as(Hash)["rows"]
end

private def lock_rows(project : Path)
  read_coda(project / "zane-lock.coda")["resolutions"].as(Hash)["rows"].as(Hash)
end

describe Zane::Commands::Remove do
  it "drops the key from both files, and points out the files that still import it" do
    with_registry do |registry, project|
      registry.publish("math", "v1.0")
      zane(["add", registry.url("math")], project)[0].should eq 0
      File.write(project / "bin" / "app" / "main.zn", "package app;\nimport math.math$sqrt;\nimport mathExtra.math;\nimport math;\n")
      zane(["remove", "math"], project).should eq({0, "Removed math.\n", "zane: warning: bin/app/main.zn:2 still names a shelf of math\n"})
      deps_rows(project).should eq({} of String => Hash(String, String))
      lock_rows(project).keys.should be_empty
      expect_raises(Zane::UserError, "does not depend on `math`; it has no dependencies") { zane(["remove", "math"], project) }
    end
  end
end

describe Zane::Commands::Update do
  it "moves a key to its newest tag, or the one named, and pins its commit" do
    with_registry do |registry, project|
      registry.publish("math", "v1.0")
      zane(["add", registry.url("math")], project)[0].should eq 0
      newest = registry.publish("math", "v1.1")
      zane(["update"], project)[1].should eq "Updated math v1.0 -> v1.1 (commit #{newest[0, 12]}).\n"
      deps_rows(project).should eq({"math" => {"version" => "v1.1", "from" => "release"}})
      lock_rows(project)["math"]["commit"].should eq newest
      File.exists?(entry("math", "v1.1") / "build" / Zane::Target::HOST / "math.o").should be_false
      zane(["fetch"], project)[0].should eq 0
      File.exists?(entry("math", "v1.1") / "build" / Zane::Target::HOST / "math.o").should be_true
      zane(["update", "math"], project)[1].should eq "math is already at its newest tag; nothing changed.\n"
      zane(["update", "math", "v1.0"], project)[1].should start_with "Updated math v1.1 -> v1.0"
    end
  end

  it "refuses a tag that moved unless told to trust it" do
    with_registry do |registry, project|
      registry.publish("math", "v1.0")
      zane(["add", registry.url("math")], project)[0].should eq 0
      repo = registry.dir / "math"
      File.write(repo / "lib" / "math" / "math.zn", "package math; // moved\n")
      git(repo, "commit", "-q", "-am", "moved")
      git(repo, "tag", "-f", "v1.0")
      moved = git(repo, "rev-parse", "HEAD")
      expect_raises(Zane::UserError, "--accept-tag-move") { zane(["update", "math", "v1.0"], project) }
      lock_rows(project)["math"]["commit"].should_not eq moved
      zane(["update", "math", "v1.0", "--accept-tag-move"], project)[0].should eq 0
      lock_rows(project)["math"]["commit"].should eq moved
      File.read(entry("math", "v1.0") / "src" / "lib" / "math" / "math.zn").should contain "moved"
    end
  end

  it "moves the pin without downloading the new version's objects, which `run` fetches" do
    with_registry do |registry, project|
      registry.publish("math", "v1.0")
      zane(["add", registry.url("math")], project)[0].should eq 0
      registry.publish("math", "v2.0")
      registry.downloads.delete(registry.downloads.keys.last)
      zane(["update", "math"], project)[0].should eq 0
      deps_rows(project).should eq({"math" => {"version" => "v2.0", "from" => "release"}})
      registry.fetched.should be_empty
      expect_raises(Zane::UserError, "404") { run_anew(project) }
    end
  end

  it "refuses a version that needs a newer compiler, and takes it once the compiler has moved" do
    with_registry do |registry, project, log|
      registry.publish("core", "v0.1")
      zane(["add", registry.url("core"), "--from-source"], project)[0].should eq 0
      registry.publish("core", "v0.2", zane_version: "v0.3")
      before = {File.read(project / "zane.coda"), File.read(project / "zane-lock.coda")}
      expect_raises(Zane::UserError, "`zane toolchain update v0.3` moves the project") { zane(["update", "core"], project) }
      {File.read(project / "zane.coda"), File.read(project / "zane-lock.coda")}.should eq before
      # The new compiler cannot build the version pinned, which does not
      # matter until a build: the compiler moves first, then the dependency.
      ENV["FAKE_ZANEC_STATUS"] = "1"
      toolchain_update(registry, project, "v0.3")[0].should eq 0
      zane(["update", "core"], project)[0].should eq 0
      ENV.delete("FAKE_ZANEC_STATUS")
      File.exists?(log).should be_false
      read_coda(project / "zane.coda")["zane-version"].should eq "v0.3"
      deps_rows(project).should eq({"core" => {"version" => "v0.2", "from" => "source"}})
    end
  end
end

describe Zane::Commands::Dev do
  it "compiles a dependency from a local project, then links its release again" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0")
      zane(["add", registry.url("math")], project)[0].should eq 0
      local = registry.dir / "math"
      from = local.relative_to(project).to_posix.to_s
      status, output, _ = zane(["dev", "math", from], project)
      status.should eq 0
      output.should contain "math now compiles from #{from}"
      deps_rows(project).should eq({"math" => {"version" => "v1.0", "from" => from}})
      run_anew(project)[0].should eq 0
      object = project / "out" / "deps" / Zane::Target::HOST / Zane::PackageUrl.parse(registry.url("math")).identity_hash / "v1.0" / "package.o"
      tiered(log).should end_with "--package #{registry.id("math", "v1.0")}=#{local / "lib" / "math"} " \
                                  "--import app:math.math=#{registry.id("math", "v1.0")} --link #{object}"

      zane(["dev", "off", "math"], project)[1].should eq "math now links its release, v1.0.\n"
      deps_rows(project).should eq({"math" => {"version" => "v1.0", "from" => "release"}})
      zane(["dev", "off", "math"], project)[1].should contain "nothing changed"
    end
  end

  it "refuses a directory that is not a project, or a project of another name" do
    with_registry do |registry, project|
      registry.publish("math", "v1.0")
      registry.publish("shapes", "v1.0")
      zane(["add", registry.url("math")], project)[0].should eq 0
      expect_raises(Zane::UserError, "is not a project") { zane(["dev", "math", registry.dir.to_s], project) }
      expect_raises(Zane::UserError, "gives the shelves shapes, but math v1.0 gives math") do
        zane(["dev", "math", (registry.dir / "shapes").to_s], project)
      end
      deps_rows(project).should eq({"math" => {"version" => "v1.0", "from" => "release"}})
    end
  end
end

describe Zane::Commands::Remap do
  it "adds a URL to `remaps` and takes it out, warning about one the graph does not hold" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0")
      registry.publish("shapes", "v2.0", deps: [{"math", "v1.0"}])
      zane(["add", registry.url("shapes")], project)[0].should eq 0
      zane(["remap", registry.url("math")], project).should eq({0, "Added #{registry.url("math")} to `remaps`.\n", ""})
      File.read(project / "zane.coda").should contain "remaps [\n    #{registry.url("math")}\n]"
      zane(["remap", registry.url("math")], project)[1].should contain "already"

      status, _, error = zane(["remap", registry.url("other")], project)
      status.should eq 0
      error.should eq "zane: warning: no package the project depends on is #{registry.url("other")}\n"
      zane(["check"], project)[2].should contain "`remaps` lists #{registry.url("other")}, which is no package"

      zane(["unremap", registry.url("other")], project)[0].should eq 0
      zane(["unremap", registry.url("math")], project)[0].should eq 0
      File.read(project / "zane.coda").should_not contain "remaps"
    end
  end
end

describe Zane::Commands::Tree do
  it "shows each package under what depends on it, and once" do
    with_registry do |registry, project|
      registry.publish("math", "v1.0")
      registry.publish("shapes", "v2.0", deps: [{"math", "v1.0"}])
      zane(["add", registry.url("shapes")], project)[0].should eq 0
      zane(["add", registry.url("math"), "--from-source"], project)[0].should eq 0
      zane(["tree"], project)[1].should eq <<-TEXT
        project
        ├── shapes v2.0 (shapes), https://example.com/shapes, prebuilt
        │   └── math v1.0 (math), https://example.com/math, from source
        └── math v1.0 (math), https://example.com/math, from source (see above)

        TEXT
    end
  end
end

# Gives the registry's project the library package geo and a test package
# for it.
private def add_library(project : Path) : Nil
  Dir.mkdir_p(project / "lib" / "geo")
  File.write(project / "lib" / "geo" / "geo.zn", "package geo;\n")
  Dir.mkdir_p(project / "test" / "geo")
  File.write(project / "test" / "geo" / "main.zn", "package test;\nimport geo;\n")
end

private def test_rows(project : Path)
  read_coda(project / "zane.coda")["test-deps"].as(Hash)["rows"]
end

describe "test-deps" do
  it "gives their packages to the test packages alone" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0")
      registry.publish("probe", "v3.0")
      add_library(project)
      zane(["add", registry.url("math")], project)[0].should eq 0
      status, output, _ = zane(["add", registry.url("probe"), "--test"], project)
      status.should eq 0
      output.should contain "Import its shelves in test/ with: import probe.probe"
      deps_rows(project).as(Hash).keys.should eq ["math"]
      test_rows(project).should eq({"probe" => {"version" => "v3.0", "from" => "release"}})
      lock_rows(project).keys.should eq ["math", "probe"]

      math, probe = registry.id("math", "v1.0"), registry.id("probe", "v3.0")
      math_src, probe_src = entry("math", "v1.0") / "src" / "lib" / "math", entry("probe", "v3.0") / "src" / "lib" / "probe"
      geo = "--package geo=#{project / "lib" / "geo"}"
      FileUtils.rm_f(log)
      zane(["check"], project)[0].should eq 0
      File.read_lines(log).should eq [
        "--check --no-root #{geo} --package #{math}=#{math_src} --import geo:math.math=#{math}",
        "--check --root --package app=#{project / "bin" / "app"} #{geo} --package #{math}=#{math_src} " \
        "--import geo:math.math=#{math} --import app:geo=geo --import app:math.math=#{math}",
        "--check --root --package test=#{project / "test" / "geo"} #{geo} " \
        "--package #{probe}=#{probe_src} --package #{math}=#{math_src} " \
        "--import geo:math.math=#{math} --import test:geo=geo --import test:math.math=#{math} --import test:probe.probe=#{probe}",
      ]

      File.delete(log)
      zane(["test"], project)[0].should eq 0
      File.read_lines(log).reject(&.starts_with?("--tier-up ")).last.should end_with(
        "--import test:probe.probe=#{probe} " \
        "--link #{entry("math", "v1.0") / "build" / Zane::Target::HOST / "math.o"} " \
        "--link #{entry("probe", "v3.0") / "build" / Zane::Target::HOST / "probe.o"}")

      zane(["tree", "--test"], project)[1].should eq <<-TEXT
        project
        ├── math v1.0 (math), https://example.com/math, prebuilt
        └── probe v3.0 (probe), https://example.com/probe, prebuilt (test)

        TEXT
      zane(["tree"], project)[1].should_not contain "probe"

      registry.publish("probe", "v3.1")
      zane(["update", "probe"], project)[0].should eq 0
      test_rows(project).should eq({"probe" => {"version" => "v3.1", "from" => "release"}})
      deps_rows(project).as(Hash).keys.should eq ["math"]

      File.write(project / "test" / "geo" / "main.zn", "package test;\nimport probe.probe$;\n")
      _, _, warning = zane(["remove", "probe"], project)
      warning.should eq "zane: warning: test/geo/main.zn:2 still names a shelf of probe\n"
      test_rows(project).should eq({} of String => Hash(String, String))
      lock_rows(project).keys.should eq ["math"]
    end
  end

  it "gives a test-dep's shelf to the test packages alone, beside a dependency's shelf of that name" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0")
      registry.publish("math-two", "v1.0", package_name: "math")
      add_library(project)
      zane(["add", registry.url("math")], project)[0].should eq 0
      zane(["add", registry.url("math-two"), "--as", "two", "--test"], project)[0].should eq 0
      FileUtils.rm_f(log)
      zane(["check"], project)[0].should eq 0
      _, app, test = File.read_lines(log)
      app.should_not contain ":two.math="
      test.should end_with "--import test:geo=geo --import test:math.math=#{registry.id("math", "v1.0")} " \
                           "--import test:two.math=#{registry.stamp("math-two", "v1.0")}math"
    end
  end
end

describe Zane::Manifest do
  it "reads test-deps and holds them to the rules of dependencies.md §2.1" do
    with_registry do |_, project|
      base = File.read(project / "zane.coda")
      lock = File.read(project / "zane-lock.coda")
      write = ->(manifest : String, locked : String) {
        File.write(project / "zane.coda", manifest)
        File.write(project / "zane-lock.coda", locked)
        nil
      }
      row = "    probe https://example.com/probe 0123456789abcdef\n"
      with_probe = lock.sub(/\]\n\z/, "#{row}]\n")
      tests = "\ntest-deps [\n    key version from\n    probe v1.0 release\n]\n"

      write.call(base + tests, with_probe)
      manifest = Zane::Manifest.load(project)
      manifest.deps.should be_empty
      manifest.test_deps.should eq [Zane::Dependency.new("probe", "v1.0", "release", true)]

      write.call(base + tests, lock)
      expect_raises(Zane::UserError, "zane-lock.coda has no row for `probe`") { Zane::Manifest.load(project) }
      write.call(base.sub("]", "    probe v1.0 release\n]") + tests, with_probe)
      expect_raises(Zane::UserError, "`probe` is in both `deps` and `test-deps`") { Zane::Manifest.load(project) }
    end
  end

  it "reads the compiler pin from `zane-commit`, and refuses a lock without one, a `zane` row included" do
    with_registry do |_, project|
      lock = project / "zane-lock.coda"
      Zane::Manifest.load(project).zane_commit.should eq "0123456789abcdef0123456789abcdef01234567"
      File.write(lock, "resolutions [\n    key url commit\n]\n")
      expect_raises(Zane::UserError, "zane-lock.coda has no `zane-commit` field") { Zane::Manifest.load(project) }
      File.write(lock, "resolutions [\n    key url commit\n    zane https://github.com/zane-lang/compiler 0123456789abcdef0123456789abcdef01234567\n]\n")
      expect_raises(Zane::UserError, "zane-lock.coda has no `zane-commit` field") { Zane::Manifest.load(project) }
      File.write(lock, "zane-commit main\n\nresolutions [\n    key url commit\n]\n")
      expect_raises(Zane::UserError, "`zane-commit` is `main`, which is not a commit hash") { Zane::Manifest.load(project) }
    end
  end
end

describe Zane::CacheEntry do
  it "prepares one version once when several builds need it at the same time" do
    with_registry do |registry, _|
      commit = registry.publish("math", "v1.0")
      results = Channel(Array(Path) | Exception).new(3)
      3.times do
        spawn do
          cached = Zane::CacheEntry.new(Zane::PackageUrl.parse(registry.url("math")), "v1.0")
          compiler = Zane::Compiler.new(DEPS_ZANEC)
          made, _ = cached.objects(commit, Zane::Target::HOST, compiler, {"v0.1", "0" * 40}).not_nil!
          results.send(made)
        rescue error
          results.send(error)
        end
      end
      object = entry("math", "v1.0") / "build" / Zane::Target::HOST / "math.o"
      3.times { results.receive.should eq [object] }
      File.exists?(object).should be_true
      registry.fetched.size.should eq 1
      Dir.children(entry("math", "v1.0")).sort!.should eq [".lock", "artifacts", "build", "src"]
    end
  end

  it "keeps one object when two builds compile a version from source at the same time" do
    with_registry do |registry, _|
      commit = registry.publish("math", "v1.0")
      started, results = Channel(Nil).new, Channel(Array(Path) | Exception).new(2)
      Zane::CacheEntry.new(Zane::PackageUrl.parse(registry.url("math")), "v1.0").source(commit)
      gate = Channel(Nil).new
      2.times do |n|
        spawn do
          cached = Zane::CacheEntry.new(Zane::PackageUrl.parse(registry.url("math")), "v1.0")
          made, _ = cached.compiled(commit, Zane::Target::HOST, {"v0.1", "0" * 40}) do |object|
            started.send(nil)
            gate.receive
            File.write(object, "object #{n}")
          end
          results.send(made)
        rescue error
          results.send(error)
        end
      end
      2.times { started.receive }
      dir = entry("math", "v1.0") / "build-from-source"
      object = dir / Zane::Target::HOST / "package.o"
      gate.send(nil)
      results.receive.should eq [object]
      kept = File.read(object)
      gate.send(nil)
      results.receive.should eq [object]
      File.read(object).should eq kept
      Dir.children(dir).sort!.should eq [Zane::Target::HOST, "#{Zane::Target::HOST}.coda"]
    end
  end
end

describe Zane::Commands::Cache do
  it "lists the cache, and cleans what interrupted fetches left" do
    with_registry do |registry, project|
      registry.publish("math", "v1.0")
      zane(["add", registry.url("math")], project)[0].should eq 0
      zane(["fetch"], project)[0].should eq 0
      zane(["cache", "path"], project)[1].should eq "#{Zane::Home.packages}\n"
      zane(["cache", "list"], project)[1].should match /\Aexample.com\/math v1.0  #{Zane::Target::HOST}  \S+\n\z/

      partial = entry("math", "v1.0") / ".src.0123abcd"
      Dir.mkdir_p(partial)
      unready = entry("math", "v1.0") / "build" / "other-target"
      Dir.mkdir_p(unready)
      zane(["cache", "clean", "--stale"], project)[0].should eq 0
      Dir.exists?(partial).should be_false
      Dir.exists?(unready).should be_false
      Dir.exists?(entry("math", "v1.0") / "build" / Zane::Target::HOST).should be_true

      zane(["cache", "clean"], project)[0].should eq 0
      Dir.exists?(Zane::Home.packages).should be_false
      zane(["cache", "list"], project)[1].should contain "is empty"
      expect_raises(Zane::UserError, "usage") { zane(["cache", "wipe"], project) }
    end
  end
end

describe Zane::Remap do
  it "chooses the best version in each window, by the pattern's priorities" do
    result = Zane::Remap.select([{"v1.2.9", "v*.+.++"}, {"v1.3.0", "v*.+.++"}, {"v1.3.1", "v*.+.++"}, {"v2.0.0", "v*.+.++"}])
    result.chosen.should eq({"v1.2.9" => "v1.3.1", "v1.3.0" => "v1.3.1"})
    result.divergent.should be_nil
  end

  it "prefers the smaller value of a `-` component" do
    Zane::Remap.select([{"v1.4", "v*.-"}, {"v1.2", "v*.-"}, {"v1.10", "v*.-"}]).chosen.should eq({"v1.4" => "v1.2", "v1.10" => "v1.2"})
  end

  it "keeps a tag of another shape apart, and notes patterns that differ" do
    result = Zane::Remap.select([{"v1.0.0", "v*.+.++"}, {"v1.0.0-rc.1", "v*.+.++"}, {"v1.1", "v*.+"}])
    result.chosen.should be_empty
    result.divergent.should eq({"v1.0.0" => "v*.+.++", "v1.0.0-rc.1" => "v*.+.++", "v1.1" => "v*.+"})
  end

  it "matches literal components as written" do
    Zane::Remap.select([{"v1.rc.2", "v*.rc.+"}, {"v1.rc.3", "v*.rc.+"}, {"v1.beta.4", "v*.rc.+"}]).chosen.should eq({"v1.rc.2" => "v1.rc.3"})
  end
end

describe Zane::Graph do
  it "links two versions of one package side by side, each importing its own" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0")
      registry.publish("math", "v2.0")
      registry.publish("shapes", "v1.0", deps: [{"math", "v1.0"}])
      zane(["add", registry.url("shapes")], project)[0].should eq 0
      zane(["add", registry.url("math"), "v2.0"], project)[0].should eq 0
      run_anew(project)[0].should eq 0
      shapes, math1, math2 = registry.id("shapes", "v1.0"), registry.id("math", "v1.0"), registry.id("math", "v2.0")
      line = tiered(log)
      line.should contain "--package #{math1}=#{entry("math", "v1.0") / "src" / "lib" / "math"}"
      line.should contain "--package #{math2}=#{entry("math", "v2.0") / "src" / "lib" / "math"}"
      line.should contain "--import app:shapes.shapes=#{shapes} --import app:math.math=#{math2}"
      line.should contain "--import #{shapes}:math.math=#{math1}"
      line.should contain "--link #{entry("math", "v1.0") / "build" / Zane::Target::HOST / "math.o"}"
      line.should contain "--link #{entry("math", "v2.0") / "build" / Zane::Target::HOST / "math.o"}"
      zane(["tree"], project)[1].should end_with "Side by side: https://example.com/math v1.0, v2.0\n"
    end
  end

  it "links two packages of one name side by side, each reached by its own project's key" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0")
      registry.publish("shapes", "v1.0", deps: [{"math", "v1.0"}])
      registry.publish("other-math", "v1.0", package_name: "math")
      zane(["add", registry.url("shapes")], project)[0].should eq 0
      zane(["add", registry.url("other-math"), "--as", "otherMath"], project)[0].should eq 0
      zane(["check"], project)[0].should eq 0
      other = "#{registry.stamp("other-math", "v1.0")}math"
      line = File.read_lines(log).last
      line.should contain "--import #{registry.id("shapes", "v1.0")}:math.math=#{registry.id("math", "v1.0")}"
      line.should end_with "--import app:shapes.shapes=#{registry.id("shapes", "v1.0")} --import app:otherMath.math=#{other}"
    end
  end

  it "checks only the releases a build links, not a version remapped onto another" do
    with_registry do |registry, project|
      registry.publish("math", "v1.0.0")
      registry.publish("math", "v1.2.0")
      registry.publish("shapes", "v1.0", deps: [{"math", "v1.0.0"}])
      registry.publish("plot", "v1.0")
      zane(["add", registry.url("shapes")], project)[0].should eq 0
      zane(["add", registry.url("math"), "v1.2.0"], project)[0].should eq 0
      zane(["remap", registry.url("math")], project)[0].should eq 0
      File.delete(entry("math", "v1.0.0") / "src" / "zane-artifacts.coda")
      zane(["add", registry.url("plot")], project)[0].should eq 0
    end
  end

  it "links one version in place of those its pattern says it can replace, when the project remaps them" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0.0")
      registry.publish("math", "v1.2.0")
      registry.publish("math", "v2.0.0")
      registry.publish("shapes", "v1.0", deps: [{"math", "v1.0.0"}])
      registry.publish("plot", "v1.0", deps: [{"math", "v2.0.0"}])
      zane(["add", registry.url("shapes")], project)[0].should eq 0
      zane(["add", registry.url("plot")], project)[0].should eq 0
      zane(["add", registry.url("math"), "v1.2.0"], project)[0].should eq 0
      zane(["remap", registry.url("math")], project)[0].should eq 0
      run_anew(project)[0].should eq 0

      shapes = registry.id("shapes", "v1.0")
      old, new = registry.stamp("math", "v1.0.0"), registry.stamp("math", "v1.2.0")
      lines = File.read_lines(log)
      build = tiered(log)
      build.should_not contain "--package #{old}math"
      build.should contain "--package #{new}math="
      build.should contain "--package #{registry.id("math", "v2.0.0")}="
      build.should contain "--import #{shapes}:math.math=#{new}math"
      remapped = project / "out" / "remapped" / Zane::Target::HOST
      shapes_object = entry("shapes", "v1.0") / "build" / Zane::Target::HOST / "shapes.o"
      lines.should contain "--remap #{old} #{new} #{shapes_object} #{remapped / "1-shapes.o"}"
      build.should contain "--link #{remapped / "1-shapes.o"}"
      build.should_not contain "--link #{entry("math", "v1.0.0")}"
      File.read(remapped / "1-shapes.o").should start_with "remapped #{old} #{new}\n"

      tree = zane(["tree"], project)[1]
      tree.should contain "│   └── math v1.0.0 (math), https://example.com/math, prebuilt (remapped onto v1.2.0)"
      tree.should contain "Side by side: https://example.com/math v1.2.0, v2.0.0"
      tree.should contain "Remapped: https://example.com/math v1.0.0 onto v1.2.0"
    end
  end

  it "compiles a library from source for any program while the project remaps, since remapping moves what its object names" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0.0")
      registry.publish("math", "v1.2.0")
      registry.publish("shapes", "v1.0", deps: [{"math", "v1.0.0"}], artifacts: false)
      zane(["add", registry.url("shapes"), "--from-source"], project)[0].should eq 0
      zane(["add", registry.url("math"), "v1.2.0"], project)[0].should eq 0
      zane(["remap", registry.url("math")], project)[0].should eq 0
      run_anew(project)[0].should eq 0
      lines = File.read_lines(log)
      compiled = lines.select(&.starts_with?("--no-root --object"))
      compiled.size.should eq 1
      compiled[0].should_not contain "--program-write-backs"
      Dir.exists?(entry("shapes", "v1.0") / "build-from-source" / Zane::Target::HOST).should be_true
    end
  end

  it "keeps versions whose patterns differ side by side, and says so" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0", pattern: "v*.+")
      registry.publish("math", "v1.1", pattern: "v+.++")
      registry.publish("shapes", "v1.0", deps: [{"math", "v1.0"}])
      zane(["add", registry.url("shapes")], project)[0].should eq 0
      zane(["add", registry.url("math"), "v1.1"], project)[0].should eq 0
      zane(["remap", registry.url("math")], project)[0].should eq 0
      status, _, error = zane(["build"], project)
      status.should eq 0
      error.should contain "zane: note: the versions of https://example.com/math declare different version-patterns"
      File.read_lines(log).none?(&.starts_with?("--remap")).should be_true
    end
  end
end

describe "remapping a version with other shelves" do
  it "gives the shelves of the version pinned, found in the version chosen in its place" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0.0")
      registry.publish("math", "v1.2.0", also: ["extra"])
      registry.publish("shapes", "v1.0", deps: [{"math", "v1.0.0"}])
      zane(["add", registry.url("shapes")], project)[0].should eq 0
      zane(["add", registry.url("math"), "v1.2.0"], project)[0].should eq 0
      zane(["remap", registry.url("math")], project)[0].should eq 0
      run_anew(project)[0].should eq 0

      shapes = registry.id("shapes", "v1.0")
      new = registry.stamp("math", "v1.2.0")
      imports = tiered(log).split(" --import ").select(&.starts_with?("#{shapes}:"))
      imports.should eq ["#{shapes}:math.math=#{new}math"]
    end
  end

  it "refuses a version chosen in place of one whose shelf it lacks" do
    with_registry do |registry, project|
      registry.publish("math", "v1.0.0", also: ["extra"])
      registry.publish("math", "v1.2.0")
      registry.publish("shapes", "v1.0", deps: [{"math", "v1.0.0"}])
      zane(["add", registry.url("shapes")], project)[0].should eq 0
      zane(["add", registry.url("math"), "v1.2.0"], project)[0].should eq 0
      zane(["remap", registry.url("math")], project)[0].should eq 0
      expect_raises(Zane::UserError, "https://example.com/math v1.2.0, linked in place of v1.0.0, has no public shelf `extra`") do
        zane(["build"], project)
      end
    end
  end
end

describe "remapping more than one version" do
  it "remaps each object once per displaced version, each pass into a file of its own" do
    with_registry do |registry, project, log|
      registry.publish("util", "v1.0")
      registry.publish("math", "v1.0.0")
      registry.publish("math", "v1.1.0")
      registry.publish("math", "v1.2.0", deps: [{"util", "v1.0"}])
      registry.publish("shapes", "v1.0", deps: [{"math", "v1.0.0"}])
      registry.publish("plot", "v1.0", deps: [{"math", "v1.1.0"}])
      zane(["add", registry.url("shapes")], project)[0].should eq 0
      zane(["add", registry.url("plot")], project)[0].should eq 0
      zane(["add", registry.url("math"), "v1.2.0"], project)[0].should eq 0
      zane(["remap", registry.url("math")], project)[0].should eq 0
      run_anew(project)[0].should eq 0

      remaps = File.read_lines(log).select(&.starts_with?("--remap"))
      remaps.each { |line| _, _, _, input, output = line.split(' '); input.should_not eq output }
      remapped = project / "out" / "remapped" / Zane::Target::HOST
      Dir.children(remapped).sort.should eq ["0-util.o", "1-math.o", "2-shapes.o", "3-plot.o"]
      File.read(remapped / "2-shapes.o").lines.count(&.starts_with?("remapped ")).should eq 2

      tree = zane(["tree"], project)[1]
      tree.should contain <<-TEXT
        ├── shapes v1.0 (shapes), https://example.com/shapes, prebuilt
        │   └── math v1.0.0 (math), https://example.com/math, prebuilt (remapped onto v1.2.0)
        │       └── util v1.0 (util), https://example.com/util, prebuilt
        TEXT
      tree.should contain "└── math v1.2.0 (math), https://example.com/math, prebuilt (see above)"
    end
  end
end

describe "a package name two libraries share" do
  it "gives each dependency's shelf the import path of its key" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0")
      registry.publish("math-two", "v1.0", package_name: "math")
      add_library(project)
      zane(["add", registry.url("math")], project)[0].should eq 0
      zane(["add", registry.url("math-two"), "--as", "two"], project)[1].should contain "Import its shelves with: import two.math"
      FileUtils.rm_f(log)
      zane(["check"], project)[0].should eq 0

      math, two = registry.id("math", "v1.0"), registry.stamp("math-two", "v1.0") + "math"
      builds = File.read_lines(log)
      builds.size.should eq 3
      {"geo", "app", "test"}.zip(builds) do |package, line|
        line.should contain "--import #{package}:math.math=#{math} --import #{package}:two.math=#{two}"
      end
      zane(["tree"], project)[1].should contain "two v1.0 (math), https://example.com/math-two"
    end
  end

  it "keys a dependency's imports by the dependency's own manifest" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0")
      registry.publish("math-two", "v1.0", package_name: "math")
      registry.publish("wrap", "v1.0", deps: [{"math", "v1.0"}])
      zane(["add", registry.url("wrap")], project)[0].should eq 0
      zane(["add", registry.url("math-two"), "--as", "math"], project)[0].should eq 0
      FileUtils.rm_f(log)
      zane(["check"], project)[0].should eq 0
      text = File.read(log)
      text.should contain "--import #{registry.id("wrap", "v1.0")}:math.math=#{registry.id("math", "v1.0")}"
      text.should contain "--import app:math.math=#{registry.stamp("math-two", "v1.0")}math"
    end
  end

  it "lets the project's own packages and a dependency's shelf share a name" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0", also: ["app", "opengl"])
      {"math", "gui", "gui/opengl"}.each do |path|
        Dir.mkdir_p(project / "lib" / path)
        File.write(project / "lib" / path / "p.zn", "package #{path.split('/').last};\n")
      end
      zane(["add", registry.url("math")], project)[0].should eq 0
      FileUtils.rm_f(log)
      zane(["check"], project)[0].should eq 0
      stamp = registry.stamp("math", "v1.0")
      app = File.read_lines(log).last
      app.should contain "--import gui:math=math --import gui:opengl=gui.opengl --import gui:math.app=#{stamp}app " \
                         "--import gui:math.math=#{stamp}math --import gui:math.opengl=#{stamp}opengl"
      app.should end_with "--import app:gui=gui --import app:math=math --import app:math.app=#{stamp}app " \
                          "--import app:math.math=#{stamp}math --import app:math.opengl=#{stamp}opengl"
    end
  end

  it "lets two subpackages of different parents share a name" do
    with_registry do |_, project|
      {"gui", "render"}.each do |top|
        Dir.mkdir_p(project / "lib" / top / "opengl")
        File.write(project / "lib" / top / "#{top}.zn", "package #{top};\n")
        File.write(project / "lib" / top / "opengl" / "gl.zn", "package opengl;\n")
      end
      zane(["check"], project)[0].should eq 0
    end
  end
end

describe "a manifest with a renames table" do
  it "cannot be written: `zane add` has no --rename" do
    with_registry do |registry, project|
      registry.publish("math", "v1.0")
      expect_raises(Zane::UserError, "unknown option --rename") do
        zane(["add", registry.url("math"), "--rename", "math=m"], project)
      end
    end
  end

  it "is refused, in the project and in a dependency" do
    with_registry do |registry, project|
      registry.publish("math", "v1.0")
      registry.publish("wrap", "v1.0", deps: [{"math", "v1.0"}], renames: true)
      expect_raises(Zane::UserError, /wrap .*a manifest has no `renames` table/) do
        zane(["add", registry.url("wrap")], project)
      end
      File.write(project / "zane.coda", File.read(project / "zane.coda") + "\nrenames [\n    dependency package name\n]\n")
      expect_raises(Zane::UserError, "a manifest has no `renames` table; its project has to delete the table and import each package by its dependency's key") do
        Zane::Manifest.load(project)
      end
    end
  end
end

describe "a dependency key" do
  it "is refused when an import path cannot begin with it" do
    with_registry do |_, project|
      File.write(project / "zane.coda", File.read(project / "zane.coda").sub("from\n", "from\n    math-lib v1.0 release\n"))
      expect_raises(Zane::UserError, "the dependency key `math-lib` is not a valid key") { Zane::Manifest.load(project) }
    end
  end
end

describe "two keys that name one version" do
  it "link one copy of it, whose code comes from one place" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0")
      zane(["add", registry.url("math")], project)[0].should eq 0
      expect_raises(Zane::UserError, "`math` and `again` are one version, example.com/math v1.0, but come from `release` and `source`") do
        zane(["add", registry.url("math"), "--as", "again", "--from-source"], project)
      end
      zane(["add", registry.url("math"), "--as", "again"], project)[0].should eq 0
      run_anew(project)[0].should eq 0
      math = registry.id("math", "v1.0")
      line = tiered(log)
      line.should contain "--import app:math.math=#{math} --import app:again.math=#{math}"
      line.scan("--link").size.should eq 1
    end
  end
end

# A `package.coda` whose `link` table holds *rows*.
private def c_settings(*rows : String) : String
  "link [\n    setting value target\n#{rows.map { |r| "    #{r}\n" }.join}]\n"
end

private def c_archive_path(text : String) : Path
  Zane::Home.archives / Zane::SHA256.hexdigest(text)
end

describe Zane::CArchives do
  it "fetches the C archives of a library package that runs on the target given alone" do
    with_registry do |registry, project|
      ENV["FAKE_REACHED"] = "1"
      FileUtils.mkdir_p(project / "lib" / "other")
      File.write(project / "lib" / "other" / "other.zn", "package other;\n")
      File.write(project / "lib" / "other" / "package.coda", "targets [\n    *-plan9-*\n]\n\n" + c_settings(registry.c_archive("other", "for plan9")))
      zane(["fetch"], project)[0].should eq 0
      File.exists?(c_archive_path("for plan9")).should be_false
      zane(["fetch", "--target", "x86_64-plan9-none"], project)[0].should eq 0
      File.read(c_archive_path("for plan9")).should eq "for plan9"
    end
  end

  it "downloads the project's C archives for a build's target once, and names their directory to every run that reads C" do
    with_registry do |registry, project, log|
      File.write(project / "bin" / "app" / "package.coda",
        c_settings(registry.c_archive("here", "for all"), registry.c_archive("windows", "for windows", "*-windows-*")))
      # No machine the specs run on has this target, so it is passed on.
      other = "riscv64-linux-musl"
      zane(["build", "--target", other], project)[0].should eq 0
      zane(["build", "--target", other], project)[0].should eq 0
      registry.fetched.should eq ["https://c.example.com/here.a"]
      File.read(c_archive_path("for all")).should eq "for all"
      Dir.children(Zane::Home.archives).size.should eq 1
      lines = File.read_lines(log)
      lines[0].should match /\A--url-archives \S+ --no-root --target #{other} --package app=\S+\z/
      lines[1].should start_with "--build "
      lines[1].should contain "--archives #{Zane::Home.archives}"

      File.delete(log)
      zane(["check"], project)[0].should eq 0
      zane(["run"], project)[0].should eq 0
      zane(["inspect", "ll"], project)[0].should eq 0
      runs = File.read_lines(log).reject(&.starts_with?("--url-archives "))
      runs.map(&.split.first).should contain "--check"
      runs.each(&.should(contain("--archives #{Zane::Home.archives}")))
      # The host's list is asked for once, and kept for the commands after.
      File.read_lines(log).count(&.starts_with?("--url-archives ")).should eq 1
      File.write(project / "bin" / "app" / "package.coda", c_settings(registry.c_archive("other", "for other")))
      zane(["run"], project)[0].should eq 0
      File.read_lines(log).count(&.starts_with?("--url-archives ")).should eq 2
      File.exists?(c_archive_path("for other")).should be_true
    end
  end

  it "downloads only the archives of the target built for" do
    with_registry do |registry, project|
      File.write(project / "bin" / "app" / "package.coda",
        c_settings(registry.c_archive("windows", "for windows", "*-windows-*"), registry.c_archive("mac", "for mac", "*-macos")))
      zane(["build", "--target", "x86_64-windows-gnu"], project)[0].should eq 0
      registry.fetched.should eq ["https://c.example.com/windows.a"]
    end
  end

  it "runs nothing more, and passes no flag, when no package names an archive by URL" do
    with_registry do |registry, project, log|
      File.write(project / "bin" / "app" / "package.coda", "c [\n    setting value target\n    define SITE=https://example.com *\n]\n")
      zane(["check"], project)[0].should eq 0
      File.read(log).should_not contain "archives"
    end
  end

  it "refuses an archive whose hash is not the row's, naming the package.coda, and keeps nothing" do
    with_registry do |registry, project|
      settings = project / "bin" / "app" / "package.coda"
      File.write(settings, c_settings(registry.c_archive("here", "for all")))
      File.write(registry.downloads["https://c.example.com/here.a"], "tampered")
      expect_raises(Zane::UserError, /\Asecurity error: .*#{Regex.escape(settings.to_s)}/) { zane(["build"], project) }
      Dir.children(Zane::Home.archives).should be_empty
    end
  end

  it "names the package.coda whose archive cannot be downloaded" do
    with_registry do |registry, project|
      settings = project / "bin" / "app" / "package.coda"
      File.write(settings, c_settings(registry.c_archive("here", "for all")))
      registry.downloads.clear
      expect_raises(Zane::UserError, "#{settings} names a C archive by URL: 404") { zane(["build"], project) }
    end
  end

  it "fetches the archives of the project, a release, a path dependency and what they depend on, for each target" do
    with_registry do |registry, project, log|
      registry.publish("math", "v1.0", c: c_settings(registry.c_archive("math", "math's")))
      commit = registry.publish("shapes", "v2.0", deps: [{"math", "v1.0"}],
        c: c_settings(registry.c_archive("shapes", "shapes'"), registry.c_archive("again", "math's")))
      File.write(project / "bin" / "app" / "package.coda", c_settings(registry.c_archive("app", "app's")))
      local = (registry.dir / "shapes").relative_to(project).to_posix
      File.write(project / "zane.coda", File.read(project / "zane.coda").sub("]", "    shapes v2.0 #{local}\n]"))
      File.write(project / "zane-lock.coda", File.read(project / "zane-lock.coda").sub(/\]\n\z/, "    shapes #{registry.url("shapes")} #{commit}\n]\n"))
      zane(["fetch"], project)[0].should eq 0
      Dir.children(Zane::Home.archives).sort!.should eq ["math's", "shapes'", "app's"].map { |t| Zane::SHA256.hexdigest(t) }.sort!
      registry.fetched.count(&.starts_with?("https://c.example.com/")).should eq 3

      # Every build then runs offline.
      registry.downloads.clear
      zane(["build"], project)[0].should eq 0
      object = File.read_lines(log).find!(&.starts_with?("--no-root --object"))
      object.should contain "--archives #{Zane::Home.archives}"
    end
  end

  it "adds a library without downloading its C archives" do
    with_registry do |registry, project|
      registry.publish("math", "v1.0", c: c_settings(registry.c_archive("math", "math's")))
      zane(["add", registry.url("math")], project)[0].should eq 0
      registry.fetched.should be_empty
    end
  end

  it "names the archives' directory in the builds an editor's server checks" do
    with_registry do |registry, project|
      File.write(project / "bin" / "app" / "package.coda", c_settings(registry.c_archive("here", "for all")))
      _, output, _ = zane(["builds"], project)
      flags = JSON.parse(output)["builds"][0]["flags"].as_a.map(&.as_s)
      flags.last(2).should eq ["--archives", Zane::Home.archives.to_s]
      File.file?(c_archive_path("for all")).should be_true
    end
  end

  it "leaves a package.coda the compiler cannot read to the build, and refuses it in a fetch, which runs none" do
    with_registry do |registry, project|
      File.write(project / "bin" / "app" / "package.coda", c_settings("malformed x#sha256= *"))
      status, _, error = zane(["check"], project)
      status.should eq 1
      error.scan("is malformed").size.should eq 1
      expect_raises(Zane::UserError, "could not list the C archives") { zane(["fetch"], project) }
    end
  end

  it "leaves a row whose URL is not quoted to the compiler, which refuses it" do
    with_registry do |registry, project|
      File.write(project / "bin" / "app" / "package.coda", c_settings(registry.c_archive("here", "for all").delete('"')))
      status, _, error = zane(["build"], project)
      status.should eq 1
      error.should contain "since `#` starts a comment"
      registry.fetched.should be_empty
    end
  end

  it "reports a compiler too old to link an archive named by URL" do
    with_registry do |registry, project|
      File.write(project / "bin" / "app" / "package.coda", c_settings(registry.c_archive("here", "for all")))
      ENV["FAKE_NO_URL_ARCHIVES"] = "1"
      expect_raises(Zane::UserError, "`zane toolchain update`") { zane(["build"], project) }
    end
  end

  it "removes an archive that changed in the cache once the compiler refuses it, and the next build downloads it again" do
    with_registry do |registry, project|
      File.write(project / "bin" / "app" / "package.coda", c_settings(registry.c_archive("here", "for all")))
      zane(["build"], project)[0].should eq 0
      File.write(c_archive_path("for all"), "changed")
      status, _, error = zane(["build"], project)
      status.should eq 1
      error.should contain "removed the C archive #{c_archive_path("for all")}"
      zane(["build"], project)[0].should eq 0
      File.read(c_archive_path("for all")).should eq "for all"
    end
  end

  it "downloads an archive it removed again for the next package the command builds" do
    with_registry do |registry, project|
      add_library(project)
      File.write(project / "lib" / "geo" / "package.coda", c_settings(registry.c_archive("here", "for all")))
      Dir.mkdir_p(project / "lib" / "shape")
      File.write(project / "lib" / "shape" / "shape.zn", "package shape;\n")
      Dir.mkdir_p(project / "test" / "shape")
      File.write(project / "test" / "shape" / "main.zn", "package test;\n")
      zane(["fetch"], project)[0].should eq 0
      File.write(c_archive_path("for all"), "changed")
      status, output, _ = zane(["test"], project)
      status.should eq 1
      output.should contain "1 of 2 test packages failed: geo"
      File.read(c_archive_path("for all")).should eq "for all"
    end
  end

  it "removes an archive that changed after the command itself downloaded it" do
    with_registry do |registry, project|
      File.write(project / "bin" / "app" / "package.coda", c_settings(registry.c_archive("here", "for all")))
      archives = Zane::CArchives.new
      flags = ["--package", "app=#{project / "bin" / "app"}"]
      archives.flags(flags, Zane::Target::HOST) { Zane::Compiler.new(DEPS_ZANEC) }
      archives.remove_changed.should be_empty
      File.write(c_archive_path("for all"), "changed")
      archives.remove_changed.size.should eq 1
      File.exists?(c_archive_path("for all")).should be_false
    end
  end

  it "is listed, and cleaned, with the package cache" do
    with_registry do |registry, project|
      File.write(project / "bin" / "app" / "package.coda", c_settings(registry.c_archive("here", "for all")))
      zane(["build"], project)[0].should eq 0
      partial = Zane::Home.archives / ".#{Zane::SHA256.hexdigest("for all")}.0123abcd"
      File.write(partial, "half")
      zane(["cache", "list"], project)[1].should match /\AC archive #{Zane::SHA256.hexdigest("for all")}  \S+\n\z/
      zane(["cache", "clean", "--stale"], project)[0].should eq 0
      File.exists?(partial).should be_false
      File.exists?(c_archive_path("for all")).should be_true
      Zane::Answers.new.keep("root-kind", "p", "t", "asked", "x" * 5_000_000) { "asked" }
      zane(["cache", "clean"], project)[1].should match /: 4\.\d+MiB freed/
      Dir.exists?(Zane::Home.archives).should be_false
      Dir.exists?(Zane::Home.answers).should be_false
    end
  end
end

# Publishes `toolkit`, whose package `toolkit` names a C archive by URL and
# whose package `gui` names none, and adds it to *project* from source.
private def add_toolkit(registry : Registry, project : Path) : Nil
  ENV["FAKE_REACHED"] = "1"
  registry.publish("toolkit", "v1.0", also: ["gui"], artifacts: false,
    c: c_settings(registry.c_archive("gpu", "the GPU library")))
  zane(["add", registry.url("toolkit"), "--from-source"], project)[0].should eq 0
end

private def app_imports(project : Path, *paths : String) : Nil
  File.write(project / "bin" / "app" / "main.zn", "package app;\n\n#{paths.map { |path| "import #{path};\n" }.join}")
end

# The names of the packages a logged compiler run was given.
private def given(line : String) : Array(String)
  line.split.each_cons_pair.select { |flag, _| flag == "--package" }.map { |_, value| value.partition('=')[0].sub(/\A(.*%|dep[A-Za-z0-9]+\.)/, "") }.to_a
end

describe Zane::Reached do
  it "builds, compiles and downloads only what the program reaches, and more once it reaches more" do
    with_registry do |registry, project, log|
      add_toolkit(registry, project)
      app_imports(project, "toolkit.gui")
      File.delete?(log)
      run_anew(project)[0].should eq 0
      registry.fetched.should be_empty
      lines = File.read_lines(log)
      given(lines.find!(&.includes?("--object"))).should eq ["gui"]
      given(lines.find!(&.starts_with?("--build"))).should eq ["app", "gui"]
      lines.any?(&.includes?("--archives")).should be_false

      app_imports(project, "toolkit.gui", "toolkit.toolkit$")
      File.delete(log)
      run_anew(project)[0].should eq 0
      registry.fetched.should eq ["https://c.example.com/gpu.a"]
      lines = File.read_lines(log)
      given(lines.find!(&.includes?("--object"))).sort.should eq ["gui", "toolkit"]
      lines.find!(&.starts_with?("--build")).should contain "--archives #{Zane::Home.archives}"

      # Each set of packages keeps an object of its own.
      app_imports(project, "toolkit.gui")
      File.delete(log)
      run_anew(project)[0].should eq 0
      File.read_lines(log).any?(&.includes?("--object")).should be_false
      slots = Dir.children(entry("toolkit", "v1.0") / "build-from-source").select { |n| !n.ends_with?(".coda") }
      slots.sort.should eq [for_program, "#{for_program}.only-#{Zane::SHA256.hexdigest("gui")[0, 16]}"]
    end
  end

  it "checks, runs, tests and inspects a build without the packages it does not reach" do
    with_registry do |registry, project, log|
      add_toolkit(registry, project)
      app_imports(project, "toolkit.gui")
      Dir.mkdir_p(project / "test" / "smoke")
      File.write(project / "test" / "smoke" / "main.zn", "package main;\n\nimport toolkit.gui;\n")
      File.delete?(log)
      [["check"], ["run"], ["test"], ["inspect", "ll"]].each { |command| zane(command, project)[0].should eq 0 }
      runs = File.read_lines(log).reject(&.starts_with?("--reached "))
      runs.count { |line| given(line).includes?("toolkit") }.should eq 0
      registry.fetched.should be_empty
    end
  end

  it "gives a compiler released before `--reached` every package" do
    with_registry do |registry, project, log|
      add_toolkit(registry, project)
      ENV.delete("FAKE_REACHED")
      app_imports(project, "toolkit.gui")
      File.delete?(log)
      zane(["build"], project)[0].should eq 0
      registry.fetched.should eq ["https://c.example.com/gpu.a"]
      given(File.read_lines(log).find!(&.starts_with?("--build"))).sort.should eq ["app", "gui", "toolkit"]
    end
  end

  it "keeps a build argument that is spelled like an option" do
    with_registry do |registry, project, log|
      add_toolkit(registry, project)
      app_imports(project, "toolkit.gui")
      File.delete?(log)
      run_anew(project, ["--build-argument", "--package", "--build-argument", "--import"])[0].should eq 0
      arguments = "--build-argument --package --build-argument --import"
      lines = File.read_lines(log)
      lines.find!(&.includes?("--object")).should match /#{arguments}.* --optimize|--optimize .*#{arguments}/
      lines.find!(&.starts_with?("--build ")).should contain "#{arguments} --package app="
      registry.fetched.should be_empty
    end
  end

  it "leaves a dependency the program reaches no package of alone" do
    with_registry do |registry, project, log|
      ENV["FAKE_REACHED"] = "1"
      registry.publish("math", "v1.0")
      zane(["add", registry.url("math")], project)[0].should eq 0
      File.delete?(log)
      zane(["build"], project)[0].should eq 0
      registry.fetched.should be_empty
      File.read_lines(log).last.should_not contain "--link"
      zane(["fetch"], project)[1].should contain "Fetched 0 packages for"
      app_imports(project, "math.math")
      zane(["fetch"], project)[1].should contain "Fetched 1 package for"
    end
  end

  it "compiles a path dependency's reached packages alone" do
    with_registry do |registry, project, log|
      add_toolkit(registry, project)
      app_imports(project, "toolkit.gui")
      zane(["dev", "toolkit", (registry.dir / "toolkit").to_s], project)[0].should eq 0
      File.delete?(log)
      run_anew(project)[0].should eq 0
      given(File.read_lines(log).find!(&.includes?("--object"))).should eq ["gui"]
      registry.fetched.should be_empty
    end
  end

  it "reports a file it cannot read before it downloads or compiles anything" do
    with_registry do |registry, project, log|
      add_toolkit(registry, project)
      File.write(project / "bin" / "app" / "main.zn", "package app;\n\nimport toolkit.toolkit;\nsyntax error\n")
      File.delete?(log)
      [["build"], ["run"], ["check"], ["fetch"]].each do |command|
        status, _, error = zane(command, project)
        status.should eq 1
        error.scan("has a syntax error").size.should eq 1
      end
      registry.fetched.should be_empty
      File.read_lines(log).map(&.split.first).uniq!.should eq ["--reached", "--check"]
    end
  end

  it "fetches what any of the project's builds reaches, so each then runs offline" do
    with_registry do |registry, project|
      add_toolkit(registry, project)
      app_imports(project, "toolkit.gui")
      zane(["fetch"], project)[0].should eq 0
      registry.fetched.should be_empty

      Dir.mkdir_p(project / "test" / "window")
      File.write(project / "test" / "window" / "main.zn", "package main;\n\nimport toolkit.toolkit;\n")
      zane(["fetch"], project)[0].should eq 0
      registry.fetched.should eq ["https://c.example.com/gpu.a"]
      registry.downloads.clear
      zane(["build"], project)[0].should eq 0
      zane(["test"], project)[0].should eq 0
    end
  end

  it "gives an editor's server every package, and downloads only what the build reaches" do
    with_registry do |registry, project|
      add_toolkit(registry, project)
      app_imports(project, "toolkit.gui")
      _, output, _ = zane(["builds"], project)
      flags = JSON.parse(output)["builds"][0]["flags"].as_a.map(&.as_s)
      given(flags.join(' ')).sort.should eq ["app", "gui", "toolkit"]
      registry.fetched.should be_empty
    end
  end
end
