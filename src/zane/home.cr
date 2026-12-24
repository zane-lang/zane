module Zane
  # Where `zane` keeps what it shares between projects: `~/.zane`, or the
  # directory `ZANE_HOME` names.
  module Home
    def self.dir : Path
      if home = ENV["ZANE_HOME"]?.presence
        Path[home].expand
      else
        Path.home / ".zane"
      end
    end

    # The installed compilers, one directory per release tag.
    def self.toolchains : Path
      dir / "toolchains"
    end

    # The package cache, shared by every project (spec dependencies.md §7).
    def self.packages : Path
      dir / "packages"
    end

    # The prebuilt C archives that packages name by URL, each named by its
    # SHA-256 and shared by every project (spec dependencies.md §7).
    def self.archives : Path
      dir / "archives"
    end

    # What the compiler answered about packages (`Answers`).
    def self.answers : Path
      dir / "answers"
    end

    # Creates the directory *path* and its missing parents. `Dir.mkdir_p`
    # raises when another process creates one of them between its check and its
    # own attempt, so this method then tries again: once for each part of
    # *path*, since that directory exists the next time.
    def self.make(path : Path) : Nil
      path.parts.size.times do
        return Dir.mkdir_p(path)
      rescue File::AlreadyExistsError
        # Another process created one of them.
      end
      Dir.mkdir_p(path)
    end
  end
end
