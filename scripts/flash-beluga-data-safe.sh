#!/usr/bin/env bash
set -Eeuo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
asteroid_dir="$(cd -- "$script_dir/.." && pwd)"
deploy_dir="$asteroid_dir/build/tmp/deploy/images/beluga"

serial=""
archive=""
rootfs="$deploy_dir/asteroid-image-beluga.rootfs-current.ext4"
boot="$deploy_dir/zImage-dtb-beluga.fastboot"
initramfs=""
kernel_config=""
source_fence=""
deploy_dir_arg=""
execute=0
intermediate=0
fastboot_bin="${FASTBOOT_BIN:-fastboot}"
fastboot_preflight_timeout_seconds="${FASTBOOT_PREFLIGHT_TIMEOUT_SECONDS:-15}"

usage() {
    cat <<'EOF'
Usage: flash-beluga-data-safe.sh --serial SERIAL --archive FILE [options]

Beluga deployment. By default the helper is qualification-gated. With
--intermediate it uses the intermediate artifact policy. In both modes it:
  - verifies the rootfs/boot/initramfs pair;
  - verifies a serial-bound data archive and its FILE.sha256 sidecar;
  - checks fastboot product, unlocked state, serial and partition fit;
  - flashes only userdata and boot.

The command is a dry-run unless --execute is supplied. It never erases,
formats, writes bootloader/system/vendor/recovery/persist/cache, or reboots.

Options:
  --serial SERIAL       Exact fastboot serial and archive serial
  --archive FILE        Verified user-data archive plus FILE.sha256
  --rootfs FILE         Root filesystem ext4 image
  --boot FILE           Android boot image
  --initramfs FILE      Deployed initramfs matching the boot image
  --kernel-config FILE  Effective packaged kernel config
  --source-fence FILE   Paired deterministic source-fence manifest
  --deploy-dir DIR      Alternate DEPLOY_DIR_IMAGE holding the stable rootfs link;
                        forwarded to the artifact verifier (default: canonical)
  --intermediate        Use intermediate artifact policy instead of qualification
  --execute             Perform the two allowlisted fastboot flash commands
  -h, --help            Show this help
EOF
}

fatal() {
    printf 'FATAL: %s\n' "$*" >&2
    exit 1
}

need_command() {
    command -v "$1" >/dev/null 2>&1 || fatal "required command is unavailable: $1"
}

fastboot_getvar() {
    local name=$1
    local output value rc
    if output="$(
        timeout --signal=TERM --kill-after=5 \
            "${fastboot_preflight_timeout_seconds}s" \
            "$fastboot_bin" -s "$serial" getvar "$name" 2>&1
    )"; then
        rc=0
    else
        rc=$?
        if ((rc == 124 || rc == 137)); then
            printf '%s\n' "$output" >&2
            fatal "fastboot getvar $name timed out after ${fastboot_preflight_timeout_seconds}s"
        fi
        printf '%s\n' "$output" >&2
        fatal "fastboot getvar $name failed"
    fi
    value="$(
        sed -nE "s/^.*${name}:[[:space:]]*//p" <<<"$output" |
            tail -n 1 |
            tr -d '\r' |
            sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//'
    )"
    [[ -n "$value" ]] || fatal "fastboot did not return '$name'"
    printf '%s' "$value"
}

parse_size() {
    local value
    value="$(sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//' <<<"$1")"
    [[ -n "$value" ]] || fatal "partition size is empty"
    case "$value" in
        0x*|0X*)
            value="${value#0x}"
            value="${value#0X}"
            [[ -n "$value" && "$value" =~ ^[0-9A-Fa-f]+$ ]] ||
                fatal "invalid hexadecimal partition size"
            printf '%d' "$((16#$value))"
            ;;
        [0-9]*)
            [[ "$value" =~ ^[0-9]+$ ]] || fatal "invalid decimal partition size"
            printf '%d' "$((10#$value))"
            ;;
        *)
            fatal "partition size is not numeric: $value"
            ;;
    esac
}

assert_hash_unchanged() {
    local label=$1
    local path=$2
    local before=$3
    local after
    after="$(sha256sum "$path" | awk '{print $1}')"
    [[ "$after" == "$before" ]] ||
        fatal "$label changed after preflight; refusing to flash"
}

parse_args() {
    while (($#)); do
        case "$1" in
            --serial|--archive|--rootfs|--boot|--initramfs|--kernel-config|--source-fence|--deploy-dir)
                (($# >= 2)) || fatal "$1 requires a value"
                case "$1" in
                    --serial) serial=$2 ;;
                    --archive) archive=$2 ;;
                    --rootfs) rootfs=$2 ;;
                    --boot) boot=$2 ;;
                    --initramfs) initramfs=$2 ;;
                    --kernel-config) kernel_config=$2 ;;
                    --source-fence) source_fence=$2 ;;
                    --deploy-dir) deploy_dir_arg=$2 ;;
                esac
                shift 2
                ;;
            --execute)
                execute=1
                shift
                ;;
            --intermediate)
                intermediate=1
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

[[ -n "$serial" ]] || fatal "--serial is required"
[[ -n "$archive" ]] || fatal "--archive is required"
[[ -n "$source_fence" ]] || fatal "--source-fence is required"
[[ "$serial" =~ ^[A-Za-z0-9._-]+$ ]] ||
    fatal "serial contains unsafe characters"

need_command "$fastboot_bin"
for command_name in awk readlink sed sha256sum stat tail tr; do
    need_command "$command_name"
done
need_command timeout
[[ "$fastboot_preflight_timeout_seconds" =~ ^[1-9][0-9]*$ ]] ||
    fatal "FASTBOOT_PREFLIGHT_TIMEOUT_SECONDS must be positive"

[[ -f "$archive" && ! -L "$archive" ]] ||
    fatal "archive must be a regular, non-symlink file"
[[ -f "$source_fence" && ! -L "$source_fence" ]] ||
    fatal "source fence must be a regular, non-symlink file"
[[ -f "$rootfs" && ! -L "$rootfs" ]] ||
    fatal "rootfs must be a regular, non-symlink file"
rootfs="$(readlink -f -- "$rootfs")"
boot_dir="$(cd -- "$(dirname "$boot")" && pwd -P)"
boot="$boot_dir/$(basename "$boot")"
archive="$(readlink -f -- "$archive")"
[[ -f "$boot" ]] || fatal "boot image is missing"
[[ -f "$archive" && ! -L "$archive" ]] ||
    fatal "archive must be a regular, non-symlink file"

verifier_args=(
    --rootfs "$rootfs"
    --boot "$boot"
)
if ((intermediate == 0)); then
    verifier_args+=(--qualification)
fi
if [[ -n "$initramfs" ]]; then
    verifier_args+=(--initramfs "$initramfs")
fi
if [[ -n "$kernel_config" ]]; then
    verifier_args+=(--kernel-config "$kernel_config")
fi
if [[ -n "$deploy_dir_arg" ]]; then
    [[ -d "$deploy_dir_arg" ]] || fatal "deploy directory is missing: $deploy_dir_arg"
    verifier_args+=(--deploy-dir "$(cd -- "$deploy_dir_arg" && pwd -P)")
fi
verifier_args+=(--source-fence "$source_fence")

rootfs_hash="$(sha256sum "$rootfs" | awk '{print $1}')"
boot_hash="$(sha256sum "$boot" | awk '{print $1}')"
archive_hash="$(sha256sum "$archive" | awk '{print $1}')"
archive_sidecar_hash="$(sha256sum "$archive.sha256" | awk '{print $1}')"
source_fence_hash="$(sha256sum "$source_fence" | awk '{print $1}')"
source_fence_sidecar_hash="$(sha256sum "$source_fence.sha256" | awk '{print $1}')"

"$script_dir/verify-beluga-artifacts.sh" "${verifier_args[@]}"
"$script_dir/verify-beluga-data-archive.sh" \
    --archive "$archive" --serial "$serial"
assert_hash_unchanged "rootfs" "$rootfs" "$rootfs_hash"
assert_hash_unchanged "boot image" "$boot" "$boot_hash"
assert_hash_unchanged "data archive" "$archive" "$archive_hash"
assert_hash_unchanged "data archive checksum" "$archive.sha256" \
    "$archive_sidecar_hash"
assert_hash_unchanged "source fence" "$source_fence" "$source_fence_hash"
assert_hash_unchanged "source fence checksum" "$source_fence.sha256" \
    "$source_fence_sidecar_hash"

product="$(fastboot_getvar product)"
[[ "$product" == "beluga" ]] ||
    fatal "fastboot product '$product' is not beluga"
reported_serial="$(fastboot_getvar serialno)"
[[ "$reported_serial" == "$serial" ]] ||
    fatal "fastboot serial '$reported_serial' does not match '$serial'"
unlocked="$(fastboot_getvar unlocked)"
[[ "$unlocked" == "yes" ]] ||
    fatal "bootloader unlocked state '$unlocked' is not 'yes'"

boot_partition="$(parse_size "$(fastboot_getvar partition-size:boot)")"
userdata_partition="$(parse_size "$(fastboot_getvar partition-size:userdata)")"
boot_size="$(stat -Lc '%s' "$boot")"
rootfs_size="$(stat -Lc '%s' "$rootfs")"
((boot_size > 0 && boot_size <= boot_partition)) ||
    fatal "boot image does not fit partition: $boot_size > $boot_partition"
((rootfs_size > 0 && rootfs_size <= userdata_partition)) ||
    fatal "rootfs does not fit userdata: $rootfs_size > $userdata_partition"

printf 'Fastboot preflight passed for Beluga %s\n' "$serial"
printf '  boot      %d / %d bytes\n' "$boot_size" "$boot_partition"
printf '  userdata  %d / %d bytes\n' "$rootfs_size" "$userdata_partition"
printf '  archive   %s\n' "$archive_hash"

if ((execute == 0)); then
    printf 'DRY RUN: allowed commands would be:\n'
    printf '  %q -s %q flash userdata %q\n' "$fastboot_bin" "$serial" "$rootfs"
    printf '  %q -s %q flash boot %q\n' "$fastboot_bin" "$serial" "$boot"
    exit 0
fi

assert_hash_unchanged "rootfs" "$rootfs" "$rootfs_hash"
assert_hash_unchanged "boot image" "$boot" "$boot_hash"
assert_hash_unchanged "data archive" "$archive" "$archive_hash"
assert_hash_unchanged "data archive checksum" "$archive.sha256" \
    "$archive_sidecar_hash"
assert_hash_unchanged "source fence" "$source_fence" "$source_fence_hash"
assert_hash_unchanged "source fence checksum" "$source_fence.sha256" \
    "$source_fence_sidecar_hash"
[[ "$(fastboot_getvar serialno)" == "$serial" ]] ||
    fatal "selected fastboot serial changed immediately before flash"
[[ "$(fastboot_getvar product)" == "beluga" ]] ||
    fatal "selected fastboot product changed immediately before flash"
[[ "$(fastboot_getvar unlocked)" == "yes" ]] ||
    fatal "bootloader lock state changed immediately before flash"

"$fastboot_bin" -s "$serial" flash userdata "$rootfs"
"$fastboot_bin" -s "$serial" flash boot "$boot"

printf 'Flashed only userdata and boot for Beluga %s.\n' "$serial"
printf 'The device was not rebooted. Restore verified data only after boot checks.\n'
