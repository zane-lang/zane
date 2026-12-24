require "./compiler"
require "./errors"

module Zane
  # A build compiled as one unit, as `zane build` makes it: the compiler takes
  # in the code of every package, so it optimizes across packages (spec
  # dependencies.md §12.1).
  #
  # The compiler treats a package that has a stamp as one compiled elsewhere,
  # into objects it is given, and compiles the packages without a stamp
  # together with the root (compiler docs/design/separate-compilation.md C1).
  # So here a dependency's package gets no stamp. Its path starts with a part
  # that spells the stamp instead, `depv0Zd27Zi3f9a1c02b7e4d6a8.core` for
  # `v0.27%3f9a1c02b7e4d6a8%core`, which keeps the versions of one package,
  # and packages of one name, apart in the unit.
  module OneUnit
    # What starts the part of a path that spells a stamp. A part is a name in
    # the compiler's sense: a lowercase letter, then letters and digits.
    MARK = "dep"

    # How a tag's characters other than letters and digits are spelled, and
    # `Z` itself, so no two tags are spelled alike.
    SPELLED = {'.' => "Zd", '_' => "Zu", '+' => "Zp", '-' => "Zh", 'Z' => "ZZ"}

    # What stands between the tag and the identity hash.
    HASH = "Zi"

    # A stamp, such as `v0.27%3f9a1c02b7e4d6a8%`, as the first part of a path.
    def self.part(stamp : String) : String
      tag, _, hash = stamp.rchop('%').rpartition('%')
      "#{MARK}#{tag.gsub(SPELLED)}#{HASH}#{hash}."
    end

    # The stamp of the package *id*, up to its last `%`, or "" when it has
    # none.
    def self.stamp(id : String) : String
      id[0, (id.rindex('%') || -1) + 1]
    end

    # *flags* with each dependency's package named without a stamp. A package of
    # the project whose path is already such a name is refused.
    def self.flags(flags : Array(String)) : Array(String)
      ids = Compiler.values(flags, "--package").map(&.partition('=')[0])
      stamped, own = ids.partition(&.includes?('%'))
      if taken = (stamped.map { |id| named(id) } & own).first?
        raise UserError.new("the project's package `#{taken}` has the name an optimized build gives a dependency's package; rename its directory")
      end
      Compiler.parts(flags).flat_map do |flag, value|
        next [flag] unless value
        case flag
        when "--package"
          id, _, dir = value.partition('=')
          [flag, "#{named(id)}=#{dir}"]
        when "--import"
          from, _, rest = value.partition(':')
          path, _, target = rest.partition('=')
          [flag, "#{named(from)}:#{path}=#{named(target)}"]
        else
          [flag, value]
        end
      end
    end

    # The compiler's diagnostics *text* on a build of *flags*, which still have
    # their stamps, with each dependency's package shown as the compiler shows a
    # stamped one: by its name alone, or with its stamp where a line names
    # two versions of it.
    def self.shown(text : String, flags : Array(String)) : String
      stamps = Compiler.values(flags, "--package").map { |value| stamp(value.partition('=')[0]) }.uniq!.reject!(&.empty?)
      return text if stamps.empty?
      parts = stamps.to_h { |s| {part(s), s} }
      spelled = /(#{parts.keys.map { |p| Regex.escape(p) }.join('|')})([A-Za-z0-9_.]+)/
      text.lines(chomp: false).join do |line|
        versions = Hash(String, Set(String)).new { |all, name| all[name] = Set(String).new }
        line.scan(spelled) { |m| versions[m[2]] << m[1] }
        line.gsub(spelled) { |_, m| versions[m[2]].size > 1 ? "#{parts[m[1]]}#{m[2]}" : m[2] }
      end
    end

    private def self.named(id : String) : String
      stamp = stamp(id)
      stamp.empty? ? id : part(stamp) + id[stamp.size..]
    end
  end
end
