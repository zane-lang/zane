require "json"
require "./spec_helper"

# The fake compiler, built once for every example.
FAKE_ZANEC = begin
  path = File.join(Dir.tempdir, "zane-spec-zanec-#{Process.pid}#{{{ flag?(:win32) ? ".exe" : "" }}}")
  status = Process.run("crystal", ["build", "spec/support/fake_zanec.cr", "-o", path], error: Process::Redirect::Inherit)
  raise "cannot build the fake compiler" unless status.success?
  path
end

# The zane under test, built once, for a command that must run as its own
# process, as `zane lsp` does to name itself to the server. The path starts
# from the temporary directory's real path, since the executable path a
# process reports has its symbolic links resolved (on macOS, `/var` links to
# `/private/var`).
ZANE_BINARY = begin
  path = File.join(File.realpath(Dir.tempdir), "zane-spec-zane-#{Process.pid}#{{{ flag?(:win32) ? ".exe" : "" }}}")
  status = Process.run("crystal", ["build", "src/zane.cr", "-o", path], error: Process::Redirect::Inherit)
  raise "cannot build zane" unless status.success?
  path
end

# The variables a project example sets, restored after it.
# An error stream whose every write fails, as an editor's does once it has
# closed its end.
class BrokenIO < IO
  def read(slice : Bytes) : Int32
    0
  end

  def write(slice : Bytes) : Nil
    raise IO::Error.new("the editor closed its error stream")
  end
end

PROJECT_ENV = %w(ZANE_COMPILER FAKE_NO_LSP FAKE_LSP_LOG_BYTES FAKE_ZANEC_LOG FAKE_ZANEC_STATUS FAKE_PROGRAM_STATUS FAKE_PROGRAM_TIER FAKE_TIER_HANG FAKE_WRITE_BACKS FAKE_ROOT_KIND FAKE_NO_LINK_AFTER FAKE_WARNING FAKE_REACHED FAKE_NO_ARGUMENTS_FILE FAKE_NO_PROGRAM PATH WSLENV)

# Where tier 1 of a program built into *path* goes (Commands::ProjectCommand#tier_library).
TIER = {{ flag?(:win32) ? ".dll" : flag?(:darwin) ? ".dylib" : ".so" }}

EXE = {{ flag?(:win32) ? ".exe" : "" }}

# A target other than the host whose programs and libraries are named as the
# host can start and load them. Windows starts only a file named `.exe`.
OTHER_TARGET = {{ flag?(:win32) ? "x86_64-windows-msvc" : "riscv64-linux-gnu" }}

# A project of one program, bin/demo/, unless *files* lays out others: each
# a path from the root and what the file holds.
private def with_project(files = {"bin/demo/main.zn" => "package demo;\n"}, deps = "", fields = "", &)
  root = Path[File.join(Dir.tempdir, "zane-spec-#{Random::Secure.hex(6)}")]
  Dir.mkdir_p(root)
  File.write(root / "zane.coda", <<-CODA)
    zane-version v0.1
    version-pattern v*.+.++
    #{fields}

    deps [
        key version from
    #{deps}]
    CODA
  File.write(root / "zane-lock.coda", <<-CODA)
    zane-commit 0123456789abcdef0123456789abcdef01234567

    resolutions [
        key url commit
    ]
    CODA
  files.each do |path, text|
    Dir.mkdir_p((root / path).parent)
    File.write(root / path, text)
  end
  log = root / "zanec.log"
  saved = PROJECT_ENV.to_h { |v| {v, ENV[v]?} }
  ENV["ZANE_COMPILER"] = FAKE_ZANEC
  ENV["FAKE_ZANEC_LOG"] = log.to_s
  begin
    yield root, log
  ensure
    saved.each { |v, value| value ? (ENV[v] = value) : ENV.delete(v) }
    FileUtils.rm_rf(root)
  end
end

# A project with library packages, a subpackage, a program and two test
# packages, one nested.
LAYOUT = {
  "lib/math/math.zn"         => "package math;\n",
  "lib/gui/gui.zn"           => "package gui;\n",
  "lib/gui/opengl/opengl.zn" => "package opengl;\n",
  "lib/_shaders/shaders.zn"  => "package _shaders;\n",
  "bin/viewer/main.zn"       => "package viewer;\n",
  "test/math/main.zn"        => "package test;\n",
  "test/gui/opengl/main.zn"  => "package test;\n",
}

# The flags every build of LAYOUT gives its library packages.
private def library_flags(root : Path) : String
  "--package _shaders=#{root / "lib" / "_shaders"} --package gui=#{root / "lib" / "gui"} " \
  "--package gui.opengl=#{root / "lib" / "gui" / "opengl"} --package math=#{root / "lib" / "math"} " \
  "--import _shaders:gui=gui --import _shaders:math=math " \
  "--import gui:_shaders=_shaders --import gui:math=math --import gui:opengl=gui.opengl " \
  "--import gui.opengl:_shaders=_shaders --import gui.opengl:math=math " \
  "--import math:_shaders=_shaders --import math:gui=gui"
end

# Runs *command* from *dir*, returning its status, output and errors.
private def zane(command, args : Array(String), dir : Path)
  output, error = IO::Memory.new, IO::Memory.new
  status = command.new(args, output, error, dir, Zane::Home.toolchains).run
  {status, output.to_s, error.to_s}
end

# Runs the block as on a system that runs no command longer than *limit*.
private def with_command_limit(limit : Int32, & : -> T) : T forall T
  before = Zane::Compiler.command_limit
  Zane::Compiler.command_limit = limit
  yield
ensure
  Zane::Compiler.command_limit = before
end

private def logged(log : Path) : Array(String)
  File.exists?(log) ? File.read_lines(log) : [] of String
end

# The builds logged but each tier-1 build, which runs beside the rest and
# may be stopped before it logs anything.
private def built(log : Path) : Array(String)
  logged(log).reject(&.starts_with?("--tier-up "))
end

describe Zane::Workspace do
  it "finds the project from a directory inside it" do
    with_project do |root|
      ws = Zane::Workspace.find(root / "bin" / "demo")
      ws.root.should eq root
      ws.zane_version.should eq "v0.1"
    end
  end

  it "says where to start when there is no project" do
    expect_raises(Zane::UserError, "no zane.coda in this directory or any above it") do
      Zane::Workspace.find(Path[Dir.tempdir] / "zane-spec-nowhere-#{Random::Secure.hex(4)}")
    end
  end

  it "refuses a dependency the lock file has no row for" do
    with_project(deps: "    core v1.0 release\n") do |root|
      expect_raises(Zane::UserError, "zane-lock.coda has no row for `core`") { Zane::Workspace.find(root) }
    end
  end

  it "finds the lines that name a shelf of a dependency, in every package" do
    with_project(LAYOUT.merge({"bin/viewer/main.zn" => "package viewer;\nimport std.math$double;\nimport stdExtra.math;\nimport std;\nexport std.audio;\n",
                               "test/math/main.zn"  => "package test;\n  import std.gui as g;\n"})) do |root|
      Zane::Workspace.find(root).importers("std").should eq [{"bin/viewer/main.zn", 2}, {"bin/viewer/main.zn", 5}, {"test/math/main.zn", 2}]
    end
  end
end

describe Zane::Layout do
  it "reads the library packages, their subpackages, the programs and the test packages" do
    with_project(LAYOUT) do |root|
      layout = Zane::Layout.new(root)
      layout.libs.map(&.path).should eq ["_shaders", "gui", "gui.opengl", "math"]
      layout.public_libs.map(&.name).should eq ["gui", "math"]
      layout.programs.map(&.name).should eq ["viewer"]
      layout.tests.map(&.label).should eq ["gui/opengl", "math"]
      opengl = layout.lib?("gui.opengl").not_nil!
      {opengl.name, opengl.parent, opengl.top, opengl.top?}.should eq({"opengl", "gui", "gui", false})
    end
  end

  it "gives each package the import paths of packages.md §4.3" do
    with_project(LAYOUT) do |root|
      layout = Zane::Layout.new(root)
      keys = ->(path : String) { layout.imports(layout.lib?(path).not_nil!).map { |k, l| "#{k}=#{l.path}" } }
      keys.call("gui").should eq ["_shaders=_shaders", "math=math", "opengl=gui.opengl"]
      keys.call("gui.opengl").should eq ["_shaders=_shaders", "math=math"]
      keys.call("math").should eq ["_shaders=_shaders", "gui=gui"]
      layout.program_imports.map(&.first).should eq ["_shaders", "gui", "math"]
      layout.test_imports(layout.tests.first).map { |k, l| "#{k}=#{l.path}" }.should eq [
        "_shaders=_shaders", "gui=gui", "math=math", "opengl=gui.opengl",
      ]
    end
  end

  it "holds the layout to the rules of packages.md §2 and §7" do
    {
      {"lib/stray.zn" => ""} => "is directly in lib/",
      {"bin/demo/main.zn" => "", "bin/demo/part/x.zn" => ""} => "is in a subdirectory of bin/demo/",
      {"lib/math/m.zn" => "", "test/math/opengl/main.zn" => ""} => "test/math/opengl/ tests no subpackage",
      {"lib/test/t.zn" => ""} => "lib/test/ cannot be a library package",
      {"lib/math/m.zn" => "", "lib/gui/g.zn" => "", "lib/gui/math/x.zn" => ""} => "a subpackage's name differs",
      {"lib/gui/g.zn" => "", "lib/gui/_x/x.zn" => ""} => "only a top-level library package's name may start with `_`",
      {"lib/gui/g.zn" => "", "lib/gui/widgets/button/b.zn" => ""} => "has no package above it",
      {"lib/My-Lib/m.zn" => ""} => "is not a package name",
      {"lib/math/README" => ""} => "holds no .zn files",
      {"README" => ""} => "has no packages",
    }.each do |files, message|
      with_project(files) do |root|
        expect_raises(Zane::UserError, message) { Zane::Layout.new(root) }
      end
    end
  end

  {% unless flag?(:win32) %}
    it "does not follow a symbolic link that loops back into lib/" do
      with_project({"lib/math/m.zn" => ""}) do |root|
        File.symlink(root / "lib", root / "lib" / "math" / "back")
        Zane::Layout.new(root).libs.map(&.path).should eq ["math"]
      end
    end
  {% end %}
end

describe Zane::Compiler do
  it "takes ZANE_COMPILER first" do
    with_project do
      Zane::Compiler.locate("v0.1").path.should eq FAKE_ZANEC
    end
  end

  it "takes the toolchain installed for the project's version, then PATH" do
    home = Path[File.join(Dir.tempdir, "zane-spec-toolchains-#{Random::Secure.hex(4)}")]
    path, compiler = ENV["PATH"]?, ENV["ZANE_COMPILER"]?
    begin
      ENV.delete("ZANE_COMPILER")
      ENV["PATH"] = home.to_s
      expect_raises(Zane::UserError, "the compiler v0.1, which is not installed, and no zanec is on PATH") do
        Zane::Compiler.locate("v0.1", home)
      end
      Dir.mkdir_p(home / "v0.1" / "bin")
      File.copy(FAKE_ZANEC, home / "v0.1" / "bin" / Zane::Compiler::EXECUTABLE)
      File.write(home / "v0.1" / Zane::CompilerRelease::RECORD, "url https://example.com/other\ncommit c\n")
      expect_raises(Zane::UserError, "no zanec is on PATH") { Zane::Compiler.locate("v0.1", home) }
      File.write(home / "v0.1" / Zane::CompilerRelease::RECORD, "url #{Zane::CompilerRelease::URL}\ncommit c\n")
      Zane::Compiler.locate("v0.1", home).path.should eq (home / "v0.1" / "bin" / Zane::Compiler::EXECUTABLE).to_s
    ensure
      path ? (ENV["PATH"] = path) : ENV.delete("PATH")
      compiler ? (ENV["ZANE_COMPILER"] = compiler) : ENV.delete("ZANE_COMPILER")
      FileUtils.rm_rf(home)
    end
  end

  it "runs a command longer than Windows allows" do
    with_project do |root, log|
      args = ["--check", "--root", "--package", "demo=#{root / "bin" / "demo"}"]
      1000.times { |i| args.push("--import", "demo:library.package#{i}=v1.0%0123456789abcdef%package#{i}") }
      error = IO::Memory.new
      Zane::Compiler.new(FAKE_ZANEC).run(args, error, error).should eq 0
      error.to_s.should eq ""
      logged(log).last.should eq args.join(" ")
      logged(log).first.should eq "@FILE" if {{ flag?(:win32) }}
    end
  end

  it "gives the compiler each argument of a file as it is, and removes the file" do
    with_project do |root, log|
      before = Dir.glob(Path[Dir.tempdir].to_posix / "zane-arguments*")
      args = ["--check", "--package", "demo=#{root / "bin" / "demo"}", "--build-argument", "@two \"words\"\nand é", "--build-argument", ""]
      with_command_limit(1) { Zane::Compiler.new(FAKE_ZANEC).run(args, IO::Memory.new, IO::Memory.new).should eq 0 }
      File.read(log).should eq "@FILE\n#{args.join(" ")}\n"
      (Dir.glob(Path[Dir.tempdir].to_posix / "zane-arguments*") - before).should be_empty
    end
  end

  it "refuses a command that is too long for a compiler that reads none from a file" do
    with_project do |root, log|
      ENV["FAKE_NO_ARGUMENTS_FILE"] = "1"
      with_command_limit(1) do
        expect_raises(Zane::UserError, "is too old to read one from a file; `zane toolchain update` moves the project") do
          zane(Zane::Commands::Check, [] of String, root)
        end
      end
      logged(log).should be_empty
    end
  end

  it "outside any project, takes the newest toolchain installed, then PATH" do
    home = Path[File.join(Dir.tempdir, "zane-spec-toolchains-#{Random::Secure.hex(4)}")]
    path, compiler = ENV["PATH"]?, ENV["ZANE_COMPILER"]?
    begin
      ENV.delete("ZANE_COMPILER")
      ENV["PATH"] = home.to_s
      expect_raises(Zane::UserError, "no compiler is installed and no zanec is on PATH") do
        Zane::Compiler.locate_newest(home)
      end
      %w(v0.9 v0.12 v0.10).each do |tag|
        Dir.mkdir_p(home / tag / "bin")
        File.copy(FAKE_ZANEC, home / tag / "bin" / Zane::Compiler::EXECUTABLE)
        File.write(home / tag / Zane::CompilerRelease::RECORD, "url #{Zane::CompilerRelease::URL}\ncommit c\n")
      end
      Zane::Compiler.locate_newest(home).path.should eq (home / "v0.12" / "bin" / Zane::Compiler::EXECUTABLE).to_s
    ensure
      path ? (ENV["PATH"] = path) : ENV.delete("PATH")
      compiler ? (ENV["ZANE_COMPILER"] = compiler) : ENV.delete("ZANE_COMPILER")
      FileUtils.rm_rf(home)
    end
  end
end

describe Zane::Commands do
  it "reports a compiler that cannot be started" do
    with_project do |root|
      ENV["ZANE_COMPILER"] = (root / "zane.coda").to_s
      expect_raises(Zane::UserError, "cannot run #{root / "zane.coda"}") do
        zane(Zane::Commands::Check, [] of String, root)
      end
    end
  end

  it "checks the library packages, then each program, then each test package, each the root of its own build" do
    with_project(LAYOUT) do |root, log|
      zane(Zane::Commands::Check, [] of String, root / "lib").should eq({0, "", ""})
      libs = library_flags(root)
      logged(log).should eq [
        "--check --no-root #{libs}",
        "--check --root --package viewer=#{root / "bin" / "viewer"} #{libs} " \
        "--import viewer:_shaders=_shaders --import viewer:gui=gui --import viewer:math=math",
        "--check --root --package test=#{root / "test" / "gui" / "opengl"} #{libs} " \
        "--import test:_shaders=_shaders --import test:gui=gui --import test:math=math --import test:opengl=gui.opengl",
        "--check --root --package test=#{root / "test" / "math"} #{libs} " \
        "--import test:_shaders=_shaders --import test:gui=gui --import test:math=math",
      ]
    end
  end

  it "lets a program share its name with a top-level library package, and import it" do
    files = {"lib/math/math.zn" => "package math;\n", "bin/math/main.zn" => "package math;\n\nimport math;\n", "bin/demo/main.zn" => "package demo;\n"}
    with_project(files) do |root, log|
      zane(Zane::Commands::Check, [] of String, root).should eq({0, "", ""})
      library = "--package math=#{root / "lib" / "math"}"
      logged(log).should eq [
        "--check --no-root #{library} --import math:math=math",
        "--check --root --package demo=#{root / "bin" / "demo"} #{library} --import demo:math=math",
        "--check --root --package bin.math=#{root / "bin" / "math"} #{library} --import bin.math:math=math",
      ]
    end
  end

  it "gives a build whose packages import nothing its first package's own name, so it is held to its imports" do
    with_project do |root, log|
      zane(Zane::Commands::Check, [] of String, root).should eq({0, "", ""})
      logged(log).should eq ["--check --root --package demo=#{root / "bin" / "demo"} --import demo:demo=demo"]
    end
  end

  it "writes the C sources' compilation database at the root, each source once, and zane_ffi.h to zane's home" do
    files = {"lib/fs/fs.zn" => "package fs;\n", "lib/fs/fs.c" => "int f(void);\n", "bin/demo/main.zn" => "package demo;\n"}
    with_project(files) do |root, log|
      ffi = root / "ffi"
      Dir.mkdir_p(ffi)
      File.write(ffi / "zane_ffi.h", "the header\n")
      ENV["FAKE_FFI_DIR"] = ffi.to_s
      begin
        zane(Zane::Commands::Check, [] of String, root).should eq({0, "", ""})
      ensure
        ENV.delete("FAKE_FFI_DIR")
      end
      database = JSON.parse(File.read(root / "compile_commands.json")).as_a
      database.map(&.["file"].as_s).should eq [(root / "lib" / "fs" / "fs.c").to_s]
      File.read(Zane::Home.dir / "include" / "zane_ffi.h").should eq "the header\n"
      logged(log).map(&.split.first).should eq ["--compile-commands", "--compile-commands", "--check", "--check"]
    end
  end

  it "writes no compilation database for a project without C" do
    with_project do |root, log|
      zane(Zane::Commands::Check, [] of String, root).should eq({0, "", ""})
      File.exists?(root / "compile_commands.json").should be_false
    end
  end

  it "lists the builds check checks, as JSON, without running the compiler" do
    with_project(LAYOUT) do |root, log|
      status, output, error = zane(Zane::Commands::Builds, [] of String, root)
      {status, error}.should eq({0, ""})
      builds = JSON.parse(output)["builds"].as_a
      builds.map(&.["label"].as_s).should eq ["the library packages", "bin/viewer/", "test/gui/opengl/", "test/math/"]
      builds.map(&.["flags"].as_a.map(&.as_s).join(" ")).first.should eq "--no-root #{library_flags(root)}"
      logged(log).should be_empty
    end
  end

  it "runs the project's compiler as the language server, naming this zane to it" do
    with_project do |root, log|
      input = IO::Memory.new("Content-Length: 2\r\n\r\n{}")
      output, error = IO::Memory.new, IO::Memory.new
      status = Process.run(ZANE_BINARY, ["lsp"], chdir: root.to_s, input: input, output: output, error: error).exit_code
      status.should eq 0
      output.to_s.should eq "Content-Length: 2\r\n\r\n{}"
      error.to_s.should contain "log: started\n"
      logged(log).should eq ["--lsp --zane #{ZANE_BINARY}"]
    end
  end

  it "keeps reading the server's log after the editor's error stream fails" do
    with_project do |root|
      # More than a pipe holds, so a server whose log nobody read would block.
      ENV["FAKE_LSP_LOG_BYTES"] = "1000000"
      Zane::Commands::Lsp.new([] of String, BrokenIO.new, root, Zane::Home.toolchains).run.should eq 0
    end
  end

  it "reports a project's broken manifest rather than serving it with another compiler" do
    with_project do |root|
      File.write(root / "zane.coda", "version-pattern v*.+.++\n")
      expect_raises(Zane::UserError, "has no `zane-version` field") do
        Zane::Commands::Lsp.new([] of String, IO::Memory.new, root / "bin", Zane::Home.toolchains).compiler
      end
    end
  end

  it "reports a compiler that has no language server" do
    with_project do |root|
      ENV["FAKE_NO_LSP"] = "1"
      expect_raises(Zane::UserError, "the compiler at #{FAKE_ZANEC} has no language server") do
        Zane::Commands::Lsp.new([] of String, IO::Memory.new, root, Zane::Home.toolchains).run
      end
    end
  end

  it "passes on the compiler's failure, and checks nothing after it" do
    with_project(LAYOUT) do |root, log|
      ENV["FAKE_ZANEC_STATUS"] = "1"
      status, _, error = zane(Zane::Commands::Check, [] of String, root)
      status.should eq 1
      error.should eq "fake compiler error\n"
      logged(log).size.should eq 1
    end
  end

  it "builds into out/host by default, and for a target into out/<target>" do
    with_project do |root, log|
      host = root / "out" / "host" / "demo#{EXE}"
      zane(Zane::Commands::Build, [] of String, root)[0].should eq 0
      File.exists?(host).should be_true
      zane(Zane::Commands::Build, ["--target", "aarch64-unknown-linux-gnu"], root)[0].should eq 0
      zane(Zane::Commands::Build, ["--target", "x86_64-pc-windows-msvc"], root)[0].should eq 0
      flags = "--root --package demo=#{root / "bin" / "demo"} --import demo:demo=demo"
      logged(log).should eq [
        "--build #{host} --optimize #{flags}",
        "--build #{root / "out" / "aarch64-unknown-linux-gnu" / "demo"} --target aarch64-unknown-linux-gnu --optimize #{flags}",
        "--build #{root / "out" / "x86_64-pc-windows-msvc" / "demo.exe"} --target x86_64-pc-windows-msvc --optimize #{flags}",
      ]
    end
  end

  it "builds every program, or the one named, and -o only for one" do
    files = {"bin/demo/main.zn" => "package demo;\n", "bin/tool/main.zn" => "package tool;\n"}
    with_project(files) do |root, log|
      status, output, _ = zane(Zane::Commands::Build, [] of String, root)
      status.should eq 0
      output.lines.size.should eq 2
      File.exists?(root / "out" / "host" / "tool#{EXE}").should be_true
      expect_raises(Zane::UserError, "-o names one file, and the project has 2 programs") do
        zane(Zane::Commands::Build, ["-o", (root / "x").to_s], root)
      end
      zane(Zane::Commands::Build, ["tool", "-o", (root / "elsewhere" / "prog").to_s], root)[0].should eq 0
      logged(log).last.should start_with "--build #{root / "elsewhere" / "prog"} --optimize --root --package tool="
      expect_raises(Zane::UserError, "bin/nope/ is no program; the programs are demo, tool") do
        zane(Zane::Commands::Build, ["nope"], root)
      end
    end
  end

  it "builds a package without `main` into a dynamic library, and runs none" do
    files = {"bin/app/main.zn" => "package app;\n\nUnit main() {}\n", "bin/plug/plug.zn" => "package plug;\n\nexport tool[app$App];\n"}
    with_project(files) do |root, log|
      ENV["FAKE_ROOT_KIND"] = "1"
      status, output, _ = zane(Zane::Commands::Build, [] of String, root)
      status.should eq 0
      output.should contain "plug#{TIER}"
      File.read(root / "out" / "host" / "plug#{TIER}").should eq "library"
      app, plug = logged(log)
      app.should start_with "--build #{root / "out" / "host" / "app#{EXE}"} --optimize --root --package app="
      plug.should start_with "--library #{root / "out" / "host" / "plug#{TIER}"} --optimize --root --package plug="
      {"x86_64-windows-gnu" => "plug.dll", "aarch64-macos" => "plug.dylib", "x86_64-linux-gnu" => "plug.so"}.each do |target, name|
        zane(Zane::Commands::Build, ["plug", "--target", target], root)[0].should eq 0
        logged(log).last.should start_with "--library #{root / "out" / target / name} --target #{target} "
      end
      zane(Zane::Commands::Build, ["plug", "-o", (root / "plug.clap").to_s], root)[0].should eq 0
      logged(log).last.should start_with "--library #{root / "plug.clap"} "
      # The project's one program is what `run` runs, and a plugin is none.
      status, output, _ = zane(Zane::Commands::Run, [] of String, root)
      status.should eq 0
      output.should contain "program ran with []"
      expect_raises(Zane::UserError, "bin/plug/ is a plugin package, which has no `main` to run; `zane build` makes the dynamic library a host loads") do
        zane(Zane::Commands::Run, ["plug"], root)
      end
    end
  end

  it "builds a package for the one target it runs on, and names a library as its packages do" do
    files = {
      "lib/page/page.zn"        => "package page;\n",
      "lib/page/package.coda"   => "targets [\n    wasm32\n]\n",
      "lib/format/format.zn"    => "package format;\n",
      "lib/format/package.coda" => "package [\n    setting value target\n    extension fmt *\n]\n",
      "bin/web/web.zn"          => "package web;\n\nimport page;\n",
      "bin/synth/synth.zn"      => "package synth;\n\nimport format;\n",
    }
    with_project(files) do |root, log|
      ENV["FAKE_ROOT_KIND"] = "1"
      ENV["FAKE_REACHED"] = "1"
      runs = -> { logged(log).reject(&.starts_with?(/--(reached|compile-commands)/)) }
      zane(Zane::Commands::Build, [] of String, root)[0].should eq 0
      synth, web = runs.call
      synth.should start_with "--library #{root / "out" / "host" / "synth.fmt"} --optimize "
      web.should start_with "--library #{root / "out" / "wasm32" / "web.wasm"} --target wasm32 --optimize "
      # The compiler refuses a target given that the packages do not run on.
      zane(Zane::Commands::Build, ["web", "--target", "riscv64-linux-gnu"], root)[0].should eq 0
      runs.call.last.should contain "--target riscv64-linux-gnu"

      File.delete(log)
      zane(Zane::Commands::Check, [] of String, root)[0].should eq 0
      format, synth, web, page = runs.call
      format.should contain "--package format="
      format.should_not contain "--package page="
      synth.should_not contain "--target"
      web.should start_with "--check --target wasm32 --root "
      page.should start_with "--check --target wasm32 --no-root --package page="

      builds = JSON.parse(zane(Zane::Commands::Builds, [] of String, root)[1])["builds"].as_a
      builds.map(&.["label"].as_s).should eq ["the library packages", "bin/synth/", "bin/web/", "lib/page for wasm32"]
      flags = builds.map(&.["flags"].as_a.map(&.as_s).join(" "))
      flags[1].should_not contain "page="
      flags[2].should start_with "--target wasm32 --root "
      flags[2].should contain "format="

      _, output, _ = zane(Zane::Commands::Inspect, ["cgt", "web"], root)
      runs.call.last.should start_with "--cgt --target wasm32 "
    end
  end

  it "names the check of each library package for another target after the package it starts from" do
    wasm = "targets [\n    wasm32\n]\n"
    files = {
      "lib/base/base.zn"      => "package base;\n",
      "lib/base/package.coda" => wasm,
      "lib/page/page.zn"      => "package page;\n\nimport base;\n",
      "lib/page/package.coda" => wasm,
    }
    with_project(files) do |root, _|
      ENV["FAKE_REACHED"] = "1"
      builds = JSON.parse(zane(Zane::Commands::Builds, [] of String, root)[1])["builds"].as_a
      builds.map(&.["label"].as_s).should eq ["lib/base for wasm32", "lib/page for wasm32"]
    end
  end

  it "leaves a library package that runs on other systems alone out of a check, and says so" do
    files = {
      "lib/geo/geo.zn"         => "package geo;\n",
      "lib/other/other.zn"     => "package other;\n",
      "lib/other/package.coda" => "targets [\n    *-plan9-*\n]\n",
    }
    with_project(files) do |root, log|
      status, _, error = zane(Zane::Commands::Check, [] of String, root)
      {status, error}.should eq({0, "zane: note: `other` does not run on this machine, so it is not checked\n"})
      logged(log).join.should_not contain "other"
    end
  end

  it "builds every package of bin/ as a program with a compiler that has no --root-kind" do
    with_project({"bin/plug/plug.zn" => "package plug;\n"}) do |root, log|
      zane(Zane::Commands::Build, [] of String, root)[0].should eq 0
      logged(log).last.should start_with "--build #{root / "out" / "host" / "plug#{EXE}"} "
    end
  end

  it "passes the manifest's region sizes to each program's and test package's build, and only those it gives" do
    files = {"lib/math/math.zn" => "package math;\n", "bin/demo/main.zn" => "package demo;\n", "test/math/main.zn" => "package test;\n"}
    with_project(files, fields: "fixed-region 1GiB\nspawned-fixed-region 16MiB") do |root, log|
      zane(Zane::Commands::Build, [] of String, root)[0].should eq 0
      zane(Zane::Commands::Test, [] of String, root)[0].should eq 0
      regions = "--root --fixed-region 1073741824 --spawned-fixed-region 16777216 --package"
      build, test = built(log)
      build.should start_with "--build #{root / "out" / "host" / "demo#{EXE}"} "
      build.should contain regions
      test.should start_with "--build #{root / "out" / "test"}"
      test.should contain regions
    end
    with_project(files, fields: "spawned-fixed-region 2MiB") do |root, log|
      zane(Zane::Commands::Build, [] of String, root)[0].should eq 0
      logged(log).first.should contain "--root --spawned-fixed-region 2097152 --package demo="
    end
  end

  it "passes the build's arguments, in order, to every run of a program's or test package's build" do
    files = {"bin/demo/main.zn" => "package demo;\n", "test/math/main.zn" => "package test;\n"}
    with_project(files) do |root, log|
      given = ["--build-argument", "alpha", "--build-argument", "beta gamma"]
      passed = "--build-argument alpha --build-argument beta gamma --package"
      zane(Zane::Commands::Build, given, root)[0].should eq 0
      logged(log).last.should start_with "--build #{root / "out" / "host" / "demo#{EXE}"} --optimize --root #{passed} demo="
      File.delete(log)
      ENV["FAKE_PROGRAM_TIER"] = (root / "tier").to_s
      zane(Zane::Commands::Run, given + ["--", "x"], root)[0].should eq 0
      logged(log).size.should eq 2
      logged(log).each(&.should(contain "--root #{passed} demo="))
      File.delete(log)
      zane(Zane::Commands::Test, given, root)[0].should eq 0
      logged(log).size.should eq 2
      logged(log).each(&.should(contain "--root #{passed} test="))
      File.delete(log)
      zane(Zane::Commands::Inspect, ["cgt"] + given, root)[0].should eq 0
      logged(log).should eq ["--cgt --root #{passed} demo=#{root / "bin" / "demo"} --import demo:demo=demo"]
      expect_raises(Zane::UserError, "--optimize, --target and --build-argument apply to decls, tst, cgt, ll") do
        zane(Zane::Commands::Inspect, ["cst"] + given, root)
      end
      expect_raises(Zane::UserError, "unknown option --build-argument") do
        zane(Zane::Commands::Check, given, root)
      end
    end
  end

  it "refuses a region size that is not a positive whole number of MiB or GiB" do
    ["fixed-region", "spawned-fixed-region"].each do |field|
      ["256", "0MiB", "00MiB", "000GiB", "1.5GiB", "256mib", "99999999999999999999GiB"].each do |size|
        with_project(fields: "#{field} #{size}") do |root|
          expect_raises(Zane::UserError, "`#{field}` is `#{size}`; it is a positive whole number") do
            zane(Zane::Commands::Build, [] of String, root)
          end
        end
      end
    end
  end

  it "accepts leading zeros in positive region counts" do
    files = {"bin/demo/main.zn" => "package demo;\n", "test/demo/main.zn" => "package test;\n"}
    with_project(files, fields: "fixed-region 0001MiB\nspawned-fixed-region 0002GiB") do |root, log|
      zane(Zane::Commands::Build, [] of String, root)[0].should eq 0
      zane(Zane::Commands::Check, [] of String, root)[0].should eq 0
      zane(Zane::Commands::Test, [] of String, root)[0].should eq 0
      lines = built(log)
      lines.size.should eq 4
      build, test = lines.first, lines.last
      build.should start_with "--build #{root / "out" / "host" / "demo#{EXE}"} "
      lines[1].should start_with "--check "
      lines[2].should start_with "--check "
      test.should start_with "--build #{root / "out" / "test"}"
      [build, test].each do |line|
        line.should contain "--fixed-region 1048576 --spawned-fixed-region 2147483648 "
      end
    end
  end

  it "passes region sizes above 32GiB without a segmented-offset cap" do
    files = {"bin/demo/main.zn" => "package demo;\n", "test/demo/main.zn" => "package test;\n"}
    with_project(files, fields: "fixed-region 64GiB\nspawned-fixed-region 32769MiB") do |root, log|
      zane(Zane::Commands::Build, [] of String, root)[0].should eq 0
      zane(Zane::Commands::Test, [] of String, root)[0].should eq 0
      logged(log).each do |line|
        line.should contain "--fixed-region 68719476736 --spawned-fixed-region 34360786944 "
      end
    end
  end

  it "keeps the largest whole-unit byte counts representable by the manifest" do
    with_project(fields: "fixed-region 8589934591GiB\nspawned-fixed-region 8796093022207MiB") do |root|
      manifest = Zane::Manifest.load(root)
      manifest.fixed_region.should eq 9223372035781033984_i64
      manifest.spawned_fixed_region.should eq 9223372036853727232_i64
    end
  end

  it "checks byte-count overflow for either region field" do
    ["fixed-region", "spawned-fixed-region"].each do |field|
      ["8589934592GiB", "8796093022208MiB"].each do |size|
        with_project(fields: "#{field} #{size}") do |root|
          expect_raises(Zane::UserError, "`#{field}` is `#{size}`; it is too large to represent in bytes") do
            zane(Zane::Commands::Build, [] of String, root)
          end
        end
      end
    end
  end

  it "refuses to build a project with no program" do
    with_project({"lib/math/m.zn" => "package math;\n"}) do |root, log|
      expect_raises(Zane::UserError, "has no program to build") do
        zane(Zane::Commands::Build, [] of String, root)
      end
      logged(log).should be_empty
    end
  end

  it "runs the program, built in tiers into out/run, with the arguments after --" do
    with_project do |root, log|
      ENV["FAKE_PROGRAM_STATUS"] = "3"
      ENV["FAKE_PROGRAM_TIER"] = (root / "tier").to_s
      zane(Zane::Commands::Run, ["--", "a", "--b"], root).should eq({3, "program ran with [a, --b]\n", ""})
      program = root / "out" / "run" / "demo#{EXE}"
      library = root / "out" / "run" / "demo.tier1#{TIER}"
      flags = "--root --package demo=#{root / "bin" / "demo"} --import demo:demo=demo"
      logged(log).sort.should eq [
        "--build #{program} --tiered #{flags}",
        "--tier-up #{library} #{flags}",
      ]
      File.read(root / "tier").should eq library.to_s
    end
  end

  it "runs a program built for another target, both tiers, from a directory of its own" do
    with_project do |root, log|
      ENV["FAKE_PROGRAM_TIER"] = (root / "tier").to_s
      target = OTHER_TARGET
      library = "demo.tier1#{Zane::Target.library_extension(target)}"
      backdate(root)
      zane(Zane::Commands::Run, ["demo", "--target", target, "--", "a"], root).should eq({0, "program ran with [a]\n", ""})
      dir = root / "out" / "run" / target
      flags = "--target #{target} --root --package demo=#{root / "bin" / "demo"} --import demo:demo=demo"
      logged(log).sort.should eq [
        "--build #{dir / "demo#{EXE}"} --tiered #{flags}",
        "--tier-up #{dir / library} #{flags}",
      ]
      # Each target keeps its own program and record.
      File.delete(log)
      zane(Zane::Commands::Run, [] of String, root)[0].should eq 0
      built(log).should eq ["--build #{root / "out" / "run" / "demo#{EXE}"} --tiered --root --package demo=#{root / "bin" / "demo"} --import demo:demo=demo"]
      File.delete(log)
      zane(Zane::Commands::Run, ["--target", target], root)[0].should eq 0
      zane(Zane::Commands::Run, [] of String, root)[0].should eq 0
      logged(log).should be_empty
      # Tier 1 of an unchanged program is built for its target too.
      File.delete(dir / library)
      zane(Zane::Commands::Run, ["--target", target], root)[0].should eq 0
      logged(log).should eq ["--tier-up #{dir / library} #{flags}"]
    end
  end

  it "names a program and its tier 1 as the target does, and treats the host's own target as none" do
    with_project do |root, log|
      ENV["FAKE_PROGRAM_TIER"] = (root / "tier").to_s
      zane(Zane::Commands::Run, ["--target", "x86_64-windows-msvc"], root)[0].should eq 0
      File.read(root / "tier").should eq (root / "out" / "run" / "x86_64-windows-msvc" / "demo.tier1.dll").to_s
      built(log).first.should start_with "--build #{root / "out" / "run" / "x86_64-windows-msvc" / "demo.exe"} "
      File.delete(log)
      zane(Zane::Commands::Run, ["--target", "x86_64-windows-msvc", "--target", Zane::Target::HOST], root)[0].should eq 0
      built(log).first.should start_with "--build #{root / "out" / "run" / "demo#{EXE}"} --tiered --root "
    end
  end

  {% unless flag?(:win32) %}
    it "gives a Windows program started from WSL its tier 1, by the path Windows has for it" do
      with_project do |root, log|
        tools = root / "tools"
        Dir.mkdir_p(tools)
        # Like some versions of `wslpath`, it translates only what exists.
        File.write(tools / "wslpath", <<-'SH', perm: 0o755)
          #!/bin/sh
          [ "$1" = -w ] && [ -e "$2" ] || exit 1
          printf '\\\\wsl.localhost\\Distro%s\n' "$(printf %s "$2" | tr / '\\')"
          SH
        ENV["PATH"] = "#{tools}:#{ENV["PATH"]}"
        ENV["FAKE_PROGRAM_TIER"] = (root / "tier").to_s
        ENV["WSLENV"] = "GOPATH/l:ZANE_TIER_UP/p"
        run = ->(args : Array(String)) do
          zane(Zane::Commands::Run, args, root)[0].should eq 0
          File.read_lines(root / "tier")
        end
        target = "x86_64-windows-gnu"
        library = root / "out" / "run" / target / "demo.tier1.dll"
        windows = "\\\\wsl.localhost\\Distro#{library.to_s.tr("/", "\\")}"
        run.call(["--target", target]).should eq [windows, "GOPATH/l:ZANE_TIER_UP/w"]
        # A Linux program takes the path as it is.
        run.call([] of String).should eq [(root / "out" / "run" / "demo.tier1#{TIER}").to_s, "GOPATH/l:ZANE_TIER_UP/p"]
        # Without `wslpath`, as under Wine, so does a Windows program.
        File.write(tools / "wslpath", "#!/bin/sh\nexit 1\n", perm: 0o755)
        run.call(["--target", target]).first.should eq library.to_s
      end
    end
  {% end %}

  it "says why a program for another target may not start, and refuses what is no target" do
    with_project do |root, log|
      ENV["FAKE_NO_PROGRAM"] = "1"
      error = expect_raises(Zane::UserError, "`zane build --target riscv64-linux-gnu` builds it to run on another") do
        zane(Zane::Commands::Run, ["--target", "riscv64-linux-gnu"], root)
      end
      error.message.not_nil!.should start_with "cannot run #{root / "out" / "run" / "riscv64-linux-gnu" / "demo"}: "
      expect_raises(Zane::UserError, "`../x` is not a target triple") do
        zane(Zane::Commands::Run, ["--target", "../x"], root)
      end
    end
  end

  it "builds both tiers from commands in files when they are too long" do
    with_project do |root, log|
      # The program waits for tier 1, so both have logged when it ends.
      ENV["FAKE_PROGRAM_TIER"] = (root / "tier").to_s
      status, output, _ = with_command_limit(1) { zane(Zane::Commands::Run, ["--", "@missing"], root) }
      status.should eq 0
      output.should contain "@missing"
      run = root / "out" / "run"
      ["--build #{run / "demo#{EXE}"} --tiered --root ", "--tier-up #{run / "demo.tier1#{TIER}"} --root "].each do |command|
        logged(log).each_cons_pair.any? { |marker, line| marker == "@FILE" && line.starts_with?(command) }.should be_true
      end
    end
  end

  it "stops a tier-1 build still going when the program ends, and clears what an earlier one left" do
    with_project do |root, log|
      library = root / "out" / "run" / "demo.tier1#{TIER}"
      Dir.mkdir_p(Path["#{library}.work"])
      File.write(library, "stale")
      File.write("#{library}.partial", "stale")
      ENV["FAKE_TIER_HANG"] = "1"
      started = Time.instant
      zane(Zane::Commands::Run, [] of String, root)[0].should eq 0
      (Time.instant - started).should be < 30.seconds
      File.exists?(library).should be_false
      File.exists?("#{library}.partial").should be_false
      Dir.exists?(Path["#{library}.work"]).should be_false
    end
  end

  it "runs the program named, and asks for a name when there are several" do
    with_project({"bin/demo/main.zn" => "package demo;\n", "bin/tool/main.zn" => "package tool;\n"}) do |root, log|
      expect_raises(Zane::UserError, "the project has 2 programs, demo, tool; name the one to run") do
        zane(Zane::Commands::Run, [] of String, root)
      end
      zane(Zane::Commands::Run, ["tool"], root)[0].should eq 0
      built(log).should eq ["--build #{root / "out" / "run" / "tool#{EXE}"} --tiered --root --package tool=#{root / "bin" / "tool"} --import tool:tool=tool"]
    end
  end

  it "starts a program again without the compiler while nothing it was built from has changed" do
    files = {"bin/demo/main.zn" => "package demo;\n", "bin/demo/demo.c" => "", "lib/math/math.zn" => "package math;\n"}
    with_project(files) do |root, log|
      ENV["FAKE_PROGRAM_TIER"] = (root / "tier").to_s
      ENV["FAKE_WARNING"] = "Warning: look here"
      builds = ->(args : Array(String)) do
        backdate(root)
        File.delete?(log)
        zane(Zane::Commands::Run, args, root)[2].should eq "Warning: look here\n"
        logged(log).any?(&.starts_with?("--build "))
      end
      builds.call([] of String).should be_true
      builds.call(["--", "x"]).should be_false
      logged(log).should be_empty
      File.write(root / "bin" / "demo" / "main.zn", "package demo;\n\n")
      builds.call([] of String).should be_true
      File.write(root / "bin" / "demo" / "added.h", "")
      builds.call([] of String).should be_true
      File.write(root / "lib" / "math" / "more.zn", "package math;\n")
      builds.call([] of String).should be_true
      File.write(root / "lib" / "math" / ".more.zn", "package math;\n")
      builds.call([] of String).should be_true
      File.write(root / "lib" / "math" / ".more.zn.swp", "")
      builds.call([] of String).should be_false
      Dir.mkdir(root / "lib" / "more")
      File.write(root / "lib" / "more" / "more.zn", "package more;\n")
      builds.call([] of String).should be_true
      File.delete(root / "bin" / "demo" / "demo.c")
      builds.call([] of String).should be_true
      builds.call(["--build-argument", "a"]).should be_true
      builds.call(["--build-argument", "a"]).should be_false
      File.write(root / "zane.coda", File.read(root / "zane.coda") + "\n")
      builds.call(["--build-argument", "a"]).should be_true
      File.write(root / "out" / "run" / "demo#{EXE}.kept", "{")
      builds.call(["--build-argument", "a"]).should be_true
      builds.call(["--build-argument", "a"]).should be_false
    end
  end

  it "keeps no record of a build whose source changed while it ran" do
    with_project do |root, log|
      source = root / "bin" / "demo" / "main.zn"
      # A record also needs the other files of the project to be older than the
      # command, and the test has only just written them.
      backdate(root)
      # A time after the build's start, as a change during the build has.
      File.utime(Time.utc + 1.hour, Time.utc + 1.hour, source)
      zane(Zane::Commands::Run, [] of String, root)[0].should eq 0
      File.exists?(root / "out" / "run" / "demo#{EXE}.kept").should be_false
      backdate(root)
      File.utime(Time.utc - 1.hour, Time.utc - 1.hour, source)
      zane(Zane::Commands::Run, [] of String, root)[0].should eq 0
      File.exists?(root / "out" / "run" / "demo#{EXE}.kept").should be_true
    end
  end

  it "keeps no record when a project file changed after the command began, or a source is gone" do
    with_project do |root, log|
      backdate(root)
      program = root / "demo"
      File.write(program, "")
      kept = ->(inputs : Array(String)) do
        File.delete?(Zane::KeptBuild.path(program))
        built = Time.utc
        Zane::KeptBuild.keep(program, "key", [] of String, "", inputs, [root], built - 10.minutes, built)
        File.exists?(Zane::KeptBuild.path(program))
      end
      Dir.mkdir(root / "fetched")
      dependency = root / "fetched" / "dep.zn"
      File.write(dependency, "")
      during = Time.utc - 5.minutes
      File.utime(during, during, dependency)
      kept.call([dependency.to_s]).should be_true
      kept.call([(root / "fetched" / "gone.zn").to_s]).should be_false
      File.utime(during, during, root / "zane.coda")
      kept.call([] of String).should be_false
    end
  end

  it "builds tier 1 of an unchanged program that ended before it was done" do
    with_project do |root, log|
      backdate(root)
      ENV["FAKE_TIER_HANG"] = "1"
      zane(Zane::Commands::Run, [] of String, root)[0].should eq 0
      ENV.delete("FAKE_TIER_HANG")
      File.delete?(log)
      ENV["FAKE_PROGRAM_TIER"] = (root / "tier").to_s
      zane(Zane::Commands::Run, [] of String, root)[0].should eq 0
      logged(log).map(&.split.first).should eq ["--tier-up"]
      File.exists?(root / "out" / "run" / "demo.tier1#{TIER}").should be_true
    end
  end

  it "starts an unchanged test package again without the compiler" do
    with_project({"bin/demo/main.zn" => "package demo;\n", "test/math/main.zn" => "package test;\n"}) do |root, log|
      ENV["FAKE_PROGRAM_TIER"] = (root / "tier").to_s
      backdate(root)
      zane(Zane::Commands::Test, [] of String, root)[0].should eq 0
      File.delete(log)
      zane(Zane::Commands::Test, [] of String, root)[0].should eq 0
      logged(log).should be_empty
    end
  end

  it "builds a copy of a project made with its out/ rather than run the original's program" do
    with_project({"bin/demo/main.zn" => "package demo;\n", "test/math/main.zn" => "package test;\n"}) do |root, log|
      # Each program waits for its tier 1, so a later run has none to build.
      ENV["FAKE_PROGRAM_TIER"] = (root / "tier").to_s
      backdate(root)
      commands = {Zane::Commands::Run, Zane::Commands::Test}
      commands.each { |command| zane(command, [] of String, root)[0].should eq 0 }
      copy = Path["#{root}-copy"]
      begin
        FileUtils.cp_r(root, copy)
        File.write(copy / "bin" / "demo" / "main.zn", "package demo;\n\n")
        File.write(copy / "test" / "math" / "main.zn", "package test;\n\n")
        backdate(copy)
        commands.each do |command|
          File.delete?(log)
          zane(command, [] of String, copy)[0].should eq 0
          built(log).join.should contain((copy / "out").to_s)
        end
        # The copy has its own record, and the original keeps its.
        {copy, root}.each do |dir|
          commands.each do |command|
            File.delete?(log)
            zane(command, [] of String, dir)[0].should eq 0
            logged(log).should be_empty
          end
        end
      ensure
        FileUtils.rm_rf(copy)
      end
    end
  end

  it "runs no program after a failed build of one that ran before" do
    with_project do |root, log|
      backdate(root)
      zane(Zane::Commands::Run, [] of String, root)[0].should eq 0
      File.write(root / "bin" / "demo" / "main.zn", "package demo;\n\n")
      ENV["FAKE_ZANEC_STATUS"] = "1"
      2.times { zane(Zane::Commands::Run, [] of String, root).should eq({1, "", "fake compiler error\n"}) }
    end
  end

  it "passes over a directory named like a source when it asks what a package is" do
    with_project do |root|
      Dir.mkdir(root / "bin" / "demo" / "assets.zn")
      zane(Zane::Commands::Run, [] of String, root)[0].should eq 0
    end
  end

  it "asks once whether an unchanged package of bin/ is a program" do
    with_project({"bin/app/main.zn" => "package app;\n\nUnit main() {}\n"}) do |root, log|
      ENV["FAKE_ROOT_KIND"] = "1"
      zane(Zane::Commands::Build, [] of String, root)[0].should eq 0
      # Without the kept answer, the compiler that has no such flag would make
      # the plugin below a program.
      File.write(root / "bin" / "app" / "main.zn", "package app;\n\nexport tool[app$App];\n")
      zane(Zane::Commands::Build, [] of String, root)[0].should eq 0
      ENV.delete("FAKE_ROOT_KIND")
      zane(Zane::Commands::Build, [] of String, root)[0].should eq 0
      logged(log).map(&.split.first).should eq ["--build", "--library", "--library"]
    end
  end

  it "says how to get a compiler that `run` can build with" do
    with_project do |root|
      ENV["FAKE_NO_LINK_AFTER"] = "1"
      expect_raises(Zane::UserError, "`zane toolchain update` moves the project to the newest compiler release") do
        zane(Zane::Commands::Run, [] of String, root)
      end
    end
  end

  it "does not run a program that failed to build" do
    with_project do |root|
      ENV["FAKE_ZANEC_STATUS"] = "1"
      zane(Zane::Commands::Run, [] of String, root)[0].should eq 1
      Dir.children(root / "out" / "run").reject(&.includes?(".tier1")).should be_empty
    end
  end

  it "rejects a stray argument" do
    with_project do |root|
      expect_raises(Zane::UserError, "unexpected argument extra") do
        zane(Zane::Commands::Check, ["extra"], root)
      end
      expect_raises(Zane::UserError, "unexpected argument extra") do
        zane(Zane::Commands::Build, ["--", "extra"], root)
      end
    end
  end

  it "builds each test package into out/test and runs it, then says how many passed" do
    with_project(LAYOUT) do |root, log|
      status, output, _ = zane(Zane::Commands::Test, ["--", "x"], root)
      status.should eq 0
      output.should eq <<-TEXT
        Testing test/gui/opengl/
        program ran with [x]
        Testing test/math/
        program ran with [x]
        2 test packages passed.

        TEXT
      built(log).map(&.split(" --root").first).should eq [
        "--build #{root / "out" / "test" / "gui.opengl#{EXE}"} --tiered",
        "--build #{root / "out" / "test" / "math#{EXE}"} --tiered",
      ]
    end
  end

  it "runs the test package named, with its own status" do
    with_project(LAYOUT) do |root, log|
      ENV["FAKE_PROGRAM_STATUS"] = "4"
      zane(Zane::Commands::Test, ["gui/opengl/"], root).should eq({4, "program ran with []\n", ""})
      built(log).size.should eq 1
      expect_raises(Zane::UserError, "test/gui/ is no test package; the test packages are gui/opengl, math") do
        zane(Zane::Commands::Test, ["gui"], root)
      end
    end
  end

  it "says which test packages failed" do
    with_project(LAYOUT) do |root|
      ENV["FAKE_PROGRAM_STATUS"] = "1"
      status, output, _ = zane(Zane::Commands::Test, [] of String, root)
      status.should eq 1
      output.lines.last.should eq "2 of 2 test packages failed: gui/opengl, math"
    end
  end

  it "does not run a test package that failed to build" do
    with_project(LAYOUT) do |root|
      ENV["FAKE_ZANEC_STATUS"] = "1"
      zane(Zane::Commands::Test, ["math"], root).should eq({1, "", "fake compiler error\n"})
    end
  end

  it "refuses to test a project with no test package" do
    with_project do |root, log|
      expect_raises(Zane::UserError, "has no test package") do
        zane(Zane::Commands::Test, [] of String, root)
      end
      logged(log).should be_empty
    end
  end

  it "inspects a program's build, optimized and for a target when asked" do
    with_project do |root, log|
      zane(Zane::Commands::Inspect, ["cgt"], root)[0].should eq 0
      zane(Zane::Commands::Inspect, ["cgt", "demo", "--optimize"], root)[0].should eq 0
      zane(Zane::Commands::Inspect, ["ll", "--target", "x86_64-windows-gnu"], root)[0].should eq 0
      flags = "--root --package demo=#{root / "bin" / "demo"} --import demo:demo=demo"
      logged(log).should eq [
        "--cgt #{flags}",
        "--cgt --optimize #{flags}",
        "--ll --target x86_64-windows-gnu #{flags}",
      ]
      Dir.exists?(root / "out").should be_false
    end
  end

  it "inspects each source file of the program for a view of one file" do
    files = {"bin/demo/b.zn" => "package demo;\n", "bin/demo/a.zn" => "package demo;\n"}
    with_project(files) do |root|
      status, output, _ = zane(Zane::Commands::Inspect, ["sst"], root)
      status.should eq 0
      output.should eq <<-TEXT
        a.zn:
        program ran with [--sst, #{root / "bin" / "demo" / "a.zn"}]
        b.zn:
        program ran with [--sst, #{root / "bin" / "demo" / "b.zn"}]

        TEXT
      expect_raises(Zane::UserError, "--optimize, --target and --build-argument apply to decls, tst, cgt, ll") do
        zane(Zane::Commands::Inspect, ["cst", "--optimize"], root)
      end
    end
  end

  it "asks for a view it knows, and for a program when there are several" do
    with_project({"bin/demo/main.zn" => "package demo;\n", "bin/tool/main.zn" => "package tool;\n"}) do |root, log|
      expect_raises(Zane::UserError, "inspect needs a view") do
        zane(Zane::Commands::Inspect, [] of String, root)
      end
      expect_raises(Zane::UserError, "ast is no view; the views are cst, sst, decls, tst, cgt, ll") do
        zane(Zane::Commands::Inspect, ["ast"], root)
      end
      expect_raises(Zane::UserError, "the project has 2 programs, demo, tool; name the one to inspect") do
        zane(Zane::Commands::Inspect, ["tst"], root)
      end
      zane(Zane::Commands::Inspect, ["tst", "tool"], root)[0].should eq 0
      logged(log).should eq ["--tst --root --package tool=#{root / "bin" / "tool"} --import tool:tool=tool"]
    end
  end

  it "cleans out/" do
    with_project do |root|
      zane(Zane::Commands::Build, [] of String, root)
      zane(Zane::Commands::Clean, [] of String, root)[0].should eq 0
      Dir.exists?(root / "out").should be_false
      zane(Zane::Commands::Clean, [] of String, root)[0].should eq 0
    end
  end
end
