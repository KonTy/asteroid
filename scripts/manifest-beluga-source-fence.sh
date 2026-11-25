#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
asteroid_dir="$(cd -- "$script_dir/.." && pwd)"
source_root="$(cd -- "$asteroid_dir/.." && pwd)"
output=""
verify=""
revisions="$source_root/source-revisions.tsv"
declare -a canonical_roots=()
declare -a metadata_paths=()

usage() {
    cat <<'EOF'
Usage:
  manifest-beluga-source-fence.sh --output FILE
  manifest-beluga-source-fence.sh --verify FILE

Create or verify a deterministic manifest of canonical Beluga build inputs.
All tracked and untracked files are included. Git metadata and build/output/
cache/transient directories are excluded.

Test-only overrides:
  --source-root DIR
  --revisions FILE
  --canonical-root REL   Repeat to replace the default root list
  --metadata-path REL    Repeat an explicit root-level metadata file
EOF
}

fatal() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

safe_relative_path() {
    [[ -n "$1" && "$1" != /* && "$1" != *$'\n'* && "$1" != *$'\r'*
       && "$1" != *$'\t'* ]] || return 1
    [[ "/$1/" != *"/../"* && "/$1/" != *"/./"* ]] || return 1
}

load_revision_roots() {
    local path expected remote absolute real
    local -a revision_paths=()
    local -A seen_path=()
    local candidate nested
    [[ -f "$revisions" ]] || fatal "source revisions file is missing: $revisions"
    while IFS=$'\t' read -r path expected remote; do
        [[ "$path" == "path" || -z "$path" ]] && continue
        safe_relative_path "$path" ||
            fatal "unsafe source revision path: $path"
        [[ -z "${seen_path[$path]:-}" ]] ||
            fatal "duplicate source revision path: $path"
        seen_path["$path"]=1
        absolute="$source_root/$path"
        if [[ ! -e "$absolute" && ! -L "$absolute" ]]; then
            fatal "source revision root is missing: $path"
        fi
        real="$(readlink -e "$absolute" 2>/dev/null)" ||
            fatal "source revision root cannot be resolved: $path"
        case "$real/" in
            "$source_root/"*) ;;
            *) fatal "source revision root escapes source root: $path" ;;
        esac
        revision_paths+=("$path")
    done <"$revisions"
    ((${#revision_paths[@]} > 0)) ||
        fatal "source revisions file contains no roots"

    for candidate in "${revision_paths[@]}"; do
        nested=0
        for path in "${revision_paths[@]}"; do
            [[ "$path" == "$candidate" ]] && continue
            if [[ "$candidate" == "$path/"* ]]; then
                nested=1
                break
            fi
        done
        ((nested)) || canonical_roots+=("$candidate")
    done

    declare -A selected_real=()
    for candidate in "${canonical_roots[@]}"; do
        real="$(readlink -e "$source_root/$candidate")"
        if [[ -n "${selected_real[$real]:-}" ]]; then
            fatal "duplicate canonical source target: $candidate and ${selected_real[$real]}"
        fi
        selected_real["$real"]="$candidate"
    done
}

hash_inputs() {
    local destination=$1
    local records="$destination.records"
    local canonical item relative type mode hash target scope
    declare -A recorded=()
    append_record() {
        local record_scope=$1
        local record_path=$2
        local record_type=$3
        local record_mode=$4
        local record_hash=$5
        local record_target=$6
        if [[ -n "${recorded[$record_path]:-}" ]]; then
            fatal "manifest input is selected more than once: $record_path"
        fi
        recorded["$record_path"]=1
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$record_scope" "$record_path" "$record_type" "$record_mode" \
            "$record_hash" "$record_target" >>"$records"
    }
    : >"$records"
    for canonical in "${canonical_roots[@]}"; do
        root="$source_root/$canonical"
        [[ -d "$root" ]] || fatal "canonical source root is missing: $canonical"
        while IFS= read -r -d '' item; do
            relative="${item#"$source_root"/}"
            safe_relative_path "$relative" ||
                fatal "source fence cannot represent path: $relative"
            mode="$(stat -c '%a' "$item")"
            if [[ -L "$item" ]]; then
                type=symlink
                hash=-
                target="$(readlink "$item")"
                [[ "$target" != *$'\n'* && "$target" != *$'\r'* &&
                   "$target" != *$'\t'* ]] ||
                    fatal "symlink target cannot be represented: $relative"
            elif [[ -d "$item" ]]; then
                type=directory
                hash=-
                target=-
            elif [[ -f "$item" ]]; then
                type=file
                hash="$(sha256sum "$item" | awk '{print $1}')"
                target=-
            else
                fatal "source fence encountered unsupported type: $relative"
            fi
            append_record source "$relative" "$type" "$mode" "$hash" "$target"
        done < <(
            find -P "$root" \
                \( -type l \( -name oe-workdir -o -name oe-logs \) -prune \) -o \
                \( -type d \( \
                    -name .git -o -name .copilot -o -name .gradle -o \
                    -name .cache -o -name __pycache__ -o -name .pytest_cache -o \
                    -name .venv -o -name venv -o -name node_modules -o \
                    -name build -o -name builds -o -name output -o -name out -o \
                    -name dist -o -name target -o -name tmp -o -name work -o \
                    -name work-shared -o -name downloads -o \
                    -name sstate-cache -o -name deploy -o \
                    -name session-state \
                \) -prune \) -o -print0
        )
    done
    for relative in "${metadata_paths[@]}"; do
        item="$source_root/$relative"
        [[ -e "$item" || -L "$item" ]] ||
            fatal "metadata input is missing: $relative"
        safe_relative_path "$relative" ||
            fatal "unsafe metadata input path: $relative"
        mode="$(stat -c '%a' "$item")"
        if [[ -L "$item" ]]; then
            type=symlink
            hash=-
            target="$(readlink "$item")"
            [[ "$target" != *$'\n'* && "$target" != *$'\r'* &&
               "$target" != *$'\t'* ]] ||
                fatal "metadata symlink target cannot be represented: $relative"
        elif [[ -f "$item" ]]; then
            type=file
            hash="$(sha256sum "$item" | awk '{print $1}')"
            target=-
        else
            fatal "metadata input is not a file or symlink: $relative"
        fi
        append_record metadata "$relative" "$type" "$mode" "$hash" "$target"
    done
    LC_ALL=C sort -u "$records" >"$destination"
    rm -f "$records"
    printf '%s  %s\n' "$(sha256sum "$destination" | awk '{print $1}')" \
        "$(basename "$destination")" >"$destination.sha256"
    chmod 0600 "$destination" "$destination.sha256"
}

while (($#)); do
    case "$1" in
        --output|--verify|--source-root|--revisions|--canonical-root|--metadata-path)
            (($# >= 2)) || fatal "$1 requires a value"
            case "$1" in
                --output) output=$2 ;;
                --verify) verify=$2 ;;
                --source-root) source_root=$2 ;;
                --revisions) revisions=$2 ;;
                --canonical-root) canonical_roots+=("$2") ;;
                --metadata-path) metadata_paths+=("$2") ;;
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

[[ -d "$source_root" ]] || fatal "source root is missing: $source_root"
if ((${#canonical_roots[@]} == 0)); then
    load_revision_roots
    metadata_paths=(
        source-revisions.tsv
        BATTERY_PLAN.md
        asteroid/build/conf/local.conf
        asteroid/build/conf/bblayers.conf
        "${metadata_paths[@]}"
    )
fi
for canonical in "${canonical_roots[@]}"; do
    safe_relative_path "$canonical" ||
        fatal "unsafe canonical root: $canonical"
done
for metadata in "${metadata_paths[@]}"; do
    safe_relative_path "$metadata" ||
        fatal "unsafe metadata path: $metadata"
done

if [[ -n "$output" && -n "$verify" ]]; then
    fatal "--output and --verify are mutually exclusive"
elif [[ -n "$output" ]]; then
    [[ ! -e "$output" && ! -e "$output.sha256" ]] ||
        fatal "refusing to overwrite source fence output"
    output_parent="$(cd -- "$(dirname "$output")" && pwd -P)"
    output="$output_parent/$(basename "$output")"
    hash_inputs "$output"
elif [[ -n "$verify" ]]; then
    [[ -f "$verify" ]] || fatal "source fence manifest is missing: $verify"
    verify_parent="$(cd -- "$(dirname "$verify")" && pwd -P)"
    verify="$verify_parent/$(basename "$verify")"
    actual="$(mktemp)"
    trap 'rm -f "$actual" "$actual.records" "$actual.sha256"' EXIT
    hash_inputs "$actual"
    if ! cmp -s "$verify" "$actual"; then
        diff -u "$verify" "$actual" >&2 || true
        fatal "source fence manifest changed"
    fi
else
    fatal "one of --output or --verify is required"
fi
