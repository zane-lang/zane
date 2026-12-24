#!/usr/bin/env bash
# Install the `zane` release ZANE_VERSION on a GitHub Actions runner, and the
# compiler that the project in the current directory pins. The steps are the
# installers' own, in one script for all three systems.
set -euo pipefail

case "$RUNNER_OS/$RUNNER_ARCH" in
    Linux/X64) asset=zane-linux-x86_64 name=zane ;;
    macOS/ARM64) asset=zane-macos-arm64 name=zane ;;
    Windows/X64) asset=zane-windows-x86_64.exe name=zane.exe ;;
    *) echo "::error::zane has no release for $RUNNER_OS on $RUNNER_ARCH."; exit 1 ;;
esac
if [[ ! "$ZANE_VERSION" =~ ^v[0-9]+(\.[0-9]+)+$ ]]; then
    echo '::error::zane-version is not a version of zane, such as v0.27.'
    exit 1
fi

temp=$(mktemp -d)
base=https://github.com/zane-lang/zane/releases/download/$ZANE_VERSION
curl -fsSL --retry 3 --proto '=https' --proto-redir '=https' "$base/$asset" -o "$temp/$name"
curl -fsSL --retry 3 --proto '=https' --proto-redir '=https' "$base/SHA256SUMS" -o "$temp/SHA256SUMS"
expected=$(awk -v name="$asset" '$2 == name { print $1 }' "$temp/SHA256SUMS")
if [[ ! "$expected" =~ ^[0-9a-f]{64}$ ]]; then
    echo "::error::zane $ZANE_VERSION has no valid checksum for $asset."
    exit 1
fi
# macOS has `shasum` alone.
if command -v sha256sum > /dev/null; then
    actual=$(sha256sum < "$temp/$name")
else
    actual=$(shasum -a 256 < "$temp/$name")
fi
if [[ "${actual%% *}" != "$expected" ]]; then
    echo "::error::$asset of zane $ZANE_VERSION does not match its checksum."
    exit 1
fi

chmod 755 "$temp/$name"
bin=$temp
if [[ "$RUNNER_OS" == Windows ]]; then bin=$(cygpath -w "$temp"); fi
echo "$bin" >> "$GITHUB_PATH"
"$temp/$name" --version

# `zane` checks the compiler's own checksum.
compiler=$(awk '$1 == "zane-version" { gsub(/\r|"/, "", $2); print $2; exit }' zane.coda)
"$temp/$name" toolchain install "$compiler"
