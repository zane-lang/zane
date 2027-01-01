require "./compiler"
require "./reached"

module Zane
  # The target each build is for and the extension of its dynamic library,
  # which the packages of a build determine (spec packages.md §2.7,
  # §2.8). The compiler reads both from their `package.coda` files
  # (`--targets`, docs/design/cli.md §5).
  module Supported
    # A build that starts from one package: its target, the host when nil;
    # whether that package runs on the target asked for, or on a target of
    # its own; its dynamic library's extension; and the packages it holds,
    # its starting package first.
    record Build, target : String?, supported : Bool, extension : String?, packages : Array(String)

    # A `package.coda` row that sets a target or an extension. Without such a row, every
    # build is for the target asked for, and no extra compiler runs.
    MARK = /^\s*(targets\s*\[|extension\s)/m

    # Whether a package of *flags* lists targets or gives an extension.
    def self.asked?(flags : Array(String)) : Bool
      Compiler.values(flags, "--package").any? do |value|
        settings = Path[value.partition('=')[2]] / "package.coda"
        File.file?(settings) && MARK.matches?(File.read(settings))
      end
    end

    # The builds of *flags* for *target*, or, when nil, for the target each
    # build is for by default: the root's alone, or, without a root, one for
    # each package. Nil when the compiler cannot list them: the build that
    # follows then reports why, such as a target its packages do not run on.
    def self.builds(flags : Array(String), target : String?, compiler : Compiler) : Array(Build)?
      file = File.tempname("zane-targets", ".txt")
      args = ["--targets", file]
      args.push("--target", target) if target
      quiet = IO::Memory.new
      return unless compiler.run(args + Reached.packages_and_imports(flags), quiet, quiet) == 0
      File.read_lines(file).reject(&.empty?).map do |line|
        given, extension, *packages = line.split(' ')
        chosen = given == "host" ? nil : target || given
        Build.new(given == "-" ? nil : chosen, given != "-", extension == "-" ? nil : extension, packages)
      end
    ensure
      File.delete?(file) if file
    end
  end
end
