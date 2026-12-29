require "./spec_helper"

# A compiler repository with releases v0.0 through v0.3 (v0.1 annotated), and
# tags that are not releases. Built once; `ls-remote` reads it like the real compiler repository.
COMPILER = File.join(Dir.tempdir, "zane-spec-compiler-#{Process.pid}")

private def git(*args, dir = COMPILER) : String
  buf = IO::Memory.new
  status = Process.run("git", ["-C", dir, "-c", "user.name=spec", "-c", "user.email=spec@example.com"] + args.to_a, output: buf)
  raise "git #{args.join(' ')} failed" unless status.success?
  buf.to_s.strip
end

# Writes the template *name* with *files* to the repository in *dir*. It
# depends on the repository, whose key is `std`, by path, and on the rows
# *deps* and *locks* add.
private def write_template(dir : String, name : String, files : Hash(String, String), deps = "", locks = "",
                           zane = "v0.1", from = "../..") : Nil
  root = Path[dir] / "templates" / name
  all = files.merge({
    "zane.coda"      => "zane-version #{zane}\nversion-pattern v*.+\n\ndeps [\n    key version from\n    std v0.9 #{from}\n#{deps}]\n",
    "zane-lock.coda" => "zane-commit #{V01}\n\nresolutions [\n    key url commit\n    std https://old.example/std #{"1" * 40}\n#{locks}]\n",
  })
  all.each do |path, text|
    Dir.mkdir_p((root / path).parent)
    File.write(root / path, text)
  end
end

Dir.mkdir_p(COMPILER)
git("init", "-q")
git("commit", "-q", "--allow-empty", "-m", "first")
git("tag", "v0.0")
git("commit", "-q", "--allow-empty", "-m", "second")
git("tag", "-a", "v0.1", "-m", "release")
git("tag", "v0.1.5")
git("tag", "nightly")
V01 = git("rev-parse", "HEAD")
V00 = git("rev-parse", "HEAD~1")
git("tag", "v0.2")
git("commit", "-q", "--allow-empty", "-m", "machine operations")
git("tag", "v0.3")
V03 = git("rev-parse", "HEAD")

# A std repository with releases v0.9 and v0.10. The newest has the templates
# `app` and `lib`, which depend on std by path. git reaches each repository in STD_ROOT at `https://example.com/<name>`
# through `insteadOf`, since a package URL cannot be a Windows path.
STD_ROOT = File.join(Dir.tempdir, "zane-spec-std-#{Process.pid}")
STD_DIR  = File.join(STD_ROOT, "std")
STD      = "https://example.com/std"
Dir.mkdir_p(File.join(STD_DIR, "lib", "core"))
File.write(File.join(STD_DIR, "zane.coda"), "zane-version v0.0\nversion-pattern v*.+\n\ndeps [\n    key version from\n]\n")
File.write(File.join(STD_DIR, "zane-lock.coda"), "zane-commit #{"0" * 40}\n\nresolutions [\n    key url commit\n]\n")
File.write(File.join(STD_DIR, "lib", "core", "core.zn"), "package core;\n")
git("init", "-q", dir: STD_DIR)
git("add", "-A", dir: STD_DIR)
git("commit", "-q", "-m", "first", dir: STD_DIR)
git("tag", "v0.9", dir: STD_DIR)
write_template(STD_DIR, "app", {
  ".gitignore"                    => "*.log\n",
  ".github/workflows/release.yml" => "name: Release\n",
  "README.md"                     => "# app\n",
  "bin/app/main.zn"               => "package app;\n\nimport std.core$;\n",
  "bin/app/parts.zn"              => "package app;\n",
})
write_template(STD_DIR, "lib", {
  "lib/lib/lib.zn"   => "package lib;\n\nimport std.core$;\n",
  "test/lib/main.zn" => "package test;\n\nimport std.core$;\nimport lib;\n\nInt four() => lib$double(Int(2));\n",
})
git("add", "-A", dir: STD_DIR)
git("commit", "-q", "-m", "second", dir: STD_DIR)
git("tag", "v0.10", dir: STD_DIR)
git("tag", "nightly", dir: STD_DIR)
STD_V010 = git("rev-parse", "HEAD", dir: STD_DIR)

# The package cache of the specs that pass none of their own, never the user's package cache.
PACKAGES = File.join(Dir.tempdir, "zane-spec-packages-#{Process.pid}")

STD_ENV = %w(GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0)

# Runs the block with git reaching STD_ROOT at `https://example.com/`.
private def with_std_registry(&)
  saved = STD_ENV.to_h { |k| {k, ENV[k]?} }
  ENV["GIT_CONFIG_COUNT"] = "1"
  ENV["GIT_CONFIG_KEY_0"] = "url.#{Path[STD_ROOT].to_posix}/.insteadOf"
  ENV["GIT_CONFIG_VALUE_0"] = "https://example.com/"
  begin
    yield
  ensure
    saved.each { |k, v| v ? (ENV[k] = v) : ENV.delete(k) }
  end
end

private def with_tmp(&)
  dir = File.join(Dir.tempdir, "zane-spec-#{Random::Secure.hex(6)}")
  Dir.mkdir_p(dir)
  begin
    yield Path[dir]
  ensure
    FileUtils.rm_rf(dir)
  end
end

private def new_project(args : Array(String), input = "", interactive = false, url = STD, compiler = COMPILER,
                        packages = Path[PACKAGES]) : String
  output = IO::Memory.new
  Zane::Commands::New.new([url] + args, IO::Memory.new(input), output, interactive, compiler, packages: packages).run
  output.to_s
end

# A copy of the std repository named *name*, reached at its own URL, to
# delete when a spec takes std offline.
private def copy_std(name : String) : String
  FileUtils.cp_r(STD_DIR, File.join(STD_ROOT, name))
  "https://example.com/#{name}"
end

# Installs a toolchain as `zane toolchain install` leaves it, under ZANE_HOME.
private def install(tag : String, commit : String, url = COMPILER, record = true) : Nil
  dir = Zane::Home.toolchains / tag
  Dir.mkdir_p(dir)
  File.write(dir / Zane::CompilerRelease::RECORD, "url #{url}\ncommit #{commit}\n") if record
end

private def with_toolchains(&)
  yield
ensure
  FileUtils.rm_rf(Zane::Home.dir)
end

describe Zane::CompilerRelease do
  it "reads the major and minor of a canonical vMAJOR.MINOR tag alone" do
    Zane::CompilerRelease.version("v0.14").should eq({0, 14})
    Zane::CompilerRelease.version("v10.0").should eq({10, 0})
    ["v01.0", "v1.00", "v1", "v1.0.0", "1.0"].each { |tag| Zane::CompilerRelease.version(tag).should be_nil }
  end

  it "takes the newest vMAJOR.MINOR tag, at the commit an annotated tag points to" do
    release = Zane::CompilerRelease.resolve(nil, COMPILER)
    release.should eq Zane::CompilerRelease.new("v0.3", V03)
    Zane::CompilerRelease.resolve("v0.1", COMPILER).should eq Zane::CompilerRelease.new("v0.1", V01)
  end

  it "takes a named release" do
    Zane::CompilerRelease.resolve("v0.0", COMPILER).should eq Zane::CompilerRelease.new("v0.0", V00)
  end

  it "orders minor versions as numbers" do
    tags = Zane::CompilerRelease.parse("a\trefs/tags/v0.9\nb\trefs/tags/v0.10\nc\trefs/tags/v0.10^{}\n")
    tags.should eq({"v0.9" => "a", "v0.10" => "c"})
  end

  it "lists the toolchains installed from a repository" do
    with_toolchains do
      install("v0.0", V00)
      install("v0.9", "a")
      install("v0.10", "b")
      install("v0.11", "c", record: false)
      install("v0.12", "d", url: "https://example.com/fork")
      install("nightly", "e")
      Zane::CompilerRelease.installed(Zane::Home.toolchains, COMPILER).should eq({"v0.0" => V00, "v0.9" => "a", "v0.10" => "b"})
      Zane::CompilerRelease.resolve(nil, COMPILER, Zane::Home.toolchains).should eq Zane::CompilerRelease.new("v0.10", "b", true)
    end
  end

  it "looks a release up online when it is not installed" do
    with_toolchains do
      install("v0.0", V00)
      Zane::CompilerRelease.resolve("v0.1", COMPILER, Zane::Home.toolchains).should eq Zane::CompilerRelease.new("v0.1", V01)
      Zane::CompilerRelease.resolve("v0.0", COMPILER, Zane::Home.toolchains).should eq Zane::CompilerRelease.new("v0.0", V00, true)
    end
  end

  it "refuses a toolchain record it cannot read" do
    with_toolchains do
      install("v0.0", V00, record: false)
      File.write(Zane::Home.toolchains / "v0.0" / "toolchain.coda", "url #{COMPILER}\n")
      expect_raises(Zane::UserError, "toolchain.coda is not a toolchain record") do
        Zane::CompilerRelease.installed(Zane::Home.toolchains, COMPILER)
      end
    end
  end

  it "refuses a tag that is not a release" do
    expect_raises(Zane::UserError, "has no release v0.1.5; its releases are v0.0, v0.1, v0.2, v0.3") do
      Zane::CompilerRelease.resolve("v0.1.5", COMPILER)
    end
  end
end

describe Zane::Project do
  it "makes a camelCase name from a directory name" do
    Zane::Project.name_from("my-tool").should eq "myTool"
    Zane::Project.name_from("MyLib").should eq "myLib"
    Zane::Project.name_from("geometry_2d").should eq "geometry2d"
    Zane::Project.name_from("2fast").should be_nil
    Zane::Project.name_from("---").should be_nil
  end

  it "checks version patterns" do
    Zane::Project.version_pattern_error("v*.+.++").should be_nil
    Zane::Project.version_pattern_error("v*.+.-").should eq "`+` and `-` share a priority level"
    Zane::Project.version_pattern_error("v*..+").should eq "it is empty"
  end
end

describe Zane::SourceRename do
  it "renames a package where it is declared, imported, exported and used" do
    source = <<-ZANE
      package lib;
      import lib;
      import std.lib as other;
      export lib[Int];
      // lib$double stays in a comment, and import lib;
      Int f(lib Int) => lib$double(lib) + a.lib$x;
      text String("lib$double \\" lib$double");
      Unit g() => lib[List[Int]]$h();
      ZANE
    Zane::SourceRename.apply(source, "lib", "geo").should eq <<-ZANE
      package geo;
      import geo;
      import std.lib as other;
      export geo[Int];
      // lib$double stays in a comment, and import lib;
      Int f(lib Int) => geo$double(lib) + a.lib$x;
      text String("lib$double \\" lib$double");
      Unit g() => geo[List[Int]]$h();
      ZANE
  end

  it "reads past comments between the name and what follows it" do
    source = "import lib // why\n;\nInt f() => lib // here\n$x;\nimport lib // key\n.core;\n"
    Zane::SourceRename.apply(source, "lib", "geo").should eq "import geo // why\n;\nInt f() => geo // here\n$x;\nimport lib // key\n.core;\n"
  end

  it "keeps a qualifier that names another package" do
    source = "package test;\r\nimport std.lib;\r\nimport lib as mine;\r\nInt f() => lib$x + mine$y;\r\n"
    Zane::SourceRename.apply(source, "lib", "geo").should eq source.sub("import lib as", "import geo as")
    Zane::SourceRename.apply("import lib$;\nimport library;\nimport lib.core;", "lib", "geo").should eq "import geo$;\nimport library;\nimport lib.core;"
  end
end

describe Zane::Commands::New do
  around_each do |example|
    with_std_registry { example.run }
  end

  it "creates a program, pinning the release its template comes from" do
    with_tmp do |tmp|
      output = new_project([(tmp / "my-app").to_s, "--template", "app", "--no-git"])
      output.should contain "with the package bin/myApp/, from the template app of std v0.10."
      output.should contain "built by the compiler v0.1, which the template names. Install it with `zane toolchain install v0.1`."
      root = tmp / "my-app"
      manifest = read_coda(root / "zane.coda")
      manifest["zane-version"].should eq "v0.1"
      manifest["version-pattern"].should eq "v*.+"
      manifest["deps"].should eq({"columns" => ["version", "from"], "rows" => {"std" => {"version" => "v0.10", "from" => "source"}}})
      lock = read_coda(root / "zane-lock.coda")
      lock["zane-commit"].should eq V01
      lock["resolutions"].should eq({"columns" => ["url", "commit"], "rows" => {"std" => {"url" => STD, "commit" => STD_V010}}})
      File.read(root / "bin" / "myApp" / "main.zn").should eq "package myApp;\n\nimport std.core$;\n"
      File.read(root / "bin" / "myApp" / "parts.zn").should eq "package myApp;\n"
      Dir.exists?(root / "bin" / "app").should be_false
      File.read(root / ".gitignore").should eq "*.log\nout/\ncompile_commands.json\n"
      File.read(root / "README.md").should eq "# app\n"
      File.exists?(root / ".git").should be_false
    end
  end

  it "renames a library's directory, source file and test package" do
    with_tmp do |tmp|
      output = new_project([(tmp / "geo").to_s, "--template", "lib", "--name", "geometry", "--no-git"])
      output.should contain "with the package lib/geometry/"
      File.read(tmp / "geo" / "lib" / "geometry" / "geometry.zn").should start_with "package geometry;\n"
      test = File.read(tmp / "geo" / "test" / "geometry" / "main.zn")
      test.should contain "import geometry;"
      test.should contain "geometry$double(Int(2))"
    end
  end

  it "keeps the package's name when the project has the template's name" do
    with_tmp do |tmp|
      new_project([(tmp / "app").to_s, "--template", "app", "--no-git"])
      File.read(tmp / "app" / "bin" / "app" / "main.zn").should eq "package app;\n\nimport std.core$;\n"
    end
  end

  it "copies the line endings a template has, whatever git is set up to convert" do
    with_tmp do |tmp|
      ENV["GIT_CONFIG_COUNT"] = "2"
      ENV["GIT_CONFIG_KEY_1"] = "core.autocrlf"
      ENV["GIT_CONFIG_VALUE_1"] = "true"
      begin
        new_project([(tmp / "x").to_s, "--template", "app", "--no-git"], packages: tmp / "packages")
      ensure
        ENV.delete("GIT_CONFIG_KEY_1")
        ENV.delete("GIT_CONFIG_VALUE_1")
      end
      File.read(tmp / "x" / "bin" / "x" / "main.zn").should eq "package x;\n\nimport std.core$;\n"
    end
  end

  it "takes the release that --tag names" do
    with_tmp do |tmp|
      expect_raises(Zane::UserError, "std v0.9 has no templates") do
        new_project([(tmp / "app").to_s, "--tag", "v0.9"])
      end
      expect_raises(Zane::UserError, "has no tag v0.11") do
        new_project([(tmp / "app").to_s, "--tag", "v0.11"])
      end
      File.exists?(tmp / "app").should be_false
    end
  end

  it "takes the newest version in the package cache when the repository cannot be reached" do
    with_tmp do |tmp|
      packages = tmp / "packages"
      std = copy_std("offline-#{Random::Secure.hex(4)}")
      url = Zane::PackageUrl.parse(std)
      release = Zane::PackageRelease.fetch(url, packages: packages)
      {release.tag, release.commit, release.cached}.should eq({"v0.10", STD_V010, false})
      FileUtils.rm_rf(File.join(STD_ROOT, Path[std].basename))

      {[] of String, ["--tag", "v0.10"]}.each_with_index do |flags, i|
        output = new_project([(tmp / "app#{i}").to_s, "--template", "app", "--no-git"] + flags, url: std, packages: packages)
        output.should contain "of std v0.10, taken from the package cache, since #{std} could not be reached".sub("std v", "#{url.basename} v")
        read_coda(tmp / "app#{i}" / "zane-lock.coda")["resolutions"].should eq({"columns" => ["url", "commit"], "rows" => {"std" => {"url" => std, "commit" => STD_V010}}})
      end
      expect_raises(Zane::UserError, "The package cache holds no v0.9 of #{std} either") do
        new_project([(tmp / "app").to_s, "--tag", "v0.9"], url: std, packages: packages)
      end
    end
  end

  it "takes the highest version in the package cache, as numbers" do
    with_tmp do |tmp|
      packages = tmp / "packages"
      url = Zane::PackageUrl.parse(STD)
      dir = packages.join(url.normalized.split('/'))
      {"v0.9", "v0.10"}.each do |tag|
        git("clone", "-q", "--branch", tag, STD_DIR, (dir / tag / "src").to_s, dir: tmp.to_s)
      end
      Dir.mkdir_p(dir / "v0.11")
      Dir.mkdir_p(dir / "v0.12" / "src")
      Zane::PackageRelease.cached(url, packages: packages).try(&.tag).should eq "v0.10"
      Zane::PackageRelease.cached(Zane::PackageUrl.parse("https://zane.invalid/std"), packages: packages).should be_nil
    end
  end

  it "orders version tags as numbers, leaving out a number too large to compare" do
    Zane::Git.versions(["v0.9", "nightly", "v1.99999999999999999999", "v0.10"]).should eq ["v0.10", "v0.9"]
  end

  it "writes nothing when the repository cannot be reached and is not in the package cache" do
    with_tmp do |tmp|
      expect_raises(Zane::UserError, "The package cache holds no release of https://example.com/missing either") do
        new_project([(tmp / "app").to_s], url: "https://example.com/missing", packages: tmp / "packages")
      end
      File.exists?(tmp / "app").should be_false
    end
  end

  it "lists the templates when several could be meant" do
    with_tmp do |tmp|
      expect_raises(Zane::UserError, "has several templates; choose one with --template: app, lib") do
        new_project([(tmp / "app").to_s])
      end
      expect_raises(Zane::UserError, "has no template `gui`; its templates are app, lib") do
        new_project([(tmp / "app").to_s, "--template", "gui"])
      end
    end
  end

  it "pins the newest installed compiler the template can be built with" do
    with_tmp do |tmp|
      with_toolchains do
        install("v0.0", V00)
        new_project([(tmp / "a").to_s, "--template", "app", "--no-git"])
        read_coda(tmp / "a" / "zane.coda")["zane-version"].should eq "v0.1"
        install("v0.2", V01)
        install("v0.10", V03)
        install("v1.0", V00)
        output = new_project([(tmp / "b").to_s, "--template", "app", "--no-git"])
        output.should contain "built by the compiler v0.10, the newest one installed."
        read_coda(tmp / "b" / "zane-lock.coda")["zane-commit"].should eq V03
      end
    end
  end

  it "pins the compiler --zane-version names, unless the template needs a newer one" do
    with_tmp do |tmp|
      new_project([(tmp / "a").to_s, "--template", "app", "--zane-version", "v0.3", "--no-git"])
      read_coda(tmp / "a" / "zane-lock.coda")["zane-commit"].should eq V03
      expect_raises(Zane::UserError, "the template app needs compiler v0.1, or a later release of the same major; v0.0 is not one") do
        new_project([(tmp / "b").to_s, "--template", "app", "--zane-version", "v0.0"])
      end
      File.exists?(tmp / "b").should be_false
    end
  end

  it "copies the template's .github/, and keeps a workflow the repository already has" do
    with_tmp do |tmp|
      new_project([(tmp / "a").to_s, "--template", "app", "--no-git"])
      File.read(tmp / "a" / ".github" / "workflows" / "release.yml").should eq "name: Release\n"
      Dir.mkdir_p(tmp / "b" / ".github" / "workflows")
      File.write(tmp / "b" / ".github" / "workflows" / "ci.yml", "name: CI\n")
      new_project([(tmp / "b").to_s, "--template", "app", "--no-git"])
      Dir.children(tmp / "b" / ".github" / "workflows").sort.should eq ["ci.yml", "release.yml"]
      File.write(tmp / "b" / ".github" / "workflows" / "release.yml", "name: Mine\n")
      Dir.mkdir(tmp / "c")
      File.rename(tmp / "b" / ".github", tmp / "c" / ".github")
      output = new_project([(tmp / "c").to_s, "--template", "app", "--no-git"])
      output.should contain "The template also has .github/workflows/release.yml, which the directory already held; yours was kept."
      File.read(tmp / "c" / ".github" / "workflows" / "release.yml").should eq "name: Mine\n"
    end
  end

  it "keeps the files of a new repository, and adds the template's lines to its .gitignore" do
    with_tmp do |tmp|
      File.write(tmp / "README.md", "# mine\n")
      File.write(tmp / ".gitignore", "*.o\n/out/")
      output = new_project([tmp.to_s, "--template", "app", "--name", "x", "--no-git"])
      output.should contain "The template also has README.md, which the directory already held; yours was kept."
      File.read(tmp / "README.md").should eq "# mine\n"
      File.read(tmp / ".gitignore").should eq "*.o\n/out/\n*.log\ncompile_commands.json\n"
    end
  end

  it "refuses a directory that holds anything else, and writes nothing" do
    with_tmp do |tmp|
      Dir.mkdir(tmp / "other-project")
      File.write(tmp / "notes.txt", "")
      expect_raises(Zane::UserError, "holds notes.txt, other-project") do
        new_project([tmp.to_s, "--template", "app", "--name", "x"])
      end
      Dir.children(tmp).sort.should eq ["notes.txt", "other-project"]
    end
  end

  it "needs --name when the directory's name is not a package name" do
    with_tmp do |tmp|
      expect_raises(Zane::UserError, "cannot make a package name from `2d`") do
        new_project([(tmp / "2d").to_s, "--template", "app"])
      end
      File.exists?(tmp / "2d").should be_false
    end
  end

  it "initialises a Git repository unless it is inside one" do
    with_tmp do |tmp|
      new_project([(tmp / "a").to_s, "--template", "app"])
      File.directory?(tmp / "a" / ".git").should be_true
      new_project([(tmp / "a" / "nested").to_s, "--template", "app"])
      File.exists?(tmp / "a" / "nested" / ".git").should be_false
    end
  end

  it "asks each question, re-asking an invalid answer" do
    with_tmp do |tmp|
      answers = "y\ngui\nlib\nBad Name\ntools\nv*.+.+\nv*.+.++\nn\n"
      output = new_project([(tmp / "my-tools").to_s], answers, interactive: true)
      output.should contain "Template (app, lib): "
      output.should contain "Answer with one of app, lib."
      output.should contain "Package name [myTools]: "
      output.should contain "`Bad Name` is not a package name"
      output.should contain "Version pattern [v*.+]: "
      output.should contain "`v*.+.+` is not a version pattern: `+` and `+` share a priority level"
      read_coda(tmp / "my-tools" / "zane.coda")["version-pattern"].should eq "v*.+.++"
      File.exists?(tmp / "my-tools" / "lib" / "tools" / "tools.zn").should be_true
      File.exists?(tmp / "my-tools" / ".git").should be_false
    end
  end

  it "writes nothing when the first question is declined" do
    with_tmp do |tmp|
      expect_raises(Zane::UserError, "cancelled") do
        new_project([(tmp / "x").to_s], "n\n", interactive: true)
      end
      File.exists?(tmp / "x").should be_false
    end
  end

  it "asks nothing for a flag it was given" do
    with_tmp do |tmp|
      output = new_project([(tmp / "x").to_s, "--template", "app", "--name", "x", "--version-pattern", "v*.+", "--no-git"], "\n", interactive: true)
      # Only the question whether to create the project has no flag.
      output.scan(": ").size.should eq 1
    end
  end

  it "needs a URL and a directory, and names std's templates" do
    expect_raises(Zane::UserError, "run `zane new https://github.com/zane-lang/std hello --template app`") do
      Zane::Commands::New.new([STD], IO::Memory.new, IO::Memory.new, false)
    end
  end

  # Each repository here has one template, so none is named.
  {
    {"it has no package of its own name", {"bin/other/main.zn" => "package other;\n"}, "", "", "../.."},
    {"its dependency `near` comes from ../near", {"bin/start/main.zn" => "package start;\n"},
     "    near v1 ../near\n", "    near https://example.com/near #{"2" * 40}\n", "../.."},
    {"its dependency `start` has the name of the package to rename", {"bin/start/main.zn" => "package start;\n"},
     "    start v1 source\n", "    start https://example.com/start #{"2" * 40}\n", "../.."},
    {"its dependency `std` comes from ../../lib", {"bin/start/main.zn" => "package start;\n"}, "", "", "../../lib"},
  }.each do |why, files, deps, locks, from|
    it "refuses a template when #{why}, and writes nothing" do
      with_tmp do |tmp|
        std = copy_std("bad-#{Random::Secure.hex(4)}")
        dir = File.join(STD_ROOT, Path[std].basename)
        FileUtils.rm_rf(File.join(dir, "templates"))
        write_template(dir, "start", files, deps, locks, from: from)
        git("add", "-A", dir: dir)
        git("commit", "-q", "-m", "bad template", dir: dir)
        git("tag", "v0.11", dir: dir)
        expect_raises(Zane::UserError, why) { new_project([(tmp / "app").to_s], url: std) }
        File.exists?(tmp / "app").should be_false
      end
    end
  end

  it "refuses a template that does not depend on its own repository" do
    with_tmp do |tmp|
      std = copy_std("alone-#{Random::Secure.hex(4)}")
      dir = File.join(STD_ROOT, Path[std].basename)
      manifest = File.join(dir, "templates", "app", "zane.coda")
      File.write(manifest, File.read(manifest).sub("../..", "source"))
      git("commit", "-q", "-a", "-m", "alone", dir: dir)
      git("tag", "v0.11", dir: dir)
      expect_raises(Zane::UserError, "it does not depend on its own repository") do
        new_project([(tmp / "app").to_s, "--template", "app"], url: std)
      end
      File.exists?(tmp / "app").should be_false
    end
  end

  it "keeps a subpackage that has the name of the template's program" do
    with_tmp do |tmp|
      std = copy_std("nested-#{Random::Secure.hex(4)}")
      dir = File.join(STD_ROOT, Path[std].basename)
      helpers = Path[dir] / "templates" / "app" / "lib" / "helpers"
      Dir.mkdir_p(helpers / "app")
      File.write(helpers / "helpers.zn", "package helpers;\n\nimport app;\n\nInt f() => app$x();\n")
      File.write(helpers / "app" / "app.zn", "package app;\n")
      git("add", "-A", dir: dir)
      git("commit", "-q", "-m", "nested", dir: dir)
      git("tag", "v0.11", dir: dir)
      new_project([(tmp / "demo").to_s, "--template", "app", "--no-git"], url: std)
      File.read(tmp / "demo" / "bin" / "demo" / "main.zn").should start_with "package demo;"
      File.read(tmp / "demo" / "lib" / "helpers" / "helpers.zn").should eq File.read(helpers / "helpers.zn")
      File.read(tmp / "demo" / "lib" / "helpers" / "app" / "app.zn").should eq "package app;\n"
    end
  end

  {% unless flag?(:win32) %}
    it "writes nothing through a symbolic link in the directory" do
      with_tmp do |tmp|
        root, outside = tmp / "app", tmp / "outside"
        Dir.mkdir_p(root)
        File.symlink(outside, root / "README.md")
        new_project([root.to_s, "--template", "app", "--no-git"]).should contain "The template also has README.md"
        File.exists?(outside).should be_false
      end
    end

    it "refuses a directory whose .gitignore is a symbolic link" do
      with_tmp do |tmp|
        root, outside = tmp / "app", tmp / "outside"
        Dir.mkdir_p(root)
        File.write(outside, "mine\n")
        File.symlink(outside, root / ".gitignore")
        expect_raises(Zane::UserError, "is a symbolic link") { new_project([root.to_s, "--template", "app"]) }
        File.read(outside).should eq "mine\n"
        Dir.children(root).should eq [".gitignore"]
      end
    end

    it "refuses a template with a symbolic link, and writes nothing" do
      with_tmp do |tmp|
        std = copy_std("link-#{Random::Secure.hex(4)}")
        dir = File.join(STD_ROOT, Path[std].basename)
        File.symlink("/etc/passwd", File.join(dir, "templates", "app", "secrets"))
        git("add", "-A", dir: dir)
        git("commit", "-q", "-m", "link", dir: dir)
        git("tag", "v0.11", dir: dir)
        expect_raises(Zane::UserError, "secrets is not a file or a directory") do
          new_project([(tmp / "app").to_s, "--template", "app"], url: std)
        end
        File.exists?(tmp / "app").should be_false
      end
    end
  {% end %}

  it "links the release's prebuilt objects when it publishes them for this machine" do
    with_tmp do |tmp|
      { {Zane::Target::HOST, "release"}, {"riscv64-linux-gnu", "source"} }.each do |target, from|
        std = copy_std("built-#{Random::Secure.hex(4)}")
        dir = File.join(STD_ROOT, Path[std].basename)
        File.write(File.join(dir, "zane-artifacts.coda"),
          "artifacts [\n    target url sha256\n    #{target} https://example.com/a.tar.gz #{"a" * 64}\n]\n")
        git("add", "-A", dir: dir)
        git("commit", "-q", "-m", "artifacts", dir: dir)
        git("tag", "v0.11", dir: dir)
        new_project([(tmp / from).to_s, "--template", "app", "--no-git"], url: std)
        read_coda(tmp / from / "zane.coda")["deps"].should eq({"columns" => ["version", "from"], "rows" => {"std" => {"version" => "v0.11", "from" => from}}})
      end
    end
  end

  it "gives a program the name of one of the template's library packages, but not of another program" do
    with_tmp do |tmp|
      std = copy_std("two-#{Random::Secure.hex(4)}")
      dir = File.join(STD_ROOT, Path[std].basename)
      {"lib/engine/engine.zn" => "package engine;\n", "bin/tool/main.zn" => "package tool;\n"}.each do |path, text|
        file = File.join(dir, "templates", "app", path)
        Dir.mkdir_p(File.dirname(file))
        File.write(file, text)
      end
      File.write(File.join(dir, "templates", "app", "bin", "app", "main.zn"), "package app;\n\nimport engine;\n")
      git("add", "-A", dir: dir)
      git("commit", "-q", "-m", "more packages", dir: dir)
      git("tag", "v0.11", dir: dir)
      new_project([(tmp / "engine").to_s, "--template", "app", "--no-git"], url: std)
      File.read(tmp / "engine" / "bin" / "engine" / "main.zn").should eq "package engine;\n\nimport engine;\n"
      File.read(tmp / "engine" / "lib" / "engine" / "engine.zn").should eq "package engine;\n"
      expect_raises(Zane::UserError, "already has a package bin/tool/") do
        new_project([(tmp / "tool").to_s, "--template", "app"], url: std)
      end
      File.exists?(tmp / "tool").should be_false
    end
  end

  it "renames both packages of a template that has a program and a library package of its name" do
    with_tmp do |tmp|
      std = copy_std("both-#{Random::Secure.hex(4)}")
      dir = File.join(STD_ROOT, Path[std].basename)
      Dir.mkdir_p(File.join(dir, "templates", "app", "lib", "app"))
      File.write(File.join(dir, "templates", "app", "lib", "app", "app.zn"), "package app;\n")
      File.write(File.join(dir, "templates", "app", "bin", "app", "main.zn"), "package app;\n\nimport app;\n\nInt four() => app$four();\n")
      git("add", "-A", dir: dir)
      git("commit", "-q", "-m", "both packages", dir: dir)
      git("tag", "v0.11", dir: dir)
      new_project([(tmp / "sketch").to_s, "--template", "app", "--no-git"], url: std)
      File.read(tmp / "sketch" / "bin" / "sketch" / "main.zn").should eq "package sketch;\n\nimport sketch;\n\nInt four() => sketch$four();\n"
      File.read(tmp / "sketch" / "lib" / "sketch" / "sketch.zn").should eq "package sketch;\n"
    end
  end
end

describe Zane::Commands::SelfCommand do
  around_each do |example|
    with_std_registry { example.run }
  end

  it "puts the newest std in the package cache with install-std" do
    with_tmp do |tmp|
      output = IO::Memory.new
      packages = tmp / "packages"
      Zane::Commands::SelfCommand.new(["install-std"], output, IO::Memory.new, STD, packages).run.should eq 0
      output.to_s.should contain "std v0.10 is in the package cache"
      Zane::PackageRelease.cached(Zane::PackageUrl.parse(STD), packages: packages).try(&.commit).should eq STD_V010
    end
  end

  it "refuses arguments after install-std" do
    expect_raises(Zane::UserError, "usage: zane self update") do
      Zane::Commands::SelfCommand.new(["install-std", "v0.1"], IO::Memory.new, IO::Memory.new).run
    end
  end
end

Spec.after_suite do
  FileUtils.rm_rf(COMPILER)
  FileUtils.rm_rf(STD_ROOT)
  FileUtils.rm_rf(PACKAGES)
end
