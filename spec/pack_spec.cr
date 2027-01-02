require "./spec_helper"
require "./support/terminal"

PACK_ENV    = %w(FAKE_REACHED ZANE_COMPILER FAKE_ZANEC_LOG FAKE_ZANEC_STATUS FAKE_ZANEC_C FAKE_ZANEC_ARGUMENTS GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_KEY_1 GIT_CONFIG_VALUE_1 GIT_CONFIG_KEY_2 GIT_CONFIG_VALUE_2)
PACK_COMMIT = "0123456789abcdef0123456789abcdef01234567"

PACK_ZANEC = begin
  path = File.join(Dir.tempdir, "zane-spec-pack-zanec-#{Process.pid}#{{{ flag?(:win32) ? ".exe" : "" }}}")
  status = Process.run("crystal", ["build", "spec/support/fake_zanec.cr", "-o", path], error: Process::Redirect::Inherit)
  raise "cannot build the fake compiler" unless status.success?
  path
end

private def git(dir : Path, *args : String) : String
  output = IO::Memory.new
  status = Process.run("git", ["-C", dir.to_s] + args.to_a, output: output, error: Process::Redirect::Inherit)
  raise "git #{args.join(" ")} failed" unless status.success?
  output.to_s.strip
end

# Writes *files*, by their paths in *root*, and commits them.
private def commit(root : Path, files : Hash(String, String)) : Nil
  unless Dir.exists?(root)
    Dir.mkdir_p(root)
    git(root, "init", "-q")
  end
  files.each do |path, text|
    Dir.mkdir_p((root / path).parent)
    File.write(root / path, text)
  end
  git(root, "add", "-A")
  git(root, "commit", "-q", "-m", "work")
end

private def manifest(deps = "", more = "", version = "v0.1") : String
  "zane-version #{version}\nversion-pattern v*.+\n#{more}\ndeps [\n    key version from\n#{deps}]\n"
end

private def lock(rows = "", commit = PACK_COMMIT) : String
  "zane-commit #{commit}\n\nresolutions [\n    key url commit\n#{rows}]\n"
end

# Yields a library, `shapes`, whose repository depends on another, `math`,
# with the compiler both pin installed and the log the fake compiler writes.
# git reaches `https://github.com/zane-spec/` in the same temporary directory.
private def with_library(&)
  base = Path[File.join(Dir.tempdir, "zane-spec-pack-#{Random::Secure.hex(6)}")]
  saved = PACK_ENV.to_h { |v| {v, ENV[v]?} }
  saved.each_key { |v| ENV.delete(v) }
  config = {"url.#{base.to_posix}/.insteadOf" => "https://github.com/zane-spec/", "user.name" => "spec", "user.email" => "spec@example.com"}
  ENV["GIT_CONFIG_COUNT"] = config.size.to_s
  config.each_with_index { |(key, value), i| ENV["GIT_CONFIG_KEY_#{i}"], ENV["GIT_CONFIG_VALUE_#{i}"] = key, value }
  ENV["FAKE_ZANEC_LOG"] = (base / "zanec.log").to_s
  toolchain = Zane::Home.toolchains / "v0.1"
  Dir.mkdir_p(toolchain / "bin")
  File.copy(PACK_ZANEC, toolchain / "bin" / Zane::Compiler::EXECUTABLE)
  File.write(toolchain / Zane::CompilerRelease::RECORD, "url #{Zane::CompilerRelease::URL}\ncommit #{PACK_COMMIT}\n")
  downloader = Zane::Archive.download
  begin
    math = base / "math"
    commit(math, {"zane.coda" => manifest, "zane-lock.coda" => lock, "lib/math/math.zn" => "package math;\n"})
    git(math, "tag", "v1.0")
    shapes = base / "shapes"
    commit(shapes, {
      "zane.coda"                 => manifest("    math v1.0 source\n"),
      "zane-lock.coda"            => lock("    math https://github.com/zane-spec/math #{git(math, "rev-parse", "HEAD")}\n"),
      ".gitignore"                => "out/\n*.local.zn\n",
      "lib/shapes/shapes.zn"      => "package shapes;\n",
      "lib/shapes/round/round.zn" => "package round;\n",
      "lib/_internal/internal.zn" => "package _internal;\n",
      "test/shapes/shapes.zn"     => "package test;\n",
    })
    yield shapes, base / "zanec.log"
  ensure
    Zane::Archive.download = downloader
    saved.each { |v, value| value ? (ENV[v] = value) : ENV.delete(v) }
    {base, Zane::Home.packages, Zane::Home.toolchains, Zane::Home.archives, Zane::Home.answers}.each { |dir| FileUtils.rm_rf(dir) }
  end
end

private def pack(dir : Path, *args) : {Int32, String, String}
  output, error = IO::Memory.new, IO::Memory.new
  status = Zane::Commands::Pack.new([*args] of String, output, error, dir).run
  {status, output.to_s, error.to_s}
end

# Checks that packing is refused with *message*, before the compiler runs and
# with nothing written.
private def refuses(root : Path, log : Path, message : String) : Nil
  expect_raises(Zane::UserError, message) { pack(root) }
  File.exists?(log).should be_false
  Dir.exists?(root / "out").should be_false
end

describe Zane::Commands::Pack do
  host = Zane::Target::HOST

  it "packs the objects of the library packages, and touches nothing but out/" do
    with_library do |root, log|
      ENV["FAKE_ZANEC_C"] = "1"
      before = git(root, "rev-parse", "HEAD")
      status, output, error = pack(root / "lib")
      archive = root / "out" / "pack" / "#{host}.tar.gz"
      {status, output}.should eq({0, "#{Zane::SHA256.file(archive)}  #{host}.tar.gz\n"})
      error.should eq "Packed the objects for #{host} into #{archive}\n"

      # The project's own packages have no stamp, so their names keep the
      # `!` placeholder; the dependency's have theirs.
      runs = File.read_lines(log)
      runs.size.should eq 1
      source = root / "lib"
      stamp = Zane::PackageUrl.parse("https://github.com/zane-spec/math").stamp("v1.0")
      runs[0].should start_with "--object #{root / "out" / "pack" / ".#{host}" / "build" / "package.o"} --optimize --no-root "
      runs[0].should_not contain "--target"
      Zane::Compiler.values(runs[0].split(' '), "--package").should eq [
        "_internal=#{source / "_internal"}", "shapes=#{source / "shapes"}", "shapes.round=#{source / "shapes" / "round"}",
        "#{stamp}math=#{Zane::Home.packages / "github.com" / "zane-spec" / "math" / "v1.0" / "src" / "lib" / "math"}",
      ]
      runs[0].should contain "--import shapes:_internal=_internal --import shapes:round=shapes.round --import shapes:math.math=#{stamp}math"

      Dir.children(root / "out" / "pack").should eq ["#{host}.tar.gz"]
      Zane::Archive.extract(archive, root / "out" / "unpacked").should eq 3
      Dir.children(root / "out" / "unpacked" / "build").sort.should eq ["package.c.0.o", "package.c.hashes", "package.o"]
      File.read(root / "out" / "unpacked" / "build" / "package.o").should start_with "object --object"
      {git(root, "rev-parse", "HEAD"), git(root, "tag"), git(root, "status", "--porcelain")}.should eq({before, "", ""})
    end
  end

  it "makes the archive a project's `run` then links, once the release records it" do
    with_library do |root, log|
      sha256 = pack(root)[1].split(' ')[0]
      archive = "https://example.com/shapes-#{host}.tar.gz"
      commit(root, {"zane-artifacts.coda" => "artifacts [\n    target url sha256\n    #{host} #{archive} #{sha256}\n]\n"})
      git(root, "tag", "v1.2")
      app = root.parent / "app"
      Dir.mkdir_p(app / "bin" / "app")
      File.write(app / "bin" / "app" / "main.zn", "package app;\n")
      File.write(app / "zane.coda", manifest("    shapes v1.2 release\n    math v1.0 source\n"))
      math = git(root.parent / "math", "rev-parse", "HEAD")
      File.write(app / "zane-lock.coda", lock("    shapes https://github.com/zane-spec/shapes #{git(root, "rev-parse", "HEAD")}\n" \
                                              "    math https://github.com/zane-spec/math #{math}\n"))
      Zane::Archive.download = ->(url : String, path : Path) {
        url.should eq archive
        File.copy(root / "out" / "pack" / "#{host}.tar.gz", path)
      }
      File.delete(log)
      Zane::Commands::Run.new([] of String, IO::Memory.new, IO::Memory.new, app).run.should eq 0
      built = Zane::Home.packages / "github.com" / "zane-spec" / "shapes" / "v1.2" / "build" / host / "package.o"
      File.read_lines(log).find!(&.starts_with?("--build ")).should contain "--link #{built}"
      File.read(built).should start_with "rewritten v1.2%"
    end
  end

  it "builds for the target named, beside the archives of other targets" do
    with_library do |root, log|
      {"riscv64-linux-gnu", "loongarch64-linux-gnu"}.each { |target| pack(root, "--target", target)[1].should end_with "  #{target}.tar.gz\n" }
      pack(root, "--target", host)[0].should eq 0
      File.read_lines(log).map { |run| run[/--target (\S+)/, 1]? }.should eq ["riscv64-linux-gnu", "loongarch64-linux-gnu", nil]
      Dir.children(root / "out" / "pack").sort.should eq ["loongarch64-linux-gnu.tar.gz", "riscv64-linux-gnu.tar.gz", "#{host}.tar.gz"].sort
    end
  end

  it "leaves out the packages that do not run on the target, and refuses when none does" do
    with_library do |root, log|
      commit(root, {"lib/page/page.zn" => "package page;\n", "lib/page/package.coda" => "targets [\n    wasm32\n]\n"})
      status, _, error = pack(root)
      status.should eq 0
      error.should contain "left out `page`, which does not run on #{host}"
      File.read(log).should_not contain "--package page="
      {"shapes", "shapes/round", "_internal"}.each { |dir| commit(root, {"lib/#{dir}/package.coda" => "targets [\n    wasm32\n]\n"}) }
      expect_raises(Zane::UserError, /^no library package of .* runs on #{host}$/) { pack(root) }
    end
  end

  it "packs every file the compiler wrote, one with a long name and an empty one too, and equal files into equal bytes" do
    dir = Path[File.join(Dir.tempdir, "zane-spec-pack-#{Random::Secure.hex(6)}")]
    begin
      Dir.mkdir_p(dir / "objects")
      long = "package.#{"subpackage." * 15}o"
      {"package.o" => "x" * 512, "package.arguments" => "", long => "long"}.each { |name, text| File.write(dir / "objects" / name, text) }
      Zane::Archive.pack(dir / "objects", dir / "a.tar.gz")
      Zane::Archive.pack(dir / "objects", dir / "b.tar.gz")
      File.read(dir / "a.tar.gz").should eq File.read(dir / "b.tar.gz")
      Zane::Archive.extract(dir / "a.tar.gz", dir / "out").should eq 3
      Dir.children(dir / "out" / "build").to_h { |name| {name, File.read(dir / "out" / "build" / name)} }
        .should eq({"package.o" => "x" * 512, "package.arguments" => "", long => "long"})
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "compiles against the versions the manifest pins, whatever the project remaps" do
    with_library do |root, log|
      math = root.parent / "math"
      commit(math, {"lib/math/more.zn" => "package math;\n"})
      git(math, "tag", "v1.1")
      File.write(root / "zane.coda", manifest("    math v1.0 source\n    newer v1.1 source\n", "\nremaps [\n    https://github.com/zane-spec/math\n]\n"))
      File.write(root / "zane-lock.coda", lock("    math https://github.com/zane-spec/math #{git(math, "rev-parse", "v1.0")}\n" \
                                               "    newer https://github.com/zane-spec/math #{git(math, "rev-parse", "v1.1")}\n"))
      git(root, "commit", "-qam", "both")
      pack(root)[0].should eq 0
      url = Zane::PackageUrl.parse("https://github.com/zane-spec/math")
      File.read(log).should contain "--import shapes:math.math=#{url.stamp("v1.0")}math --import shapes:newer.math=#{url.stamp("v1.1")}math"
    end
  end

  it "refuses a dependency from a path, and takes a test dependency from one" do
    with_library do |root, log|
      rows = File.read(root / "zane-lock.coda")
      File.write(root / "zane.coda", manifest("    math v1.0 ../math\n"))
      git(root, "commit", "-qam", "path")
      refuses(root, log, "a dependency that comes from a path: `math` (../math)")
      File.write(root / "zane.coda", manifest + "\ntest-deps [\n    key version from\n    math v1.0 ../math\n]\n")
      File.write(root / "zane-lock.coda", rows)
      git(root, "commit", "-qam", "test path")
      pack(root)[0].should eq 0
    end
  end

  it "refuses a project that has nothing to import" do
    with_library do |root, log|
      FileUtils.rm_rf([root / "lib" / "shapes", root / "test"])
      refuses(root, log, "has no public library package")
    end
  end

  it "refuses a compiler other than the pinned one" do
    with_library do |root, log|
      ENV["ZANE_COMPILER"] = PACK_ZANEC
      refuses(root, log, "ZANE_COMPILER is set")
      ENV.delete("ZANE_COMPILER")
      File.write(root / "zane-lock.coda", File.read(root / "zane-lock.coda").sub(PACK_COMMIT, "f" * 40))
      git(root, "commit", "-qam", "commit")
      refuses(root, log, "the compiler v0.1 installed is commit #{PACK_COMMIT}, but the lock file pins #{"f" * 40}")
      File.write(root / "zane.coda", File.read(root / "zane.coda").sub("v0.1", "v0.2"))
      git(root, "commit", "-qam", "tag")
      refuses(root, log, "`zane toolchain install v0.2` installs it")
    end
  end

  it "leaves no archive when the objects do not compile, an older one included" do
    with_library do |root, _|
      pack(root)[0].should eq 0
      ENV["FAKE_ZANEC_STATUS"] = "1"
      status, output, error = pack(root)
      {status, output}.should eq({1, ""})
      error.should contain "fake compiler error"
      Dir.children(root / "out" / "pack").should be_empty
    end
  end

  it "refuses arguments it does not take" do
    expect_raises(Zane::UserError, "unexpected argument v1.2") { pack(Path["."], "v1.2") }
    expect_raises(Zane::UserError, "`../x` is not a target triple") { pack(Path["."], "--target", "../x") }
  end
end
