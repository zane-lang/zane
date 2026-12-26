require "../git"
require "../toolchain"
require "../progress"
require "./deps"

module Zane::Commands
  # `zane toolchain install [tag]` and `zane toolchain update [tag]` (§4).
  class Toolchain
    USAGE = "usage: zane toolchain install [vMAJOR.MINOR] | zane toolchain update [vMAJOR.MINOR] [--accept-tag-move]"

    def initialize(@args : Array(String), @output : IO, @error : IO)
    end

    def run : Int32
      case @args.first?
      when "install"
        raise UserError.new(USAGE) unless @args.size <= 2
        release = Progress.run(@error) do |progress|
          Zane::Toolchain.install(@args[1]?, progress: progress)
        end
        @output.puts "Zane toolchain #{release.tag} is installed in #{Home.toolchains / release.tag}."
        0
      when "update"
        ToolchainUpdate.new(@args[1..], @output, @error).run
      else
        raise UserError.new(USAGE)
      end
    end
  end

  # `zane toolchain update [tag] [--accept-tag-move]` (§4): installs the
  # compiler release named, or else the newest of the project's major, and
  # moves the project's compiler pin to it, `zane-version` and `zane-commit`
  # together.
  class ToolchainUpdate < EditCommand
    @accept_tag_move = false

    def usage : String
      "usage: zane toolchain update [vMAJOR.MINOR] [--accept-tag-move]"
    end

    def arity : Range(Int32, Int32)
      0..1
    end

    private def options(p : OptionParser) : Nil
      p.on("--accept-tag-move", "Trust the commit the compiler tag points to now, though the lock file pins another") { @accept_tag_move = true }
    end

    def run : Int32
      ws = workspace
      current, locked = ws.toolchain
      tag = @args[0]? || newest_in_major(current)
      release = Progress.run(@error) do |progress|
        Zane::Toolchain.install(tag, @toolchains,
          vet: ->(r : CompilerRelease) { check_tag_move(r, locked) if r.tag == current; nil },
          progress: progress)
      end
      if release.tag == current && Git.same_commit?(release.commit, locked)
        @output.puts "The project is already built by #{current}, which is installed; nothing changed."
        return 0
      end

      resolve(ws.manifest.with_compiler(release.tag, release.commit))
      ProjectFiles.change(ws.root,
        ->(doc : Coda::Doc) { doc.root["zane-version"] = release.tag; nil },
        ->(doc : Coda::Doc) { doc.root[Manifest::COMPILER_COMMIT] = release.commit; nil })
      @output.puts "Updated zane #{current} -> #{release.tag} (commit #{release.commit[0, 12]})."
      0
    end

    # The newest compiler release of *current*'s major, from *current* on, that is
    # installed or has an archive for this host. A release is published before its
    # macOS archives are built. When no release qualifies, the newest is returned,
    # and installing it reports the missing archive. Moving to another major can require changes to the project's code, so it is done only by
    # naming the release (spec dependencies.md §2.3, §14).
    private def newest_in_major(current : String) : String
      major = CompilerRelease.version(current).not_nil![0]
      progress = Progress.current
      progress.step("Listing the releases of #{CompilerRelease::URL}")
      releases = Zane::Toolchain.releases.call
      progress.done("Found #{releases.size} compiler #{releases.size == 1 ? "release" : "releases"}")
      since = CompilerRelease.version(current).not_nil!
      candidates = CompilerRelease.newest_first(releases).select do |tag|
        version = CompilerRelease.version(tag).not_nil!
        version[0] == major && version >= since
      end
      if candidates.empty?
        raise UserError.new("#{CompilerRelease::URL} has no release of major #{major} from #{current} on; name the release to move to")
      end
      installed = CompilerRelease.installed(@toolchains)
      return candidates.first if installed.has_key?(candidates.first)
      progress.step("Finding the newest release for #{Zane::Toolchain.host}")
      newer = candidates.take_while { |tag| !installed.has_key?(tag) }
      found = Archive.newest_with(CompilerRelease::URL, newer, ->(tag : String) { Zane::Toolchain.asset(tag) },
        limit: Archive::TRIED + 1) ||
              candidates.find { |tag| installed.has_key?(tag) }
      progress.done(found ? "The newest release for #{Zane::Toolchain.host} is #{found}" : "Found no release for #{Zane::Toolchain.host}")
      found || candidates.first
    end

    # A compiler tag that now points to another commit than the lock pins has
    # moved, which `zane` accepts only with `--accept-tag-move` (spec
    # dependencies.md §4, §14).
    private def check_tag_move(release : CompilerRelease, locked : String) : Nil
      return if @accept_tag_move || Git.same_commit?(release.commit, locked)
      raise UserError.new("security error: #{CompilerRelease::URL} tag #{release.tag} is commit #{release.commit}, " \
                          "but the lock file pins #{locked}. The tag has moved; to trust the new commit, run " \
                          "`zane toolchain update #{release.tag} --accept-tag-move`")
    end
  end
end
