require "json"
require "./compiler"
require "./home"
require "./sha256"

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
    # when it was given for the question *asked* (`Answers.question`).
    def find(kind : String, package : String, target : String, asked : String) : String?
      question, _, answer = File.read(path(kind, package, target)).partition('\n')
      answer if question == asked
    rescue File::Error
      nil
    end

    # Keeps *answer* for the question *asked*, which the caller takes before the
    # compiler runs. The block gives the question again: when a file or the
    # compiler changed meanwhile the two differ, and nothing is kept.
    def keep(kind : String, package : String, target : String, asked : String, answer : String, & : -> String) : Nil
      return unless yield == asked
      path = path(kind, package, target)
      partial = "#{path}.#{Random::Secure.hex(4)}"
      Home.make(@dir)
      File.write(partial, "#{asked}\n#{answer}")
      File.rename(partial, path)
    rescue File::Error
      # The next command asks the compiler again.
      File.delete?(partial) if partial
    end

    private def path(kind : String, package : String, target : String) : Path
      @dir / SHA256.hexdigest({kind, package, target}.to_json)
    end

    # A digest of *compiler* and of *text*, the text of the files an answer
    # depends on.
    def self.question(compiler : Compiler, text : String) : String
      info = File.info(compiler.path)
      time = info.modification_time
      SHA256.hexdigest({compiler.path, info.size, time.to_unix, time.nanosecond, text}.to_json)
    end
  end
end
