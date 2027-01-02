<!-- markdownlint-disable-next-line MD041 -- the logo floats before the title -->
<img height="96" align="right" src="https://raw.githubusercontent.com/zane-lang/logos/main/zane/zane.svg" alt="Zane logo" />

# Zane

Zane is a systems programming language. Its strict rules give the compiler
enough information to make programs fast, and Zane programs free memory
deterministically, with no garbage collector and no lifetime annotations.

This repository holds **`zane`**, the command you use to work with Zane: it
creates projects, fetches their dependencies, installs compilers, and builds,
runs and tests programs.

<!-- The maintainer's note keeps its personal voice. prose-lint: ignore -->
> [!NOTE]
> Maintainer here: Zane is still very young and in its experimental phase. This means stuff may break a lot while its major version is zero. I am also using AI heavily to iterate quickly and test out different approaches to problems; again, because Zane is still experimental. However, this doesn't mean I'm not involved. Zane started with the idea…
>
> <details>
> <summary>Read more</summary>
>
> <!-- prose-lint: ignore -->
> …of creating a language that doesn't have GC pauses, doesn't require manual management and doesn't need lifetime annotations (these goals mainly come from audio dsp). In December 2025 I started thinking more seriously about bringing it to life. So that's when I started with the language design. I didn't know much at the time, but as I researched more and more, I gathered a lot of knowledge which ultimately enabled me to make a great language. Once I had too many ideas, I couldn't really spend a lot of time writing nice documents about them. So I decided to use AI to record my ideas in the [spec repo](https://github.com/zane-lang/spec). This also meant that I could now keep the history of my decisions (which I find particularly important) as I didn't need to write them myself. I decided to spend extra time on the spec, as I wanted to have a well thought out language. I spent roughly 3/4 year designing the language, which shows how much thought went into it. The compiler was then made with substantial AI assistance too, because it meant that I had more flexibility in changing things up and I could explore different paths to the destination. Importantly, without AI I wouldn't have had the capacity to make a compiler in the first place, unless I decided to stick with an idea and never change something up, which directly goes against my philosophy.
>
> </details>

## A taste of Zane

```zane
package hello;

import std.core$;

type Point = struct {
	x Int;
	y Int;
}
Point(x Int, y Int) => init{ x; y; }

/// A method: `this` is the `Point` written before `:` or `!` in the call.
Int steps(this Point) => this.x + this.y;

Unit main(console Console) {
	console!print("Hello, Zane!");

	p Point(Int(3), Int(4));
	far Bool = if(Int(5) < p:steps()) {
		console!print("far away");
	}
	far:else() {
		console!print("close by");
	}

	loop(Int(3)) {
		(i);
		console!print(String(i));
	}
	return Unit();
}
```

A few features that stand out:

- A variable declaration puts the variable's name first and its type second:
  `x Int`, `p Point(…)`. A function declaration starts with its return type:
  `Int steps(…)`.
- `Int`, `Bool`, `if`, `else` and `loop` are ordinary code from the
  [`core`](https://github.com/zane-lang/std/tree/main/lib/core) package, written in Zane. The
  language itself has no `if` or `while` keyword.
- The operator in a method call shows whether the method may change its
  subject: with `:`, `p:steps()` only reads `p`; with `!`, `console!print(…)`
  may change `console`.
- A block receives a value through its binder, the statement `(i);` at the
  block's start: `loop` passes each run its count, 1 through 3.
- The console is a capability: the program hands it to `main` as a
  parameter, and code that is not given it cannot print.

## Install

On **Linux x86_64** or **macOS on Apple Silicon**:

```sh
curl -fsSL https://github.com/zane-lang/zane/releases/latest/download/install.sh | sh
```

This puts `zane` in `~/.local/bin`. Add that directory to your `PATH` if it is
not there yet (`export PATH="$HOME/.local/bin:$PATH"` in `~/.bashrc` or
`~/.zshrc`).

On **Windows x86_64**, in PowerShell:

```powershell
& ([scriptblock]::Create((Invoke-RestMethod https://github.com/zane-lang/zane/releases/latest/download/install.ps1)))
```

Both installers check the download's SHA-256 and need no administrator
access. [`docs/releasing.md`](docs/releasing.md#how-the-installers-work)
explains how to install into another directory or install another version. You can also
take the binaries from [Releases](https://github.com/zane-lang/zane/releases)
and read the scripts before running them.

Then install a compiler:

```sh
zane toolchain install
zane --version
```

Compiler releases are packaged for Linux x86_64, macOS (Apple Silicon and
Intel) and Windows x86_64. Each compiler release includes everything needed
to build programs for all three systems, so you don't install a C compiler or
LLVM yourself. The macOS archives are built after a release is published, and a
release stays without them when that build fails. On a Mac,
`zane toolchain install` therefore installs the newest release that has one.

## Your first project

```sh
zane new https://github.com/zane-lang/std hello --template app
cd hello
zane run
```

`zane new` creates a project from a template that a repository offers, here
the template `app` of [`std`](https://github.com/zane-lang/std), which holds
the `core` package. The project pins the newest installed compiler that the
template can be built with, or the template's own compiler when none is
installed, and the newest `std`. It has a program in `bin/hello/main.zn`; `zane run` builds it
and prints `hello world`. To try the example above, replace `bin/hello/main.zn`
with it (keeping `package hello;` as its first line).

The installer and `zane self update` keep the newest `std` in zane's package
cache, so `zane new` falls back to it when it cannot reach GitHub. After
updating from a `zane` older than this, run `zane self install-std` once.

A **library** project keeps its code in `lib/` and its tests in `test/`:

```sh
zane new https://github.com/zane-lang/std geometry --template lib --name math
cd geometry
zane test
```

Other libraries offer templates too, which start a project that already
depends on the library. This command starts an audio plugin with
[`clap`](https://github.com/zane-lang/clap):

```sh
zane new https://github.com/zane-lang/clap gain
```

### Offering a template

A template is a project in your repository's `templates/<name>/`, with its own
`zane.coda` and `zane-lock.coda`, and a package called `<name>` in `lib/` or
`bin/`, which `zane new` names after the new project. It depends on your
library by path:

```text
deps [
    key       version  from
    geometry  v1.2     ../..
]
```

So `zane build` in `templates/<name>/` builds the template against your
library's current code, and your CI can check it before each release.
`zane new` replaces the path, the version and the locked commit with those of
the release it takes the template from.

To release your library with prebuilt objects, or your program for each system,
call one of the GitHub Actions workflows that
[`docs/project-releases.md`](docs/project-releases.md) describes.

## Everyday commands

| Command | Effect |
|---|---|
| `zane new <url> <dir>` | Create a project from a template of the repository at `url` |
| `zane check` | Type-check the project without building it |
| `zane build [program]` | Build the programs and plugins in `bin/` into `out/`, each compiled from source as one unit with its dependencies, for this machine or for the only target its packages run on; a plugin needs a compiler with `--root-kind` ([`cli.md`](docs/design/cli.md) §2.3) |
| `zane run [program]` | Build a program and run it; an unchanged one starts at once. `--target` builds it for another target, and this system must be able to start it ([`cli.md`](docs/design/cli.md) §2.4) |
| `zane test [test]` | Build and run the test packages in `test/` |
| `zane add <url> [tag]` | Depend on a library |
| `zane update [key [tag]]` | Move dependencies to a newer tag |
| `zane remove <key>` | Drop a dependency |
| `zane tree` | Show what the project depends on |
| `zane pack` | Build a library's objects and pack them into the archive a release publishes for other projects to link ([`cli.md`](docs/design/cli.md) §4.3) |
| `zane lsp` | Run the language server an editor starts for Zane files |
| `zane toolchain install [version]` | Install a compiler |
| `zane toolchain update [version]` | Move the project to another compiler |
| `zane self update [version]` | Update `zane` itself |

`zane help` lists every command, and
[`docs/design/cli.md`](docs/design/cli.md) explains each command's behaviour and
the reasons for it.

### Compilers and projects

Each project pins its compiler version in `zane.coda` (`zane-version`) and
the compiler's commit in `zane-lock.coda` (`zane-commit`). For that project,
`zane` runs the installed toolchain of the pinned version. Compilers are installed side by side in `~/.zane/toolchains/`, so projects
on different versions work next to each other; installing a newer compiler changes no
project until you run `zane toolchain update` in it.

To use a compiler you built yourself, point `zane` at it:

```sh
export ZANE_COMPILER=/absolute/path/to/zanec
```

```powershell
$env:ZANE_COMPILER = 'C:\path\to\zanec.exe'
```

`zane` uses `ZANE_COMPILER` in preference to the pinned toolchain. When
`ZANE_COMPILER` is unset and the pinned toolchain is not installed, `zane` uses
a `zanec` found on `PATH`. `zane` checks neither of these compilers against the
project's pin.

## Learning the language

Start at <https://zane-lang.org/docs>: installing, a first project, and a tour
of the language, with every example checked against the current compiler. The
same site holds the [specification](https://zane-lang.org/spec), its
[design stories](https://zane-lang.org/stories), the
[`std` library](https://zane-lang.org/std), and the design of this command
([`docs/`](docs/README.md), also at <https://zane-lang.org/tools>), all
searchable.

## The other repositories

| Repository | Contents |
|---|---|
| [`compiler`](https://github.com/zane-lang/compiler) | `zanec`, the compiler that `zane` runs |
| [`spec`](https://github.com/zane-lang/spec) | The language specification and its design stories |
| [`std`](https://github.com/zane-lang/std) | The `core`, `math` and `regex` packages: numbers, text, lists, control flow, regular expressions |
| [`zane-nvim`](https://github.com/zane-lang/zane-nvim) | Neovim support |
| [`coda`](https://github.com/zane-lang/coda) | The configuration format of `zane.coda` and other Zane files |
| [`docs`](https://github.com/zane-lang/docs) | The Learn pages of the website |
| [`website`](https://github.com/zane-lang/website) | The website, <https://zane-lang.org>, which publishes the documentation of all of these |

## Building `zane` from source

`zane` is written in [Crystal](https://crystal-lang.org/). The toolchain comes
from [devbox](https://www.jetify.com/devbox):

```sh
git clone --recurse-submodules https://github.com/zane-lang/zane
cd zane
devbox run -- just build     # build/zane
devbox run -- just test      # the specs
```

`just` with no arguments lists every recipe.
[`docs/releasing.md`](docs/releasing.md) describes how a release is published.

## License

`zane` is under the MIT license; see [`LICENSE`](LICENSE). The compiler it
installs has its own license, in
[`zane-lang/compiler`](https://github.com/zane-lang/compiler).
