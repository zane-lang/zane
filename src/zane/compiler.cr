require "./compiler_release"
require "./errors"
require "./home"

module Zane
  # The `zanec` a project is built with, which `zane` runs as a separate
  # program (docs/design/cli.md §5).
  class Compiler
    EXECUTABLE = {% if flag?(:win32) %} "zanec.exe" {% else %} "zanec" {% end %}

    # The longest command the system runs, in UTF-16 units, or nil where no
    # build comes near the limit. Windows counts the NUL that ends a command,
    # so its limit of 32,767 leaves one less.
    class_property command_limit : Int32? = {% if flag?(:win32) %} 32_766 {% else %} nil {% end %}

    getter path : String

    # Whether the compiler takes its arguments from a file, once asked.
    @reads_file : Bool? = nil

    def initialize(@path : String)
    end

    # The options of *flags* that a build's packages, imports and arguments
    # are given with, each with its value.
    VALUED = {"--package", "--import", "--build-argument"}

    # *flags* split into its parts: each option of `VALUED` with its value,
    # and every other flag alone. A user's build argument may be spelled like
    # an option, so code that looks for one reads *flags* through this.
    def self.parts(flags : Array(String)) : Array({String, String?})
      parts = [] of {String, String?}
      i = 0
      while i < flags.size
        value = VALUED.includes?(flags[i]) ? flags[i + 1]? : nil
        parts << {flags[i], value}
        i += value ? 2 : 1
      end
      parts
    end

    # The values that *flags* gives *option*, one of `VALUED`.
    def self.values(flags : Array(String), option : String) : Array(String)
      parts(flags).compact_map { |flag, value| value if flag == option }
    end

    # The flag that marks whether a build has a root package: a program's,
    # a plugin's or a test's build has one, a library build has none (spec packages.md
    # §6.1).
    def self.root_flags(root : Bool) : Array(String)
      [root ? "--root" : "--no-root"]
    end

    def root_flags(root : Bool) : Array(String)
      Compiler.root_flags(root)
    end

    # The compiler for a project built by *zane_version*, from the first of:
    # `ZANE_COMPILER`, the toolchain installed for that version (§4.1), and
    # `zanec` on `PATH`.
    def self.locate(zane_version : String, toolchains : Path = Home.toolchains) : Compiler
      if path = ENV["ZANE_COMPILER"]?.presence
        return new(path) if File.file?(path)
        raise UserError.new("ZANE_COMPILER names #{path}, which is not a file")
      end
      installed = toolchains / zane_version / "bin" / EXECUTABLE
      if CompilerRelease.installed(toolchains).has_key?(zane_version) && File.file?(installed)
        return new(installed.to_s)
      end
      if found = Process.find_executable("zanec")
        return new(found)
      end
      raise UserError.new(
        "the project is built by the compiler #{zane_version}, which is not installed, " \
        "and no zanec is on PATH; set ZANE_COMPILER to the compiler to use")
    end

    # The compiler for an editor's language server started outside any
    # project, from the first of: `ZANE_COMPILER`, the newest toolchain
    # installed, and `zanec` on `PATH`.
    def self.locate_newest(toolchains : Path = Home.toolchains) : Compiler
      if path = ENV["ZANE_COMPILER"]?.presence
        return new(path) if File.file?(path)
        raise UserError.new("ZANE_COMPILER names #{path}, which is not a file")
      end
      newest = CompilerRelease.installed(toolchains).keys
        .select { |tag| File.file?(toolchains / tag / "bin" / EXECUTABLE) }
        .max_by? { |tag| CompilerRelease.version(tag).not_nil! }
      return new((toolchains / newest / "bin" / EXECUTABLE).to_s) if newest
      if found = Process.find_executable("zanec")
        return new(found)
      end
      raise UserError.new("no compiler is installed and no zanec is on PATH; install one with `zane toolchain install`")
    end

    # Runs the compiler, its output going to *output* and *error*, and
    # returns its exit status.
    def run(args : Array(String), output : IO, error : IO) : Int32
      fitted(args) { |fitting| Compiler.launch(@path, fitting, output: output, error: error) }
    end

    # Runs the compiler on *args* in the background while the block runs, with
    # nothing of what it writes shown, and stops it if it is still going when
    # the block ends.
    def run_beside(args : Array(String), & : -> T) : T forall T
      fitted(args) do |fitting|
        process = begin
          Process.new(@path, fitting, output: Process::Redirect::Close, error: Process::Redirect::Close)
        rescue error : IO::Error
          raise UserError.new("cannot run #{@path}: #{error.message}")
        end
        begin
          yield
        ensure
          process.terminate unless process.terminated?
          process.wait
        end
      end
    end

    # Runs the compiler on *args*, which hold `--link-after FILE`, its output
    # going to *output* and *error*, and returns its exit status. The block is
    # called once the compiler has written *file*, and gives the objects to
    # link, which the compiler reads from its standard input when it comes to
    # link. It is not called when the compiler ends before it writes *file*.
    def run_linking_after(file : Path, args : Array(String), output : IO, error : IO, & : -> Array(String)) : Int32
      fitted(args) { |fitting| link_after(file, fitting, output, error) { yield } }
    end

    private def link_after(file : Path, args : Array(String), output : IO, error : IO, & : -> Array(String)) : Int32
      process = Process.new(@path, args, input: Process::Redirect::Pipe, output: output, error: error)
      begin
        until File.exists?(file) || process.terminated?
          sleep 1.millisecond
        end
        if File.exists?(file)
          objects = yield
          begin
            objects.each { |o| process.input.puts o }
          rescue IO::Error
            # The compiler has ended, and its status reports why.
          end
        end
        process.input.close
        Compiler.exit_code(process.wait)
      rescue raised
        process.terminate unless process.terminated?
        process.wait
        raise raised
      end
    rescue error : IO::Error
      raise UserError.new("cannot run #{@path}: #{error.message}")
    end

    # Yields *args*, or when the system runs no command as long as they make,
    # the `@FILE` that gives the compiler the same arguments from a file. The
    # file is removed after the block, so the compiler must have ended by then.
    private def fitted(args : Array(String), & : Array(String) -> T) : T forall T
      limit = Compiler.command_limit
      return yield args unless limit && Process.quote_windows([@path] + args).to_utf16.size > limit
      unless reads_file?
        raise UserError.new("the project has so many packages that a command to the compiler is longer than Windows allows, " \
                            "and the compiler at #{@path} is too old to read one from a file; " \
                            "`zane toolchain update` moves the project to the newest compiler release")
      end
      file = arguments_file(args)
      begin
        yield ["@#{file}"]
      ensure
        File.delete?(file)
      end
    end

    # Writes *args* to a temporary file, each ended by a NUL, and returns its
    # path.
    private def arguments_file(args : Array(String)) : String
      file = File.tempfile("zane-arguments", ".txt")
      begin
        args.each { |arg| file << arg << '\0' }
        file.close
      rescue error : IO::Error
        file.close rescue nil
        file.delete
        raise error
      end
      file.path
    rescue error : IO::Error
      raise UserError.new("cannot write the compiler's arguments to a temporary file: #{error.message}")
    end

    # Whether the compiler has `@FILE`, by the usage it prints when it is given
    # no arguments.
    private def reads_file? : Bool
      known = @reads_file
      return known unless known.nil?
      usage = IO::Memory.new
      Compiler.launch(@path, [] of String, output: usage, error: usage)
      @reads_file = usage.to_s.includes?("@FILE")
    end

    # Runs the program at *path* to its end and returns its exit code, or
    # raises a UserError when it cannot be started at all.
    def self.launch(path : String, args : Array(String), **options) : Int32
      exit_code(Process.run(path, args, **options))
    rescue error : IO::Error
      raise UserError.new("cannot run #{path}: #{error.message}")
    end

    # A finished process's status as an exit code; one a signal ended is
    # 128 plus the signal's number, as a shell reports it.
    def self.exit_code(status : Process::Status) : Int32
      {% if flag?(:win32) %}
        status.exit_code
      {% else %}
        status.signal_exit? ? 128 + status.exit_signal.value : status.exit_code
      {% end %}
    end
  end
end
