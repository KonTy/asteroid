#!/usr/bin/env bash
set -Eeuo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
archive=""
serial=""
host=""
port=22
port_was_set=0
transport=""
adb_serial=""
execute=0
stop_writers=0
tmpdir=""
ssh_bin="${SSH_BIN:-ssh}"
adb_bin="${ADB_BIN:-adb}"

usage() {
    cat <<'EOF'
Usage:
  restore-beluga-data.sh --transport ssh --serial SERIAL --host root@HOST \
    --archive FILE [options]
  restore-beluga-data.sh --transport adb --adb-serial SERIAL \
    --archive FILE [options]

Validate and stream a Beluga user-data archive back to the watch, then verify
the restored numeric ownership, mode, size, hash and symlink target.

The command is a dry-run unless --execute is supplied. A booted watch must be
root-reachable over the selected transport. Add --stop-writers to quiesce
active timed, user, powerd and journal writers; without it, any active writer
is rejected. Only originally active units are restarted.

Options:
  --transport ssh|adb  Explicit restore transport
  --archive FILE       Verified data archive
  --serial SERIAL      Archive serial; required for SSH
  --host root@HOST     SSH destination
  --port PORT          SSH port (default: 22)
  --adb-serial SERIAL  Exact selected ADB serial; unrelated devices are allowed
  --stop-writers       Stop/restart originally active writer services
  --execute            Perform the restore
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

restart_services() {
    restart_writer_services
}

cleanup() {
    if ((${#unit_stopped[@]} > 0)); then
        restart_services || true
    fi
    if [[ -n "$tmpdir" && -d "$tmpdir" ]]; then
        rm -rf -- "$tmpdir"
    fi
}
trap cleanup EXIT

remote() {
    if [[ "$transport" == "ssh" ]]; then
        "$ssh_bin" "${ssh_args[@]}" "$host" "$1"
    else
        "$adb_bin" -s "$adb_serial" shell "$1"
    fi
}

writer_remote()
{
    remote "$1"
}

# shellcheck source=beluga-writer-control.sh
source "$script_dir/beluga-writer-control.sh"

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
        if [[ "$device" == "$adb_serial" ]]; then
            selected_count=$((selected_count + 1))
            selected_state="$state"
        fi
    done
    ((selected_count == 1)) ||
        fatal "selected ADB serial '$adb_serial' is missing or duplicated"
    [[ "$selected_state" == "device" ]] ||
        fatal "ADB device '$adb_serial' is '$selected_state', expected 'device'"
}

parse_args() {
    while (($#)); do
        case "$1" in
            --archive|--serial|--host|--port|--transport|--adb-serial)
                (($# >= 2)) || fatal "$1 requires a value"
                case "$1" in
                    --archive) archive=$2 ;;
                    --serial) serial=$2 ;;
                    --host) host=$2 ;;
                    --port) port=$2; port_was_set=1 ;;
                    --transport) transport=$2 ;;
                    --adb-serial) adb_serial=$2 ;;
                esac
                shift 2
                ;;
            --stop-writers)
                stop_writers=1
                shift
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

[[ -n "$archive" ]] || fatal "--archive is required"
if [[ -z "$transport" ]]; then
    if [[ -n "$host" && -z "$adb_serial" ]]; then
        transport=ssh
    elif [[ -n "$adb_serial" && -z "$host" ]]; then
        transport=adb
    else
        fatal "select exactly one transport with --transport ssh or --transport adb"
    fi
fi

case "$transport" in
    ssh)
        [[ -n "$serial" ]] || fatal "--serial is required for SSH restore"
        [[ -n "$host" ]] || fatal "--host is required for SSH restore"
        [[ -z "$adb_serial" ]] ||
            fatal "--adb-serial cannot be combined with SSH restore"
        [[ "$host" =~ ^root@[A-Za-z0-9._:-]+$ ]] ||
            fatal "--host must be an explicit root@HOST destination"
        [[ "$port" =~ ^[0-9]+$ ]] && ((port >= 1 && port <= 65535)) ||
            fatal "--port is invalid"
        need_command "$ssh_bin"
        ssh_args=(-p "$port" -o BatchMode=yes -o ConnectTimeout=10)
        ;;
    adb)
        [[ -n "$adb_serial" ]] || fatal "--adb-serial is required for ADB restore"
        [[ -z "$host" ]] ||
            fatal "--host cannot be combined with ADB restore"
        ((port_was_set == 0)) ||
            fatal "--port cannot be combined with ADB restore"
        if [[ -n "$serial" && "$serial" != "$adb_serial" ]]; then
            fatal "--serial and --adb-serial do not match"
        fi
        serial="$adb_serial"
        need_command "$adb_bin"
        ;;
    *)
        fatal "--transport must be 'ssh' or 'adb'"
        ;;
esac

[[ "$serial" =~ ^[A-Za-z0-9._-]+$ ]] ||
    fatal "serial contains unsafe characters"
for command_name in cat mktemp readlink sha256sum tar tr; do
    need_command "$command_name"
done

[[ -f "$archive" && ! -L "$archive" ]] ||
    fatal "archive must be a regular, non-symlink file"
archive="$(readlink -f -- "$archive")"

"$script_dir/verify-beluga-data-archive.sh" \
    --archive "$archive" --serial "$serial"

if [[ "$transport" == "adb" ]]; then
    parse_adb_devices
fi

remote_product="$(remote 'getprop ro.product.device 2>/dev/null' | tr -d '\r\n')"
[[ "$remote_product" == "beluga" ]] ||
    fatal "$transport target product '$remote_product' is not beluga"
remote_serial="$(remote 'getprop ro.serialno 2>/dev/null' | tr -d '\r\n')"
[[ "$remote_serial" == "$serial" ]] ||
    fatal "$transport target serial '$remote_serial' does not match '$serial'"
remote_uid="$(remote 'id -u' | tr -d '\r\n')"
[[ "$remote_uid" == "0" ]] ||
    fatal "$transport destination is not root"
remote_tools="$(remote 'for c in awk bash busctl id sha256sum stat sync systemctl tar; do command -v "$c" >/dev/null || exit 1; done; echo ok' | tr -d '\r\n')"
[[ "$remote_tools" == "ok" ]] ||
    fatal "$transport target lacks restore/verification tools"

detect_writer_states
if ((writer_active_count > 0 && stop_writers == 0)); then
    fatal "writers are active; pass --stop-writers or quiesce them first"
fi

target_label="$host"
[[ "$transport" == "adb" ]] && target_label="$adb_serial (ADB)"
printf 'Restore preflight passed for Beluga %s at %s\n' "$serial" "$target_label"
print_writer_states
if ((execute == 0)); then
    printf 'DRY RUN: no data was changed; re-run with --execute to stream the archive.\n'
    exit 0
fi

if ((stop_writers)); then
    stop_writer_services
fi
remote sync
assert_writers_quiesced

if [[ "$transport" == "ssh" ]]; then
    cat "$archive" | remote \
        "set -eu; tar -xpf - -C / --numeric-owner \
--exclude=BELUGA-DATA --exclude=BELUGA-DATA/manifest.tsv; sync"
else
    cat "$archive" | "$adb_bin" -s "$adb_serial" exec-in \
        tar -xpf - -C / --numeric-owner \
        --exclude=BELUGA-DATA --exclude=BELUGA-DATA/manifest.tsv
    remote sync
fi
assert_writers_quiesced

tmpdir="$(mktemp -d)"
tar -xOf "$archive" BELUGA-DATA/manifest.tsv >"$tmpdir/manifest.tsv"

verify_remote='
set -eu
fail=0
first=1
while IFS="$(printf "\t")" read -r path kind mode uid gid size hash link extra; do
    if [ "$first" -eq 1 ]; then
        first=0
        [ "$path" = "# bolide-beluga-data-v1" ] || {
            echo "remote manifest header mismatch" >&2
            exit 1
        }
        continue
    fi
    case "$path" in
        PRODUCT|SERIAL|CREATED_UTC|"")
            continue
            ;;
    esac
    target="/$path"
    case "$kind" in
        file)
            [ -f "$target" ] && [ ! -L "$target" ] || {
                echo "missing file: $target" >&2
                fail=1
                continue
            }
            actual_hash="$(sha256sum "$target" | awk "{print \$1}")"
            [ "$actual_hash" = "$hash" ] || {
                echo "hash mismatch: $target" >&2
                fail=1
            }
            ;;
        dir)
            [ -d "$target" ] && [ ! -L "$target" ] || {
                echo "missing directory: $target" >&2
                fail=1
                continue
            }
            ;;
        symlink)
            [ -L "$target" ] || {
                echo "missing symlink: $target" >&2
                fail=1
                continue
            }
            [ "$(readlink "$target")" = "$link" ] || {
                echo "symlink mismatch: $target" >&2
                fail=1
            }
            ;;
        *)
            echo "unsupported manifest type: $kind" >&2
            fail=1
            continue
            ;;
    esac
    metadata="$(stat -c "%a %u %g %s" "$target")"
    actual_mode="${metadata%% *}"
    rest="${metadata#* }"
    actual_uid="${rest%% *}"
    rest="${rest#* }"
    actual_gid="${rest%% *}"
    actual_size="${rest#* }"
    expected_mode="$mode"
    while [ "${expected_mode#0}" != "$expected_mode" ]; do
        expected_mode="${expected_mode#0}"
    done
    [ -n "$expected_mode" ] || expected_mode=0
    if [ "$actual_mode" != "$expected_mode" ] ||
       [ "$actual_uid" != "$uid" ] ||
       [ "$actual_gid" != "$gid" ]; then
        echo "metadata mismatch: $target" >&2
        fail=1
    fi
    if [ "$kind" = "file" ] && [ "$actual_size" != "$size" ]; then
        echo "size mismatch: $target" >&2
        fail=1
    fi
done
exit "$fail"
'

if [[ "$transport" == "ssh" ]]; then
    remote "$verify_remote" <"$tmpdir/manifest.tsv"
else
    "$adb_bin" -s "$adb_serial" exec-in bash -c "$verify_remote" \
        <"$tmpdir/manifest.tsv"
fi

assert_writers_quiesced
restart_services ||
    fatal "restore verified, but one or more stopped writers did not restart"

printf 'Restore verified for Beluga %s.\n' "$serial"
