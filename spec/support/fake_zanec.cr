require "../../src/zane/compiler"
require "json"
require "../../src/zane/sha256"
require "../../src/zane/target"

# Stands in for `zanec` in the specs.
# - `--rewrite STAMP INPUT OUTPUT` writes the stamp's line followed by the
#   input. Given the compiler's marker of a read of the build's arguments,
#   which is no object, the fake compiler exits with status 1 instead.
# - `--remap FROM TO INPUT OUTPUT` writes a line naming both stamps followed
#   by the input.
# - Run as a compiler (any run given `--package`), it appends its arguments
#   to the file `FAKE_ZANEC_LOG` names and exits with `FAKE_ZANEC_STATUS`.
#   Besides that:
#   - `--build OUT` copies the fake compiler itself to OUT, or, with
#     `FAKE_NO_PROGRAM` set, writes nothing, so no program can start.
#   - `--object OUT` writes its arguments to OUT. With `FAKE_ZANEC_C` set, it
#     also writes beside OUT what a package's C adds: `STEM.c.0.o` and
#     `STEM.c.hashes`. With `FAKE_ZANEC_ARGUMENTS` set and a
#     `--build-argument` given, it writes the empty `STEM.arguments`, as the
#     compiler does when a `comptime` call reads the build's arguments.
#   - `--tier-up OUT` writes OUT once it has logged, unless `FAKE_TIER_HANG`
#     is set, in which case it never finishes.
#   - `--compile-commands OUT` writes a database of each `.c` file directly in
#     a `--package` directory, whose arguments name `FAKE_FFI_DIR` with
#     `-isystem`.
#   - `--url-archives OUT` writes `SHA256 URL PACKAGE` for each `archive` row
#     with a URL in a `--package` directory's `package.coda` whose pattern matches
#     the target. With `FAKE_NO_URL_ARCHIVES` set, it prints its usage and
#     exits with 2, as a compiler that has no such flag does.
#   - `--reached OUT` writes the packages that the first package reaches
#     through the `import` lines of its `.zn` files, or, with `--no-root`,
#     that any package of the first package's project reaches. The fake
#     compiler refuses a file that holds `syntax error`, as it does in every
#     run that reaches such a file. Unless `FAKE_REACHED` is set, it prints its
#     usage, logs nothing and exits with 2, as a compiler that has no such
#     flag does.
#   - `--root-kind OUT` writes `program` when a `.zn` file of the package holds
#     ` main(`, or else `plugin`. Unless `FAKE_ROOT_KIND` is set, it prints its
#     usage, logs nothing and exits with 2, as a compiler that has no such
#     flag does.
#   - `--targets OUT` writes `TARGET EXTENSION PACKAGE...` for the first
#     package, or, with `--no-root`, for each one, from the `targets` list and
#     the `extension` rows of each `package.coda`, and refuses a root that does not
#     run on the target. The run is not logged.
#   - `--library OUT` writes OUT.
#   - In any other run but `--compile-commands`, the fake compiler refuses
#     such a row unless `--archives DIR` is given and `DIR/SHA256` holds the
#     bytes. The fake compiler refuses a `package.coda` that holds `malformed` in
#     every run, and one whose URL is not quoted, since an unquoted `#`
#     starts a comment in Coda.
#   - `--link-after FILE` writes the packages the build reaches to
#     `FILE.reached`, all of them unless `FAKE_REACHED` is set, and then
#     `FAKE_WRITE_BACKS` to FILE, or a file naming no place when that is unset,
#     and reads the objects to link from standard input. The log names them as `--link` would, in place of the
#     flag and of `--inputs`, whose files are named at random. With
#     `FAKE_NO_LINK_AFTER` set, it prints its usage and exits with 2, as a
#     compiler that has no such flag does.
#   - `--inputs OUT` writes the `.zn`, `.c` and `.coda` files of each package
#     reached to OUT, and the path of `added.h` in the first package's
#     directory, where a header would be read if it were there.
#   - With `FAKE_WARNING` set, `--build` and `--cgt` write that warning.
# - `--lsp --zane ZANE` logs its arguments, writes `log: ` to standard error
#   and copies standard input to standard output. With `FAKE_NO_LSP` set, it
#   prints its usage and exits with 2, as a compiler with no language server
#   does. With `FAKE_LSP_LOG_BYTES` set, it writes that many bytes to
#   standard error instead of copying, and exits.
# - `@FILE` alone takes the arguments from FILE, each ended by a NUL, and logs
#   a line `@FILE` first. With no arguments, the fake compiler prints its
#   usage and exits with 2; the usage names `@FILE` unless
#   `FAKE_NO_ARGUMENTS_FILE` is set. A program is told from the compiler by
#   `ZANE_TIER_UP`, which `zane` sets for each program it runs.
# - Run as the program that `--build` produced, it prints its arguments and
#   exits with `FAKE_PROGRAM_STATUS`. With `FAKE_PROGRAM_TIER` set, it first
#   waits for the file `ZANE_TIER_UP` names, unless it is under
#   `\\wsl.localhost`, which only Windows opens, and writes that name to `FAKE_PROGRAM_TIER`, with
#   `WSLENV` on a second line when that is set.

# The `archive` rows with a URL that apply to this run's target: each one's
# SHA-256, URL and package.
def url_rows : Array({String, String, String})
  target = ARGV.index("--target").try { |i| ARGV[i + 1] } || Zane::Target::HOST
  packages = Zane::Compiler.values(ARGV, "--package").map { |value| value.split('=', 2) }.to_a
  packages.flat_map do |(id, dir)|
    settings = File.join(dir, "package.coda")
    next [] of {String, String, String} unless File.file?(settings)
    if File.read(settings).includes?("malformed")
      STDERR.puts "fake compiler error: #{settings} is malformed"
      exit 1
    end
    rows = File.read_lines(settings).map(&.split).select { |row| row[0]? == "archive" && row[1].includes?("://") }
    if bare = rows.find { |row| !row[1].starts_with?('"') }
      STDERR.puts "fake compiler error: #{settings}: quote #{bare[1]}, since `#` starts a comment"
      exit 1
    end
    rows.select { |row| File.match?(row[2], target) }
      .map { |row| row[1].strip('"') }
      .map { |url| {url.split("#sha256=").last, url, id} }
  end
end

# The packages this run reaches, by name, from the root, or with `--no-root`
# from every package of the first package's project.
def reached(from : String? = nil) : Array(String)
  packages = Zane::Compiler.values(ARGV, "--package").map { |value| value.split('=', 2) }.to_h { |(id, dir)| {id, dir} }
  imports = Zane::Compiler.values(ARGV, "--import")
  stamp = packages.first_key.rpartition('%')[0]
  found = from ? [from] : ARGV.includes?("--no-root") ? packages.keys.select { |id| id.rpartition('%')[0] == stamp } : [packages.first_key]
  found.each do |id|
    Dir.children(packages[id]).select(&.ends_with?(".zn")).sort.each do |name|
      file = File.join(packages[id], name)
      File.read_lines(file).each do |line|
        if line == "syntax error"
          STDERR.puts "fake compiler error: #{file} has a syntax error"
          exit 1
        end
        next unless line.starts_with?("import ")
        path = line.lchop("import ").rstrip(";").rstrip('$')
        target = imports.find(&.starts_with?("#{id}:#{path}=")).try(&.rpartition('=')[2])
        found << target if target && !found.includes?(target)
      end
    end
  end
  found
end

# The entries of the `targets` list in *dir*'s `package.coda`.
def listed_targets(dir : String) : Array(String)
  settings = File.join(dir, "package.coda")
  return [] of String unless File.file?(settings)
  File.read(settings)[/^targets \[\n(.*?)^\]/m, 1]?.try(&.split) || [] of String
end

# What `--targets` writes, or nil when the root does not run on the target.
def target_lines : Array(String)?
  packages = Zane::Compiler.values(ARGV, "--package").to_h { |value| {value.split('=', 2)[0], value.split('=', 2)[1]} }
  asked = ARGV.index("--target").try { |i| ARGV[i + 1] }
  root = !ARGV.includes?("--no-root")
  (root ? [packages.first_key] : packages.keys).map do |id|
    names = reached(id)
    lists = names.map { |name| listed_targets(packages[name]) }.reject(&.empty?)
    runs = ->(target : String) { lists.all?(&.any? { |entry| File.match?(entry, target) }) }
    target = asked || "host" if runs.call(asked || Zane::Target::HOST)
    target ||= lists.flatten.uniq!.find { |entry| !entry.includes?('*') && runs.call(entry) } unless asked
    return nil if root && target.nil?
    extension = names.compact_map { |name| (Path[packages[name]] / "package.coda").try { |f| File.file?(f) ? File.read(f)[/extension\s+(\S+)/, 1]? : nil } }.first?
    extension = extension ? ".#{extension}" : Zane::Target.library_extension(target && target != "host" ? target : Zane::Target::HOST)
    "#{target || "-"} #{root ? extension : "-"} #{names.join(' ')}"
  end
end

program = ENV.has_key?("ZANE_TIER_UP")

if !program && ARGV.size == 1 && ARGV[0].starts_with?('@')
  arguments = File.read(ARGV[0].lchop('@')).split('\0')
  raise "the arguments' file does not end in a NUL" unless arguments.pop.empty?
  ARGV.replace(arguments)
  ENV["FAKE_ZANEC_LOG"]?.try { |log| File.open(log, "a", &.puts("@FILE")) }
end

if !program && ARGV.empty?
  STDERR.puts "usage: zanec [--cst|--sst] (SOURCE|-)"
  STDERR.puts "       zanec @FILE" unless ENV["FAKE_NO_ARGUMENTS_FILE"]?
  exit 2
elsif ARGV.first? == "--reached" && ENV["FAKE_REACHED"]?.nil?
  STDERR.puts "usage: zanec [--cst|--sst] (SOURCE|-)"
  exit 2
elsif ARGV.first? == "--targets"
  unless lines = target_lines
    STDERR.puts "fake compiler error: a package does not run on the target"
    exit 1
  end
  File.write(ARGV[1], lines.map { |line| "#{line}\n" }.join)
elsif ARGV.first? == "--root-kind"
  if ENV["FAKE_ROOT_KIND"]?.nil?
    STDERR.puts "usage: zanec [--cst|--sst] (SOURCE|-)"
    exit 2
  end
  dir = Zane::Compiler.values(ARGV, "--package").first.split('=', 2).last
  sources = Dir.children(dir).select(&.ends_with?(".zn")).map { |name| File.read(File.join(dir, name)) }
  File.write(ARGV[1], sources.any?(&.includes?(" main(")) ? "program\n" : "plugin\n")
elsif ARGV.first? == "--lsp"
  if ENV["FAKE_NO_LSP"]?
    STDERR.puts "usage: zanec [--cst|--sst] (SOURCE|-)"
    exit 2
  end
  if log = ENV["FAKE_ZANEC_LOG"]?
    File.open(log, "a") { |f| f.puts ARGV.join(" ") }
  end
  STDERR.puts "log: started"
  if bytes = ENV["FAKE_LSP_LOG_BYTES"]?
    STDERR.write(Bytes.new(bytes.to_i, 'x'.ord.to_u8))
    STDERR.flush
    exit 0
  end
  IO.copy(STDIN, STDOUT)
elsif ARGV.first? == "--rewrite"
  if log = ENV["FAKE_ZANEC_LOG"]?
    File.open(log, "a") { |f| f.puts ARGV.join(" ") }
  end
  _, stamp, input, output = ARGV
  if input.ends_with?(".arguments")
    STDERR.puts "fake compiler error: #{input} is no object"
    exit 1
  end
  File.write(output, "rewritten #{stamp}\n#{File.read(input)}")
elsif ARGV.first? == "--remap"
  if log = ENV["FAKE_ZANEC_LOG"]?
    File.open(log, "a") { |f| f.puts ARGV.join(" ") }
  end
  _, from, to, input, output = ARGV
  File.write(output, "remapped #{from} #{to}\n#{File.read(input)}")
elsif ARGV.includes?("--package")
  if ARGV.includes?("--link-after") && ENV["FAKE_NO_LINK_AFTER"]?
    STDERR.puts "usage: zanec [--cst|--sst] (SOURCE|-)"
    exit 2
  end
  after, inputs = {"--link-after", "--inputs"}.map { |flag| ARGV.index(flag).try { |i| ARGV.delete_at(i, 2)[1] } }
  linked = [] of String
  if after && ENV.fetch("FAKE_ZANEC_STATUS", "0") == "0"
    packages = Zane::Compiler.values(ARGV, "--package").to_h { |value| {value.split('=', 2)[0], value.split('=', 2)[1]} }
    names = ENV["FAKE_REACHED"]? ? reached : packages.keys
    File.write("#{after}.reached", names.map { |id| "#{id}\n" }.join)
    File.write("#{after}.partial", ENV.fetch("FAKE_WRITE_BACKS", "zanec write-backs 1\n"))
    File.rename("#{after}.partial", after)
    linked = STDIN.each_line.flat_map { |path| ["--link", path] }.to_a
    if inputs
      files = names.flat_map { |id| Dir.children(packages[id]).select(&.matches?(/\.(zn|c|coda)$/)).map { |f| File.join(packages[id], f) } }
      File.write(inputs, (files << File.join(packages.first_value, "added.h")).join('\n'))
    end
  end
  if log = ENV["FAKE_ZANEC_LOG"]?
    File.open(log, "a") { |f| f.puts (ARGV.to_a + linked).join(" ") }
  end
  status = ENV.fetch("FAKE_ZANEC_STATUS", "0").to_i
  if status != 0
    STDERR.puts "fake compiler error"
    exit status
  end
  if ENV["FAKE_REACHED"]?
    listed = reached
    if i = ARGV.index("--reached")
      File.write(ARGV[i + 1], listed.map { |id| "#{id}\n" }.join)
      exit 0
    end
  end
  if i = ARGV.index("--url-archives")
    if ENV["FAKE_NO_URL_ARCHIVES"]?
      STDERR.puts "usage: zanec [--cst|--sst] (SOURCE|-)"
      exit 2
    end
    File.write(ARGV[i + 1], url_rows.map { |row| "#{row.join(" ")}\n" }.join)
    exit 0
  end
  unless ARGV.includes?("--compile-commands")
    dir = ARGV.index("--archives").try { |i| ARGV[i + 1] }
    url_rows.each do |sha256, url, id|
      path = File.join(dir || "", sha256)
      next if dir && File.file?(path) && Zane::SHA256.file(Path[path]) == sha256
      STDERR.puts "fake compiler error: #{id} has no usable archive for #{url}"
      exit 1
    end
  end
  if ARGV.first? == "--cgt"
    ENV["FAKE_WARNING"]?.try { |text| STDERR.puts text }
  end
  if i = ARGV.index("--build")
    ENV["FAKE_WARNING"]?.try { |text| STDERR.puts text }
    File.copy(Process.executable_path.not_nil!, ARGV[i + 1]) unless ENV["FAKE_NO_PROGRAM"]?
  end
  if i = ARGV.index("--library")
    File.write(ARGV[i + 1], "library")
  end
  if i = ARGV.index("--object")
    File.write(ARGV[i + 1], "object #{ARGV.join(" ")}")
    if ENV["FAKE_ZANEC_C"]?
      stem = Path[ARGV[i + 1]].parent / Path[ARGV[i + 1]].stem
      File.write("#{stem}.c.0.o", "assembled")
      File.write("#{stem}.c.hashes", "hashes")
    end
    if ENV["FAKE_ZANEC_ARGUMENTS"]? && ARGV.includes?("--build-argument")
      File.write("#{Path[ARGV[i + 1]].parent / Path[ARGV[i + 1]].stem}.arguments", "")
    end
  end
  if i = ARGV.index("--compile-commands")
    dirs = Zane::Compiler.values(ARGV, "--package").map { |value| value.split('=').last }
    entries = dirs.flat_map do |dir|
      Dir.children(dir).select(&.ends_with?(".c")).sort.map do |c|
        file = File.join(dir, c)
        {"directory" => dir, "file" => file, "arguments" => ["clang", "-isystem", ENV.fetch("FAKE_FFI_DIR", ""), "-c", file]}
      end
    end
    File.write(ARGV[i + 1], entries.to_json)
  end
  if i = ARGV.index("--tier-up")
    sleep 1.hour if ENV["FAKE_TIER_HANG"]?
    File.write(ARGV[i + 1], "tier 1")
  end
else
  if tier = ENV["FAKE_PROGRAM_TIER"]?
    library = ENV["ZANE_TIER_UP"]? || ""
    deadline = Time.instant + 10.seconds
    until library.empty? || library.starts_with?("\\\\wsl.localhost\\") || File.exists?(library) || Time.instant > deadline
      sleep 10.milliseconds
    end
    File.write(tier, [library, ENV["WSLENV"]?].compact.join('\n'))
  end
  puts "program ran with [#{ARGV.join(", ")}]"
  exit ENV.fetch("FAKE_PROGRAM_STATUS", "0").to_i
end
