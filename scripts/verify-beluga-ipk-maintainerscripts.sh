#!/usr/bin/env bash
set -Eeuo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
asteroid_dir="$(cd -- "$script_dir/.." && pwd)"
ipk_dir="$asteroid_dir/build/tmp/deploy/ipk"
tmpdir=""
packages=(
    bolide-powerd
    bolide-power-config
    bolide-user-lifecycle
)

usage() {
    cat <<'EOF'
Usage: verify-beluga-ipk-maintainerscripts.sh [--ipk-dir DIR]

Extract and execute the Bolide lifecycle, powerd, and power-config prerm scripts
from deployed IPKs. A fake systemctl verifies successful completion and
propagation of operations that can corrupt package enablement.
EOF
}

fatal() {
    printf 'FATAL: %s\n' "$*" >&2
    exit 1
}

cleanup() {
    if [[ -n "$tmpdir" && -d "$tmpdir" ]]; then
        rm -rf -- "$tmpdir"
    fi
}
trap cleanup EXIT

need_command() {
    command -v "$1" >/dev/null 2>&1 || fatal "required command is unavailable: $1"
}

extract_prerm() {
    local ipk=$1
    local destination=$2
    local member
    member="$(ar t "$ipk" |
        grep -E '^control\.tar(\.gz|\.xz|\.zst)?$' | head -1)"
    [[ -n "$member" ]] ||
        fatal "control archive is missing from $(basename "$ipk")"
    case "$member" in
        control.tar.gz)
            ar p "$ipk" "$member" |
                tar -xzOf - ./prerm >"$destination"
            ;;
        control.tar.xz)
            ar p "$ipk" "$member" |
                tar -xJOf - ./prerm >"$destination"
            ;;
        control.tar.zst)
            ar p "$ipk" "$member" |
                tar --zstd -xOf - ./prerm >"$destination"
            ;;
        control.tar)
            ar p "$ipk" "$member" |
                tar -xOf - ./prerm >"$destination"
            ;;
    esac
    [[ -s "$destination" ]] ||
        fatal "prerm is missing from $(basename "$ipk")"
    sh -n "$destination" ||
        fatal "prerm syntax is invalid in $(basename "$ipk")"
}

assert_self_errexit() {
    local prerm=$1
    local ipk=$2
    local set_errexit_line first_systemctl_line
    set_errexit_line="$(
        awk '/^[[:space:]]*set[[:space:]]+-e[[:space:]]*(#.*)?$/ {
            print NR
            exit
        }' "$prerm"
    )"
    first_systemctl_line="$(
        awk '$0 !~ /^[[:space:]]*#/ && index($0, "systemctl") {
            print NR
            exit
        }' "$prerm"
    )"
    [[ -n "$set_errexit_line" ]] ||
        fatal "prerm lacks standalone 'set -e': $ipk"
    [[ -n "$first_systemctl_line" ]] ||
        fatal "prerm has no systemctl command to validate: $ipk"
    ((set_errexit_line < first_systemctl_line)) ||
        fatal "prerm enables errexit after its first systemctl command: $ipk"
}

verify_prerm() {
    local ipk=$1
    local package=$2
    local work_dir="$tmpdir/${package}-$(basename "$ipk")"
    local prerm="$work_dir/prerm"
    local fake_bin="$work_dir/bin"
    local log="$work_dir/systemctl.log"
    local failure_action
    mkdir -p "$work_dir" "$fake_bin"
    extract_prerm "$ipk" "$prerm"
    assert_self_errexit "$prerm" "$ipk"
    cat >"$fake_bin/systemctl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$FAKE_SYSTEMCTL_LOG"
case " $* " in
    *" stop "*) action=stop ;;
    *" disable "*) action=disable ;;
    *) action=probe ;;
esac
[ "${FAKE_SYSTEMCTL_FAIL:-}" != "$action" ]
EOF
    chmod 700 "$fake_bin/systemctl"

    if ! env D= FAKE_SYSTEMCTL_LOG="$log" \
        PATH="$fake_bin:$PATH" sh "$prerm"; then
        printf 'prerm failure output for %s:\n' "$ipk" >&2
        sed -n '1,80p' "$log" >&2 || true
        fatal "successful systemctl operations make prerm fail: $ipk"
    fi
    grep -Eq '(^|[[:space:]])stop([[:space:]]|$)' "$log" ||
        fatal "prerm did not issue systemctl stop: $ipk"
    grep -Eq '(^|[[:space:]])disable([[:space:]]|$)' "$log" ||
        fatal "prerm did not issue systemctl disable: $ipk"

    for failure_action in stop disable; do
        if env D= FAKE_SYSTEMCTL_LOG="$log" \
            FAKE_SYSTEMCTL_FAIL="$failure_action" \
            PATH="$fake_bin:$PATH" sh "$prerm" >/dev/null 2>&1; then
            if [[ "$package" != "bolide-user-lifecycle" ||
                  "$failure_action" != "stop" ]]; then
                fatal "prerm hid a $failure_action failure: $ipk"
            fi
        elif [[ "$package" == "bolide-user-lifecycle" &&
                "$failure_action" == "stop" ]]; then
            fatal "lifecycle prerm must tolerate a busy stop during upgrade: $ipk"
        fi
    done
    printf 'Verified IPK prerm: %s\n' "$(basename "$ipk")"
}

while (($#)); do
    case "$1" in
        --ipk-dir)
            (($# >= 2)) || fatal "--ipk-dir requires a value"
            ipk_dir=$2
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

for command_name in ar awk env find grep mktemp sed sh sort tar; do
    need_command "$command_name"
done
[[ -d "$ipk_dir" ]] || fatal "IPK deployment directory is missing: $ipk_dir"
tmpdir="$(mktemp -d)"

for package in "${packages[@]}"; do
    mapfile -d '' -t ipks < <(
        find "$ipk_dir" -type f -name "${package}_*.ipk" -print0 | sort -z
    )
    ((${#ipks[@]} > 0)) ||
        fatal "no deployed main IPK found for $package under $ipk_dir"
    for ipk in "${ipks[@]}"; do
        verify_prerm "$ipk" "$package"
    done
done

