#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source_root=""
archive=""
serial=""
policy="$script_dir/beluga-data-policy.json"
tmpdir=""
archive_tmp=""

usage() {
    cat <<'EOF'
Usage: create-beluga-data-archive.sh --source-root DIR --archive FILE --serial SERIAL

Create an uncompressed, serial-bound Beluga data archive from an already
exported and quiescent filesystem tree. DIR must contain root-relative paths,
for example:

  DIR/home/ceres/.config/...
  DIR/root/.config/bolide-powerd/...

The source tree's numeric ownership and modes are copied into the tar archive.
Run this command as root when the exported tree is owned by the watch's numeric
UID/GID. This tool never connects to a device.

Options:
  --source-root DIR  Staged root-relative export
  --archive FILE     Output archive; FILE must not already exist
  --serial SERIAL    Source Beluga serial
  --policy FILE      Data-path policy JSON
  -h, --help         Show this help
EOF
}

fatal() {
    printf 'FATAL: %s\n' "$*" >&2
    exit 1
}

cleanup() {
    if [[ -n "$archive_tmp" && -e "$archive_tmp" ]]; then
        rm -f -- "$archive_tmp"
    fi
    if [[ -n "$tmpdir" && -d "$tmpdir" ]]; then
        rm -rf -- "$tmpdir"
    fi
}
trap cleanup EXIT

need_command() {
    command -v "$1" >/dev/null 2>&1 || fatal "required command is unavailable: $1"
}

safe_relative_path() {
    [[ -n "$1" && "$1" != /* && "$1" != *"//"* &&
       "$1" != *$'\n'* && "$1" != *$'\r'* ]] || return 1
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

policy_ancestor_path() {
    local candidate=$1
    local root
    while IFS= read -r root; do
        if [[ "$root" == "$candidate/"* ]]; then
            return 0
        fi
    done < <(jq -r '.allowed_roots[]' "$policy")
    return 1
}

parse_args() {
    while (($#)); do
        case "$1" in
            --source-root|--archive|--serial|--policy)
                (($# >= 2)) || fatal "$1 requires a value"
                case "$1" in
                    --source-root) source_root=$2 ;;
                    --archive) archive=$2 ;;
                    --serial) serial=$2 ;;
                    --policy) policy=$2 ;;
                esac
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
}

parse_args "$@"

[[ -n "$source_root" ]] || fatal "--source-root is required"
[[ -n "$archive" ]] || fatal "--archive is required"
[[ -n "$serial" ]] || fatal "--serial is required"
[[ "$serial" =~ ^[A-Za-z0-9._-]+$ ]] ||
    fatal "serial contains unsafe characters"
[[ -d "$source_root" ]] || fatal "source root is not a directory"
[[ -f "$policy" ]] || fatal "policy file is missing: $policy"
[[ ! -e "$archive" && ! -e "$archive.sha256" ]] ||
    fatal "refusing to overwrite archive or checksum sidecar"

for command_name in awk date find jq mktemp mv mkdir readlink realpath \
    sha256sum sort stat tar; do
    need_command "$command_name"
done
jq -e '.format == 1 and .product == "beluga" and
       (.allowed_roots | length > 0)' "$policy" >/dev/null 2>&1 ||
    fatal "invalid Beluga data policy: $policy"

source_root="$(readlink -f -- "$source_root")"
archive_parent="$(cd -- "$(dirname "$archive")" && pwd -P)"
archive="$archive_parent/$(basename "$archive")"
policy="$(readlink -f -- "$policy")"
while IFS= read -r policy_path; do
    safe_policy_path "$policy_path" ||
        fatal "data policy contains an unsafe path: $policy_path"
done < <(jq -r '.allowed_roots[], .excluded_roots[]? // empty' "$policy")
tmpdir="$(mktemp -d)"
mkdir -p "$tmpdir/BELUGA-DATA"
manifest="$tmpdir/BELUGA-DATA/manifest.tsv"

printf '# bolide-beluga-data-v1\n' >"$manifest"
printf 'PRODUCT\tbeluga\n' >>"$manifest"
printf 'SERIAL\t%s\n' "$serial" >>"$manifest"
printf 'CREATED_UTC\t%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" >>"$manifest"

declare -A included=()
entry_count=0
while IFS= read -r -d '' item; do
    relative="${item#"$source_root"/}"
    [[ -n "$relative" ]] || continue
    safe_relative_path "$relative" ||
        fatal "source contains an unsafe path: $relative"
    excluded_data_path "$relative" && continue
    if allowed_data_path "$relative"; then
        continue
    fi
    if policy_ancestor_path "$relative" &&
       [[ -d "$item" && ! -L "$item" ]]; then
        continue
    fi
    fatal "source contains data outside the allowed persistent roots: $relative"
done < <(find "$source_root" -mindepth 1 -print0)

while IFS= read -r root; do
    absolute="$source_root/$root"
    [[ -e "$absolute" || -L "$absolute" ]] || continue
    while IFS= read -r -d '' item; do
        relative="${item#"$source_root"/}"
        safe_relative_path "$relative" ||
            fatal "source contains an unsafe path: $relative"
        excluded_data_path "$relative" && continue
        allowed_data_path "$relative" ||
            fatal "source path is outside the allowed roots: $relative"
        [[ -z "${included[$relative]:-}" ]] || continue
        included["$relative"]=1

        mode="$(stat -c '%a' "$item")"
        mode="0$mode"
        uid="$(stat -c '%u' "$item")"
        gid="$(stat -c '%g' "$item")"

        if [[ -L "$item" ]]; then
            kind="symlink"
            size=0
            hash="-"
            link="$(readlink "$item")"
            safe_link_target "$link" ||
                fatal "source symlink has an unsafe target: $relative"
            resolved_link="$(realpath -m -- "$(dirname "$item")/$link")"
            resolved_link="${resolved_link#"$source_root"/}"
            allowed_data_path "$resolved_link" ||
                fatal "source symlink resolves outside allowed roots: $relative"
        elif [[ -d "$item" ]]; then
            kind="dir"
            size=0
            hash="-"
            link=""
        elif [[ -f "$item" ]]; then
            kind="file"
            size="$(stat -c '%s' "$item")"
            hash="$(sha256sum "$item" | awk '{print $1}')"
            link=""
        else
            fatal "source contains an unsupported file type: $relative"
        fi

        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$relative" "$kind" "$mode" "$uid" "$gid" "$size" "$hash" "$link" \
            >>"$manifest"
        entry_count=$((entry_count + 1))
    done < <(find "$absolute" -print0)
done < <(jq -r '.allowed_roots[]' "$policy")

((entry_count > 0)) ||
    fatal "source root contains no allowed persistent data"

archive_tmp="$archive.tmp.$$"
tar --format=posix --hard-dereference -C "$tmpdir" \
    -cf "$archive_tmp" BELUGA-DATA/manifest.tsv
awk -F '\t' 'NR > 1 && $1 !~ /^(PRODUCT|SERIAL|CREATED_UTC)$/ {
    if ($1 != "") print $1
}' "$manifest" >"$tmpdir/members.list"
tar --format=posix --hard-dereference --numeric-owner --no-recursion \
    -C "$source_root" -rf "$archive_tmp" -T "$tmpdir/members.list"
mv "$archive_tmp" "$archive"

archive_hash="$(sha256sum "$archive" | awk '{print $1}')"
printf '%s  %s\n' "$archive_hash" "$(basename "$archive")" >"$archive.sha256"
chmod 0600 "$archive" "$archive.sha256"

"$script_dir/verify-beluga-data-archive.sh" \
    --archive "$archive" --serial "$serial"
