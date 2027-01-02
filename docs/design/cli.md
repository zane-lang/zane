# The `zane` command

`zane` is the tool a Zane programmer runs. It creates projects, manages their
dependencies, and builds and runs them. It does not compile anything itself.
The `zane-version` of the project being built names the compiler that builds
it and every package it depends on, and `zane` installs and runs that
compiler, `zanec`
([`dependencies.md` §14](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#14-toolchain-version)).

This document lists every command, says which parts of the spec each one
carries out, and states what `zane` needs from `zanec`. The spec is the source
of truth for the files and the rules; this document cites it rather than
restating it.

---

## 1. What `zane` owns, and what it leaves to `zanec`

`zane` is not pinned by any project, so one installed copy must build projects
pinned to any compiler version. Everything whose behavior a pin has to fix
belongs to the compiler instead.

| `zane` | `zanec` (the pinned compiler) |
|---|---|
| Creating projects | Parsing, checking, lowering, code generation |
| Reading, validating and writing `zane.coda` and `zane-lock.coda` | Rewriting the `!` placeholder prefix of a library's exports |
| Resolving tags, verifying commits and archive hashes | Linking a program with the runtime it carries |
| The global package cache | Cross-compilation for `--target` |
| Downloading and verifying the C archives a `package.coda` names by URL (§3.1) | Reading `package.coda`, and choosing the rows that apply to a target |
| Installing compilers and running the pinned compiler, and updating itself (§4.2) | Writing a library's objects for a release |
| Listing a project's builds for an editor, and starting the language server (§2.7, §2.8) | The language server: what an editor shows of a project's code |

The interface between the two is a contract (§5). A change to it is the one
kind of change that can break a project nobody touched.

`zane` is written in [Crystal](https://crystal-lang.org) for now, and is to be
ported to Zane once Zane can carry it. It reads and writes `.coda` files
through the Crystal binding of [`zane-lang/coda`](https://github.com/zane-lang/coda),
vendored as a submodule, and it hashes with its own SHA-256, so a release links
no TLS or crypto library. Repositories are fetched with `git` and archives
downloaded with `curl`, which every supported system ships. `zane` reads a release archive's tar format
itself, decompressing it with the zlib Crystal links, so that it checks every
entry before it writes anything (§3.1).

### 1.1 Progress on a terminal

When stderr is a terminal and `TERM` is not `dumb`, every command reports its
slow steps there as they happen: listing a repository's tags or the
compiler's releases, finding the release `new` takes a template from, fetching a package's
checkout, downloading, verifying and unpacking an archive, a C archive
named by URL included,
rewriting and remapping objects, compiling a dependency or the project's
packages, and installing a toolchain (§4.1). A finished step stays on screen
with a check mark, what it found and how long it took; the running step is
redrawn in place with a spinner and, when it counts bytes or files, a
progress bar with the amount done and the time left, and the rate for bytes.
The redrawn line is fitted to the terminal's width. A failed step is marked
`✗` above the error.

Versions whose objects the cache already holds, prebuilt or compiled from
source, are named in one line as coming from the cache. `build` uses no such
objects (§2.3), and its line names the dependencies as compiled from source.

What `zanec` writes while it checks or compiles the project's packages is
held and written once the step is marked done or failed, so it never lands
inside the redrawn line; a program `run` or `test` starts writes straight to
the terminal. Compiling a dependency, rewriting and remapping show what the
compiler wrote only when it fails, as part of the error. The lines
commands print to stdout come between steps. A non-empty `NO_COLOR` turns
colours off. Redirected stderr and dumb terminals get none of this, and see
`zanec`'s output as it is written.

---

## 2. Project commands

### 2.1 `zane new <url> <dir>`

Creates a project in `dir` from a template of the repository at `url`. `dir`
is created if it does not exist, and `.` is the current directory. `zane`
holds no templates of its own, so a new user starts from the templates of
[`std`](https://github.com/zane-lang/std), whose README gives the command:

```sh
zane new https://github.com/zane-lang/std hello --template app
```

A template is a project of its own in the repository's `templates/<name>/`
([`dependencies.md` §3.3](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#33-project-templates)).
Its manifest names its own repository by path, as `../..`, so the library's
CI builds each template against the library's current code.

**Finding the template.** `new` lists the repository's tags with
`git ls-remote`, as `zane add` does (§3), takes the highest version tag, or
the tag `--tag` names, and checks it out into the package cache. When the tags
cannot be listed, `new` takes the highest version whose checkout is already in
the package cache, or the version `--tag` names, and its closing message names
the cache as the source. The installers and `zane self update` put the newest
`std` in the cache (§4.2), so `std`'s templates work offline. With neither,
`new` fails. `--template` names one of the repository's templates. A
repository with one template needs no `--template`. For a repository with
several, `new` asks in a terminal, and otherwise fails and lists them.

**The target directory** must be empty except for the files a newly created
repository holds: `.git/`, `.github/`, `README*`, `LICENSE*`, `COPYING*`,
`.gitignore` and `.gitattributes`. Anything else is an error, which lists what
was found. This stops `zane new` run by mistake in a folder of projects from
filling that folder with project files. `new` keeps each file that is already
there and names the files of the template it left out. A symbolic link counts
as such a file, so `new` writes nothing outside `dir`; a `.gitignore` that is
one is an error. It adds the lines of
the template's `.gitignore` to an existing one.

In a terminal, `new` asks these questions, showing the default for each:

| Question | Default | Flag |
|---|---|---|
| Create the project in `<absolute path>`? | yes | `--yes` |
| Template, when the repository has several | none | `--template` |
| Package name | the directory's name, converted to camelCase | `--name` |
| Version pattern | the template's | `--version-pattern` |
| Initialise a Git repository? | yes, unless already inside one | `--no-git` |

`--yes` accepts every default. When standard input is not a terminal, `new`
asks nothing: it uses the flags and defaults, and fails if a default cannot be
worked out. The name must be a valid package name
([`lexical.md` §3](https://github.com/zane-lang/spec/blob/main/spec/lexical.md)).
The version-pattern question explains the pattern in one line, because the
spec fixes the pattern when the project is created
([`dependencies.md` §2.1](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#21-manifest-zanecoda)).

**What `new` writes** is a copy of the template with these changes:

- **The package named like the template gets the project's name.** `new`
  renames its directory in `lib/`, `bin/` or both, its test package's directory, and
  the source file `<template>.zn` in each. In every source file it rewrites
  the `package`, `import` and `export` lines that name the package, and the
  qualifier `<template>$` in a file whose import allows it. It leaves strings
  and comments as they are, and a subpackage that has the template's name.
- **The dependency on the template's repository is pinned** to the release the
  template came from: the row's path becomes `release` when that release
  publishes prebuilt objects for this machine, and `source` otherwise, and the
  lock file gets the URL, as given to `new`, and the commit. The other
  dependencies keep the template's pins, which its author built it with.
- **`zane-version`** becomes the newest installed compiler that has the major
  of the template's `zane-version` and is no older (§4.1). With none
  installed, it stays the template's, whose commit the template's lock file
  holds, and `new` prints the command that installs it. `--zane-version` names
  another compiler, held to the same rule.
- **`version-pattern`** becomes the answer to the question above.
- **`.gitignore`** gets `out/` and `compile_commands.json` where it lacks
  them.

`new` makes the whole project in a temporary directory first, and holds it to
the rules of a project. So a template it cannot use, a name that another of
the template's packages has, or a cancelled question leaves `dir` untouched,
though the package cache may by then hold the checkout. `new` refuses a
template that

- does not depend on its own repository by path;
- has no package of its own name in `lib/` or `bin/`, or has a dependency
  whose key is that name;
- depends by path on anything other than its own repository, since the new
  project could not reach that path; or
- holds a symbolic link, which could lead out of the template.

`new` runs no code of the template.

### 2.2 `zane check`

Runs the compiler up to and including semantic checking and stops. This is the
fast loop while editing. It checks the project's library packages together, in
a build with no root, then each package of `bin/` and each test package as the
root of its own build (§5), and stops at the first that fails. A library
package's C files are compiled in each of those builds, so `zane` shows a C
warning the compiler gives once, at the first build that gives it; `build` and
`run` do the same across their programs.

Each check is for the target that `zane build` builds for (§2.3). The build of
the library packages holds those that run on this machine. A library package that runs
on exactly one other target by name has a check of its own, labelled
`lib/page for wasm32`, which runs after all others because it needs a C compiler
for that target. `zane` notes a library package that runs on neither and leaves
it out.

When a package holds C (a `.c` file or a `package.coda`), `check` first writes
`compile_commands.json` at the project's root, the compilation database an
editor's C language server (clangd) reads, so a binding's C sees
`<zane_ffi.h>` and the `include` and `define` rows of its `package.coda`. Each
build's database comes from `zanec --compile-commands`, and `zane` merges
them, each source once; what a build cannot list is left to the check to
report. `zane new` puts the file in `.gitignore`. `check` also copies
`zane_ffi.h` to `include/` of zane's home (`~/.zane/include`), a path that
does not move, for an editor set up by hand. It works from
any directory inside the project, as every command below does: `zane` looks
for `zane.coda` there and in each directory above.

Before calling the compiler, `zane` reads the project's packages from `lib/`,
`bin/` and `test/` and holds them to the rules of
[`packages.md` §2 and §7](https://github.com/zane-lang/spec/blob/main/spec/packages.md#2-projects-and-packages), since `zane`, not the
compiler, lists the directories: a `.zn` file directly in one of the three, a
program package with a subdirectory of sources, a nested test package that
mirrors no subpackage, and the names a project keeps apart.

### 2.3 `zane build [PROGRAM] [--target T] [-o OUT] [--build-argument A ...]`

Resolves and fetches dependencies
([`dependencies.md` §13](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#13-build-flow)),
then has `zanec` build every package in `bin/`, or only
the package you name. Each goes to `out/<target>/<name>`, with
`out/host/<name>` when no target is given, and `-o` names the file when one
package is built. A package that declares no `main` is a plugin package
([`packages.md` §8.1](https://github.com/zane-lang/spec/blob/main/spec/packages.md#81-a-plugin-package-builds-a-dynamic-library)),
so `zane` builds it into the dynamic library a host loads, named
`<name>.so`, or `<name>.dylib` for macOS, `<name>.dll` for Windows and
`<name>.wasm` for WebAssembly, unless a library it exports gives another
extension, such as `.clap`
([`packages.md` §2.8](https://github.com/zane-lang/spec/blob/main/spec/packages.md#28-a-packages-settings-are-in-its-packagecoda)). `zane`
asks the compiler which packages these are (§5). With a pinned compiler
from before `--root-kind` (§5), `zane` builds a plugin package as a program,
and that build fails for the missing `main`. The build is optimized. `T`
is a target triple, spelled as `zig cc` reads it, such as `x86_64-windows-gnu`
([compiler `platforms.md`](https://github.com/zane-lang/compiler/blob/main/docs/design/platforms.md)),
or `wasm32` for a WebAssembly app. It defaults to the host, which `zane` names the same
way: `x86_64-linux-gnu`, `aarch64-macos` or `x86_64-windows-gnu`. When a package
that the build reaches does not run on the host, the default is the one target
that those packages allow instead
([`packages.md` §2.7](https://github.com/zane-lang/spec/blob/main/spec/packages.md#27-a-package-may-list-the-targets-it-runs-on)),
so a Cambrian app goes to `out/wasm32/<name>.wasm`. A
project with no package in `bin/` is refused: its library packages are checked
with `check` and packed for a release with `pack`.

`build` compiles the program or plugin, and every package of the project and of
its dependencies that the build reaches, from their sources, together, as one unit
([`dependencies.md` §12.1](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#121-compiling-a-dependency-from-source)).
The compiler then sees the whole program, so it inlines, evaluates and removes
code across packages. `build` reads no `zane-artifacts.coda`, downloads no
release archive, and neither reads nor writes the objects in the cache, so a
dependency's `from` decides only where its sources are, and `T` may be a target
that no release lists. It downloads the C archives that packages name by URL
(§3.1), as every build does. When the project remaps a version, each package
that named it is compiled against the chosen version, so a signature that does
not fit is an error of the build. `run` and `test` link objects instead (§3.1),
since they are to start the program soon.

The compiler takes a package that has a stamp as one compiled elsewhere, into
objects it is given, so `build` gives no package a stamp (§5). A dependency's
package gets a first part of its path that spells the stamp instead,
`depv0Zd27Zi3f9a1c02b7e4d6a8.core` for `v0.27%3f9a1c02b7e4d6a8%core`, so two
versions of one package, and packages of one name, stay apart in the unit. A
part of a path holds letters and digits only: `Zd` spells `.`, `Zu` `_`, `Zp`
`+`, `Zh` `-` and `ZZ` `Z`, and `Zi` comes before the identity hash. These
names show in a debugger and in `inspect --optimize` (§4). In the compiler's
diagnostics `zane` shows a package by its own name, with its stamp where a line
names two versions of it, as the compiler does for a package with a stamp.
`zane` also leaves out the C compiler's warnings about a dependency's C, which
are for its author to fix.

The project's `fixed-region` and `spawned-fixed-region`, when its manifest
gives them, set how much memory each thread of execution's nested scopes may
take, in every program, plugin and test package it builds
([`memory.md` §3.7](https://github.com/zane-lang/spec/blob/main/spec/memory.md#37-nested-scopes-share-a-bounded-fixed-size-region)).
`zane` checks that each is a positive whole number of `MiB` or `GiB` whose
byte count fits its `Int64` representation, and passes it in bytes (§5).
There is no `32GiB` cap: native addresses let the runtime reserve whatever
range the target system permits. A dependency's manifest cannot set either
([`dependencies.md` §2.1](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#21-manifest-zanecoda)).

`--build-argument A`, given any number of times, adds `A` to the arguments
the build is started with, in order: inside a call marked `comptime`, the
runtime's `arguments` gives them
([`effects.md` §5.6](https://github.com/zane-lang/spec/blob/main/spec/effects.md#56-explicit-compile-time-evaluation)).
`build`, `run`, `test` and `inspect` take it, and pass it to every compiler
run of the program's, plugin's or test package's own build, both tiers of `run` and
`test` included, so the two tiers compute the same values. Each dependency
that `run` or `test` compiles from source or a path is compiled with them too,
and `fetch` takes it for those dependencies alone.
Only the root package reaches the runtime
([`packages.md` §6.1](https://github.com/zane-lang/spec/blob/main/spec/packages.md#61-program-plugin-and-test-packages-are-roots)),
but an exported lambda has the rights of root-package code wherever it is
declared
([§8.4](https://github.com/zane-lang/spec/blob/main/spec/packages.md#84-exports-have-entry-point-rights)),
so a library's exported lambda can read them. The compiler marks an object
whose marked calls read them (§5), and the cache reuses such an object only
for the same arguments; an object without the mark is reused whatever they
are (§3.1). A release whose prebuilt objects carry the mark was compiled with
its publisher's arguments, so `run` and `test` compile it from source instead. With
none given, nothing is passed, so a compiler released before `comptime`
still builds the project.

### 2.4 `zane run [PROGRAM] [--target T] [--build-argument A ...] [-- ARGS]`

Builds a program package for the host into `out/run/<name>`, or for the target
`--target` names into `out/run/<target>/<name>`, then runs it with `ARGS` and
exits with its status. In a project with several programs, you name
the program to run. A plugin package (§2.3) is no program to run: `run` leaves
the project's plugin packages out when it is given no name, and refuses one
that is named. `run` uses the build that gives the program's result
soonest, counting the build and the run together: the compiler's tiered build
([compiler `tiers.md`](https://github.com/zane-lang/compiler/blob/main/docs/design/tiers.md)).
`zane` builds the program unoptimized, tier 0, and runs it as soon as it is
linked. The optimized build, tier 1, starts at the same moment in the
background, so the two builds do not compete for the processor. `ZANE_TIER_UP`
names tier 1's library beside the program, `<name>.tier1.so`
(`.dylib` for macOS, `.dll` for Windows). Tier 0 moves each of its functions to
tier 1 once that library is there, so a short program never waits for the
optimizer and a long one finishes on optimized code. A tier-1 build still
going when the program ends is stopped, and what an earlier run left beside
the program is removed before the build. The program behaves the same either
way, so only its speed differs from the program `build` makes.

`--target T` builds both tiers for another target, spelled as `build` takes it
(§2.3), into `out/run/<target>/`, and starts the program on this machine. The
system must be able to start a program for that target: macOS on ARM64 starts
an x86-64 program through Rosetta, WSL starts a Windows program, and Linux
starts a foreign program through Wine or QEMU once `binfmt_misc` is set up for
it. Only the system can answer that, so `zane` builds the program first, and
when the system refuses to start it, the error names `zane build --target T`.
From WSL, `zane` lists `ZANE_TIER_UP` in `WSLENV`, since WSL passes a Windows
program no other variable, and spells the library's path as Windows does, so
the program finds its tier 1.
The host's own triple has the same effect as no `--target`. Each target keeps its
own program, tier 1 and record, so switching between targets builds nothing
again. The dependencies' objects are linked for the target too (§3.1), so `run`
refuses a release that lists none for it, while `build` compiles every
dependency from source and takes any target.

While nothing a program was built from has changed, `run` starts it again
without running the compiler. It takes the tier-1 library the last run left, or
builds tier 1 in the background when that run ended before the library was done,
and shows the warnings of the build again. A record beside the program,
`<name>.kept`, holds what the build depended on:

- each path the compiler lists (`--inputs`, §5), with the file's size and
  modification time, or that there was no file;
- the manifest, the lock file and every Zane source of the project and of each
  path dependency, in the same way, and the names in each directory that holds a
  source or a package, but hidden ones;
- the project's directory, the compiler's path, the build's arguments, `zane`'s
  own version, and the `ZANE_*` and `ZIG` variables.

The record names each file by its absolute path, so it holds only for the
project directory it was written in. After a project is copied or moved, its
`out/` included, the next run builds again. A run that reaches the project by
another path, such as through a symbolic link, also builds again when the shell
sets `$PWD` to that path.

When a source was modified after the build started, or just before it, `zane`
writes no record, since the build may have read the file before the change. The record does not
hold the system's shared libraries or the files of the toolchain beside the
compiler, so after a change to one of those, `zane clean` makes the next run
build again.

### 2.5 `zane test [TEST] [--build-argument A ...] [-- ARGS]`

Builds every test package in `test/`, or only the test package named by its
directory under `test/`, such as `gui/opengl`, for the host into `out/test/`,
and runs each with `ARGS`, each built and run as `run` builds and runs a
program, an unchanged one without the compiler, so the two never differ. Each test package is the root of its
own build, and the project's library packages are compiled with it
([`packages.md` §7.2](https://github.com/zane-lang/spec/blob/main/spec/packages.md#72-each-test-package-is-the-root-of-its-own-test-build)).
The graph is the project's `deps` and `test-deps` together
([`dependencies.md` §13](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#13-build-flow)).
Run on one test package, `test` exits with its status. Run on all, it names
each as it starts, then says how many passed or which failed, and exits with
1 when any did. A project with no test package is refused.

Each test package defines its own tests and their reporting: `zane` runs
one program for each test package and passes on that program's exit status, so a
testing library in `test-deps` decides how failures are counted and shown.

### 2.6 `zane clean`

Deletes `out/`.

### 2.7 `zane builds`

Prints the builds `zane check` checks, as one JSON object on standard output.
It runs the compiler to list the packages each build reaches, and downloads
the C archives those packages name by URL and the cache lacks (§3.1):

```json
{"builds": [{"label": "the library packages", "flags": ["--no-root", "--package", "geo=/p/lib/geo", "..."]},
            {"label": "bin/app/", "flags": ["--root", "--package", "app=/p/bin/app", "..."]}]}
```

Each build has the label `zane check` shows for it and the flags `check`
passes the compiler (§5), `--target` included when the build is for another
target than the host, without `--check`, but with every package that the build
may import and that runs on its target rather than those it reaches, since an
editor offers packages the source does not import yet. The language server (§2.8) runs
`zane builds` in each project an editor opens and checks each file in the
first build that holds it, so an editor shows the problems `zane check`
reports. Like `check`, `builds` fetches what the project's graph needs
first, those C archives included, and its progress and warnings go to standard error.

### 2.8 `zane lsp`

Runs the language server an editor starts for Zane files: the compiler's own
server, `zanec --lsp --zane ZANE`, on `zane lsp`'s standard input and output,
with `ZANE` the path of this `zane`, which the server runs as `zane builds`
(§2.7). The server's log passes through to standard error.

Started inside a project, `zane lsp` runs the project's compiler, as every
other command does. Started anywhere else, it runs the compiler
`ZANE_COMPILER` names, then the newest toolchain installed, then `zanec` on
`PATH`. A compiler released before the language server prints its usage
for `--lsp`, and `zane lsp` then says so and names `zane toolchain update`.
The server itself, and what it offers an editor, is described in the
compiler's
[`language-server.md`](https://github.com/zane-lang/compiler/blob/main/docs/design/language-server.md).

---

## 3. Dependency commands

These and `zane toolchain update` (§4) are the only commands that write
`zane.coda` and `zane-lock.coda`, and they always change the two files together
([`dependencies.md` §2.3](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#23-files-are-recorded-and-updated-by-commands)).

| Command | Does |
|---|---|
| `zane add <url> [tag] [--as key] [--from-source] [--test]` | Resolves the tag, newest when omitted, and pins its commit. The newest is the highest tag of a `v` and dot-separated numbers. The key defaults to the last part of the URL path. Resolves the graph with the library in it before writing either file, so a library that cannot be resolved is never recorded. Refuses a project with no public shelf. Refuses, too, a graph in which a package linked as a release has no `zane-artifacts.coda`, since no program could link it: the library itself, unless `--from-source` is given, or one of its own dependencies, which are always linked as releases. A release whose artifact manifest lists no archive for the host is recorded with a warning, since the project may build for the targets it lists. Prints an `import` line for each of its public shelves, whose import path is the key and the shelf's name ([`dependencies.md` §8](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#8-importing-a-dependencys-shelves)). With `--test`, writes the row into `test-deps` instead of `deps`. With `--from-source`, for a library the project already depends on at that URL, in the block `--test` names, sets its `from` to `source` at the version it pins; `zane dev off` sets it back to `release`. A dependency compiled from a local project is left as it is. |
| `zane remove <key>` | Removes the key, from `deps` or `test-deps`, from both files, and warns about each `import` or `export` line of the project's packages whose import path still begins with the key. |
| `zane update [key [tag]] [--accept-tag-move]` | Moves one key, or every key, to the tag named, or else the newest, and pins its commit. When the tag named is the tag the lock file already pins, and that tag now points to another commit, the tag has moved: without the flag, `zane update` refuses it with a security error. Refuses, as `add` does, a release it would move to a tag that publishes no prebuilt objects. |
| `zane dev <key> <path>` / `zane dev off <key>` | Sets the key's `from` to a local project, or back to `release`. The path is given from where the command runs and written from the project's root. `dev off` refuses, as `add` does, a release that publishes no prebuilt objects. |
| `zane remap <url>` / `zane unremap <url>` | Adds the URL to the `remaps` list, or takes it out. Warns when no package of the graph has the URL. |
| `zane fetch [--target T …] [--build-argument A …]` | Gets what the project's builds need, for each target. For CI and offline work. `build` needs the dependencies' sources (§2.3); `run` and `test` link their objects too, so `fetch` prepares those for each target: for the host, the objects that programs and test packages link, and for another target, those that programs link, since `test` takes no `--target` (§2.5). A release that lists no objects for that other target is noted and left out, since `build` needs none. It covers the packages that any of the project's builds reaches: that of its library packages, each `bin/` package's and each test package's. Those that only a plugin reaches need no objects, since `build` alone builds a plugin. Nor do those that only a program built for another target than the host by default (§2.3) reaches. It also downloads the C archives those packages name by URL (§3.1), so the builds that follow need nothing online. When the compiler cannot list a build's packages, `fetch` checks that build, which reports the error, and fetches nothing. It links no program, so it compiles a `source` dependency for any program; `run` and `test` compile it again for the program it links into, which needs nothing online (§3.1). It compiles a dependency whose marked calls read the build's arguments with those given here, and that object is reused only for the same `--build-argument` values (§2.3). |
| `zane tree [--test]` | With `--test`, prints the test build's graph, the `test-deps` rows marked. Prints the resolved graph: each package under what depends on it, with its key, tag, public shelves, URL and where its code comes from. A version reached again is printed once more, marked, without what it depends on, and a version remapping displaced is marked with the version chosen in its place, whose dependencies follow beneath it. Then it lists the versions of each package linked side by side, and those remapping collapsed. |

`update` and `dev` apply to a `test-deps` key as to a `deps` key. `add`, `update`
and `dev` resolve the changed graph, `test-deps` included, before writing either
file: each version's source is checked out to read its manifest, and the graph
is held to the rules of §3.1 that need no objects, its packages' `zane-version`
included, so a change that leaves it unable to resolve is refused and nothing is
written. They download no archive and compile nothing; the next `build`, `run`,
`test` or `fetch` does that, once, for the pins it finds, and a dependency that
does not build is reported there. `remove`, `remap` and `unremap` write without
resolving. `check`, `build`, `run` and `test` resolve and fetch the graph as §3.1 says,
and warn about each URL in `remaps` that names no package of the graph
([`dependencies.md` §2.1](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#21-manifest-zanecoda)).

### 3.1 Fetching

`check`, `build`, `run`, `test` and `fetch` each read the graph from the
project's two files and, recursively, from each dependency's own two files at
its pinned commit ([`dependencies.md` §13](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#13-build-flow)).
`check` and `build` need the sources and the C archives they name by URL
(§2.3). `run` and `test` also link objects of the dependencies, and `fetch`
prepares those.

A build takes only the packages it reaches: its root package and those that
one reaches through imports
([`ffi.md` §2.4](https://github.com/zane-lang/spec/blob/main/spec/ffi.md#24-prebuilt-archives-and-system-libraries)).
Before each build, `zane` has `zanec --reached` (§5) list them, and passes the
compiler only those packages and the imports between them. So a build neither
downloads nor compiles a dependency it reaches no package of, and needs no C
library that only an unreached package uses. When the compiler cannot list
them, as for a file with a syntax error, `zane` runs `--check` on the build
instead, which reports the error before anything is downloaded.

`run` and `test` leave that run of the compiler out when the cache holds every
C archive that the build's packages name by URL, or when they name none, since
nothing is then downloaded that the build may not reach. The build itself lists
the packages it reaches (`--link-after`, §5) before `zane` fetches or compiles
any object. It checks the program first, so most errors are reported before
that; a few are found while the objects are picked.

The project's compiler compiles the project and each `source` and path
dependency, reads every package a build reaches, and rewrites and links the
objects. The objects of a `release` dependency that `run` and `test` link come
from its own `zane-version`,
unless, at major `0`, another compiler than the
project's built them (**Which compiler built the objects**, below): the
project's compiler then compiles it too. Once the sources are read, and before any archive is downloaded,
`zane` refuses a package whose `zane-version` is of a major other than the
project's, or newer than the project's, naming each such package
([§14](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#14-toolchain-version)).
When a newer compiler of the project's major would build them all, the error
names the `zane toolchain update` that moves the project to it. The
project's `test-deps` rows join the graph for `test`, `fetch`, and the test
packages `check` checks, and never for `build` or `run`; a dependency's own
`test-deps` never join it
([`dependencies.md` §2.1](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#21-manifest-zanecoda)).

- **Sources.** Each version of each package is cloned at its tag into the
  cache, `~/.zane/packages/<normalized url>/<tag>/src/`, and refused with a
  security error unless the tag is the commit the lock file pins
  ([§4](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#4-tag-and-commit-verification)).
  A checkout already in the cache at the pinned commit is used without going
  online. The commit fixes what the checkout holds, so a tag that moved since
  cannot change it, and builds work offline once `zane fetch` has run.
- **Archives.** For a `release` dependency that `run` or `test` links, `zane` reads the row of
  the checkout's `zane-artifacts.coda` for the build's target, the host unless `run --target` names another, downloads its URL with
  `curl --proto =https --proto-redir =https`, and refuses the file unless its
  SHA-256 matches the committed hash
  ([§5](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#5-fetching)).
  It then unpacks the archive into `artifacts/<target>/build/`, refusing it
  whole if any entry is not a directory or regular file under `build/`. A
  release with no row for the target stops the command with an error that names it
  and suggests `from source`.
- **Which compiler built the objects.** A release's own checkout names the
  compiler that built its objects, in its `zane-version` and `zane-commit`
  ([§3.2](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#32-publishing-a-release)).
  When the project's compiler is of major `0`, `zane` links the objects only
  if the project pins that same compiler, by both fields. Otherwise it
  downloads no archive, compiles the dependency from its checkout as a `source`
  dependency is compiled, and prints a note that names both compilers. Two
  compilers of major `0` may lay out one value differently, and the linker
  reports nothing when a program mixes their objects. From major `1` on, a
  compiler links the objects of every earlier compiler of its major
  ([§14](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#14-toolchain-version)),
  so `zane` links them too. The rule applies to each `release` package of the
  graph on its own, and it compares pins, so it does not see a compiler that
  `ZANE_COMPILER` or `PATH` puts in the pin's place. `run` and `test` refuse
  a release that lists no objects for the target, whichever compiler built it.
- **C archives named by URL.** An `archive` row of a `package.coda` may
  name a prebuilt C library by URL and SHA-256
  ([`ffi.md` §2.4](https://github.com/zane-lang/spec/blob/main/spec/ffi.md#24-prebuilt-archives-and-system-libraries)),
  as in `archive "https://example.org/lib.a#sha256=4f2a…" *`. The value is
  quoted, since an unquoted `#` starts a comment in a `.coda` file.
  Before a compiler run that reads such a package's C, a check included,
  `zane` has `zanec --url-archives` (§5) list the rows of the packages the
  build reaches that apply to the run's target, downloads each archive the cache lacks as it downloads a
  release archive, and refuses it with a security error, storing nothing,
  unless its SHA-256 matches the row's. It is kept as
  `~/.zane/archives/<sha256>`, which every project and version that names the
  same hash shares, and which a path dependency's archives enter too. A
  package is listed once in a command for each target, and only when its
  `package.coda` contains `#sha256=`, so a project with no such row runs no
  extra compiler. When the compiler cannot read a `package.coda`, the build that
  follows reports the error; `fetch`, which runs none, reports it itself.
  The compiler hashes a stored archive again each time it reads one. When a
  run fails, `zane` hashes the archives the command gave the compiler, and
  removes and names each one that has changed, so the next run, in the same
  command or a later one, downloads it again. `add`, `update` and `dev` download none.
- **Rewriting.** `zanec --rewrite` (§5) turns each object's placeholder into
  the package's stamp, into `build/<target>/`, and stamps the packages of
  the file of C module hashes beside them. Last, `zane` writes
  `build/<target>.coda`, recording the commit, target, archive hash and
  compiler pin (`zane-version` and `zane-commit`) the objects
  were made with. The objects are reused only while all five match;
  otherwise they are rewritten again, from the kept archive when its hash
  still matches. An archive that holds the compiler's mark of a read of the
  build's arguments (§5) is not rewritten: its objects hold its publisher's
  arguments, so `build/<target>.coda` records that the archive read them,
  and the dependency is compiled from source as a `source` dependency is.
- **Compiling from source.** For `run` and `test`, those library packages of a `source` dependency,
  or of a release whose objects `zane` does not link, that the build reaches are compiled on their own, optimized, from its checkout, into `build-from-source/<target>/package.o`, with the
  files the compiler writes beside it (§5), named with its stamp, against the versions its own lock file pins
  ([§12.1](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#121-compiling-a-dependency-from-source)).
  `build-from-source/<target>.coda` records the commit, target and compiler
  pin it was compiled with, and that it was optimized, and the object is
  reused only while all five match, and, for one compiled for a program,
  the hash below. When the compiler marked the object as reading the
  build's arguments (§5), the record also keeps the hash of those
  arguments, and the object is reused only for a build given the same
  `--build-argument` values; a build given other values compiles it again
  in its place. The object is the code a program runs wherever it calls
  the dependency without inlining it, so it is optimized, once, and reused.
  Before a program or test is linked, the compiler that builds it writes
  the file of the places its spawned calls write back into (`--link-after`, §5),
  into a file of its own in `out/write-backs/`, removed once the build ends,
  and each `source` and path dependency is compiled for that
  program alone with `--program-write-backs`, so its reads of every other
  place are plain loads rather than snapshots (compiler
  [`lowering.md`](https://github.com/zane-lang/compiler/blob/main/docs/design/lowering.md)
  §9, "Snapshots"). Such an object is kept in
  `build-from-source/<target>.<places>/`, `<places>` being the first 16
  digits of the file's SHA-256, with `<target>.<places>.coda` recording the
  whole hash too, so it is reused only for programs that write back into the
  same places: programs that write back into none all write one file, and
  share one object. An object that leaves some of the dependency's packages
  out is kept in a directory whose name also ends in `.only-<packages>`, the
  first 16 digits of the SHA-256 of the names it holds, and its record keeps
  those names. A program that starts to use another package of the dependency
  therefore compiles an object of its own. For `fetch`, which builds no
  program, and while remapping moves what the
  objects name, which those places do not follow, a dependency is compiled
  for any program, into `build-from-source/<target>/`. A path dependency is compiled the same way on every build, but
  unoptimized, so a build stays quick while it changes, into the
  project's `out/deps/<target>/`, emptied first so it holds only that
  build's files, and never enters the cache
  ([§12.2](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#122-local-path-dependencies)).
- **Remapping.** For each URL in `remaps`, the versions in the graph are
  grouped by the `version-pattern` each one's manifest declares, and within
  a group by their `*` components; each group of more than one version is
  collapsed onto its best version by the pattern's priorities
  ([§15.3](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#153-selection-best-of-both)).
  A tag of another shape is kept apart quietly, and versions whose patterns
  differ are kept apart with a note (§15.4). A displaced version is neither
  compiled against nor linked: every key that named it names the chosen version,
  and for `run` and `test` `zanec --remap` (§5) moves each linked object's references to it,
  into the project's `out/remapped/<target>/`, since which versions are
  displaced is the project's choice.
- **Linking.** For `run` and `test`, the compiler is given each package the build reaches with
  `--package STAMPNAME=DIR`, the import paths each package may use, the
  project's included, with `--import`, and every object with `--link`
  ([compiler `separate-compilation.md`](https://github.com/zane-lang/compiler/blob/main/docs/design/separate-compilation.md) C10).
  Each version is a package of its own, so versions of one package, and
  packages of one name, are linked side by side
  ([§11](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#11-multiple-version-coexistence)).
  A project's packages import each public shelf of a dependency by its import
  path: the key the project's own manifest gives the dependency, then `.`,
  then the shelf's name, such as `std.core`
  ([§8](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#8-importing-a-dependencys-shelves)).
  Two dependencies may therefore ship shelves of one name, and a shelf may
  share its name with a package of the project. Two keys of the project's own manifest may
  name one version of one dependency when both have the same `from`, since a
  program links one copy of a version.

Each part of a cache entry is made beside where it goes and renamed into place
once whole, so an interrupted fetch leaves nothing that looks ready. A `zane`
locks the file `.lock` in a version's directory while it changes that version's
entry. A second `zane` that needs the same version waits for the lock, and then uses
the finished parts. Two processes that compile the same version from source at
once both compile it, and the cache keeps one of the objects.

---

### 3.2 Answers `zane` keeps

`zane` keeps two answers of the compiler about a package in
`~/.zane/answers/`, so the next command need not ask again: whether a package of
`bin/` is a program or a plugin (`--root-kind`), and which C archives a
`package.coda` names by URL for a target (`--url-archives`). An answer is
kept with a hash of what it depends on, the text of the package's Zane files or
of its `package.coda`, and of the compiler's path, size and modification time. It is
used while that hash is the same, and replaced by the next answer about the same
package, so the directory holds at most two answers for each package and target.

## 4. Publishing, toolchains and the cache

| Command | Does |
|---|---|
| `zane pack [--target T]` | Builds the objects of the project's library packages for one target, the host by default, and packs them into the archive a release publishes for it, `out/pack/<target>.tar.gz`. §4.3 describes each step. |
| `zane toolchain install [tag]` | Installs the latest published compiler release that has an archive for the host, or the tag named, into the shared toolchain directory (§4.1). Works outside a project. |
| `zane toolchain update [tag] [--accept-tag-move]` | Installs the tag named, or else the newest release of the project's major that has an archive for the host and is no older than the project's compiler, found by listing the tags of `zane-lang/compiler` with `git ls-remote`, as `install` does, then moves the project's compiler pin to it: `zane-version` and `zane-commit` together. Resolves the project's graph with that pin first, as `update` does (§3), so a pin older than a package's `zane-version`, or of another major, is refused and nothing is written. It compiles nothing, so a dependency the new compiler cannot build as pinned does not stop it: `zane update` then moves that dependency to a version the compiler builds, and the next build compiles them. When the tag named is the project's current `zane-version`, and that tag now points to another commit than `zane-commit`, the tag has moved: without the flag, `zane toolchain update` refuses it with a security error. |
| `zane self update [tag]` | Replaces the running `zane` with the latest published CLI release that has a binary for the host, or the tag named, then puts the newest `std` in the package cache (§4.2). Works outside a project and changes none, though it writes the package cache. |
| `zane self install-std` | Puts the newest `std` in the package cache, for `zane new` to use offline (§2.1, §4.2). The installers run it. Works outside a project and changes none, though it writes the package cache. |
| `zane cache list` / `path` / `clean [--stale]` | Lists each version in `~/.zane/packages` with the targets its objects are ready for and its size, then each C archive in `~/.zane/archives` (§3.1) with its SHA-256 and size; prints the directory of the versions; or empties both directories, and `~/.zane/answers` (§3.2). With `--stale`, removes only what no build uses: the parts an interrupted fetch left beside where they go, in both, and rewritten objects without their record. |
| `zane inspect cst\|sst\|decls\|tst\|cgt\|ll [PROGRAM] [--optimize] [--target T] [--build-argument A ...]` | One of the pinned compiler's debug views of a program or plugin, printed, for the project's only package in `bin/` or, when there are several, the package you name. `decls`, `tst`, `cgt` and `ll` view the program's build, given the packages `build` gives it (§5), once the C archives they name by URL are downloaded (§3.1), and `--optimize`, `--target` and `--build-argument` (§2.3) show it as `zane build` makes it, for the target of `zane build` without a `--target`, with `--optimize` one unit with its dependencies (§2.3), which is how a reader sees what an optimized build computed while it compiled. `cst` and `sst` view each source file of the program package, in name order. |

### 4.1 Installed toolchains

`zane` keeps what projects share in `~/.zane`, or in the directory `ZANE_HOME`
names. Each installed compiler is a directory `toolchains/<tag>/` holding the
compiler at `bin/zanec` and its record, `toolchain.coda`:

```coda
url https://github.com/zane-lang/compiler
commit 0123456789abcdef0123456789abcdef01234567
```

`url` is the repository the compiler was built from, and `commit` the commit
its tag pointed to, which is what a project's `zane-commit` pins. Installation finds
the latest release where `releases/latest` redirects on GitHub, and the commit
of a tag with `git ls-remote`. It never calls GitHub's API, which limits the
calls one address makes, since CI machines share addresses. A release is
published before its macOS archives are built, and stays without them when
their build fails. So when the latest release's `SHA256SUMS` lists no archive
for the host, `zane` checks the nine releases before it, listed with
`git ls-remote`, and takes the newest that has one. A release that is named is
never swapped for another. It
downloads the selected GitHub Release archive for the CLI's host and verifies
it against that release's `SHA256SUMS`. It checks the archive's version and
record against the repository tag, then atomically publishes the complete
directory. An already installed matching release is reused; existing incomplete
or conflicting directories are preserved and reported. Installing does not
change any project's compiler pin. A directory without a record is an interrupted install
and is ignored, as is a toolchain from another `url`. A toolchain is found from
its record alone; `zane` never queries the compiler for its version.

### 4.2 Updating `zane` itself

`zane self update [tag]` installs a release of the CLI from
[`zane-lang/zane`](https://github.com/zane-lang/zane/releases) over the binary
that is running. It finds the release without GitHub's API, as
`toolchain install` does, and checks the binary as the installers do. Without a
tag it takes the latest release that has a binary for the host, found as in
§4.1, and only when that is newer than the running
binary; a tag names any release, older ones included. A tag is `vMAJOR.MINOR`,
and versions compare as numbers, so `v0.10` is newer than `v0.9`. A release
names its binaries `zane-linux-x86_64`, `zane-macos-arm64` and `zane-windows-x86_64.exe`,
and the update downloads the binary for its host into a directory beside the
binary, checks it against the release's `SHA256SUMS`, runs it with
`--version` to check that it starts and is that release, and then renames it
over the old binary, so an interrupted update leaves one or the other whole.
Windows does not replace a running executable but does rename it, so there the
old binary is moved aside first, under a name starting `.zane-old-`, and the
next run of `zane` deletes it.

A binary whose real path lies in the Nix store or a Homebrew `Cellar` belongs
to that package manager, and a development build, whose version is not a
release tag, to its source tree, so the update refuses both and names what
updates them instead. The update of the binary writes only in the directory
that holds it, so it needs the access to it that installing did. Updating the
CLI changes no project and installs no compiler (§1); besides that directory,
it writes only the package cache, as below.

After the binary, whether or not it changed, `self update` puts the newest
release of [`std`](https://github.com/zane-lang/std) in the package cache, as
`zane self install-std` does: it lists `std`'s tags with `git ls-remote` and
checks out the highest version tag into the package cache (`packages/` in
`~/.zane`, or in `ZANE_HOME`), where
`zane add --from-source` would, unless that checkout is there already. This is
what `zane new` falls back to offline (§2.1). The installers run
`zane self install-std` once the binary is in place. A failure there is only
warned of, since the CLI is installed either way. An older `zane`, which does
not do this, updates itself without it, so after updating from one, run
`zane self install-std` once.

### 4.3 Packing a library's objects

`zane pack [--target T]` does the part of
[`dependencies.md` §3.2](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#32-publishing-a-release)
that needs the compiler: it builds the archive of one target. `zane` never runs
a git command that changes the project's repository, contacts GitHub for a
release or writes `zane-artifacts.coda`. Those steps belong to a release, which
gathers archives built on several machines. The workflow
[`library-release.yml`](../project-releases.md) does them for a repository on
GitHub.

**What `zane` refuses**, before it compiles anything:

- a project with no public library package;
- a path `from` in `deps`. A `test-deps` row may keep one, since no other
  project reads it;
- a compiler that is not installed, or whose commit is not the project's
  `zane-commit`. `zane` refuses to pack while `ZANE_COMPILER` is set, and it
  never takes a `zanec` from `PATH`: other projects take the pin as the
  compiler that built the objects (§3.1).

**What it builds.** The compiler writes the optimized objects of all library
packages, private ones and subpackages included, with `--object --no-root`
(§5). It leaves out each package that does not run on the target, with a note, and
`zane` stops with an error when no package does. The project's packages have no stamp, so their symbols begin with `!`.
The dependencies have theirs, at the versions the lock file pins; the project's
`remaps` do not apply, as when `run` compiles a dependency from source. The
archive holds every file the compiler wrote, under `build/`. An object whose
marked calls read the build's arguments is packed with the compiler's mark, so
`run` and `test` in a project that depends on the release compile it from source
with their own arguments (§3.1). An archive records no time and no owner, so equal objects
give an equal hash. `zane` builds from the files in the project's directory, so
a release has to pack a clean checkout of its commit.

**What it prints.** Standard output gets one line, in the format of
`sha256sum`: the archive's SHA-256, two spaces and `<target>.tar.gz`. The
file's name without its ending is the row's `target`, spelled as `build` spells
it (§2.3), since `run` and `test` find their target's row by that name. When the compiler fails,
`zane` prints no such line and leaves no archive for the target, not even one
from an earlier run.

While the compiler is of major `0`, a release's objects help only the projects
that pin the same compiler (§3.1). In any other project, `run` and `test`
compile the library from source, as `build` does in every project.

---

## 5. What `zane` needs from `zanec`

A library package is named by its path within its project's `lib/`, and
which packages each package may import follows from where it lies
([`packages.md` §2.2 and §4.3](https://github.com/zane-lang/spec/blob/main/spec/packages.md#43-which-packages-a-package-may-import)),
which only `zane` reads off the directories, so the contract is:

- **`--package PATH=DIR`** names a package by its path, `gui.opengl` for a
  subpackage, whose last part is the name its files declare, and
  **`--package STAMPPATH=DIR`** gives it its stamp as well: the pinned tag,
  `%`, the identity hash of its URL and `%`
  ([`dependencies.md` §6.1](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#61-placeholder-prefix-rewriting)).
  A program or plugin package's path is its name, or `bin.<name>` when `lib/`
  has a top-level package of the same name, so that the compiler tells the two
  apart: `bin/math/` beside `lib/math/` is `--package bin.math=DIR`, and its
  `import math` is `--import bin.math:math=math`. No subpackage has the path
  `bin.math` then, since a subpackage's name differs from every top-level
  library package's.
  A package with a stamp is known by its stamped path, so each version of a
  project is a set of packages of its own. The compiler compiles the packages
  without a stamp with the first package, and takes a package with a stamp as compiled
  elsewhere. `build` therefore passes no stamps, and spells each in the
  package's path (§2.3). The first `--package` comes first:
  the program or test package being built, or the first library package of a
  library build.
- **`--import PACKAGE:PATH=PACKAGE`** gives a package each package it may
  import, by the import path its sources write
  ([`packages.md` §3.1](https://github.com/zane-lang/spec/blob/main/spec/packages.md#31-imports-are-file-scoped)):
  the package's name for a package of its own project, such as `mesh`, and
  the dependency's key, `.` and the shelf's name for a dependency's public
  shelf, such as `std.core`. The importing and the imported package are each
  named as `--package` names them. Once any `--import` is given, a package
  imports through these paths alone, so an import the rules forbid is the
  compiler's error. A build whose packages import nothing gives the first
  package its own name as an import path, so the rule still holds.
- **`--root`** or **`--no-root`**. A program's, a plugin's or a test's build
  passes `--root`: its first package is the root. `--build` and `--tiered`
  refuse a root without `main`, and `--library` one with it
  ([`packages.md` §6.2](https://github.com/zane-lang/spec/blob/main/spec/packages.md#62-main-is-the-entry-point)).
  A library build passes `--no-root` and has no root, so none of its
  packages reaches `@program$`.
- **`--fixed-region BYTES`** and **`--spawned-fixed-region BYTES`**: the
  size of the main thread of execution's range of frames and of each
  spawned call's, passed in bytes after converting the manifest's whole
  number of `MiB` or `GiB`. `zane` passes them only for a
  manifest that sets them; the compiler's default stands for the other.
- **`--build-argument A`**, any number of times, given to the build of a
  program, a plugin or a test package, and to each dependency's `--object` build, only
  when the user gives it (§2.3): the arguments the build is started with,
  which a `comptime` call reads.
- **`--check`**, **`--build OUT`**, **`--target T`** and **`--optimize`**.
  `T` is spelled as `zig cc` reads it; the compiler hands LLVM its normal
  form and the C compiler the triple as written.
- **`--library OUT`**, in place of `--build OUT` for a plugin package, whose
  root declares no `main`: the dynamic library a host loads. It takes the
  same flags as an optimized `--build`.
- **`--root-kind OUT`**, given `--root` and the root's own `--package`, writes
  `program` to `OUT` when that package declares `main`, or else `plugin`. It
  reads the package's Zane files alone. With a compiler that refuses the flag,
  one released before it, `zane` builds every package of `bin/` as a program.
- **`--targets OUT`**, given the `--root` or `--no-root`, `--package` and
  `--import` flags of a build, and `--target` when the user gave one, writes a line
  `TARGET EXTENSION PACKAGE...` to `OUT` for the root's build, or for each package
  without a root: the target to build for, `host` when it is the host and `-` when
  the package does not run on the target; the dynamic library's extension; and the packages
  the build reaches. `zane` runs it only when the `package.coda` of some package it gives holds a
  `targets` list or an `extension` row, so no other project needs a compiler
  that has the flag.
- **`--build OUT --tiered`** and **`--tier-up OUT`**, the two tiers `run`
  and `test` build (§2.4): tier 0, an executable that loads the
  library named by `ZANE_TIER_UP` while it runs, and tier 1, that library.
  Both take the same packages and imports; tier 1 takes no `--link`.
- **`--link-after FILE`**, given with `--build --tiered` in place of `--link`:
  once the compiler has checked the program, it writes the packages the build
  reaches to `FILE.reached`, as `--reached` does, and then the places the
  program's spawned calls write back into to `FILE`. `zane` picks,
  and when needed compiles, the dependencies' objects from the two files while
  the build goes on, and writes the objects' paths to the compiler's standard
  input, a line each. **`--inputs FILE`** lists the files the program was made
  from, for the record beside the program (§2.4). The compiler writes no such file
  when a `comptime` evaluation called C or read the clock, or a C source tests for
  a file it names by a macro, and `run` then builds the program each time. `run` and `test` refuse a compiler released before these flags,
  with the advice to run `zane toolchain update`.
- A stamped dependency arrives as objects of its own, so the compiler emits
  nothing it declares. **`--link FILE`** adds one of them to the link of
  `--build`. An optimized build that links objects also compares the hashes of
  the dependency's C modules before it inlines them (`--c-hashes`,
  [compiler `ffi.md`](https://github.com/zane-lang/compiler/blob/main/docs/design/ffi.md) F13).
  `zane` makes no such build, since the tiered build of `run` and `test` inlines
  none and `build` links no objects, so it never passes the flag.
- **`--object OUT`** writes the objects of the library packages it is given of the
  project being compiled, the packages that share the first package's stamp:
  the first package's into `OUT`, and each other's into a file beside it,
  every symbol they define under the `!` placeholder, or under their stamp
  when they have one. Beside `OUT` it writes `STEM.c.N.o`, an object for
  each C source holding assembly, and `STEM.c.hashes`, the hashes of the
  packages' C modules, `STEM` being `OUT` without its extension
  ([compiler `ffi.md`](https://github.com/zane-lang/compiler/blob/main/docs/design/ffi.md) F15);
  each is as much the package's as the object is. When a `comptime` call of
  the build read the build's arguments, it also writes `STEM.arguments`, an
  empty file that marks the read
  ([compiler `comptime.md`](https://github.com/zane-lang/compiler/blob/main/docs/design/comptime.md));
  `zane` keys the cache on it and links none of it.
  `zane pack` packs the first (§4.3), and a dependency compiled from source
  or a path is the second (§3.1).
- **`--reached OUT`**, given `--root` or `--no-root` and the `--package` and
  `--import` flags of a build, writes to `OUT`, one to a line, the name of
  each package the build reaches. It reads the imports of Zane files, and no C.
  A compiler that refuses it, one released before it, is given every package,
  as if the build reached them all.
- **`--url-archives OUT`**, given `--no-root`, `--package` flags and
  `--target`, writes a line `SHA256 URL PACKAGE` to `OUT` for each `archive`
  row with a URL that applies to the target, in the `package.coda` of those
  packages. It parses no Zane source and runs no C compiler. **`--archives
  DIR`** names the directory those archives are in, each a file named by its
  SHA-256, and `zane` passes it to every run that reads the C of a package
  with such a row (§3.1). A project with such a row that is pinned to a
  compiler released before these flags is refused, with the advice to run
  `zane toolchain update`.
- **`--program-write-backs FILE`**, given with `--no-root --object OUT` and the
  file `--link-after` wrote,
  builds a dependency's object for that program alone, its reads of every
  other place plain loads rather than snapshots (compiler
  [`lowering.md`](https://github.com/zane-lang/compiler/blob/main/docs/design/lowering.md)
  §9, "Snapshots").
- **`--lsp --zane ZANE`** runs the language server on standard input and
  output, running `ZANE builds` in each project it serves (§2.8).
- **`--rewrite STAMP INPUT OUTPUT`** writes the object `INPUT` with every `!`
  in its symbols replaced by `STAMP`, for ELF, Mach-O and COFF objects, and
  a file of C module hashes with every `!` of its packages replaced by `STAMP` too. It is
  the compiler's step because the symbol spelling is the compiler's, so the
  pinned compiler rewrites what that same version built.
- **`--remap FROM TO INPUT OUTPUT`** writes the object `INPUT` with every
  reference to the version stamped `FROM` moved to the version of the same
  package stamped `TO`, for remapping
  ([`dependencies.md` §15.6](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#156-mechanism-reuses-pull-time-rewriting)).

- **`@FILE`**, alone on the command line, takes every argument of the command from
  `FILE`, each ended by a NUL byte. Windows runs no command longer than 32,767
  characters, and a build whose packages may import many others has more
  `--import` flags than that. There `zane` writes such a command to a temporary
  file, and runs every shorter one as it is. A project that needs the file and is
  pinned to a compiler released before `@FILE`, whose usage does not name it, is
  refused, with the advice to run `zane toolchain update`.

`zane` passes these flags to every compiler alike. While the language is at
major `0`, it drives only the compiler releases that take them, and a project
pinned to an earlier one moves its pin to a release `zane` drives by naming
that release's tag to `zane toolchain update`
([`dependencies.md` §14](https://github.com/zane-lang/spec/blob/main/spec/dependencies.md#14-toolchain-version)).

`zane` passes each build its packages in this order: the first package, the
project's library packages, then every version its graph links, each with its
library packages. A program's build gives the program package the project's
top-level library packages and its dependencies' public shelves; a test
package's adds those of `test-deps`, and for a nested test package the
subpackage it tests
([`packages.md` §7.3](https://github.com/zane-lang/spec/blob/main/spec/packages.md#73-a-test-package-stands-where-its-packages-user-stands)).

---

## 6. Phases

1. **Local projects.** `check`, `build`, `run`, `clean`, and the `zanec` flags
   of §5. No dependencies, so a project uses the storage
   primitives (`@primitives$`) directly, as the compiler's test fixtures do.
2. **Dependencies.** `new`, which fetches a template's repository, `add`, `remove`, `update`, `dev`, `remap`, `fetch`,
   `tree`, and the cache (§3, §3.1). Built.
3. **Releases.** `pack` (§4.3), and the workflows that release a library or a
   program on GitHub ([`project-releases.md`](../project-releases.md)). Built.
4. **Toolchains.** `toolchain install [tag]` and `toolchain update [tag]`,
   and `self update [tag]` and `self install-std` for the CLI itself (§4.2).
   Built.
5. **Layout and tests.** The `lib/`, `bin/` and `test/` layout with
   subpackages, programs per directory of `bin/`, `test`, the `test-deps`
   block, `add --test` and `tree --test` (§2.5). Built.
6. **Inspection.** `inspect` and its six views, with `--optimize` and
   `--target` for the views of a build (§4). Built.
7. **Editors.** `builds` and `lsp`, which start the compiler's language
   server on a project's builds (§2.7, §2.8). Built.

`zane` runs the first compiler it finds among these, in this order: the
compiler `ZANE_COMPILER` names, the toolchain installed for the project's
`zane-version` (§4.1), and `zanec` on `PATH`; `zane lsp` outside any
project takes the newest toolchain installed in place of the project's
(§2.8). A compiler selected by
`ZANE_COMPILER` or `PATH` is not checked against the project's pin.
