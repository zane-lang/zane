require "./spec_helper"
require "./support/terminal"

RELEASE_ENV    = %w(FAKE_REACHED ZANE_COMPILER FAKE_ZANEC_LOG FAKE_ZANEC_STATUS FAKE_ZANEC_C FAKE_ZANEC_ARGUMENTS GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_CONFIG_KEY_1 GIT_CONFIG_VALUE_1 GIT_CONFIG_KEY_2 GIT_CONFIG_VALUE_2)
RELEASE_COMMIT = "0123456789abcdef0123456789abcdef01234567"

RELEASE_ZANEC = begin
  path = File.join(Dir.tempdir, "zane-spec-release-zanec-#{Process.pid}#{{{ flag?(:win32) ? ".exe" : "" }}}")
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

private def lock(rows = "", commit = RELEASE_COMMIT) : String
  "zane-commit #{commit}\n\nresolutions [\n    key url commit\n#{rows}]\n"
end

# Yields a library, `shapes`, whose repository depends on another, `math`,
# with the compiler both pin installed and the log the fake compiler writes.
# git reaches `https://github.com/zane-spec/` in the same temporary directory.
private def with_library(&)
  base = Path[File.join(Dir.tempdir, "zane-spec-release-#{Random::Secure.hex(6)}")]
  saved = RELEASE_ENV.to_h { |v| {v, ENV[v]?} }
  saved.each_key { |v| ENV.delete(v) }
  config = {"url.#{base.to_posix}/.insteadOf" => "https://github.com/zane-spec/", "user.name" => "spec", "user.email" => "spec@example.com"}
  ENV["GIT_CONFIG_COUNT"] = config.size.to_s
  config.each_with_index { |(key, value), i| ENV["GIT_CONFIG_KEY_#{i}"], ENV["GIT_CONFIG_VALUE_#{i}"] = key, value }
  ENV["FAKE_ZANEC_LOG"] = (base / "zanec.log").to_s
  toolchain = Zane::Home.toolchains / "v0.1"
  Dir.mkdir_p(toolchain / "bin")
  File.copy(RELEASE_ZANEC, toolchain / "bin" / Zane::Compiler::EXECUTABLE)
  File.write(toolchain / Zane::CompilerRelease::RECORD, "url #{Zane::CompilerRelease::URL}\ncommit #{RELEASE_COMMIT}\n")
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
    # Named by hand: git would write the address `insteadOf` gives.
    git(shapes, "remote", "add", "origin", "git@github.com:zane-spec/shapes.git")
    yield shapes, base / "zanec.log"
  ensure
    Zane::Archive.download = downloader
    saved.each { |v, value| value ? (ENV[v] = value) : ENV.delete(v) }
    {base, Zane::Home.packages, Zane::Home.toolchains, Zane::Home.archives, Zane::Home.answers}.each { |dir| FileUtils.rm_rf(dir) }
  end
end

private def release(dir : Path, *args : String) : {Int32, String, String}
  release(dir, args.to_a)
end

private def release(dir : Path, args : Array(String)) : {Int32, String, String}
  output, error = IO::Memory.new, IO::Memory.new
  status = Zane::Commands::Release.new(args, output, error, dir).run
  {status, output.to_s, error.to_s}
end

# The rows of the artifact manifest in *root*: target, URL and SHA-256.
private def artifacts(root : Path) : Array(Array(String))
  Coda::Doc.parse_file(root / "zane-artifacts.coda") do |doc|
    table = doc.root["artifacts"].as_table
    table.columns.should eq ["target", "url", "sha256"]
    table.map { |row| [row["target"], row["url"], row["sha256"]] }.to_a
  end
end

# Checks that the release is refused with *message*, and that the repository, the
# compiler and `out/` are left alone.
private def refuses(root : Path, log : Path, message : String, *args : String) : Nil
  before = {git(root, "rev-parse", "HEAD"), git(root, "tag"), git(root, "status", "--porcelain")}
  expect_raises(Zane::UserError, message) { release(root, args.to_a) }
  {git(root, "rev-parse", "HEAD"), git(root, "tag"), git(root, "status", "--porcelain")}.should eq before
  File.exists?(log).should be_false
  Dir.exists?(root / "out" / "release").should be_false
end

describe Zane::Commands::Release do
  host = Zane::Target::HOST

  it "packs the objects of the library packages, records the archive, and commits and tags it" do
    with_library do |root, log|
      ENV["FAKE_ZANEC_C"] = "1"
      before = git(root, "rev-parse", "HEAD")
      status, output, error = release(root / "lib", "v1.2")
      {status, error}.should eq({0, ""})

      # The project's own packages have no stamp, so their names keep the
      # `!` placeholder; the dependency's have theirs.
      runs = File.read_lines(log)
      runs.size.should eq 1
      source = root / "out" / "release" / ".work" / "source" / "lib"
      stamp = Zane::PackageUrl.parse("https://github.com/zane-spec/math").stamp("v1.0")
      runs[0].should start_with "--object #{root / "out" / "release" / ".work" / "objects" / host / "package.o"} --optimize --no-root "
      runs[0].should_not contain "--target"
      Zane::Compiler.values(runs[0].split(' '), "--package").should eq [
        "_internal=#{source / "_internal"}", "shapes=#{source / "shapes"}", "shapes.round=#{source / "shapes" / "round"}",
        "#{stamp}math=#{Zane::Home.packages / "github.com" / "zane-spec" / "math" / "v1.0" / "src" / "lib" / "math"}",
      ]
      runs[0].should contain "--import shapes:_internal=_internal --import shapes:round=shapes.round --import shapes:math.math=#{stamp}math"

      archive = root / "out" / "release" / "v1.2" / "shapes-#{host}.tar.gz"
      url = "https://github.com/zane-spec/shapes/releases/download/v1.2/shapes-#{host}.tar.gz"
      artifacts(root).should eq [[host, url, Zane::SHA256.file(archive)]]
      Dir.children(root / "out" / "release").should eq ["v1.2"]
      Zane::Archive.extract(archive, root / "out" / "unpacked").should eq 3
      Dir.children(root / "out" / "unpacked" / "build").sort.should eq ["package.c.0.o", "package.c.hashes", "package.o"]
      File.read(root / "out" / "unpacked" / "build" / "package.o").should start_with "object --object"

      git(root, "rev-parse", "HEAD~").should eq before
      git(root, "rev-parse", "v1.2^{commit}").should eq git(root, "rev-parse", "HEAD")
      git(root, "show", "--format=%s", "--name-only", "HEAD").should eq "Release v1.2\n\nzane-artifacts.coda"
      git(root, "status", "--porcelain").should eq ""
      output.should contain "https://github.com/zane-spec/shapes/releases/tag/v1.2"
      output.should contain archive.to_s
    end
  end

  it "makes a release that a project then links, downloading its archive" do
    with_library do |root, log|
      release(root, "v1.2")[0].should eq 0
      app = root.parent / "app"
      Dir.mkdir_p(app / "bin" / "app")
      File.write(app / "bin" / "app" / "main.zn", "package app;\n")
      File.write(app / "zane.coda", manifest("    shapes v1.2 release\n    math v1.0 source\n"))
      math = git(root.parent / "math", "rev-parse", "HEAD")
      File.write(app / "zane-lock.coda", lock("    shapes https://github.com/zane-spec/shapes #{git(root, "rev-parse", "HEAD")}\n" \
                                              "    math https://github.com/zane-spec/math #{math}\n"))
      Zane::Archive.download = ->(url : String, path : Path) {
        url.should eq artifacts(root)[0][1]
        File.copy(root / "out" / "release" / "v1.2" / "shapes-#{host}.tar.gz", path)
      }
      File.delete(log)
      Zane::Commands::Build.new([] of String, IO::Memory.new, IO::Memory.new, app).run.should eq 0
      built = Zane::Home.packages / "github.com" / "zane-spec" / "shapes" / "v1.2" / "build" / host / "package.o"
      File.read_lines(log).last.should contain "--link #{built}"
      File.read(built).should start_with "rewritten v1.2%"
    end
  end

  it "builds one archive for each target, in the order named, and replaces the rows of the release before" do
    with_library do |root, log|
      release(root, "v1.2")[0].should eq 0
      File.delete(log)
      release(root, "v1.3", "--targets", "riscv64-linux-gnu", "loongarch64-linux-gnu", "riscv64-linux-gnu")[0].should eq 0
      artifacts(root).map(&.first(2)).should eq ["riscv64-linux-gnu", "loongarch64-linux-gnu"].map { |target|
        [target, "https://github.com/zane-spec/shapes/releases/download/v1.3/shapes-#{target}.tar.gz"]
      }
      File.read_lines(log).map { |run| run[/--target (\S+)/, 1] }.should eq ["riscv64-linux-gnu", "loongarch64-linux-gnu"]
      git(root, "tag").lines.should eq ["v1.2", "v1.3"]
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

  it "builds from the commit, so a file git ignores reaches no object" do
    with_library do |root, log|
      Dir.mkdir_p(root / "lib" / "draft")
      File.write(root / "lib" / "draft" / "draft.local.zn", "package draft;\n")
      release(root, "v1.2")[0].should eq 0
      File.read(log).should_not contain "draft"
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
      release(root, "v1.2")[0].should eq 0
      url = Zane::PackageUrl.parse("https://github.com/zane-spec/math")
      File.read(log).should contain "--import shapes:math.math=#{url.stamp("v1.0")}math --import shapes:newer.math=#{url.stamp("v1.1")}math"
    end
  end

  it "refuses a tree with changes that are not committed" do
    with_library do |root, log|
      File.write(root / "lib" / "shapes" / "shapes.zn", "package shapes;\n\n")
      File.write(root / "note.txt", "")
      refuses(root, log, "M lib/shapes/shapes.zn\n?? note.txt", "v1.2")
    end
  end

  it "refuses a tag that does not fit the version pattern, or that exists" do
    with_library do |root, log|
      {"v1", "v1.2.3", "1.2", "v1.x", "v1."}.each { |tag| refuses(root, log, "does not fit the project's `version-pattern`, v*.+", tag) }
      git(root, "tag", "v1.2")
      refuses(root, log, "the tag v1.2 already exists", "v1.2")
    end
  end

  it "refuses a dependency from a path, and takes a test dependency from one" do
    with_library do |root, log|
      rows = File.read(root / "zane-lock.coda")
      File.write(root / "zane.coda", manifest("    math v1.0 ../math\n"))
      git(root, "commit", "-qam", "path")
      refuses(root, log, "a dependency that comes from a path: `math` (../math)", "v1.2")
      File.write(root / "zane.coda", manifest + "\ntest-deps [\n    key version from\n    math v1.0 ../math\n]\n")
      File.write(root / "zane-lock.coda", rows)
      git(root, "commit", "-qam", "test path")
      release(root, "v1.2")[0].should eq 0
    end
  end

  it "refuses a project that has nothing to import, or is not its repository's root" do
    with_library do |root, log|
      commit(root, {"templates/app/zane.coda" => manifest, "templates/app/zane-lock.coda" => lock, "templates/app/lib/app/app.zn" => "package app;\n"})
      expect_raises(Zane::UserError, "is not the root of a git repository") { release(root / "templates" / "app", "v1.2") }
      git(root, "rm", "-rqf", "lib/shapes", "test")
      git(root, "commit", "-qm", "private")
      refuses(root, log, "has no public library package", "v1.2")
    end
  end

  it "refuses a compiler other than the pinned one" do
    with_library do |root, log|
      ENV["ZANE_COMPILER"] = RELEASE_ZANEC
      refuses(root, log, "ZANE_COMPILER is set", "v1.2")
      ENV.delete("ZANE_COMPILER")
      File.write(root / "zane-lock.coda", File.read(root / "zane-lock.coda").sub(RELEASE_COMMIT, "f" * 40))
      git(root, "commit", "-qam", "commit")
      refuses(root, log, "the compiler v0.1 installed is commit #{RELEASE_COMMIT}, but the lock file pins #{"f" * 40}", "v1.2")
      File.write(root / "zane.coda", File.read(root / "zane.coda").sub("v0.1", "v0.2"))
      git(root, "commit", "-qam", "tag")
      refuses(root, log, "`zane toolchain install v0.2` installs it", "v1.2")
    end
  end

  it "refuses a remote that is not on github.com, without showing its address" do
    with_library do |root, log|
      {"https://user:secret@gitlab.com/zane-spec/shapes", "/srv/secret/shapes.git"}.each do |url|
        git(root, "remote", "set-url", "origin", url)
        refuses(root, log, "`origin` is not a repository on github.com", "v1.2")
        expect_raises(Zane::UserError, /\A(?!.*secret)/m) { release(root, "v1.2") }
      end
      git(root, "remote", "set-url", "origin", "https://user:secret@github.com/zane-spec/shapes.git")
      release(root, "v1.2")[0].should eq 0
      File.read(root / "zane-artifacts.coda").should_not contain "secret"
    end
  end

  it "commits and keeps nothing when a target's objects do not compile" do
    with_library do |root, _|
      ENV["FAKE_ZANEC_STATUS"] = "1"
      before = git(root, "rev-parse", "HEAD")
      status, _, error = release(root, "v1.2")
      status.should eq 1
      error.should contain "fake compiler error"
      {git(root, "rev-parse", "HEAD"), git(root, "tag"), Dir.children(root / "out" / "release")}.should eq({before, "", [] of String})
      File.exists?(root / "zane-artifacts.coda").should be_false
    end
  end

  it "puts zane-artifacts.coda back when git refuses the commit" do
    with_library do |root, _|
      release(root, "v1.2")[0].should eq 0
      before = {File.read(root / "zane-artifacts.coda"), git(root, "rev-parse", "HEAD")}
      hook = root / ".git" / "hooks" / "pre-commit"
      Dir.mkdir_p(hook.parent)
      File.write(hook, "#!/bin/sh\necho no commits today >&2\nexit 1\n")
      File.chmod(hook, 0o755)
      expect_raises(Zane::UserError, "no commits today") { release(root, "v1.3") }
      {File.read(root / "zane-artifacts.coda"), git(root, "rev-parse", "HEAD")}.should eq before
      {git(root, "status", "--porcelain"), git(root, "tag"), Dir.children(root / "out" / "release")}.should eq({"", "v1.2", ["v1.2"]})
    end
  end

  it "refuses arguments it does not take" do
    expect_raises(Zane::UserError, "release takes the tag") { release(Path["."], [] of String) }
    expect_raises(Zane::UserError, "unexpected argument v1.3") { release(Path["."], "v1.2", "v1.3") }
    expect_raises(Zane::UserError, "`../x` is not a target triple") { release(Path["."], "v1.2", "--targets", "../x") }
    expect_raises(Zane::UserError, "`zane release upload` is not built yet") { release(Path["."], "upload", "v1.2") }
  end
end
