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
  end
end
