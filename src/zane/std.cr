module Zane
  # The `std` project, which holds `core` and the templates most projects
  # start from. The installers and `zane self update` keep its newest release
  # in the package cache, so `zane new` can use its templates offline
  # (docs/design/cli.md §2.1, §4.2).
  module Std
    URL = "https://github.com/zane-lang/std"

    # The command that creates a program from std's templates, which `zane`
    # shows to a user who has no project yet.
    NEW = "zane new #{URL} hello --template app"
  end
end
