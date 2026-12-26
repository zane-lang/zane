#!/usr/bin/env bash
# Offline installer integration tests: the hash and filesystem operations are real.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/bin" "$scratch/fixtures"
export ZANE_INSTALL_DIR="$scratch/install with spaces"
export ZANE_TEST_FIXTURES="$scratch/fixtures"
export ZANE_TEST_OS=Linux ZANE_TEST_ARCH=x86_64 ZANE_TEST_FAILURE=
export ZANE_TEST_LOG="$scratch/requests"

cat > "$scratch/bin/uname" <<'SH'
#!/bin/sh
case "$1" in -s) printf '%s\n' "$ZANE_TEST_OS" ;; -m) printf '%s\n' "$ZANE_TEST_ARCH" ;; esac
SH
cat > "$scratch/bin/curl" <<'SH'
#!/bin/sh
set -eu
out=
url=
while [ "$#" -gt 0 ]; do
    case "$1" in
        -o) out=$2; shift 2 ;;
        --proto|--proto-redir|-w) shift 2 ;;
        -*) shift ;;
        *) url=$1; shift ;;
    esac
done
printf '%s\n' "$url" >> "$ZANE_TEST_LOG"
[ -z "$ZANE_TEST_FAILURE" ] || exit 22
case "$url" in
    https://github.com/zane-lang/zane/releases/latest)
        printf 'https://github.com/zane-lang/zane/releases/tag/%s' "$ZANE_TEST_LATEST" ;;
    https://github.com/zane-lang/zane/releases/download/v0.1[01]/SHA256SUMS)
        printf '%064d  zane-linux-x86_64\n' 0 > "$out" ;;
    https://github.com/zane-lang/zane/releases/download/v0.0/*)
        [ -e "$ZANE_TEST_FIXTURES/${url##*/}" ] || { printf 404; exit 22; }
        cp "$ZANE_TEST_FIXTURES/${url##*/}" "$out" ;;
    */SHA256SUMS) printf %s "${ZANE_TEST_STATUS:-404}"; exit 22 ;;
    *) exit 22 ;;
esac
SH
# Tags of which v0.9 has no release, and v0.10 and v0.11 no macOS binary.
cat > "$scratch/bin/git" <<'SH'
#!/bin/sh
[ "$*" = 'ls-remote --tags --refs https://github.com/zane-lang/zane' ] || exit 1
[ -z "${ZANE_TEST_GIT_FAILURE:-}" ] || exit 128
for tag in v0.0 v0.10 v0.11 v0.12 v0.9 v1.0 v0.x other; do printf '%040d\trefs/tags/%s\n' 0 "$tag"; done
SH
chmod +x "$scratch/bin/uname" "$scratch/bin/curl" "$scratch/bin/git"
export ZANE_TEST_LATEST=v0.0
export PATH="$scratch/bin:$PATH"
printf '#!/bin/sh\nprintf "zane v0.0\\n"\n' > "$scratch/fixtures/zane-linux-x86_64"
cp "$scratch/fixtures/zane-linux-x86_64" "$scratch/fixtures/zane-macos-arm64"
if command -v sha256sum >/dev/null; then
    digest=$(sha256sum "$scratch/fixtures/zane-linux-x86_64" | cut -d ' ' -f 1)
else
    digest=$(shasum -a 256 "$scratch/fixtures/zane-linux-x86_64" | cut -d ' ' -f 1)
fi
printf '%s  zane-linux-x86_64\n%s  zane-macos-arm64\n' "$digest" "$digest" > "$scratch/fixtures/SHA256SUMS"

expect_failure() {
    if sh "$root/install.sh" "$@" > "$scratch/output" 2>&1; then
        echo "Installer unexpectedly succeeded: $*" >&2
        exit 1
    fi
    cmp "$scratch/old" "$ZANE_INSTALL_DIR/zane"
    for staged in "$ZANE_INSTALL_DIR"/.zane.*; do
        if [ -e "$staged" ] || [ -L "$staged" ]; then
            echo 'Installer left a staged binary' >&2
            exit 1
        fi
    done
}

sh "$root/install.sh"
test "$("$ZANE_INSTALL_DIR/zane" --version)" = 'zane v0.0'
test -x "$ZANE_INSTALL_DIR/zane"
test "$(wc -l < "$ZANE_TEST_LOG" | tr -d ' ')" = 3
grep -q '/releases/download/v0.0/zane-linux-x86_64$' "$ZANE_TEST_LOG"
# The next install replaces this old file rather than writing through it.
printf 'old binary\n' > "$ZANE_INSTALL_DIR/zane"
sh "$root/install.sh" v0.0
test "$("$ZANE_INSTALL_DIR/zane")" = 'zane v0.0'
cp "$ZANE_INSTALL_DIR/zane" "$scratch/old"

printf 'corrupt\n' >> "$scratch/fixtures/zane-linux-x86_64"
expect_failure v0.0
grep -q 'checksum mismatch' "$scratch/output"
cp "$scratch/fixtures/zane-macos-arm64" "$scratch/fixtures/zane-linux-x86_64"
cp "$scratch/fixtures/SHA256SUMS" "$scratch/checksums"
printf 'invalid checksums\n' > "$scratch/fixtures/SHA256SUMS"
expect_failure v0.0
cp "$scratch/checksums" "$scratch/fixtures/SHA256SUMS"
export ZANE_TEST_FAILURE=download
expect_failure v0.0
expect_failure
export ZANE_TEST_FAILURE=
expect_failure 'v0.0; touch unwanted'
expect_failure $'v0.0\ninvalid'
expect_failure v00.0
: > "$ZANE_TEST_LOG"
expect_failure v0.0.0
grep -q 'use a version such as' "$scratch/output"
test ! -s "$ZANE_TEST_LOG"
expect_failure v0.0 extra
export ZANE_TEST_ARCH=aarch64
expect_failure v0.0
export ZANE_TEST_OS=Darwin ZANE_TEST_ARCH=arm64
sh "$root/install.sh" v0.0
test "$("$ZANE_INSTALL_DIR/zane")" = 'zane v0.0'
# The latest release has no macOS binary, so the installer takes the newest
# earlier release that has one, unless a version is named.
cp "$ZANE_INSTALL_DIR/zane" "$scratch/old"
export ZANE_TEST_LATEST=v0.11
: > "$ZANE_TEST_LOG"
sh "$root/install.sh" > "$scratch/output"
grep -q 'zane v0.11 has no zane-macos-arm64, so zane v0.0 is installed' "$scratch/output"
test "$(sed 's|.*/download/||' "$ZANE_TEST_LOG")" = 'https://github.com/zane-lang/zane/releases/latest
v0.11/SHA256SUMS
v0.10/SHA256SUMS
v0.9/SHA256SUMS
v0.0/SHA256SUMS
v0.0/zane-macos-arm64'
expect_failure v0.11
export ZANE_TEST_GIT_FAILURE=1
expect_failure
grep -q 'git cannot list the older ones' "$scratch/output"
unset ZANE_TEST_GIT_FAILURE
export ZANE_TEST_STATUS=503
expect_failure
grep -q 'cannot download the checksums of v0.9' "$scratch/output"
unset ZANE_TEST_STATUS
mv "$scratch/fixtures/SHA256SUMS" "$scratch/checksums"
expect_failure
grep -q 'neither the latest release, v0.11, nor any of the nine before it has zane-macos-arm64' "$scratch/output"
echo 'Unix installer integration tests passed'
