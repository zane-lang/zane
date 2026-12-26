#!/bin/sh
# Install the CLI from a GitHub Release. The compiler is installed separately.
set -eu

fail() { printf 'zane: %s\n' "$*" >&2; exit 1; }

# Download the checksums of the release $1, and print the HTTP status.
fetch_checksums() {
    curl -fsSL --proto '=https' --proto-redir '=https' -w '%{http_code}' \
        "$repo/releases/download/$1/SHA256SUMS" -o "$temp_dir/SHA256SUMS"
}

# The checksums downloaded last list a binary for this system.
lists_binary() {
    awk -v name="$asset" '$2 == name { found = 1 } END { exit !found }' "$temp_dir/SHA256SUMS"
}

# The nine versions before $1, newest first, among the tags $2 that git listed.
older_versions() {
    printf '%s\n' "$2" | awk -v latest="${1#v}" '
        BEGIN { split(latest, top, ".") }
        $2 ~ /^refs\/tags\/v(0|[1-9][0-9]*)[.](0|[1-9][0-9]*)$/ {
            split(substr($2, 12), at, ".")
            if (at[1] + 0 < top[1] + 0 || (at[1] == top[1] && at[2] + 0 < top[2] + 0)) print at[1] "." at[2]
        }' | sort -t. -k1,1nr -k2,2nr | head -n 9 | sed 's/^/v/'
}

main() {
    [ "$#" -le 1 ] || fail 'usage: install.sh [vMAJOR.MINOR]'
    version=${1:-latest}
    install_dir=${ZANE_INSTALL_DIR:-"$HOME/.local/bin"}
    repo=https://github.com/zane-lang/zane

    case "$(uname -s)/$(uname -m)" in
        Linux/x86_64) asset=zane-linux-x86_64 ;;
        Darwin/arm64|Darwin/aarch64) asset=zane-macos-arm64 ;;
        *) fail 'supported platforms: Linux x86_64 and macOS arm64; use install.ps1 on Windows x86_64' ;;
    esac
    command -v curl >/dev/null 2>&1 || fail 'curl is required'
    if command -v sha256sum >/dev/null 2>&1; then
        hasher=sha256sum
    elif command -v shasum >/dev/null 2>&1; then
        hasher=shasum
    else
        fail 'sha256sum or shasum is required'
    fi

    latest=false
    if [ "$version" = latest ]; then
        latest=true
        # Resolve once so the binary and checksum always come from the same tag.
        url=$(curl -fsSL --proto '=https' --proto-redir '=https' \
            -o /dev/null -w '%{url_effective}' "$repo/releases/latest") \
            || fail 'cannot find the latest release; check your connection and whether a release has been published'
        case "$url" in
            "$repo/releases/tag/"*) version=${url##*/} ;;
            *) fail 'GitHub did not return a release tag' ;;
        esac
    fi
    case "$version" in *[!v0-9.]*) fail 'use a version such as v0.1' ;; esac
    printf '%s\n' "$version" | LC_ALL=C grep -Eq '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' \
        || fail 'use a version such as v0.1'

    temp_dir=$(mktemp -d)
    staged=
    trap 'rm -rf "$temp_dir"; if [ -n "$staged" ]; then rm -f "$staged"; fi' 0
    trap 'exit 1' HUP INT TERM
    # A release is published before its macOS binary is built, so the latest
    # release can lack it. The newest release before it that has one is then installed.
    fetch_checksums "$version" > /dev/null || fail 'cannot download release checksums'
    if [ "$latest" = true ] && ! lists_binary; then
        command -v git >/dev/null 2>&1 \
            || fail "the latest release, $version, has no $asset, and finding an older one requires git; install git, or name a version"
        tags=$(git ls-remote --tags --refs "$repo") \
            || fail "the latest release, $version, has no $asset, and git cannot list the older ones; check your connection, or name a version"
        found=
        for older in $(older_versions "$version" "$tags"); do
            if status=$(fetch_checksums "$older" 2>/dev/null); then
                if lists_binary; then found=$older; break; fi
            elif [ "$status" != 404 ]; then # A tag without a release gives 404.
                fail "cannot download the checksums of $older; check your connection, or name a version"
            fi
        done
        [ -n "$found" ] || fail "neither the latest release, $version, nor any of the nine before it has $asset"
        printf 'zane %s has no %s, so zane %s is installed\n' "$version" "$asset" "$found"
        version=$found
    fi
    base="$repo/releases/download/$version"
    printf 'Downloading zane %s (%s)\n' "$version" "$asset"
    curl -fsSL --proto '=https' --proto-redir '=https' "$base/$asset" -o "$temp_dir/zane" \
        || fail 'cannot download the CLI'
    expected=$(awk -v name="$asset" '$2 == name { print $1 }' "$temp_dir/SHA256SUMS")
    printf '%s\n' "$expected" | LC_ALL=C grep -Eq '^[0-9a-f]{64}$' \
        || fail 'the release has no valid checksum for this binary'
    if [ "$hasher" = sha256sum ]; then
        actual=$(sha256sum "$temp_dir/zane" | cut -d ' ' -f 1)
    else
        actual=$(shasum -a 256 "$temp_dir/zane" | cut -d ' ' -f 1)
    fi
    [ "$actual" = "$expected" ] || fail 'checksum mismatch; nothing was installed'

    mkdir -p "$install_dir"
    [ ! -d "$install_dir/zane" ] || fail "$install_dir/zane is a directory"
    # Stage beside the destination so replacing an existing CLI is atomic.
    staged=$(mktemp "$install_dir/.zane.XXXXXX")
    cat "$temp_dir/zane" > "$staged"
    chmod 755 "$staged"
    mv -f "$staged" "$install_dir/zane"
    staged=
    printf 'Installed zane %s at %s/zane\n' "$version" "$install_dir"
    case ":$PATH:" in
        *":$install_dir:"*) ;;
        *) printf 'Add this directory to your PATH: %s\n' "$install_dir" ;;
    esac
    # std goes into the package cache as `zane add` puts it there, so that
    # `zane new` can use its templates when it cannot reach std.
    "$install_dir/zane" self install-std \
        || printf 'zane: warning: could not put the newest std in the package cache; run "zane self install-std" once online\n' >&2
    printf 'The CLI also needs a compiler: put zanec on PATH or set ZANE_COMPILER.\n'
}

# Keep execution inside a function: piping a truncated download cannot run a
# partially downloaded installer.
main "$@"
