# Publishing a `zane` release

`zane` versions are independent of compiler versions. A tag has two numeric
components, `vMAJOR.MINOR`, without leading zeroes. There are no patch
releases: a fix is a new minor, so each major can be maintained on its own.

## Running the release

The workflow works out the version from the tags that exist
(`.github/scripts/next-version.sh`), so a release cannot skip one.

- **Actions → Release minor → Run workflow**, on `main`, releases the next
  minor: `v0.29` after `v0.28`. The run fails when `main` has no commit since
  the last release.
- **Actions → Release major → Run workflow**, on `main`, releases the next
  major: `v1.0` after `v0.28`. You type that tag to confirm, and the run fails
  unless it matches the version that the workflow worked out.

The workflow tests and builds Linux x86_64, macOS arm64 and Windows x86_64
from the exact commit selected when it starts. It embeds the tag in
`zane --version`, creates the Git tag, uploads the Linux and Windows binaries,
both installers and `SHA256SUMS` to a draft release, then publishes it.
No source version edit, local tag, manual push, or extra token is required.
Only the job that publishes the release and the job that adds the macOS binary
have write access.

The release does not wait for macOS, because GitHub is often short of macOS
runners. When the macOS build succeeds, the workflow adds its binary to the
published release and its checksum to `SHA256SUMS`
(`.github/scripts/attach-assets.sh`). When the build fails or never gets a
runner, the release stays without a macOS binary. To build it again, use
**Re-run failed jobs**.

Of two runs started at once, the run that comes to publish first releases its
commit. The other run stops, because its version is taken or no longer the next.

## Maintaining an older major

`main` always carries the newest major. To fix a bug in an older one, make a
branch from its last tag, named after the major, such as `v1` from `v1.8`,
commit the fix there and push it. **Release minor** on that branch releases `v1.9`, which does not become
the latest release. A branch needs to exist only once there is such a fix, and
it runs the workflows as they were at the tag it began from. A tag from before
`release-minor.yml` existed needs the release workflows and scripts of `main`
committed to the branch first.

## When a step fails

An existing tag is reused only when it points to the exact source commit and
has no release. If tag creation succeeds but release creation fails, use
**Re-run failed jobs** on the original Actions run: it keeps the original
commit and reuses the successful builds. A new run on the same commit takes the
same tag again. No newer version is released while the newest tag has no
published release. A tag pointing elsewhere, or a draft
or published release for that tag, is refused.

If uploading fails, delete the draft, keep its tag, and use **Re-run failed
jobs**. Publishing the draft by hand leaves out the macOS binary, because the job
that adds it runs only after the job that publishes. Never replace a published
version's tag or binaries.

## How the installers work

`install.sh` (Linux and macOS) verifies the binary's SHA-256 and writes
`~/.local/bin/zane`; `ZANE_INSTALL_DIR` chooses another directory, and a tag
passed as its argument (`sh -s -- v0.0`) installs that version. Without a tag,
it installs the latest release. When that has no binary for the system, as
before the macOS binary is added, it installs the newest release that has one,
among the nine before it. Finding that one requires git.
`install.ps1` (Windows) verifies the binary's SHA-256, installs into
`%LOCALAPPDATA%\Programs\Zane\bin`, and adds that folder to the user `Path`
and the current terminal's; `-Version v0.0` chooses a version and
`-InstallDir <folder>` another directory, passed after the installer command
the README shows (`& ([scriptblock]::Create(...)) -InstallDir D:\Tools\zane`).
Both then run `zane self install-std`, which checks out the newest
[`std`](https://github.com/zane-lang/std) into the package cache, so that
`zane new` can use its templates offline; when it fails, they warn and carry on.
`zane self update` (`docs/design/cli.md` §4.2) replaces an installed binary
the same way, and puts the newest `std` in the cache too.
