#!/usr/bin/env bash
# The steps of library-release.yml and program-release.yml, on real git
# repositories, with a `gh` that answers from them and a `zane` that writes
# small files. Nothing is published.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "${scratch:?}"' EXIT
mkdir -p "$scratch/bin"
export LOG="$scratch/log" PROTECTED='' FAIL_AT='' LOST=''

cat > "$scratch/bin/gh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
g() { git -C "$ORIGIN" "$@"; }
echo "$*" >> "$LOG"
[[ -z "$FAIL_AT" || "$*" != *"$FAIL_AT"* ]] || { echo 'HTTP 500' >&2; exit 1; }
if [[ "$1" == release ]]; then
    case "$2" in
        create) [[ "$3" == "$TAG" && " $* " == *' --draft '* ]] || exit 1; mkdir "$RELEASES/$TAG"; echo draft > "$RELEASES/$TAG/state" ;;
        upload)
            if [[ "${*: -1}" == --clobber ]]; then
                [[ "$(cat "$RELEASES/$TAG/state")" == public ]] || exit 1; cp "$4" "$RELEASES/$TAG/"; exit
            fi
            [[ "$(cat "$RELEASES/$TAG/state")" == draft ]] || exit 1; shift 3; cp "$@" "$RELEASES/$TAG/" ;;
        edit) [[ "$*" == "release edit $TAG --draft=false${LATEST:+ --latest=$LATEST}" ]] || exit 1; g rev-parse --quiet --verify "refs/tags/$TAG" > /dev/null; echo public > "$RELEASES/$TAG/state" ;;
        delete) mkdir -p "$RELEASES-deleted"; mv "$RELEASES/$TAG" "$RELEASES-deleted/" ;;
        *) exit 9 ;;
    esac
    exit
fi
shift
jq=. body='{}'
while [[ $# -gt 0 ]]; do
    case "$1" in
        --jq) jq=$2; shift 2 ;;
        --method) shift 2 ;;
        --paginate | --silent) shift ;;
        --input) body=$(cat); shift 2 ;;
        -f | -F) body=$(jq -c --arg k "${2%%=*}" --arg v "${2#*=}" '.[$k] = $v' <<< "$body"); shift 2 ;;
        *) url=${1#repos/"$GH_REPO"/}; shift ;;
    esac
done
field() { jq -r "$1" <<< "$body"; }
case "$url" in
    'releases?per_page=100') ls "$RELEASES" | jq -Rn '[inputs | {tag_name: .}]' ;;
    releases/tags/*)
        for file in "$RELEASES/${url##*/}"/*; do
            [[ "${file##*/}" != state ]] || continue
            if command -v sha256sum > /dev/null; then sum=$(sha256sum < "$file"); else sum=$(shasum -a 256 < "$file"); fi
            jq -n --arg name "${file##*/}" --arg digest "sha256:${sum%% *}" '{id: $name, name: $name, digest: $digest, state: "uploaded"}'
        done | jq -s '{assets: .}' ;;
    releases/assets/*) # The id of a file is its name here. Only a renamed file has a name in the body.
        name=$(field '.name // ""')
        if [[ -n "$name" ]]; then
            [[ ! -e "$RELEASES/$TAG/$name" ]] || exit 1; mv "$RELEASES/$TAG/${url##*/}" "$RELEASES/$TAG/$name"
        else
            mkdir -p "$RELEASES-deleted"; mv "$RELEASES/$TAG/${url##*/}" "$RELEASES-deleted/"
        fi
        echo '{}' ;;
    git/matching-refs/tags/*) { g for-each-ref --format='%(refname)' | grep "^refs/tags/${url##*/}" || true; } | jq -Rn '[inputs | {ref: .}]' ;;
    commits/tags/*) jq -n --arg sha "$(g rev-parse "${url##*/}^{commit}")" '{sha: $sha}' ;;
    compare/*)
        range=${url#compare/}
        if g merge-base --is-ancestor "${range#*...}" "${range%...*}"; then status=identical; else status=ahead; fi
        jq -n --arg status "$status" '{status: $status}' ;;
    git/commits/*) jq -n --arg sha "$(g rev-parse "${url##*/}^{tree}")" '{tree: {sha: $sha}}' ;;
    git/trees)
        blob=$(jq -j '.tree[0].content' <<< "$body" | g hash-object -w --stdin)
        export GIT_INDEX_FILE="$ORIGIN/.git/release-index"
        g read-tree "$(field .base_tree)"
        g update-index --add --cacheinfo "$(field '.tree[0].mode'),$blob,$(field '.tree[0].path')"
        jq -n --arg sha "$(g write-tree)" '{sha: $sha}' ;;
    git/commits)
        jq -n --arg sha "$(g commit-tree "$(field .tree)" -p "$(field '.parents[0]')" -m "$(field .message)")" '{sha: $sha}' ;;
    git/refs/heads/*)
        branch=refs/heads/${url#git/refs/heads/}
        if [[ -n "$PROTECTED" || "$(field .force)" != false ]] || ! g merge-base --is-ancestor "$branch" "$(field .sha)"; then
            echo 'HTTP 422' >&2; exit 1
        fi
        g update-ref "$branch" "$(field .sha)"; echo '{}' ;;
    git/refs) g update-ref "$(field .ref)" "$(field .sha)" ''; [[ -z "$LOST" ]] || { echo 'HTTP 502' >&2; exit 1; }; echo '{}' ;;
    *) echo "unexpected $url" >&2; exit 9 ;;
esac | jq -r "$jq"
SH
cat > "$scratch/bin/zane" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
    pack)
        [[ "$3" != "${BROKEN_TARGET:-}" ]] || { echo 'does not compile' >&2; exit 1; }
        headers=
        if [[ -n "${ZANE_CC:-}" ]]; then headers=$(ls "$(sed -n 's/.* -I "\(.*\)"$/\1/p' "$ZANE_CC")"); fi
        echo "objects $3 $headers" > "out/pack/$3.tar.gz"
        if command -v sha256sum > /dev/null; then sum=$(sha256sum < "out/pack/$3.tar.gz"); else sum=$(shasum -a 256 < "out/pack/$3.tar.gz"); fi
        echo "${sum%% *}  $3.tar.gz" ;;
    build) mkdir -p out/host; printf '#!/bin/sh\n' > out/host/tool; chmod 755 out/host/tool; echo plugin > out/host/synth.so; echo clap > out/host/gain.clap; echo no > out/host/synth.pdb; echo no > out/host/tool.tier1.so ;;
    test) echo tested >> "$LOG" ;;
esac
SH
# shellcheck disable=SC2016 # The command written expands these.
printf '#!/bin/sh\necho "sudo $*" >> "$LOG"\n' > "$scratch/bin/sudo"
# The releases of zane: v0.11 is the latest, v0.10 has no macOS binary either,
# v0.9 has a tag alone, and v0.8 has every binary.
cat > "$scratch/bin/curl" <<'SH'
#!/usr/bin/env bash
for url; do :; done
case "$url" in
    */zane/releases/latest) printf 'https://github.com/zane-lang/zane/releases/tag/v0.11' ;;
    */v0.9/SHA256SUMS) printf '\n%s' "${NO_RELEASE:-404}"; exit 22 ;;
    */SHA256SUMS)
        echo '0  zane-linux-x86_64'; echo '0  zane-windows-x86_64.exe'
        if [[ "$url" == */"${MACOS_SINCE:-v0.8}"/* ]]; then echo '0  zane-macos-arm64'; fi ;;
    *) exit 9 ;;
esac
SH
cat > "$scratch/bin/git" <<SH
#!/usr/bin/env bash
if [[ "\$1" == ls-remote ]]; then
    for tag in v0.10 v0.11 v0.12 v0.8 v0.9; do printf '0\trefs/tags/%s\n' "\$tag"; done
else
    exec "$(command -v git)" "\$@"
fi
SH
chmod +x "$scratch"/bin/*
export PATH="$scratch/bin:$PATH" GH_REPO=someone/shapes GITHUB_REF=refs/heads/main RUNNER_OS=Linux
export GIT_CONFIG_GLOBAL="$scratch/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.name Test
git config --global user.email test@example.invalid

fail() { echo "$*" >&2; cat "$scratch/output" >&2; exit 1; }
step() { "$BASH" "$root/.github/scripts/project-release.sh" "$@" > "$scratch/output" 2>&1; }
passes() { step "$@" || fail "$* failed"; }
refuses() { # message, step
    local message=$1; shift
    if step "$@"; then fail "$* passed, not refused with: $message"; fi
    grep -Fq -- "$message" "$scratch/output" || fail "$* did not say: $message"
}
sum_of() {
    local sum
    if command -v sha256sum > /dev/null; then sum=$(sha256sum < "$1"); else sum=$(shasum -a 256 < "$1"); fi
    echo "${sum%% *}"
}

# A fresh repository, its checkout, which becomes the current directory, and an
# empty directory for the publishing job.
runs=0
start() {
    runs=$((runs + 1))
    export ORIGIN="$scratch/$runs/origin" RELEASES="$scratch/$runs/releases" GITHUB_OUTPUT="$scratch/$runs/outputs"
    publish="$scratch/$runs/publish"
    mkdir -p "$ORIGIN"/{bin/tool,bin/synth,bin/gain,lib/shapes,test/shapes} "$RELEASES" "$publish"
    printf 'zane-version v0.1\nversion-pattern v*.+\n' > "$ORIGIN/zane.coda"
    touch "$ORIGIN"/{bin/tool,bin/synth,bin/gain,lib/shapes,test/shapes}/a.zn
    echo old > "$ORIGIN/zane-artifacts.coda"
    git -C "$ORIGIN" init --quiet --initial-branch main
    git -C "$ORIGIN" add -A
    git -C "$ORIGIN" commit --quiet -m source
    GITHUB_SHA=$(git -C "$ORIGIN" rev-parse HEAD)
    export GITHUB_SHA
    git clone --quiet "$ORIGIN" "$scratch/$runs/work"
    : > "$LOG"
    cd "$scratch/$runs/work"
}

# The plan.
export KIND=library TAG=v1.2 ZANE_VERSION=v0.28
export TARGETS='x86_64-linux-gnu aarch64-linux-gnu aarch64-macos x86_64-macos x86_64-windows-gnu'
all=$TARGETS
start
passes plan
grep -Fxq "targets=$TARGETS" "$GITHUB_OUTPUT"
grep -Fxq 'zane-version=v0.28' "$GITHUB_OUTPUT"
matrix=$(sed -n 's/^matrix=//p' "$GITHUB_OUTPUT")
test "$(jq -r '.include[] | "\(.runner): \(.targets)"' <<< "$matrix")" = "ubuntu-latest: x86_64-linux-gnu aarch64-linux-gnu aarch64-macos x86_64-macos
windows-latest: x86_64-windows-gnu"
grep -Fxq 'late-matrix=' "$GITHUB_OUTPUT"
# A program is built for macOS on macOS, which its release does not wait for,
# unless it is the only system.
targets_of() { sed -n "s/^$1=//p" "$GITHUB_OUTPUT" | jq -r '.include[] | "\(.runner) \(.artifact): \(.targets)"'; }
: > "$GITHUB_OUTPUT"
KIND=program TARGETS='aarch64-macos x86_64-linux-gnu x86_64-windows-gnu' passes plan
test "$(targets_of matrix)" = "ubuntu-latest zane-release-ubuntu-latest: x86_64-linux-gnu
windows-latest zane-release-windows-latest: x86_64-windows-gnu"
test "$(targets_of late-matrix)" = 'macos-latest zane-late-macos-latest: aarch64-macos'
: > "$GITHUB_OUTPUT"
KIND=program TARGETS=aarch64-macos passes plan
test "$(targets_of matrix)" = 'macos-latest zane-release-macos-latest: aarch64-macos'
grep -Fxq 'late-matrix=' "$GITHUB_OUTPUT"
: > "$GITHUB_OUTPUT"
WAIT_FOR_MACOS=true KIND=program TARGETS='x86_64-linux-gnu aarch64-macos' passes plan
test "$(targets_of matrix)" = "macos-latest zane-release-macos-latest: aarch64-macos
ubuntu-latest zane-release-ubuntu-latest: x86_64-linux-gnu"
grep -Fxq 'late-matrix=' "$GITHUB_OUTPUT"
# `latest` is the newest zane with a binary for every runner, or the latest when
# there is none.
zane_for() { : > "$GITHUB_OUTPUT"; ZANE_VERSION=latest TARGETS=$1 passes plan; sed -n 's/^zane-version=//p' "$GITHUB_OUTPUT"; }
test "$(zane_for x86_64-linux-gnu)" = v0.11
test "$(zane_for 'x86_64-linux-gnu aarch64-macos')" = v0.8
test "$(MACOS_SINCE=v9 zane_for 'x86_64-linux-gnu aarch64-macos')" = v0.11
NO_RELEASE=503 ZANE_VERSION=latest TARGETS=aarch64-macos refuses 'Cannot download the checksums of zane v0.9' plan
for tag in 1.2 v1 v1.2.3 v1.x; do TAG=$tag refuses "does not fit the project's version-pattern, v*.+" plan; done
# shellcheck disable=SC2016 # The tag is meant to stay unexpanded.
for tag in '' 'v1.2 x' 'v1.2/../x' '$(touch pwned)' -v1 $'v1.2\nv1.3'; do TAG=$tag refuses 'The tag is not a version' plan; done
test ! -e pwned
for row in 'v*.+.++ v1.20.3' '*.- 1.2' 'v2.* v2.4' 'v1.0-rc v1.0-rc' 'v*.+.b+1 v1.2.b+1' '"v*.+" v1.2'; do
    echo "version-pattern ${row% *}" > zane.coda
    TAG=${row#* } passes plan
done
for row in 'v2.* v1.4' 'v1.0-rc v1.0' 'v*.b+1 v1.bb1'; do
    echo "version-pattern ${row% *}" > zane.coda
    TAG=${row#* } refuses 'does not fit' plan
done
git checkout --quiet zane.coda
TARGETS='x86_64-linux-gnu riscv64-linux-gnu' refuses 'targets may hold' plan
TARGETS=' ' refuses 'targets names no target' plan
KIND=program TARGETS=x86_64-macos refuses 'targets may hold x86_64-linux-gnu, aarch64-macos, x86_64-windows-gnu.' plan
FAIL_AT=matching-refs refuses 'HTTP 500' plan
git -C "$ORIGIN" tag v1.20
passes plan
git -C "$ORIGIN" tag v1.2
refuses 'The tag v1.2 already exists' plan
# A program's tag may be on the commit already, since pushing it can start the
# release.
KIND=program TARGETS=x86_64-linux-gnu passes plan
GITHUB_SHA=$(printf '0%.0s' {1..40}) KIND=program TARGETS=x86_64-linux-gnu refuses 'names another commit' plan
mkdir "$RELEASES/v1.2"
KIND=program refuses 'The release v1.2 already exists' plan

# A bump works the tag out, and the tag then passes the same checks.
export DEFAULT_BRANCH=main
start
TAG='' BUMP=minor passes plan
grep -Fxq 'tag=v0.1' "$GITHUB_OUTPUT"
TAG='' BUMP=major CONFIRM=v1.0 passes plan
grep -Fxq 'tag=v1.0' "$GITHUB_OUTPUT"
TAG='' BUMP=major CONFIRM=v2.0 refuses 'The next major release is v1.0.' plan
BUMP=minor refuses 'Give either bump or tag, not both.' plan
TAG='' refuses 'The tag is not a version' plan
echo 'version-pattern v*.+.++' > zane.coda
TAG='' BUMP=minor refuses "The tag v0.1 does not fit the project's version-pattern, v*.+.++." plan
git checkout --quiet zane.coda
git -C "$ORIGIN" tag v0.1
TAG='' BUMP=minor refuses 'v0.1 has a tag but no published release' plan
KIND=program TARGETS=x86_64-linux-gnu TAG='' BUMP=minor passes plan
test "$(grep '^tag=' "$GITHUB_OUTPUT" | tail -n 1)" = tag=v0.1

# The Debian packages, which only Linux installs.
start
APT_PACKAGES=$'libx11-dev  xvfb\ndbus\n' passes packages
grep -Fxq 'sudo apt-get install -y --no-install-recommends -- libx11-dev xvfb dbus' "$LOG"
: > "$LOG"
APT_PACKAGES=' ' passes packages
APT_PACKAGES=xvfb RUNNER_OS=macOS passes packages
test ! -s "$LOG"

# The tests.
start
export TEST_LINUX=default TEST_MACOS='exit 3; true' TEST_WINDOWS=''
passes test
grep -Fxq tested "$LOG"
: > "$LOG"
RUNNER_OS=Windows passes test
if RUNNER_OS=macOS step test; then fail 'a failing test passed'; fi
mv test untested
passes test
test ! -s "$LOG"

# A library, packed on two runners.
library() {
    start
    TARGETS='x86_64-linux-gnu aarch64-linux-gnu aarch64-macos x86_64-macos' ARM64_HEADERS='' passes pack
    TARGETS=x86_64-windows-gnu ARM64_HEADERS=X11 passes pack
    cp -R out/pack "$publish/archives"
    cd "$publish"
}
unreleased() { test -z "$(git -C "$ORIGIN" tag)$(ls "$RELEASES")"; }
unchanged() { unreleased && test "$(git -C "$ORIGIN" rev-parse main)" = "$GITHUB_SHA"; }
export UPDATE_BRANCH=true
library
passes publish-library
test "$(git -C "$ORIGIN" rev-parse main^)" = "$GITHUB_SHA"
test "$(git -C "$ORIGIN" rev-parse v1.2)" = "$(git -C "$ORIGIN" rev-parse main)"
test "$(git -C "$ORIGIN" show --format=%s --name-only main)" = $'Release v1.2\n\nzane-artifacts.coda'
git -C "$ORIGIN" show v1.2:zane-artifacts.coda > "$scratch/artifacts"
test "$(sed -n '1,2p;$p' "$scratch/artifacts")" = $'artifacts [\n    target url sha256\n]'
count=0
while read -r target url digest; do
    test "$url" = "https://github.com/someone/shapes/releases/download/v1.2/shapes-$target.tar.gz"
    test "$(sum_of "$RELEASES/v1.2/${url##*/}")" = "$digest"
    case " $all " in *" $target "*) count=$((count + 1)) ;; *) fail "unexpected $target" ;; esac
done < <(sed '1,2d;$d' "$scratch/artifacts")
test "$count" = 5
test "$(cat "$RELEASES/v1.2/state")" = public

# A release named v1.1 comes before, from a commit before the source.
earlier() {
    git -C "$ORIGIN" tag v1.1 "$(git -C "$ORIGIN" commit-tree -m earlier "$GITHUB_SHA^{tree}")"
    mkdir "$RELEASES/v1.1"
}
library
earlier
BUMP=minor LATEST=true passes publish-library
# An older major is released from its own branch.
library
earlier
git -C "$ORIGIN" tag v2.0
mkdir "$RELEASES/v2.0"
git -C "$ORIGIN" branch v1
GITHUB_REF=refs/heads/v1 BUMP=minor LATEST=false passes publish-library
# A major that came out while this minor was built stops it.
library
earlier
git -C "$ORIGIN" tag v2.0 v1.1
mkdir "$RELEASES/v2.0"
BUMP=minor refuses 'The next release is v2.1 by now, not v1.2' publish-library
test ! -e "$RELEASES/v1.2"
# A tag that exists although its request failed keeps the draft it needs.
library
LOST=1 refuses 'The tag v1.2 may exist' publish-library
test "$(cat "$RELEASES/v1.2/state")" = draft
library
FAIL_AT=git/refs refuses 'HTTP 500' publish-library
unreleased

# A branch that is protected, or has moved, stops the release, unless the
# release leaves the branch alone.
library
PROTECTED=1 refuses 'update-branch: false' publish-library
unchanged
library
PROTECTED=1 UPDATE_BRANCH=false passes publish-library
test "$(git -C "$ORIGIN" rev-parse main)" = "$GITHUB_SHA"
test "$(git -C "$ORIGIN" rev-parse v1.2^)" = "$GITHUB_SHA"
library
git -C "$ORIGIN" commit --quiet --allow-empty -m newer
refuses 'has a newer commit' publish-library
unreleased
# So does an archive that is missing or changed, or a failed upload.
library
mv archives/x86_64-macos.tar.gz elsewhere
if step publish-library; then fail 'a missing archive passed'; fi
unchanged
library
echo x >> archives/x86_64-macos.tar.gz
refuses 'The archive for x86_64-macos' publish-library
unchanged
library
FAIL_AT='release upload' refuses 'HTTP 500' publish-library
unchanged
library
FAIL_AT='release create' refuses 'HTTP 500' publish-library
unchanged
if grep -q 'release delete' "$LOG"; then fail 'a run deleted a draft it did not make'; fi
library
git -C "$ORIGIN" tag v1.2
refuses 'The tag v1.2 already exists' publish-library
test -z "$(ls "$RELEASES")"

# Tests that change a file of the commit stop the release; new files do not.
start
echo new > test/shapes/image.actual.png
echo 'zane-version v0.2' > zane.coda
ARM64_HEADERS='' refuses 'The tests changed files of the commit: zane.coda' pack
TARGETS=x86_64-linux-gnu refuses 'The tests changed files of the commit: zane.coda' build
git checkout --quiet zane.coda
TARGETS=x86_64-linux-gnu ARM64_HEADERS='' passes pack

# A target that does not compile is named.
start
BROKEN_TARGET=x86_64-macos TARGETS='aarch64-macos x86_64-macos' ARM64_HEADERS='' refuses '::error::Packing for x86_64-macos failed.' pack
ARM64_HEADERS=no-such-header TARGETS=aarch64-linux-gnu refuses '/usr/include has no no-such-header.' pack
# macOS and Nix have no /usr/include to take a header from.
if [[ -e /usr/include/stdio.h ]]; then
    ARM64_HEADERS=stdio.h TARGETS='x86_64-linux-gnu aarch64-linux-gnu' passes pack
    grep -Fxq 'objects aarch64-linux-gnu stdio.h' out/pack/aarch64-linux-gnu.tar.gz
    grep -Fxq 'objects x86_64-linux-gnu ' out/pack/x86_64-linux-gnu.tar.gz
fi

# Programs and plugins.
program() {
    start
    TARGETS=x86_64-linux-gnu passes build
    cp -R out/release/upload "$publish/dist"
    cd "$publish"
}
export KIND=program PACKAGE=''
program
passes publish-programs
archive=shapes-x86_64-linux-gnu
test "$(git -C "$ORIGIN" rev-parse v1.2)" = "$GITHUB_SHA"
test "$(ls "$RELEASES/v1.2")" = "SHA256SUMS
$archive.tar.gz
state"
test "$(cat "$RELEASES/v1.2/state")" = public
test "$(cat "$RELEASES/v1.2/SHA256SUMS")" = "$(sum_of "$RELEASES/v1.2/$archive.tar.gz")  $archive.tar.gz"
tar -xzf "$RELEASES/v1.2/$archive.tar.gz"
test "$(ls "$archive")" = $'gain.clap\nsynth.so\ntool'
test -x "$archive/tool"
# The macOS archive is added to the published release, with its checksum.
rm -rf dist && mkdir dist
echo mac > dist/shapes-aarch64-macos.tar.gz
passes attach-programs
test "$(cat "$RELEASES/v1.2/SHA256SUMS")" = "$(sum_of dist/shapes-aarch64-macos.tar.gz)  shapes-aarch64-macos.tar.gz
$(sum_of "$RELEASES/v1.2/$archive.tar.gz")  $archive.tar.gz"
# shellcheck disable=SC2016 # The step expands these.
PACKAGE='mkdir "$PACKAGE_DIR/synth.clap"; mv "$PACKAGE_DIR/synth.so" "$PACKAGE_DIR/synth.clap/$TARGET"' program
tar -xzf "dist/$archive.tar.gz"
test -f "$archive/synth.clap/x86_64-linux-gnu"
program
git -C "$ORIGIN" tag v1.2
passes publish-programs
program
FAIL_AT=git/refs refuses 'HTTP 500' publish-programs
unchanged
start
if TARGETS=x86_64-linux-gnu PACKAGE='false; true' step build; then fail 'a failing package command passed'; fi
echo 'The release steps work.'
