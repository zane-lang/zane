# Releasing a Zane project on GitHub

This repository has two GitHub Actions workflows that other repositories call:

| Workflow | Releases |
|---|---|
| [`library-release.yml`](../.github/workflows/library-release.yml) | A library, with prebuilt objects that other projects link |
| [`program-release.yml`](../.github/workflows/program-release.yml) | The programs and plugins in `bin/` |

Both run one job on each of Linux x86-64, macOS on Apple Silicon and Windows
x86-64, at the same time. Each job installs `zane` and the compiler that the
project's `zane.coda` pins, checks their SHA-256, runs the project's tests and
builds. When every job has succeeded, a last job publishes the release. When one
fails, nothing is released.

## A library

Save this as `.github/workflows/release.yml`:

```yaml
name: Release

on:
  workflow_dispatch:
    inputs:
      tag:
        description: The tag to release, such as v0.1
        required: true
        type: string

permissions: {}

jobs:
  release:
    permissions:
      contents: write
    uses: zane-lang/zane/.github/workflows/library-release.yml@main
    with:
      tag: ${{ inputs.tag }}
```

Then open **Actions → Release → Run workflow**, choose the branch and enter a
new tag, which has to fit the project's `version-pattern`. The workflow

1. packs the objects of the library packages with `zane pack`. The Linux job
   packs for `x86_64-linux-gnu` and `aarch64-linux-gnu`, the macOS job for
   `aarch64-macos` and `x86_64-macos`, and the Windows job for
   `x86_64-windows-gnu`. The tests run on the three systems themselves, so
   nothing runs the objects for ARM64 Linux or Intel Macs;
2. commits `zane-artifacts.coda` with the address and SHA-256 of each archive,
   on top of the commit it built;
3. tags that commit, and publishes the archives in the tag's GitHub release.

While the compiler's major version is `0`, a project links the archives only when
it pins the same compiler as the library, and otherwise compiles the library from
source. From major version `1` on, any compiler of the same major links them
([`design/cli.md`](design/cli.md) §3.1).

### A protected branch

The workflow adds the commit of step 2 to the branch it runs on. When the branch
takes changes only through pull requests, GitHub refuses the commit and nothing
is released. Call the workflow with `update-branch: false` for such a branch: the
tag then names a commit that is on no branch. A project that depends on the
library reads `zane-artifacts.coda` from the tag's commit, so it works the same,
and the branch needs no exception to its rules. A ruleset that restricts who
creates tags has to let the workflow create this one.

## A program or a plugin

Take the file above and call `program-release.yml` instead. The workflow runs
`zane build` on each runner and publishes one archive for each system, a
`.tar.gz` or, for Windows, a `.zip`, named after the repository and the target,
such as `hello-aarch64-macos.tar.gz`. It adds a `SHA256SUMS` file, and tags the commit it
built. The tag may exist already on that commit, so a workflow that runs when a
tag is pushed can call it with `tag: ${{ github.ref_name }}`.

`package` is a shell command that can rearrange the files before they are
archived. It runs on each runner, in the project's directory. `PACKAGE_DIR` is
the directory of the built files, and `RUNNER_OS` is `Linux`, `macOS` or
`Windows`. This one makes CLAP plugins, whose files end in `.clap`, and which
are bundles on macOS:

```yaml
    with:
      tag: ${{ inputs.tag }}
      apt-packages: libx11-dev libxcursor-dev libxrandr-dev libxext-dev
      package: |
        for plugin in "$PACKAGE_DIR"/*; do
          name=$(basename "${plugin%.*}")
          bundle=$PACKAGE_DIR/$name.clap
          if [ "$RUNNER_OS" != macOS ]; then
            mv "$plugin" "$bundle"
            continue
          fi
          mkdir -p "$bundle/Contents/MacOS"
          mv "$plugin" "$bundle/Contents/MacOS/$name"
          cat > "$bundle/Contents/Info.plist" <<END
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>CFBundleExecutable</key><string>$name</string>
          <key>CFBundleIdentifier</key><string>com.example.$name</string>
          <key>CFBundleName</key><string>$name</string>
          <key>CFBundlePackageType</key><string>BNDL</string>
          <key>CFBundleShortVersionString</key><string>${TAG#v}</string>
          <key>CFBundleVersion</key><string>${TAG#v}</string>
        </dict>
        </plist>
        END
          codesign --force --sign - "$bundle"
        done
```

Nothing is signed with a developer certificate, so macOS and Windows warn about
a downloaded program.

## Inputs

| Input | Workflow | Default | Meaning |
|---|---|---|---|
| `tag` | both | | The tag to release |
| `targets` | both | a library: the five targets above; a program: `x86_64-linux-gnu aarch64-macos x86_64-windows-gnu` | The targets to release for, separated by spaces. A runner with no target in the list does not run, and neither do its tests. A program can be built only for the systems of the three runners |
| `zane-version` | both | `latest` | The release of `zane` that builds the project, such as `v0.28`. The first release with `zane pack` is the oldest that a library can use |
| `apt-packages` | both | | Debian packages that the Linux job installs, for the project's tests and C code |
| `test-linux`, `test-macos`, `test-windows` | both | `zane test`, when the project has a `test/` | The shell command that tests the project on that system. bash runs it on Windows too. An empty one runs no test |
| `arm64-headers` | library | | Names in `/usr/include` that the C code needs on ARM64 Linux, such as `X11`. The compiler then finds the x86-64 machine's copies of those headers and no other header of that machine, so name only headers that are the same on both architectures |
| `update-branch` | library | `true` | Whether the branch receives the commit with `zane-artifacts.coda` |
| `package` | program | | The command described above |

A library that opens windows, such as
[tessera](https://github.com/zane-lang/tessera), needs system packages and a
display for its tests:

```yaml
    with:
      tag: ${{ inputs.tag }}
      apt-packages: >-
        libx11-dev libxcursor-dev libxrandr-dev libxext-dev mesa-vulkan-drivers xvfb dbus
      arm64-headers: X11
      test-linux: xvfb-run --auto-servernum zane test
      test-macos: zane test gui && zane test layout && zane test plot && zane test examples
      test-windows: zane test gui && zane test layout && zane test plot && zane test examples
```

## Permissions

The calling job has to grant `contents: write`, because a called workflow
cannot have more rights than its caller. Only the last job uses it. The jobs that
run the project's own code read the repository and cannot write to it.

`@main` gives a project each correction to the workflow, and trusts this
repository with that right. Write a commit's full hash in its place to decide
yourself when the workflow changes. The workflow's scripts come from the same
commit as the workflow.

## When a run fails

Until the tag exists, a failed run deletes its draft release, so correct
the cause and run the workflow again with the same tag. A failure in the last
seconds of a run can leave one of these behind:

- The release's commit on the branch, without a tag. Run the workflow
  again on the branch, which now begins from that commit.
- The tag, with a release that is still a draft. For a library, publish the draft
  by hand on the repository's releases page: the workflow creates the tag only
  after it uploaded every archive. For a program, delete the draft and run the
  workflow again, since the tag may be older than the draft.
