#!/usr/bin/env bash
set -Eeuo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
asteroid_dir="$(cd -- "$script_dir/.." && pwd)"
source_dir="$(cd -- "$asteroid_dir/.." && pwd)"
local_conf="$asteroid_dir/build/conf/local.conf"
layers_conf="$asteroid_dir/build/conf/bblayers.conf"
build_wrapper="$asteroid_dir/build-beluga.sh"
revisions="$source_dir/source-revisions.tsv"
retained_frame_guard="$source_dir/meta-smartwatch/meta-beluga/recipes-kernel/linux/tests/test-retained-frame-safety.sh"
canonical_kernel_tree="$asteroid_dir/build/tmp/work/beluga-oe-linux-gnueabi/linux-beluga/4.9+pie/git"
source_frozen=0
evidence_file=""

fatal() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
Usage: verify-beluga-build-entrypoints.sh [--source-frozen]

Verify that the Beluga container/build entrypoint selects the canonical
external source trees and asteroid-image target. --source-frozen records actual head/status evidence; dirty trees and base-head
differences are allowed, but missing/unreadable repositories fail.
--evidence-file FILE
Write source identity/status evidence to FILE.
--revisions FILE
Use a revision evidence file other than source-revisions.tsv.
EOF
}

expect_assignment() {
    local file=$1
    local key=$2
    local expected=$3
    local matches
    matches="$(grep -Fc "$key = \"$expected\"" "$file")" || true
    ((matches == 1)) ||
        fatal "$file does not contain exactly one '$key = \"$expected\"'"
}

expect_file_text() {
    local file=$1
    local text=$2
    grep -Fq -- "$text" "$file" ||
        fatal "$file is missing '$text'"
}

while (($#)); do
    case "$1" in
        --source-frozen)
            source_frozen=1
            shift
            ;;
        --revisions)
            (($# >= 2)) || fatal "--revisions requires a value"
            revisions=$2
            shift 2
            ;;
        --evidence-file)
            (($# >= 2)) || fatal "--evidence-file requires a value"
            evidence_file=$2
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            fatal "unknown argument: $1"
            ;;
    esac
done

for path in \
    "$local_conf" \
    "$layers_conf" \
    "$build_wrapper" \
    "$revisions" \
    "$retained_frame_guard"; do
    [[ -f "$path" ]] || fatal "required build entrypoint is missing: $path"
done
[[ -x "$script_dir/publish-beluga-current-artifacts.sh" ]] ||
    fatal "current-artifact publisher is missing or not executable"

expect_assignment "$local_conf" MACHINE beluga
expect_assignment "$local_conf" DISTRO asteroid
expect_assignment "$local_conf" PACKAGE_CLASSES package_ipk
expect_file_text "$local_conf" 'INHERIT += "rm_work externalsrc"'
expect_assignment "$local_conf" "EXTERNALSRC:pn-bolide-powerd" \
    "$source_dir/bolide-powerd"
expect_assignment "$local_conf" "EXTERNALSRC:pn-bolide-shell" \
    "$source_dir/bolide-shell"
expect_assignment "$local_conf" "EXTERNALSRC:pn-bolide-fitness" \
    "$source_dir/bolide-fitness"

for component in bolide-powerd bolide-shell bolide-fitness; do
    git -C "$source_dir/$component" rev-parse --git-dir >/dev/null 2>&1 ||
        fatal "EXTERNALSRC component is not a repository: $component"
done

expect_file_text "$layers_conf" '${SRCDIR}/meta-smartwatch/meta-beluga'
expect_file_text "$layers_conf" '${BOLIDE}'
expect_file_text "$layers_conf" '${SRCDIR}/meta-asteroid'
[[ -f "$source_dir/meta-bolide/recipes-core/image/asteroid-image.bbappend" ]] ||
    fatal "meta-bolide image bbappend is missing"

expect_file_text "$build_wrapper" 'bitbake asteroid-image'
wrapper_calls="$(grep -Eo 'bitbake[[:space:]]+[A-Za-z0-9_.+-]+' "$build_wrapper")"
[[ "$wrapper_calls" == "bitbake asteroid-image" ]] ||
    fatal "build wrapper targets unexpected BitBake command(s): $wrapper_calls"
expect_file_text "$build_wrapper" '-v "$source_dir:$source_dir"'
expect_file_text "$build_wrapper" \
    '"$asteroid_dir/scripts/publish-beluga-current-artifacts.sh"'

if [[ -n "${KERNEL_TREE:-}" ]]; then
    "$retained_frame_guard" "$KERNEL_TREE"
elif [[ -d "$canonical_kernel_tree" ]]; then
    "$retained_frame_guard" "$canonical_kernel_tree"
else
    "$retained_frame_guard"
fi

if ((source_frozen)); then
    if [[ -n "$evidence_file" ]]; then
        [[ ! -e "$evidence_file" ]] ||
            fatal "refusing to overwrite source evidence: $evidence_file"
        umask 077
        printf 'path\texpected_head\tactual_head\thead_match\tstate\tchange_count\n' \
            >"$evidence_file"
    fi
    while IFS=$'\t' read -r path expected remote; do
        [[ "$path" == "path" || -z "$path" ]] && continue
        repo="$source_dir/$path"
        actual="$(git -C "$repo" rev-parse HEAD 2>/dev/null)" ||
            fatal "cannot read frozen source repository: $path"
        status="$(git -C "$repo" status --porcelain --untracked-files=normal)"
        state=clean
        [[ -n "$status" ]] && state=dirty
        head_match=true
        [[ "$actual" == "$expected" ]] || head_match=false
        change_count=0
        [[ -z "$status" ]] ||
            change_count="$(printf '%s\n' "$status" | grep -c .)"
        printf '  provenance %-42s head=%s base_match=%s state=%s\n' \
            "$path" "$actual" "$head_match" "$state"
        if [[ -n "$evidence_file" ]]; then
            printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
                "$path" "$expected" "$actual" "$head_match" "$state" \
                "$change_count" >>"$evidence_file"
            while IFS= read -r status_line; do
                [[ -n "$status_line" ]] &&
                    printf 'status\t%s\t%s\n' "$path" "$status_line" \
                        >>"$evidence_file"
            done <<<"$status"
        fi
    done <"$revisions"
fi

printf 'Verified Beluga build entrypoints: MACHINE=beluga, EXTERNALSRC=canonical, image=asteroid-image.\n'
