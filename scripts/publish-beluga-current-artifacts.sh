#!/usr/bin/env bash
set -Eeuo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
deploy_dir="${1:-"$script_dir/../build/tmp/deploy/images/beluga"}"
declare -a temporary=()

usage() {
    cat <<'EOF'
Usage: publish-beluga-current-artifacts.sh [DEPLOY_DIR]

Atomically publish the stable Beluga image aliases expected by the verifier
and flash tooling as hard links to BitBake's latest timestamped outputs.
EOF
}

fatal() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

cleanup() {
    if ((${#temporary[@]})); then
        rm -f -- "${temporary[@]}"
    fi
}
trap cleanup EXIT

if (($# > 1)); then
    usage >&2
    exit 2
fi

[[ -d "$deploy_dir" ]] || fatal "deploy directory is missing: $deploy_dir"
deploy_dir="$(cd -- "$deploy_dir" && pwd -P)"

publish() {
    local source_link=$1 destination=$2 source temp
    source_link="$deploy_dir/$source_link"
    destination="$deploy_dir/$destination"
    [[ -e "$source_link" && ! -d "$source_link" ]] ||
        fatal "latest artifact is missing: $source_link"
    source="$(readlink -f -- "$source_link")" ||
        fatal "cannot resolve latest artifact: $source_link"
    [[ -f "$source" && ! -L "$source" ]] ||
        fatal "latest artifact does not resolve to a regular file: $source_link"

    if [[ -e "$destination" && ! -L "$destination" &&
          "$source" -ef "$destination" ]]; then
        printf 'Current %s -> %s\n' \
            "$(basename "$destination")" "$(basename "$source")"
        return
    fi
    if [[ -f "$destination" && ! -L "$destination" &&
          "$source" -ef "$destination" ]]; then
        printf 'Current %s already points to %s\n' \
            "$(basename "$destination")" "$(basename "$source")"
        return
    fi

    temp="$destination.tmp.$$"
    [[ ! -e "$temp" && ! -L "$temp" ]] ||
        fatal "temporary artifact path already exists: $temp"
    temporary+=("$temp")
    ln -- "$source" "$temp" ||
        fatal "cannot hard-link artifact: $source"
    mv -Tf -- "$temp" "$destination"
    [[ -f "$destination" && ! -L "$destination" && "$source" -ef "$destination" ]] ||
        fatal "published artifact is not the expected hard link: $destination"
    printf 'Published %s -> %s\n' \
        "$(basename "$destination")" "$(basename "$source")"
}

publish asteroid-image-beluga.rootfs.ext4 \
    asteroid-image-beluga.rootfs-current.ext4
publish asteroid-image-beluga.rootfs.manifest \
    asteroid-image-beluga.rootfs-current.manifest
publish asteroid-image-beluga.rootfs.testdata.json \
    asteroid-image-beluga.rootfs-current.testdata.json
publish initramfs-android-image-beluga.cpio.gz \
    initramfs-android-image-beluga-current.cpio.gz
