require "digest/sha256"
require "json"
require "./compiler"
require "./home"

module Zane
  # What the compiler answered an earlier command about a package's own files,
  # such as whether it is a program or a plugin, kept in `~/.zane/answers/` so
  # the next command need not ask again (docs/design/cli.md §3.2). A package
  # keeps one answer of each kind for each target, so an edit replaces an
  # answer and adds no file.
  class Answers
    def initialize(@dir : Path = Home.answers)
    end

    # The answer of kind *kind* about the package in *package* for *target*,
    # when *compiler* gave it for the same *text*, what the answer depends on.
    def find(kind : String, package : String, target : String, compiler : Compiler, text : String) : String?
      asked, _, answer = File.read(path(kind, package, target)).partition('\n')
      answer if asked == asked(compiler, text)
    rescue File::Error
      nil
    end

    def keep(kind : String, package : String, target : String, compiler : Compiler, text : String, answer : String) : Nil
      path = path(kind, package, target)
      partial = "#{path}.#{Random::Secure.hex(4)}"
      Home.make(@dir)
      File.write(partial, "#{asked(compiler, text)}\n#{answer}")
      File.rename(partial, path)
    rescue File::Error
      # The next command asks the compiler again.
      File.delete?(partial) if partial
    end

    private def path(kind : String, package : String, target : String) : Path
      @dir / Digest::SHA256.hexdigest({kind, package, target}.to_json)
    end

    # The compiler and the text an answer was given for.
    private def asked(compiler : Compiler, text : String) : String
      info = File.info(compiler.path)
      time = info.modification_time
      Digest::SHA256.hexdigest({compiler.path, info.size, time.to_unix, time.nanosecond, text}.to_json)
    end
  end
end
