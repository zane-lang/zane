#!/usr/bin/env bash
# The steps of library-release.yml and program-release.yml, which other
# repositories call. Each step reads its values from the environment, never
# from text that a workflow pastes into a script.
#
# The script runs in the bash 3.2 of macOS too, and in Git's bash on Windows.
set -euo pipefail

usage='usage: project-release.sh plan|packages|test|pack|publish-library|build|publish-programs|attach-programs'

scripts=$(cd "$(dirname "$0")" && pwd)

fail() { echo "::error::$*" >&2; exit 1; }

sha256() {
    local sum
    if command -v sha256sum > /dev/null; then sum=$(sha256sum < "$1") || return 1; else sum=$(shasum -a 256 < "$1") || return 1; fi
    echo "${sum%% *}"
}

# The value of the key given in zane.coda, which may stand in quotes.
manifest() {
    awk -v key="$1" '$1 == key { gsub(/\r|"/, "", $2); print $2; exit }' zane.coda
}

# Refuse to build when the tests changed a file of the commit, since the
# release's tag names the commit alone.
refuse_changes() {
    git diff --quiet HEAD -- || fail "The tests changed files of the commit: $(git diff --name-only HEAD -- | tr '\n' ' ')"
}

# The runner that builds each target. A program is built only for the runners'
# own systems, where its tests run too. A library's objects for macOS are packed
# on Linux, so its release needs no macOS runner.
runner_of() {
    case "$KIND/$1" in program/aarch64-linux-gnu | program/x86_64-macos) return 1 ;; esac
    case "$KIND/$1" in library/*-macos) echo ubuntu-latest; return ;; esac
    case "$1" in
        x86_64-linux-gnu | aarch64-linux-gnu) echo ubuntu-latest ;;
        aarch64-macos | x86_64-macos) echo macos-latest ;;
        x86_64-windows-gnu) echo windows-latest ;;
        *) return 1 ;;
    esac
}

# Refuse a tag that has a release. A token that can write sees drafts too.
refuse_release() {
    local releases
    releases=$(gh api --paginate "repos/$GH_REPO/releases?per_page=100" --jq '.[].tag_name')
    if grep -Fxq -- "$TAG" <<< "$releases"; then fail "The release $TAG already exists. Delete its draft, or choose a new tag."; fi
}

# The commit the tag names, or nothing when the repository has no such tag. A
# failed request fails the function, so it never counts as a free tag: bash
# turns `errexit` off inside `$(...)`.
tagged_commit() {
    local refs
    refs=$(gh api "repos/$GH_REPO/git/matching-refs/tags/$TAG" --jq '.[].ref') || return 1
    if grep -Fxq -- "refs/tags/$TAG" <<< "$refs"; then
        gh api "repos/$GH_REPO/commits/tags/$TAG" --jq .sha
    fi
}

# A library's tag must be new, since the commit it names does not exist yet. A
# program's tag may exist, on the commit being built: pushing it can start the
# release.
check_tag() {
    local commit
    refuse_release
    commit=$(tagged_commit)
    [[ -z "$commit" ]] && return
    if [[ "$KIND" == library ]]; then fail "The tag $TAG already exists. Choose a new tag."; fi
    if [[ "$commit" != "$GITHUB_SHA" ]]; then fail "The tag $TAG names another commit than the one being built."; fi
}

# The checksums file of the `zane` release $1 lists a binary for each of the
# systems of the runners $2.
serves() {
    local sums runner asset
    # The last line is the HTTP status. A tag without a release gives 404.
    if ! sums=$(curl -fsSL --retry 3 --proto '=https' --proto-redir '=https' -w '\n%{http_code}' \
        "https://github.com/zane-lang/zane/releases/download/$1/SHA256SUMS"); then
        [[ "${sums##*$'\n'}" == 404 ]] || fail "Cannot download the checksums of zane $1."
        return 1
    fi
    for runner in $2; do
        case "$runner" in
            macos-*) asset=zane-macos-arm64 ;;
            windows-*) asset=zane-windows-x86_64.exe ;;
            *) asset=zane-linux-x86_64 ;;
        esac
        awk -v name="$asset" '$2 == name { found = 1 } END { exit !found }' <<< "$sums" || return 1
    done
}

# The newest release of `zane` with a binary for each of the runners $1. The
# latest release can lack the one for macOS, which is added to it later. When
# none of the ten versions up to the latest has them all, the latest it is, so
# only the job without a binary fails.
newest_zane() {
    local url latest refs version
    url=$(curl -fsSL --retry 3 --proto '=https' --proto-redir '=https' -o /dev/null -w '%{url_effective}' \
        https://github.com/zane-lang/zane/releases/latest) || return 1
    latest=${url##*/}
    if ! serves "$latest" "$1"; then
        refs=$(git ls-remote --tags --refs https://github.com/zane-lang/zane) || return 1
        for version in $(awk -v latest="${latest#v}" '
            BEGIN { split(latest, top, ".") }
            $2 ~ /^refs\/tags\/v(0|[1-9][0-9]*)[.](0|[1-9][0-9]*)$/ {
                split(substr($2, 12), at, ".")
                if (at[1] + 0 < top[1] + 0 || (at[1] == top[1] && at[2] + 0 < top[2] + 0)) print at[1] "." at[2]
            }' <<< "$refs" | sort -t. -k1,1nr -k2,2nr | head -n 9); do
            if serves "v$version" "$1"; then echo "v$version"; return; fi
        done
    fi
    echo "$latest"
}

# The matrix of the targets whose runner is macOS, when $1 is `late`, or of the
# other targets.
matrix_of() {
    local runner target part
    for runner in $runners; do
        part=release
        if [[ "$runner" == "$late" ]]; then part=late; fi
        [[ "$part" == "$1" ]] || continue
        for target in $chosen; do
            if [[ "$(runner_of "$target")" == "$runner" ]]; then echo "$runner $target"; fi
        done
    done | jq -Rcn --arg part "$1" '[inputs | split(" ")] | group_by(.[0]) |
        map({runner: .[0][0], targets: (map(.[1]) | join(" ")), artifact: "zane-\($part)-\(.[0][0])"}) | {include: .}'
}

# Check what can be checked before any runner builds, and write the outputs
# `tag`, `zane-version`, `targets`, `matrix` and `late-matrix`. The release does
# not wait for the runners of `late-matrix`, which is empty when macOS is the
# only system the project releases for, or when WAIT_FOR_MACOS is true.
plan() {
    local pattern shape known target runner chosen='' runners='' late=macos-latest reuse=true matrix late_matrix
    if [[ -n "${BUMP:-}" ]]; then
        [[ -z "$TAG" ]] || fail 'Give either bump or tag, not both.'
        # The tag of a library names a commit that the failed run made.
        if [[ "$KIND" == library ]]; then reuse=false; fi
        TAG=$(REUSE_TAG=$reuse "$BASH" "$scripts/next-version.sh")
    fi
    # The tag becomes part of URLs and arguments, so it holds only what `zane`
    # takes in one.
    if [[ ! "$TAG" =~ ^[0-9A-Za-z][0-9A-Za-z._+-]*$ ]]; then fail 'The tag is not a version such as v0.1 or v1.2.3.'; fi
    pattern=$(manifest version-pattern)
    # A part that is a `*`, or only `+` or only `-`, stands for a number, and
    # any other part for itself.
    shape=$(awk '{
        if (sub(/^v/, "")) printf "v"
        count = split($0, parts, ".")
        for (i = 1; i <= count; i++) {
            if (parts[i] ~ /^([*]+|[+]+|-+)$/) parts[i] = "[0-9]+"
            else gsub(/[^0-9A-Za-z_-]/, "[&]", parts[i])
            printf "%s%s", (i > 1 ? "[.]" : ""), parts[i]
        }
    }' <<< "$pattern")
    if [[ -z "$pattern" ]] || ! grep -Exq -- "$shape" <<< "$TAG"; then
        fail "The tag $TAG does not fit the project's version-pattern, $pattern."
    fi
    check_tag

    known='x86_64-linux-gnu, aarch64-macos, x86_64-windows-gnu'
    if [[ "$KIND" == library ]]; then known="$known, aarch64-linux-gnu, x86_64-macos"; fi
    for target in $TARGETS; do
        runner=$(runner_of "$target") || fail "targets may hold $known."
        case " $chosen " in *" $target "*) continue ;; esac
        chosen="$chosen $target"
        case " $runners " in *" $runner "*) ;; *) runners="$runners $runner" ;; esac
    done
    [[ -n "$chosen" ]] || fail 'targets names no target.'
    if [[ "$runners" == " $late" || "${WAIT_FOR_MACOS:-}" == true ]]; then late=''; fi
    matrix=$(matrix_of release)
    late_matrix=$(matrix_of late)

    # One version for every runner, even when a new one comes out meanwhile.
    if [[ "$ZANE_VERSION" == latest ]]; then
        # The tests of a library run on macOS, though its archives are packed on Linux.
        if [[ "$chosen" == *-macos* ]]; then runners="$runners macos-latest"; fi
        ZANE_VERSION=$(newest_zane "$runners")
    fi
    [[ "$ZANE_VERSION" =~ ^v[0-9]+(\.[0-9]+)+$ ]] || fail 'zane-version is not a version of zane, such as v0.27.'
    {
        echo "tag=$TAG"
        echo "zane-version=$ZANE_VERSION"
        echo "targets=${chosen# }"
        echo "matrix=$matrix"
        if [[ "$late_matrix" == '{"include":[]}' ]]; then late_matrix=''; fi
        echo "late-matrix=$late_matrix"
    } >> "$GITHUB_OUTPUT"
}

# Install the Debian packages APT_PACKAGES names, on Linux.
packages() {
    local packages
    [[ "$RUNNER_OS" == Linux ]] || return 0
    read -r -a packages <<< "$(tr '\n' ' ' <<< "$APT_PACKAGES")"
    [[ ${#packages[@]} -gt 0 ]] || return 0
    sudo apt-get update
    sudo apt-get install -y --no-install-recommends -- "${packages[@]}"
}

# Run the test command of this runner's system. An empty one runs nothing, and
# the default is `zane test` in a project that has tests.
run_tests() {
    local command
    case "$RUNNER_OS" in Linux) command=$TEST_LINUX ;; macOS) command=$TEST_MACOS ;; *) command=$TEST_WINDOWS ;; esac
    if [[ "$command" == default ]]; then
        [[ -d test ]] || { echo 'The project has no test/.'; return 0; }
        command='zane test'
    fi
    bash -euo pipefail -c "$command"
}

# Pack the archive of each target in TARGETS, and record their checksums.
pack() {
    local target headers name compiler wrapper=''
    refuse_changes
    if [[ -n "${ARM64_HEADERS//[[:space:]]/}" && " $TARGETS " == *" aarch64-linux-gnu "* ]]; then
        # Debian's headers of the names given are the same for each
        # architecture, but /usr/include as a whole holds this machine's C
        # library. So the compiler gets a directory with those names alone.
        headers=$(mktemp -d)
        for name in $ARM64_HEADERS; do
            [[ "$name" =~ ^[A-Za-z0-9_.+-]+$ && -e "/usr/include/$name" ]] || fail "arm64-headers: /usr/include has no $name."
            ln -s "/usr/include/$name" "$headers/$name"
        done
        compiler=$(manifest zane-version)
        wrapper=$headers/.zig-cc
        printf '#!/bin/sh\nexec "%s" "$@" -I "%s"\n' \
            "${ZANE_HOME:-$HOME/.zane}/toolchains/$compiler/bin/zig-cc" "$headers" > "$wrapper"
        chmod 755 "$wrapper"
    fi
    mkdir -p out/pack
    for target in $TARGETS; do
        echo "::group::$target"
        if [[ "$target" == aarch64-linux-gnu && -n "$wrapper" ]]; then
            ZANE_CC=$wrapper zane pack --target "$target" > "out/pack/$target.sha256" || fail "Packing for $target failed."
        else
            zane pack --target "$target" > "out/pack/$target.sha256" || fail "Packing for $target failed."
        fi
        cat "out/pack/$target.sha256"
        echo '::endgroup::'
    done
}

# Delete this run's draft. A library's tag may exist although the request that
# made it failed, and the draft then holds the only archives of its commit.
discard_draft() {
    local commit
    if [[ "$KIND" == library ]]; then
        if ! commit=$(tagged_commit) || [[ -n "$commit" ]]; then
            echo "::error::The tag $TAG may exist. If it does, publish its draft by hand; otherwise delete the draft."
            return
        fi
    fi
    gh release delete "$TAG" --yes || true
}

# Create the release from the files in dist/, as a draft first: a failed upload
# leaves no incomplete public release. A failure before the tag exists takes the
# draft back, so the workflow can run again.
draft() {
    gh release create "$TAG" --title "$TAG" --generate-notes --draft
    # Only from here on is the draft this run's own.
    trap discard_draft EXIT
    gh release upload "$TAG" dist/*
}

# GitHub decides which release is the latest when the caller chose the tag.
publish_draft() {
    local latest=''
    if [[ -n "${BUMP:-}" ]]; then latest=$("$BASH" "$scripts/next-version.sh" latest "$TAG"); fi
    gh release edit "$TAG" --draft=false ${latest:+"--latest=$latest"}
}

create_ref() {
    gh api --method POST "repos/$GH_REPO/git/refs" --silent -f ref="refs/tags/$TAG" -f sha="$1"
}

# With BUMP, refuse a tag that is no longer the next, since another release can
# have come out while this one was built.
check_next() {
    local reuse=true next
    [[ -n "${BUMP:-}" ]] || return 0
    if [[ "$KIND" == library ]]; then reuse=false; fi
    next=$(REUSE_TAG=$reuse "$BASH" "$scripts/next-version.sh")
    [[ "$next" == "$TAG" ]] || fail "The next release is $next by now, not $TAG. Start a new run."
}

# Commit zane-artifacts.coda with a row for each archive in archives/, tag that
# commit and publish the archives. GitHub creates the commit, so no
# credentials are written to the disk.
publish_library() {
    local target name digest rows='' tree commit branch
    check_tag
    check_next
    mkdir dist
    for target in $TARGETS; do
        digest=$(sha256 "archives/$target.tar.gz")
        [[ "$(cat "archives/$target.sha256")" == "$digest  $target.tar.gz" ]] || fail "The archive for $target is not the one that was packed."
        name=${GH_REPO##*/}-$target.tar.gz
        mv "archives/$target.tar.gz" "dist/$name"
        rows+="    $target https://github.com/$GH_REPO/releases/download/$TAG/$name $digest"$'\n'
    done

    tree=$(gh api "repos/$GH_REPO/git/commits/$GITHUB_SHA" --jq .tree.sha)
    tree=$(jq -n --arg base "$tree" --arg text "$(printf 'artifacts [\n    target url sha256\n%s]' "$rows")"$'\n' \
        '{base_tree: $base, tree: [{path: "zane-artifacts.coda", mode: "100644", type: "blob", content: $text}]}' |
        gh api --method POST "repos/$GH_REPO/git/trees" --input - --jq .sha)
    commit=$(jq -n --arg message "Release $TAG" --arg tree "$tree" --arg parent "$GITHUB_SHA" \
        '{message: $message, tree: $tree, parents: [$parent]}' |
        gh api --method POST "repos/$GH_REPO/git/commits" --input - --jq .sha)

    draft
    if [[ "$UPDATE_BRANCH" == true ]]; then
        branch=${GITHUB_REF#refs/heads/}
        # Without `force`, GitHub refuses a branch that has moved on.
        gh api --method PATCH "repos/$GH_REPO/git/refs/heads/$branch" --silent -f sha="$commit" -F force=false ||
            fail "GitHub refused to add the release's commit to $branch. Either the branch has a newer commit, and a new run will do, or it is protected, and the workflow needs \`update-branch: false\`. Nothing was released."
    fi
    create_ref "$commit"
    trap - EXIT
    publish_draft
}

# Build the packages of bin/ for this runner, let PACKAGE rearrange them, and
# put them into one archive in out/release/upload/.
build() {
    local dir name built count=0 archive
    refuse_changes
    archive=${GH_REPO##*/}-$TARGETS
    dir=$PWD/out/release/$archive
    rm -rf out/release
    mkdir -p "$dir" out/release/upload
    zane build
    for name in bin/*/; do
        name=$(basename "$name")
        # A plugin's library may give the file another extension, such as `.clap`.
        for built in "out/host/$name" "out/host/$name".*; do
            [[ "${built#"out/host/$name"}" != .*.* && "$built" != *.pdb && "$built" != *.lib && "$built" != *.exp ]] || continue
            # On Windows, `-f` finds `name.exe` under `name` as well.
            if [[ -f "$built" && ! ("$built" != *.exe && -f "$built.exe") ]]; then
                cp -p "$built" "$dir/"
                count=$((count + 1))
            fi
        done
    done
    [[ $count -gt 0 ]] || fail 'zane build made no program and no plugin.'
    if [[ -n "$PACKAGE" ]]; then PACKAGE_DIR=$dir TARGET=$TARGETS bash -euo pipefail -c "$PACKAGE"; fi
    [[ -n "$(ls -A "$dir")" ]] || fail 'The package command left nothing to release.'
    if [[ "$RUNNER_OS" == Windows ]]; then
        # Windows's own tar writes zip archives, and Git's does not.
        (cd out/release && "$SYSTEMROOT/System32/tar.exe" -a -cf "upload/$archive.zip" "$archive")
    else
        # Without the variable, the tar of macOS adds `._` files.
        COPYFILE_DISABLE=1 tar -czf "out/release/upload/$archive.tar.gz" -C out/release "$archive"
    fi
    ls -l out/release/upload
}

publish_programs() {
    local file digest commit
    check_tag
    check_next
    for file in dist/*; do
        digest=$(sha256 "$file")
        echo "$digest  ${file##*/}"
    done > SHA256SUMS
    mv SHA256SUMS dist/
    draft
    commit=$(tagged_commit)
    [[ -n "$commit" ]] || create_ref "$GITHUB_SHA"
    [[ "${commit:-$GITHUB_SHA}" == "$GITHUB_SHA" ]] || fail "The tag $TAG moved to another commit than the one that was built."
    trap - EXIT
    publish_draft
}

# Add the archives in dist/, which a macOS runner built after the release was
# published, to the release.
attach_programs() {
    VERSION=$TAG "$BASH" "$scripts/attach-assets.sh" dist/*
}

case "${1:-}" in
    plan | packages | pack | build) "$1" ;;
    test) run_tests ;;
    publish-library) publish_library ;;
    publish-programs) publish_programs ;;
    attach-programs) attach_programs ;;
    *) echo "$usage" >&2; exit 1 ;;
esac
