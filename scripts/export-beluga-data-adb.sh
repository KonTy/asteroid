#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
archive=""
serial=""
policy="$script_dir/beluga-data-policy.json"
execute=0
adb_bin="${ADB_BIN:-adb}"
tmpdir=""
archive_created=0
archive_verified=0
remote_script_path=""
remote_members_path=""
remote_script_installed=0
remote_members_installed=0

usage() {
    cat <<'EOF'
Usage: export-beluga-data-adb.sh --adb-serial SERIAL --archive FILE [options]

Create a serial-bound Beluga data archive through root ADB. The selected
`--adb-serial` row must appear exactly once and be in `device` state; unrelated
connected devices are ignored. The command also rejects non-Beluga products,
non-root ADB and missing remote tools, and is a dry-run unless --execute is
supplied.

During an executed export, only writer services that were active are stopped
and they are restarted on every exit path. The archive includes only policy
roots and records numeric UID/GID, mode, size, file hash and symlink target.

Options:
  --adb-serial SERIAL  Exact selected ADB serial; unrelated devices are allowed
  --archive FILE       New archive path; FILE and FILE.sha256 must not exist
  --policy FILE        Data-path policy JSON
  --execute            Quiesce and export
  -h, --help           Show this help
EOF
}

fatal() {
    printf 'FATAL: %s\n' "$*" >&2
    exit 1
}

need_command() {
    command -v "$1" >/dev/null 2>&1 || fatal "required command is unavailable: $1"
}

safe_policy_path() {
    [[ -n "$1" && "$1" != /* && "$1" != *"//"* ]] || return 1
    [[ "$1" =~ ^[A-Za-z0-9._/+@-]+$ ]] || return 1
    [[ "/$1/" != *"/../"* && "/$1/" != *"/./"* ]] || return 1
}

safe_data_member_path() {
    [[ -n "$1" && "$1" != /* && "$1" != *"//"* &&
       "$1" != *$'\n'* && "$1" != *$'\r'* ]] || return 1
    [[ "$1" =~ ^[A-Za-z0-9._/+:@-]+$ ]] || return 1
    [[ "/$1/" != *"/../"* && "/$1/" != *"/./"* ]] || return 1
}

adb_device() {
    "$adb_bin" -s "$serial" "$@"
}

writer_remote()
{
    adb_device shell "$1"
}

# shellcheck source=beluga-writer-control.sh
source "$script_dir/beluga-writer-control.sh"

excluded_data_path() {
    local candidate=$1
    local root
    while IFS= read -r root; do
        if [[ "$candidate" == "$root" || "$candidate" == "$root/"* ]]; then
            return 0
        fi
    done < <(jq -r '.excluded_roots[]? // empty' "$policy")
    return 1
}

allowed_data_path() {
    local candidate=$1
    local root
    excluded_data_path "$candidate" && return 1
    while IFS= read -r root; do
        if [[ "$candidate" == "$root" || "$candidate" == "$root/"* ]]; then
            return 0
        fi
    done < <(jq -r '.allowed_roots[]' "$policy")
    return 1
}

restart_services() {
    restart_writer_services
}

cleanup_remote_temps() {
    local remote_paths=()
    if ((remote_script_installed)); then
        remote_paths+=("$remote_script_path")
    fi
    if ((remote_members_installed)); then
        remote_paths+=("$remote_members_path")
    fi
    if ((${#remote_paths[@]} > 0)); then
        adb_device shell rm -f "${remote_paths[@]}" >/dev/null 2>&1 || true
    fi
    remote_script_installed=0
    remote_members_installed=0
}

cleanup() {
    cleanup_remote_temps
    if ((${#unit_stopped[@]} > 0)); then
        restart_services || true
    fi
    if ((archive_verified == 0 && archive_created == 1)); then
        rm -f -- "$archive" "$archive.sha256"
    fi
    if [[ -n "$tmpdir" && -d "$tmpdir" ]]; then
        rm -rf -- "$tmpdir"
    fi
}
trap cleanup EXIT

parse_adb_devices() {
    local output row device state selected_count=0 selected_state=""
    output="$("$adb_bin" devices -l 2>/dev/null)" ||
        fatal "adb devices failed"
    mapfile -t adb_devices < <(awk '
        NR > 1 && NF >= 2 &&
        $2 ~ /^(device|offline|unauthorized|recovery|sideload|bootloader)$/ {
            print $1 "\t" $2
        }' <<<"$output")
    for row in "${adb_devices[@]}"; do
        IFS=$'\t' read -r device state <<<"$row"
        if [[ "$device" == "$serial" ]]; then
            selected_count=$((selected_count + 1))
            selected_state="$state"
        fi
    done
    ((selected_count == 1)) ||
        fatal "selected ADB serial '$serial' is missing or duplicated"
    [[ "$selected_state" == "device" ]] ||
        fatal "ADB device '$serial' is '$selected_state', expected 'device'"
}

parse_args() {
    while (($#)); do
        case "$1" in
            --adb-serial|--archive|--policy)
                (($# >= 2)) || fatal "$1 requires a value"
                case "$1" in
                    --adb-serial) serial=$2 ;;
                    --archive) archive=$2 ;;
                    --policy) policy=$2 ;;
                esac
                shift 2
                ;;
            --execute)
                execute=1
                shift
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
}

parse_args "$@"

[[ -n "$serial" ]] || fatal "--adb-serial is required"
[[ -n "$archive" ]] || fatal "--archive is required"
[[ "$serial" =~ ^[A-Za-z0-9._-]+$ ]] ||
    fatal "ADB serial contains unsafe characters"
[[ -f "$policy" ]] || fatal "policy file is missing: $policy"
[[ ! -e "$archive" && ! -e "$archive.sha256" ]] ||
    fatal "refusing to overwrite archive or checksum sidecar"

for command_name in awk date jq mktemp mv readlink sha256sum tar tr; do
    need_command "$command_name"
done
need_command "$adb_bin"
jq -e '.format == 1 and .product == "beluga" and
       (.allowed_roots | length > 0)' "$policy" >/dev/null 2>&1 ||
    fatal "invalid Beluga data policy: $policy"
policy="$(readlink -f -- "$policy")"
archive_parent="$(cd -- "$(dirname "$archive")" && pwd -P)"
archive="$archive_parent/$(basename "$archive")"

mapfile -t policy_roots < <(jq -r '.allowed_roots[]' "$policy")
mapfile -t policy_exclusions < <(jq -r '.excluded_roots[]? // empty' "$policy")
for path in "${policy_roots[@]}" "${policy_exclusions[@]}"; do
    safe_policy_path "$path" ||
        fatal "data policy contains an unsafe path: $path"
done

parse_adb_devices
remote_product="$(adb_device shell getprop ro.product.device | tr -d '\r\n')"
[[ "$remote_product" == "beluga" ]] ||
    fatal "ADB product '$remote_product' is not beluga"
remote_serial="$(adb_device shell getprop ro.serialno | tr -d '\r\n')"
[[ "$remote_serial" == "$serial" ]] ||
    fatal "ADB serial '$remote_serial' does not match '$serial'"
remote_uid="$(adb_device shell id -u | tr -d '\r\n')"
[[ "$remote_uid" == "0" ]] ||
    fatal "ADB shell is not root"
remote_tools="$(adb_device shell \
    'for c in awk bash busctl chmod date find readlink rm sha256sum stat sync systemctl tar; do command -v "$c" >/dev/null || exit 1; done; echo ok' |
    tr -d '\r\n')"
[[ "$remote_tools" == "ok" ]] ||
    fatal "ADB target lacks export tools"

detect_writer_states

root_probe='for p do
    if [ -e "/$p" ] || [ -L "/$p" ]; then printf "%s\n" "$p"; fi
done'
mapfile -t existing_roots < <(adb_device exec-out sh -c "$root_probe" sh \
    "${policy_roots[@]}")
((${#existing_roots[@]} > 0)) ||
    fatal "none of the policy roots exist on the target"
adb_device shell 'test -d /dev/shm && test -w /dev/shm' ||
    fatal "/dev/shm is not writable on the target"

printf 'ADB export preflight passed for Beluga %s\n' "$serial"
print_writer_states

if ((execute == 0)); then
    printf 'DRY RUN: no writer was stopped and no archive was created.\n'
    exit 0
fi

adb_device shell sync
stop_writer_services
adb_device shell sync
assert_writers_quiesced

tmpdir="$(mktemp -d)"
remote_tag="bolide-export-$(basename "$tmpdir")-$$"
remote_script_path="/dev/shm/$remote_tag-manifest.bash"
remote_members_path="/dev/shm/$remote_tag-members.list"
remote_script="$tmpdir/remote-manifest.bash"
{
    printf 'set -Eeuo pipefail\n'
    printf 'serial=%q\n' "$serial"
    printf 'roots=('
    for root in "${existing_roots[@]}"; do
        printf ' %q' "$root"
    done
    printf ' )\n'
    printf 'exclusions=('
    for root in "${policy_exclusions[@]}"; do
        printf ' %q' "$root"
    done
    printf ' )\n'
    cat <<'REMOTE'
is_excluded() {
    local candidate=$1 excluded
    for excluded in "${exclusions[@]}"; do
        [[ "$candidate" == "$excluded" || "$candidate" == "$excluded/"* ]] &&
            return 0
    done
    return 1
}

printf '# bolide-beluga-data-v1\n'
printf 'PRODUCT\tbeluga\n'
printf 'SERIAL\t%s\n' "$serial"
printf 'CREATED_UTC\t%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"

for root in "${roots[@]}"; do
    absolute="/$root"
    while IFS= read -r -d '' item; do
        relative="${item#/}"
        is_excluded "$relative" && continue

        mode_raw="$(stat -c '%a' -- "$item")"
        printf -v mode '%04o' "$((8#$mode_raw))"
        uid="$(stat -c '%u' -- "$item")"
        gid="$(stat -c '%g' -- "$item")"
        if [[ -L "$item" ]]; then
            kind=symlink
            size=0
            hash=-
            link="$(readlink -- "$item")"
        elif [[ -d "$item" ]]; then
            kind=dir
            size=0
            hash=-
            link=
        elif [[ -f "$item" ]]; then
            kind=file
            size="$(stat -c '%s' -- "$item")"
            hash="$(sha256sum -- "$item" | awk '{print $1}')"
            link=
        else
            printf 'unsupported exported file type: %s\n' "$relative" >&2
            exit 1
        fi
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$relative" "$kind" "$mode" "$uid" "$gid" "$size" "$hash" "$link"
    done < <(find "$absolute" -xdev -print0)
done
REMOTE
} >"$remote_script"

manifest="$tmpdir/BELUGA-DATA/manifest.tsv"
mkdir -p "$(dirname "$manifest")"
chmod 0600 "$remote_script"
adb_device push "$remote_script" "$remote_script_path" >/dev/null
remote_script_installed=1
adb_device shell chmod 0600 "$remote_script_path"
adb_device exec-out bash "$remote_script_path" >"$manifest"

members="$tmpdir/members.list"
awk -F '\t' 'NR > 1 && $1 !~ /^(PRODUCT|SERIAL|CREATED_UTC)$/ &&
             $1 != "" { print $1 }' "$manifest" >"$members"
[[ -s "$members" ]] || fatal "remote manifest contains no data entries"
while IFS= read -r path; do
    safe_data_member_path "$path" ||
        fatal "remote manifest contains an unsafe path: $path"
    allowed_data_path "$path" ||
        fatal "remote manifest path is outside the policy: $path"
done <"$members"
chmod 0600 "$members"
adb_device push "$members" "$remote_members_path" >/dev/null
remote_members_installed=1
adb_device shell chmod 0600 "$remote_members_path"

assert_writers_quiesced
data_tar="$tmpdir/data.tar"
adb_device exec-out tar --numeric-owner --no-recursion \
    -C / -cf - -T "$remote_members_path" >"$data_tar"
assert_writers_quiesced
cleanup_remote_temps

archive_tmp="$tmpdir/archive.tar"
tar --format=posix -C "$tmpdir" -cf "$archive_tmp" \
    BELUGA-DATA/manifest.tsv
tar --concatenate -f "$archive_tmp" "$data_tar"

mv "$archive_tmp" "$archive"
archive_created=1
archive_hash="$(sha256sum "$archive" | awk '{print $1}')"
printf '%s  %s\n' "$archive_hash" "$(basename "$archive")" \
    >"$archive.sha256"
chmod 0600 "$archive" "$archive.sha256"

"$script_dir/verify-beluga-data-archive.sh" \
    --archive "$archive" --serial "$serial"
archive_verified=1

restart_services ||
    fatal "export completed, but one or more stopped writers did not restart"
printf 'ADB export completed and was verified.\n'
