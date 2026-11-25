#!/usr/bin/env bash
set -Eeuo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
archive=""
serial=""
policy="$script_dir/beluga-data-policy.json"
quiet=0
tmpdir=""

usage() {
    cat <<'EOF'
Usage: verify-beluga-data-archive.sh --archive FILE --serial SERIAL [options]

Verify a serial-bound, uncompressed Beluga user-data tar archive and its
adjacent FILE.sha256 sidecar. The archive must contain:

  BELUGA-DATA/manifest.tsv
  root-relative persistent paths listed in the manifest

Options:
  --archive FILE   User-data archive
  --serial SERIAL  Expected Beluga serial
  --policy FILE    Data-path policy JSON
  --quiet          Suppress the success summary
  -h, --help       Show this help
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

safe_name() {
    [[ -n "$1" && "$1" != /* && "$1" != *$'\n'* && "$1" != *$'\r'* ]] || return 1
    [[ "$1" != *"//"* ]] || return 1
    [[ "$1" =~ ^[A-Za-z0-9._/+:@-]+$ ]] || return 1
    [[ "/$1/" != *"/../"* && "/$1/" != *"/./"* ]] || return 1
}

safe_policy_path() {
    [[ -n "$1" && "$1" != /* && "$1" != *"//"* ]] || return 1
    [[ "$1" =~ ^[A-Za-z0-9._/+@-]+$ ]] || return 1
    [[ "/$1/" != *"/../"* && "/$1/" != *"/./"* ]] || return 1
}

safe_link_target() {
    [[ -n "$1" && "$1" != /* && "$1" != *"//"* &&
       "$1" != *$'\n'* && "$1" != *$'\r'* ]] || return 1
    [[ "$1" =~ ^[A-Za-z0-9._/+:@-]+$ ]] || return 1
    [[ "/$1/" != *"/../"* && "/$1/" != *"/./"* ]] || return 1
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

permission_octal() {
    local permissions=$1
    local value=0 c
    [[ "${#permissions}" -eq 10 ]] || return 1
    [[ "${permissions:0:1}" =~ ^[-dl]$ ]] || return 1

    [[ "${permissions:1:1}" == "r" ]] && value=$((value + 0400))
    [[ "${permissions:2:1}" == "w" ]] && value=$((value + 0200))
    c="${permissions:3:1}"
    if [[ "$c" == "x" || "$c" == "s" ]]; then
        value=$((value + 0100))
    fi
    [[ "$c" == "s" || "$c" == "S" ]] && value=$((value + 04000))

    [[ "${permissions:4:1}" == "r" ]] && value=$((value + 0040))
    [[ "${permissions:5:1}" == "w" ]] && value=$((value + 0020))
    c="${permissions:6:1}"
    if [[ "$c" == "x" || "$c" == "s" ]]; then
        value=$((value + 0010))
    fi
    [[ "$c" == "s" || "$c" == "S" ]] && value=$((value + 02000))

    [[ "${permissions:7:1}" == "r" ]] && value=$((value + 0004))
    [[ "${permissions:8:1}" == "w" ]] && value=$((value + 0002))
    c="${permissions:9:1}"
    if [[ "$c" == "x" || "$c" == "t" ]]; then
        value=$((value + 0001))
    fi
    [[ "$c" == "t" || "$c" == "T" ]] && value=$((value + 01000))

    printf '%04o' "$value"
}

normalize_member() {
    local member=$1
    while [[ "$member" == */ && "$member" != "/" ]]; do
        member="${member%/}"
    done
    printf '%s' "$member"
}

verify_sidecar() {
    local sidecar="$archive.sha256"
    local line expected actual listed_name expected_name
    [[ -f "$sidecar" && ! -L "$sidecar" ]] ||
        fatal "archive checksum sidecar is missing: $sidecar"
    mapfile -t checksum_lines <"$sidecar"
    ((${#checksum_lines[@]} == 1)) ||
        fatal "checksum sidecar must contain exactly one line"
    line="${checksum_lines[0]}"
    [[ "$line" =~ ^([[:xdigit:]]{64})[[:space:]]+([^[:space:]]+)$ ]] ||
        fatal "checksum sidecar has an invalid sha256sum format"
    expected="${BASH_REMATCH[1],,}"
    listed_name="${BASH_REMATCH[2]}"
    listed_name="${listed_name#\*}"
    listed_name="${listed_name#./}"
    expected_name="$(basename "$archive")"
    [[ "$listed_name" == "$expected_name" ]] ||
        fatal "checksum sidecar names '$listed_name', expected '$expected_name'"
    actual="$(sha256sum "$archive" | awk '{print $1}')"
    [[ "$actual" == "$expected" ]] ||
        fatal "archive checksum mismatch: $actual != $expected"
}

parse_args() {
    while (($#)); do
        case "$1" in
            --archive|--serial|--policy)
                (($# >= 2)) || fatal "$1 requires a value"
                case "$1" in
                    --archive) archive=$2 ;;
                    --serial) serial=$2 ;;
                    --policy) policy=$2 ;;
                esac
                shift 2
                ;;
            --quiet)
                quiet=1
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
[[ -n "$serial" ]] || fatal "--serial is required"
[[ "$serial" =~ ^[A-Za-z0-9._-]+$ ]] || fatal "serial contains unsafe characters"
[[ -f "$archive" && ! -L "$archive" ]] ||
    fatal "archive must be a regular, non-symlink file"
[[ -f "$policy" ]] || fatal "policy file is missing: $policy"

for command_name in awk dd dirname grep jq mktemp realpath sha256sum \
    sort stat tar uniq; do
    need_command "$command_name"
done
jq -e '.format == 1 and .product == "beluga" and
       (.allowed_roots | length > 0)' "$policy" >/dev/null 2>&1 ||
    fatal "invalid Beluga data policy: $policy"

archive="$(realpath "$archive")"
policy="$(realpath "$policy")"
while IFS= read -r policy_path; do
    safe_policy_path "$policy_path" ||
        fatal "data policy contains an unsafe path: $policy_path"
done < <(jq -r '.allowed_roots[], .excluded_roots[]? // empty' "$policy")
tmpdir="$(mktemp -d)"

verify_sidecar
tar_magic="$(dd if="$archive" bs=1 skip=257 count=5 status=none 2>/dev/null || true)"
[[ "$tar_magic" == "ustar" ]] ||
    fatal "archive must be an uncompressed POSIX/GNU tar file"

if ! tar -tf "$archive" >"$tmpdir/members" 2>"$tmpdir/tar-error"; then
    cat "$tmpdir/tar-error" >&2
    fatal "archive is not a readable tar file"
fi
[[ -s "$tmpdir/members" ]] || fatal "archive is empty"

declare -A actual_member=()
declare -A expected_member=()
member_count=0
while IFS= read -r member; do
    [[ -n "$member" ]] || fatal "archive contains an empty member name"
    safe_name "$member" || fatal "archive contains an unsafe member: $member"
    normalized="$(normalize_member "$member")"
    if [[ -n "${actual_member[$normalized]:-}" ]]; then
        fatal "archive contains a duplicate member: $normalized"
    fi
    actual_member["$normalized"]="$member"
    member_count=$((member_count + 1))
done <"$tmpdir/members"

manifest_member="BELUGA-DATA/manifest.tsv"
manifest_archive_member="${actual_member[$manifest_member]:-}"
[[ -n "$manifest_archive_member" ]] ||
    fatal "archive does not contain $manifest_member"
mapfile -t manifest_tar_lines < <(tar --no-recursion --numeric-owner \
    -tvf "$archive" -- "$manifest_archive_member")
((${#manifest_tar_lines[@]} == 1)) ||
    fatal "archive manifest tar metadata is ambiguous"
[[ "${manifest_tar_lines[0]:0:1}" == "-" ]] ||
    fatal "archive manifest is not a regular file"
if ! tar -xOf "$archive" "$manifest_archive_member" \
    >"$tmpdir/manifest.tsv" 2>/dev/null; then
    fatal "archive manifest cannot be read"
fi

header_seen=0
product_seen=0
serial_seen=0
created_seen=0
entry_count=0
declare -A expected_mode=()
declare -A expected_uid=()
declare -A expected_gid=()
declare -A expected_size=()
declare -A expected_hash=()
declare -A expected_type=()
declare -A expected_link=()

while IFS=$'\t' read -r path type mode uid gid size hash link extra; do
    if ((header_seen == 0)); then
        [[ "$path" == "# bolide-beluga-data-v1" && -z "$type" ]] ||
            fatal "manifest format header is missing"
        header_seen=1
        continue
    fi
    case "$path" in
        PRODUCT)
            ((product_seen == 0)) || fatal "manifest repeats PRODUCT"
            [[ "$type" == "$(jq -er '.product' "$policy")" ]] ||
                fatal "manifest product is not Beluga"
            product_seen=1
            continue
            ;;
        SERIAL)
            ((serial_seen == 0)) || fatal "manifest repeats SERIAL"
            [[ "$type" == "$serial" ]] ||
                fatal "manifest serial '$type' does not match '$serial'"
            serial_seen=1
            continue
            ;;
        CREATED_UTC)
            ((created_seen == 0)) || fatal "manifest repeats CREATED_UTC"
            [[ "$type" =~ ^20[0-9]{2}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] ||
                fatal "manifest CREATED_UTC is invalid"
            created_seen=1
            continue
            ;;
        ""|\#*)
            continue
            ;;
    esac

    [[ -z "$extra" ]] || fatal "manifest row has too many fields: $path"
    safe_name "$path" || fatal "manifest contains an unsafe path: $path"
    allowed_data_path "$path" ||
        fatal "manifest path is outside the allowed restore roots: $path"
    [[ -z "${expected_member[$path]:-}" ]] ||
        fatal "manifest repeats path: $path"
    [[ -n "${actual_member[$path]:-}" ]] ||
        fatal "manifest path is absent from archive: $path"
    [[ "$type" == "file" || "$type" == "dir" || "$type" == "symlink" ]] ||
        fatal "manifest has unsupported type '$type' for $path"
    [[ "$mode" =~ ^[0-7]{3,4}$ ]] ||
        fatal "manifest has invalid mode '$mode' for $path"
    mode_number=$((8#$mode))
    ((mode_number <= 07777)) || fatal "manifest mode is out of range for $path"
    printf -v mode_normalized '%04o' "$mode_number"
    [[ "$uid" =~ ^[0-9]+$ && "$gid" =~ ^[0-9]+$ ]] ||
        fatal "manifest has non-numeric ownership for $path"
    [[ "$size" =~ ^[0-9]+$ ]] ||
        fatal "manifest has invalid size for $path"

    case "$type" in
        file)
            [[ "$hash" =~ ^[0-9a-f]{64}$ ]] ||
                fatal "manifest has invalid file hash for $path"
            [[ -z "$link" ]] ||
                fatal "file row has a link target: $path"
            ;;
        dir)
            [[ "$hash" == "-" && "$link" == "" ]] ||
                fatal "directory row has file metadata: $path"
            [[ "$size" == "0" ]] ||
                fatal "directory row has nonzero size: $path"
            ;;
        symlink)
            [[ "$hash" == "-" ]] ||
                fatal "symlink row has a content hash: $path"
            [[ "$size" == "0" ]] ||
                fatal "symlink row has nonzero size: $path"
            safe_link_target "$link" ||
                fatal "manifest has an unsafe symlink target for $path"
            resolved_link="$(realpath -m -- "/$(dirname "$path")/$link")"
            resolved_link="${resolved_link#/}"
            allowed_data_path "$resolved_link" ||
                fatal "symlink resolves outside allowed roots: $path -> $link"
            ;;
    esac

    expected_member["$path"]=1
    expected_type["$path"]="$type"
    expected_mode["$path"]="$mode_normalized"
    expected_uid["$path"]="$uid"
    expected_gid["$path"]="$gid"
    expected_size["$path"]="$size"
    expected_hash["$path"]="$hash"
    expected_link["$path"]="$link"
    entry_count=$((entry_count + 1))
done <"$tmpdir/manifest.tsv"

((header_seen == 1 && product_seen == 1 && serial_seen == 1 && created_seen == 1)) ||
    fatal "manifest metadata is incomplete"
((entry_count > 0)) || fatal "manifest contains no data entries"

for normalized in "${!actual_member[@]}"; do
    case "$normalized" in
        BELUGA-DATA|BELUGA-DATA/manifest.tsv)
            ;;
        *)
            [[ -n "${expected_member[$normalized]:-}" ]] ||
                fatal "archive contains an unlisted member: $normalized"
            ;;
    esac
done

for path in "${!expected_member[@]}"; do
    tar_member="${actual_member[$path]:-}"
    mapfile -t tar_lines < <(tar --no-recursion --numeric-owner \
        -tvf "$archive" -- "$tar_member")
    ((${#tar_lines[@]} == 1)) ||
        fatal "tar metadata is ambiguous for: $path"
    tar_line="${tar_lines[0]}"
    read -r permissions owner tar_size _ <<<"$tar_line"
    actual_mode="$(permission_octal "$permissions")" ||
        fatal "tar metadata has an invalid mode for: $path"
    actual_type=""
    case "${permissions:0:1}" in
        -) actual_type="file" ;;
        d) actual_type="dir" ;;
        l) actual_type="symlink" ;;
        *) fatal "tar member has unsupported type for: $path" ;;
    esac
    [[ "$actual_type" == "${expected_type[$path]}" ]] ||
        fatal "tar type mismatch for $path"
    [[ "$actual_mode" == "${expected_mode[$path]}" ]] ||
        fatal "tar mode mismatch for $path"
    [[ "$owner" == "${expected_uid[$path]}/${expected_gid[$path]}" ]] ||
        fatal "tar ownership mismatch for $path"
    [[ "$tar_size" == "${expected_size[$path]}" ]] ||
        fatal "tar size mismatch for $path"

    case "$actual_type" in
        file)
            actual_hash="$(tar -xOf "$archive" -- "$tar_member" | sha256sum | awk '{print $1}')"
            [[ "$actual_hash" == "${expected_hash[$path]}" ]] ||
                fatal "file checksum mismatch for $path"
            ;;
        symlink)
            actual_link="${tar_line##* -> }"
            [[ "$actual_link" == "${expected_link[$path]}" ]] ||
                fatal "symlink target mismatch for $path"
            ;;
    esac
done

if ((quiet == 0)); then
    archive_hash="$(sha256sum "$archive" | awk '{print $1}')"
    printf 'Verified Beluga data archive: %s\n' "$archive"
    printf '  serial: %s\n' "$serial"
    printf '  entries: %s\n' "$entry_count"
    printf '  sha256: %s\n' "$archive_hash"
fi
