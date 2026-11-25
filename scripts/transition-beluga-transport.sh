#!/usr/bin/env bash
set -Eeuo pipefail

serial=""
target=""
execute=0
adb_bin="${ADB_BIN:-adb}"
fastboot_bin="${FASTBOOT_BIN:-fastboot}"
command_timeout_seconds="${BELUGA_TRANSPORT_COMMAND_TIMEOUT_SECONDS:-15}"
wait_timeout_seconds="${BELUGA_TRANSPORT_WAIT_SECONDS:-90}"

usage() {
    cat <<'EOF'
Usage:
  transition-beluga-transport.sh --serial 231aef53 --to-fastboot [--execute]
  transition-beluga-transport.sh --serial 231aef53 --to-android [--execute]

Move the one authorized Beluga between ADB and Fastboot transport. Every
identity check and transition is bounded and bound to the exact serial. The
command is a dry-run unless --execute is supplied.
EOF
}

fatal() {
    printf 'FATAL: %s\n' "$*" >&2
    exit 1
}

need_command() {
    command -v "$1" >/dev/null 2>&1 || fatal "required command is unavailable: $1"
}

bounded() {
    timeout --signal=TERM --kill-after=5 \
        "${command_timeout_seconds}s" "$@"
}

parse_fastboot_value() {
    local name=$1
    local output
    output="$(bounded "$fastboot_bin" -s "$serial" getvar "$name" 2>&1)" ||
        fatal "fastboot getvar $name failed or timed out"
    sed -nE "s/^.*${name}:[[:space:]]*//p" <<<"$output" |
        tail -n 1 |
        tr -d '\r' |
        sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//'
}

adb_state() {
    local output
    output="$(bounded "$adb_bin" devices -l 2>/dev/null)" ||
        fatal "adb devices failed or timed out"
    awk -v serial="$serial" '
        NR > 1 && $1 == serial &&
        $2 ~ /^(device|offline|unauthorized|recovery|sideload|bootloader)$/ {
            print $2
        }' <<<"$output"
}

verify_adb_identity() {
    local state product reported_serial
    state="$(adb_state)"
    [[ "$state" == "device" ]] ||
        fatal "ADB device '$serial' is '${state:-missing}', expected 'device'"
    product="$(bounded "$adb_bin" -s "$serial" shell \
        getprop ro.product.device | tr -d '\r\n')" ||
        fatal "ADB product query failed or timed out"
    [[ "$product" == "beluga" ]] ||
        fatal "ADB product '$product' is not beluga"
    reported_serial="$(bounded "$adb_bin" -s "$serial" shell \
        getprop ro.serialno | tr -d '\r\n')" ||
        fatal "ADB serial query failed or timed out"
    [[ "$reported_serial" == "$serial" ]] ||
        fatal "ADB serial '$reported_serial' does not match '$serial'"
}

fastboot_serial_present() {
    local output
    output="$(bounded "$fastboot_bin" devices 2>&1)" || return 1
    awk -v serial="$serial" '$1 == serial && $2 == "fastboot" { found=1 }
        END { exit !found }' <<<"$output"
}

verify_fastboot_identity() {
    local product reported_serial
    fastboot_serial_present ||
        fatal "Fastboot serial '$serial' is missing"
    product="$(parse_fastboot_value product)"
    [[ "$product" == "beluga" ]] ||
        fatal "Fastboot product '$product' is not beluga"
    reported_serial="$(parse_fastboot_value serialno)"
    [[ "$reported_serial" == "$serial" ]] ||
        fatal "Fastboot serial '$reported_serial' does not match '$serial'"
}

wait_for_fastboot() {
    local deadline=$((SECONDS + wait_timeout_seconds))
    while ((SECONDS < deadline)); do
        if fastboot_serial_present; then
            return 0
        fi
        sleep 1
    done
    fastboot_serial_present ||
        fatal "Fastboot serial '$serial' did not appear within ${wait_timeout_seconds}s"
}

wait_for_adb() {
    local deadline=$((SECONDS + wait_timeout_seconds))
    local state
    while ((SECONDS < deadline)); do
        state="$(adb_state 2>/dev/null || true)"
        if [[ "$state" == "device" ]]; then
            verify_adb_identity
            return 0
        fi
        sleep 1
    done
    fatal "ADB serial '$serial' did not return within ${wait_timeout_seconds}s"
}

parse_args() {
    while (($#)); do
        case "$1" in
            --serial)
                (($# >= 2)) || fatal "--serial requires a value"
                serial=$2
                shift 2
                ;;
            --to-fastboot)
                [[ -z "$target" ]] ||
                    fatal "exactly one destination may be selected"
                target=fastboot
                shift
                ;;
            --to-android)
                [[ -z "$target" ]] ||
                    fatal "exactly one destination may be selected"
                target=android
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

[[ -n "$serial" && "$serial" == "231aef53" ]] ||
    fatal "--serial must select authorized Beluga 231aef53"
[[ -n "$target" ]] || fatal "select --to-fastboot or --to-android"
[[ "$command_timeout_seconds" =~ ^[1-9][0-9]*$ &&
   "$wait_timeout_seconds" =~ ^[1-9][0-9]*$ ]] ||
    fatal "transport timeout values must be positive"

need_command awk
need_command sleep
need_command tail
need_command timeout
need_command tr
need_command "$adb_bin"
need_command "$fastboot_bin"

if [[ "$target" == "fastboot" ]]; then
    verify_adb_identity
    if ((execute == 0)); then
        printf 'DRY RUN: would run adb -s %q reboot bootloader and wait for the same Fastboot serial.\n' \
            "$serial"
        exit 0
    fi
    bounded "$adb_bin" -s "$serial" reboot bootloader ||
        fatal "ADB reboot to bootloader failed or timed out"
    wait_for_fastboot
    verify_fastboot_identity
    printf 'Beluga %s is in verified Fastboot mode.\n' "$serial"
else
    verify_fastboot_identity
    if ((execute == 0)); then
        printf 'DRY RUN: would run fastboot -s %q reboot and wait for the same ADB serial.\n' \
            "$serial"
        exit 0
    fi
    bounded "$fastboot_bin" -s "$serial" reboot ||
        fatal "Fastboot reboot failed or timed out"
    wait_for_adb
    printf 'Beluga %s returned to verified ADB mode.\n' "$serial"
fi
