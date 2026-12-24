require "spec"
require "file_utils"
require "../src/zane/cli"
require "../src/zane/sha256"
require "../src/zane/coda"

alias CodaValue = String | Hash(String, Array(String) | Hash(String, Hash(String, String)))

# The top-level fields of a `.coda` file, with strings as themselves and keyed
# tables as their columns and rows, so a whole file compares with one `eq`.
def read_coda(path : Path) : Hash(String, CodaValue)
  Coda::Doc.parse_file(path) do |doc|
    doc.root.to_h do |key, node|
      value = case node
              when Coda::StringNode then node.value
              when Coda::KeyedTable
                rows = node.to_h { |k, row| {k, row.to_h} }
                {"columns" => node.columns, "rows" => rows}.as(Hash(String, Array(String) | Hash(String, Hash(String, String))))
              else raise "unexpected #{node.class} at #{key}"
              end
      {key, value.as(CodaValue)}
    end
  end
end

# Toolchains the specs install go here, never into the real ~/.zane.
ENV["ZANE_HOME"] = File.join(Dir.tempdir, "zane-spec-home-#{Process.pid}")

# Makes the files a person writes under *root* an hour older when they were
# written in the last minute, so a build may be kept (`KeptBuild`) even on a
# file system that keeps whole seconds.
def backdate(root : Path) : Nil
  Dir.glob((root / "**" / "*").to_posix.to_s, match: :dot_files) do |path|
    next unless Zane::KeptBuild::SOURCES.includes?(File.extname(path))
    modified = File.info(path).modification_time
    next if modified < Time.utc - 1.minute
    File.utime(modified - 1.hour, modified - 1.hour, path)
  end
end
