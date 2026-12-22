require "./compiler"

module Zane
  # The packages a build reaches from its root through imports. A build
  # compiles, links and downloads C archives for no other package (spec
  # ffi.md §2.4, packages.md §6.1). `zane` gives the compiler every package a build may
  # import; the compiler reads the imports and lists those it reaches
  # (docs/design/cli.md §5).
  #
  # One object serves a whole command, so each build is listed once.
  class Reached
    @listed = {} of Array(String) => Set(String)?
    # Whether the project's compiler has no `--reached`.
    @unsupported = false

    # The packages that the `--package` flags of *flags* name.
    def self.packages(flags : Array(String)) : Set(String)
      flags.each_cons_pair.select { |flag, _| flag == "--package" }.map { |_, value| value.partition('=')[0] }.to_set
    end

    # *flags* without the `--package` of each package outside *packages*, and
    # without the `--import`s that such a package makes or names.
    def self.only(flags : Array(String), packages : Set(String)) : Array(String)
      kept = [] of String
      i = 0
      while i < flags.size
        flag, value = flags[i], flags[i + 1]?
        case flag
        when "--package"
          kept.push(flag, value) if value && packages.includes?(value.partition('=')[0])
          i += 2
        when "--import"
          if value && packages.includes?(value.partition(':')[0]) && packages.includes?(value.rpartition('=')[2])
            kept.push(flag, value)
          end
          i += 2
        else
          kept << flag
          i += 1
        end
      end
      kept
    end

    # A build's *flags* with only the packages it reaches. They stay as they
    # are when the compiler cannot list those packages: one released before
    # `--reached` builds with every package, and a check reports a file
    # whose imports it cannot read (`failed?`). The block gives the
    # project's compiler.
    def narrow(flags : Array(String), & : -> Compiler) : Array(String)
      return flags if @unsupported
      asked = asked(flags)
      return flags unless asked.includes?("--package")
      packages = @listed.fetch(asked) { @listed[asked] = list(asked, yield) }
      packages ? Reached.only(flags, packages) : flags
    end

    # Whether the compiler has `--reached` and could not list the packages a
    # build of *flags* reaches, as when it cannot parse a file. Such a build
    # fails, so nothing is downloaded or compiled for it.
    def failed?(flags : Array(String)) : Bool
      return false if @unsupported
      asked = asked(flags)
      @listed.has_key?(asked) && @listed[asked].nil?
    end

    # What of *flags* the compiler needs to list the packages.
    private def asked(flags : Array(String)) : Array(String)
      asked = [flags.includes?("--no-root") ? "--no-root" : "--root"]
      flags.each_cons_pair { |flag, value| asked.push(flag, value) if flag.in?("--package", "--import") }
      asked
    end

    # The packages a build of *flags* reaches, or nil when the compiler
    # cannot list them.
    private def list(flags : Array(String), compiler : Compiler) : Set(String)?
      file = File.tempname("zane-reached", ".txt")
      error = IO::Memory.new
      unless compiler.run(["--reached", file] + flags, error, error) == 0
        text = error.to_s.lstrip
        @unsupported = text.starts_with?("usage: zanec") && !text.includes?("--reached")
        return nil
      end
      File.read_lines(file).reject(&.empty?).to_set
    ensure
      File.delete?(file) if file
    end
  end
end
