require "./version"
require "./errors"
require "./progress"
require "./std"
require "./commands/build"
require "./commands/cache"
require "./commands/deps"
require "./commands/inspect"
require "./commands/lsp"
require "./commands/new"
require "./commands/pack"
require "./commands/self"
require "./commands/toolchain"

module Zane::CLI
  USAGE = <<-TEXT
    usage: zane <command> [arguments]

      new <url> <dir>        create a project in dir from a template of the repository at url,
                             at its newest tag; takes --template NAME, --tag TAG,
                             --name NAME, --version-pattern PATTERN,
                             --zane-version TAG, --no-git and --yes
      check                  check the project without building it
      build [program]        build every program and plugin in bin/, or the one named,
                             into out/
      run [program]          build a program, then run it; takes --target TRIPLE, for a
                             target whose programs this system can start
      test [test]            build and run every test package in test/, or the one named;
                             build, run and test take --build-argument ARGUMENT, any
                             number of times, which comptime calls read as arguments
      clean                  delete out/
      builds                 print the builds check checks, as JSON, for a language server
      lsp                    run the language server an editor starts
      inspect <view> [program]  print the compiler's view of a program: cst, sst, decls,
                             tst, cgt or ll; the last four also take --optimize,
                             --target TRIPLE and --build-argument, as zane build does
      add <url> [tag]        depend on the library at url, at its newest tag or the one named;
                             with --test, for the test package alone; with --from-source,
                             compiled here, which also switches a library already added
      remove <key>           stop depending on key
      update [key [tag]]     move key, or every dependency, to its newest tag or the one named
      dev <key> <path>       compile key from the local project at path
      dev off <key>          link key's release again
      remap <url>            link the interchangeable versions of the package at url as one
      unremap <url>          link its versions side by side again
      fetch                  fetch what a build needs, so it can then run offline;
                             takes --target TRIPLE and --build-argument ARGUMENT, each repeatable
      tree [--test]          show the packages the project, or its test build, depends on
      pack                   build the library packages' objects and pack them into the archive
                             a release publishes for one target; takes --target TRIPLE,
                             this machine when omitted
      cache list|path|clean  show, locate or empty the package cache; list and clean
                             cover the C archives packages name by URL too
      toolchain install [version]  install the latest compiler release for this system, or the version named
      toolchain update [version]   install it, and build the project with it from now on
      self update [version]  replace this zane with the latest release for this system, or the version named
      self install-std       put the newest std in the package cache, for `zane new` offline
      help                   show this text
      version                show the version of zane

    To create your first project, run `#{Std::NEW}`.

    The commands still to come are designed in https://zane-lang.org/tools/design/cli.
    TEXT

  # Runs one invocation and returns its exit status. Questions are asked only
  # when *interactive*, which is true when standard input is a terminal.
  def self.run(args : Array(String), stdout : IO = STDOUT, stderr : IO = STDERR,
               stdin : IO = STDIN, interactive : Bool = STDIN.tty?) : Int32
    # A single progress display shows the slow steps of the command being run.
    Progress.run(stderr) do
      case args.first?
      when nil, "help", "-h", "--help"
        stdout.puts USAGE
        0
      when "version", "--version"
        stdout.puts "zane #{VERSION}"
        0
      when "new"
        Commands::New.new(args[1..], stdin, stdout, interactive).run
        0
      when "check"     then Commands::Check.new(args[1..], stdout, stderr).run
      when "build"     then Commands::Build.new(args[1..], stdout, stderr).run
      when "run"       then Commands::Run.new(args[1..], stdout, stderr).run
      when "test"      then Commands::Test.new(args[1..], stdout, stderr).run
      when "clean"     then Commands::Clean.new(args[1..], stdout, stderr).run
      when "builds"    then Commands::Builds.new(args[1..], stdout, stderr).run
      when "lsp"       then Commands::Lsp.new(args[1..], stderr).run
      when "inspect"   then Commands::Inspect.new(args[1..], stdout, stderr).run
      when "add"       then Commands::Add.new(args[1..], stdout, stderr).run
      when "fetch"     then Commands::Fetch.new(args[1..], stdout, stderr).run
      when "remove"    then Commands::Remove.new(args[1..], stdout, stderr).run
      when "update"    then Commands::Update.new(args[1..], stdout, stderr).run
      when "dev"       then Commands::Dev.new(args[1..], stdout, stderr).run
      when "remap"     then Commands::Remap.new(true, args[1..], stdout, stderr).run
      when "unremap"   then Commands::Remap.new(false, args[1..], stdout, stderr).run
      when "tree"      then Commands::Tree.new(args[1..], stdout, stderr).run
      when "pack"      then Commands::Pack.new(args[1..], stdout, stderr).run
      when "cache"     then Commands::Cache.new(args[1..], stdout, stderr).run
      when "toolchain" then Commands::Toolchain.new(args[1..], stdout, stderr).run
      when "self"      then Commands::SelfCommand.new(args[1..], stdout, stderr).run
      else
        stderr.puts "zane: unknown command `#{args.first}`"
        stderr.puts USAGE
        2
      end
    end
  rescue e : UserError
    stderr.puts "zane: #{e.message}"
    1
  end
end
