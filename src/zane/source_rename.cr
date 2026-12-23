require "string_scanner"

module Zane
  # Renames a package in Zane source text: in its `package` declarations, in
  # the `import` and `export` lines that name it, and where a file qualifies a
  # member with its name (spec packages.md §2.4, §3.3, §8.3). It changes no
  # string and no comment.
  module SourceRename
    # What the scanner reads as one piece. A string ends at an unescaped quote
    # (spec lexical.md §7.1), and a comment at the end of its line.
    TOKEN = /"(?:\\.|[^"\\])*"|\/\/[^\n]*|[\p{L}_][\p{L}\p{N}_]*|\s+|./m

    # What may stand between two tokens: white space and comments.
    TRIVIA = /(?:\s|\/\/[^\n]*)*/

    # What follows a package's name where the name qualifies a member: `$`,
    # after the argument list of an instance (packages.md §3.10).
    QUALIFIES = /#{TRIVIA}(\[(?:[^\[\]]|(?1))*\])?#{TRIVIA}\$/

    # What follows the name in an import that lets the file qualify members
    # with it: the end of the line's declaration.
    PLAIN = /#{TRIVIA}(\[(?:[^\[\]]|(?1))*\])?#{TRIVIA};/

    # *source* with the package *old* renamed to *new*: in its `package`
    # declarations when *declared*, and in the `import` and `export` lines and
    # the qualifiers when *imported*.
    def self.apply(source : String, old : String, new : String, declared : Bool = true, imported : Bool = true) : String
      qualified = imported && qualified?(source, old)
      rewrite(source) do |name, before, keyword, scanner|
        next name unless name == old
        rest = scanner.rest
        # A name followed by `.` in an import path is a dependency's key.
        named = keyword == "package" ? declared : imported
        path = keyword && named && !rest.matches?(/\A#{TRIVIA}\./)
        use = qualified && !{".", "$", ":", "!", "@"}.includes?(before) && rest.matches?(/\A#{QUALIFIES}/)
        path || use ? new : name
      end
    end

    # Whether the file imports *old* in the form that writes its members as
    # `old$member`. Otherwise `old$` names another package, such as a
    # dependency's shelf.
    private def self.qualified?(source : String, old : String) : Bool
      found = false
      rewrite(source) do |name, _, keyword, scanner|
        found ||= keyword == "import" && name == old && scanner.rest.matches?(/\A#{PLAIN}/)
        name
      end
      found
    end

    # Replaces each identifier of *source* with what the block returns. The
    # block is given the identifier, the text of the token before it, the
    # keyword `package`, `import` or `export` when it comes directly before,
    # and the scanner, which stands after the identifier.
    private def self.rewrite(source : String, & : String, String, String?, StringScanner -> String) : String
      scanner = StringScanner.new(source)
      before = ""
      String.build do |io|
        while token = scanner.scan(TOKEN)
          if token[0].whitespace? || token.starts_with?("//")
            io << token
            next
          end
          if token[0].letter? || token[0] == '_'
            keyword = before if {"package", "import", "export"}.includes?(before)
            io << yield(token, before, keyword, scanner)
            keyword = nil
          else
            io << token
          end
          before = token
        end
      end
    end
  end
end
