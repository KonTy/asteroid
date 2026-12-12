#!/usr/bin/env bash
set -Eeuo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
asteroid_dir="$(cd -- "$script_dir/.." && pwd)"
source_dir="$(cd -- "$asteroid_dir/.." && pwd)"
deploy_dir="$asteroid_dir/build/tmp/deploy/images/beluga"

rootfs="$deploy_dir/asteroid-image-beluga.rootfs-current.ext4"
boot="$deploy_dir/zImage-dtb-beluga.fastboot"
initramfs=""
manifest=""
testdata=""
kernel_config=""
ikconfig_tool=""
embedded_config_only=""
policy="$script_dir/beluga-image-policy.json"
revisions="$source_dir/source-revisions.tsv"
source_fence=""
qualification=0
source_root=""
cyttsp_patch_only=0
deploy_link_only=0
deploy_dir_arg=""
rootfs_explicit=0
boot_explicit=0

errors=0
warnings=0
tmpdir=""

usage() {
    cat <<'EOF'
Usage: verify-beluga-artifacts.sh [options]

Verify a completed Beluga image pair without mounting, flashing or building it.

Options:
  --rootfs PATH          Root filesystem ext4 image
  --boot PATH            Android boot image
  --initramfs PATH       Deployed initramfs used to assemble --boot
  --manifest PATH        BitBake rootfs manifest
  --testdata PATH        BitBake rootfs testdata JSON
  --kernel-config PATH   Effective packaged kernel config; must be byte-identical
                         to the IKCONFIG embedded in the image kernel
  --extract-ikconfig PATH
                         extract-ikconfig script (default: the single one under
                         build/tmp/work-shared/*/kernel-source/scripts)
  --check-embedded-config-only KERNEL
                         Check only KERNEL's embedded config against --kernel-config
  --policy PATH          Verification policy JSON
  --revisions PATH       source-revisions.tsv
  --source-fence FILE   Deterministic source fence paired with the image
  --qualification        Require a paired source fence and Week/qualification gates
  --source-root DIR      Override the source root for isolated checks
  --deploy-dir DIR       Deploy directory holding the stable rootfs link when the
                         image was built with a non-default DEPLOY_DIR_IMAGE.
                         Default --rootfs/--boot move with it; the stable link
                         must still resolve to the same rootfs and IMAGE_NAME.
  --check-deploy-link-only
                         Check only the rootfs vs IMAGE_NAME link contract
  --check-cyttsp-patch-only
                         Check only the CYTTSP5 patch scope contract
  -h, --help             Show this help
EOF
}

error() {
    printf 'ERROR: %s\n' "$*" >&2
    errors=$((errors + 1))
}

warning() {
    printf 'WARNING: %s\n' "$*" >&2
    warnings=$((warnings + 1))
}

fatal() {
    printf 'FATAL: %s\n' "$*" >&2
    exit 2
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

absolute_file() {
    local path=$1
    [[ -f "$path" ]] || return 1
    readlink -f -- "$path"
}

rootfs_stat() {
    debugfs -R "stat $1" "$rootfs" 2>/dev/null || true
}

rootfs_present() {
    local output
    output="$(rootfs_stat "$1")"
    [[ -n "$output" && "$output" != *"File not found"* && "$output" != *"Inode: 0"* ]]
}

rootfs_masked() {
    local output destination
    output="$(rootfs_stat "$1")"
    [[ "$output" == *"Type: symlink"* ]] || return 1
    destination="$(sed -n 's/^Fast link dest: "\([^"]*\)"/\1/p' <<<"$output")"
    [[ "$destination" == "/dev/null" ]]
}

rootfs_dump() {
    local source=$1
    local destination=$2
    debugfs -R "dump -p $source $destination" "$rootfs" >/dev/null 2>&1
}

check_hash() {
    local path=$1
    local hash
    hash="$(sha256sum "$path" | awk '{print $1}')"
    printf '  sha256  %-58s %s\n' "$(basename "$path")" "$hash"
}

json_string() {
    jq -er "$1" "$testdata"
}

check_symbol() {
    local symbol=$1
    local expected=$2
    local wanted
    if [[ "$expected" == "n" ]]; then
        wanted="# $symbol is not set"
    else
        wanted="$symbol=$expected"
    fi
    if ! grep -Fqx -- "$wanted" "$kernel_config"; then
        error "kernel config does not contain '$wanted'"
    fi
}

check_kernel_symbols() {
    local section=$1
    local symbol expected
    while IFS=$'\t' read -r symbol expected; do
        check_symbol "$symbol" "$expected"
    done < <(jq -er --arg section "$section" \
        '.kernel_symbols[$section] | to_entries[] | [.key, .value] | @tsv' "$policy")
}

check_mask() {
    local scope=$1
    local unit=$2
    local path="/etc/systemd/$scope/$unit"
    if ! rootfs_masked "$path"; then
        error "$scope unit is not masked at $path"
        if [[ "$scope" == "user" ]] &&
           rootfs_masked "/etc/systemd/system/$unit"; then
            error "$unit is masked in system scope instead of user scope"
        fi
    fi
}

rootfs_list_names() {
    local path=$1
    debugfs -R "ls -p $path" "$rootfs" 2>/dev/null |
        awk -F/ 'NF >= 7 && $6 != "." && $6 != ".." { print $6 }'
}

check_only_permanent_masks() {
    local scope=$1
    local path="/etc/systemd/$scope"
    local unit
    declare -A allowed=()
    while IFS= read -r unit; do
        [[ -n "$unit" ]] && allowed["$unit"]=1
    done < <(jq -r --arg scope "$scope" --arg phase intermediate \
        '.[$scope + "_masks"][$phase][]' "$policy")
    while IFS= read -r unit; do
        [[ -n "$unit" ]] && allowed["$unit"]=1
    done < <(jq -r --arg scope "$scope" --arg phase qualification \
        '.[$scope + "_masks"][$phase][]' "$policy")

    while IFS= read -r unit; do
        if rootfs_masked "$path/$unit" && [[ -z "${allowed[$unit]:-}" ]]; then
            error "unexpected $scope mask: $unit"
        fi
    done < <(rootfs_list_names "$path")
}

check_enabled() {
    local scope=$1
    local unit=$2
    local target_dir
    if [[ "$scope" == "system" ]]; then
        target_dir="multi-user.target.wants"
    else
        target_dir="default.target.wants"
    fi
    if ! rootfs_present "/usr/lib/systemd/$scope/$target_dir/$unit" &&
       ! rootfs_present "/etc/systemd/$scope/$target_dir/$unit"; then
        error "$scope unit is not enabled: $unit"
    fi
}

check_not_enabled_at() {
    local scope=$1
    local target=$2
    local unit=$3
    local base="/usr/lib/systemd/$scope/$target.wants/$unit"
    local override="/etc/systemd/$scope/$target.wants/$unit"
    if rootfs_present "$base" || rootfs_present "$override"; then
        error "$scope unit is enabled at $target: $unit"
    fi
}

check_not_enabled_anywhere() {
    local scope=$1
    local unit=$2
    local base wants_dir
    for base in "/usr/lib/systemd/$scope" "/etc/systemd/$scope"; do
        while IFS= read -r wants_dir; do
            [[ "$wants_dir" == *.wants ]] || continue
            if rootfs_present "$base/$wants_dir/$unit"; then
                error "$scope unit is enabled in $wants_dir: $unit"
            fi
        done < <(rootfs_list_names "$base")
    done
}

check_rootfs_path_policy() {
    local path
    while IFS= read -r path; do
        rootfs_present "$path" || error "required rootfs path is missing: $path"
    done < <(jq -r '.required_rootfs_paths[]' "$policy")
    while IFS= read -r path; do
        if rootfs_present "$path"; then
            error "forbidden rootfs path is present: $path"
        fi
    done < <(jq -r '.forbidden_rootfs_paths[]' "$policy")
}

check_rootfs_file_lines() {
    local path line content_file
    while IFS=$'\t' read -r path line; do
        if ! rootfs_present "$path"; then
            error "required content file is missing: $path"
            continue
        fi
        content_file="$(mktemp "$tmpdir/rootfs-content.XXXXXX")"
        if ! rootfs_dump "$path" "$content_file"; then
            error "could not inspect rootfs file: $path"
            continue
        fi
        if ! grep -Fqx -- "$line" "$content_file"; then
            error "$path does not contain required line '$line'"
        fi
    done < <(jq -r '.required_rootfs_file_lines[] |
        [.path, .line] | @tsv' "$policy")

    while IFS=$'\t' read -r path line; do
        if ! rootfs_present "$path"; then
            error "content-checked rootfs file is missing: $path"
            continue
        fi
        content_file="$(mktemp "$tmpdir/rootfs-content.XXXXXX")"
        if ! rootfs_dump "$path" "$content_file"; then
            error "could not inspect rootfs file: $path"
            continue
        fi
        if grep -Fq -- "$line" "$content_file"; then
            error "$path contains forbidden content '$line'"
        fi
    done < <(jq -r '.forbidden_rootfs_file_content[] |
        [.path, .contains] | @tsv' "$policy")
}

check_android_init_policy() {
    local service init_rc="$tmpdir/init.rc"
    if ! rootfs_present /init.rc; then
        error "required rootfs /init.rc is missing"
        return
    fi
    if ! rootfs_dump /init.rc "$init_rc"; then
        error "could not inspect /init.rc"
        return
    fi
    while IFS= read -r service; do
        if ! awk -v expected="$service" '
            $1 == "service" && $2 == expected { inside = 1; next }
            inside && $1 == "service" { inside = 0 }
            inside && $1 == "disabled" { found = 1 }
            END { exit(found ? 0 : 1) }
        ' "$init_rc"; then
            error "/init.rc service is not disabled: $service"
        fi
    done < <(jq -r '.android_init_disabled_services[]' "$policy")
}

check_safe_relative_path() {
    local path=$1
    [[ "$path" != /* && "$path" != *$'\n'* && "$path" != *$'\r'* ]] || return 1
    [[ "$path" != "." && "$path" != ".." ]] || return 1
    [[ "/$path/" != *"/../"* && "/$path/" != *"/./"* ]] || return 1
}

check_week_profile() {
    local profile_path profile_id profile_file field expected jq_expected hr_ok steps_ok
    profile_path="$(jq -er '.week_profile.installed_path' "$policy")"
    profile_id="$(jq -er '.week_profile.id' "$policy")"
    profile_file="$tmpdir/default-profiles.json"

    if ! rootfs_present "$profile_path"; then
        if ((qualification)); then
            error "qualification profile file is missing from rootfs: $profile_path"
        else
            warning "Week profile file is not present yet: $profile_path"
        fi
        return
    fi
    rootfs_dump "$profile_path" "$profile_file" ||
        fatal "could not extract default profile file"
    jq -e . "$profile_file" >/dev/null 2>&1 ||
        fatal "installed default profile file is not valid JSON"

    if ! jq -e --arg id "$profile_id" \
        '[.profiles[]? | select(.id == $id)] | length == 1' \
        "$profile_file" >/dev/null; then
        if ((qualification)); then
            error "qualification profile '$profile_id' is missing or duplicated"
        else
            warning "profile '$profile_id' is not available yet"
        fi
        return
    fi

    while IFS=$'\t' read -r field jq_expected; do
        expected="$jq_expected"
        if ! jq -e --arg id "$profile_id" --arg field "$field" \
            --argjson expected "$expected" \
            '(.profiles[] | select(.id == $id)) as $profile |
             $profile | getpath($field | split(".")) == $expected' \
            "$profile_file" >/dev/null; then
            error "profile '$profile_id' has an invalid $field field"
        fi
    done < <(jq -r '.week_profile.fields |
        to_entries[] | [.key, (.value | tojson)] | @tsv' "$policy")

    hr_ok=0
    while IFS=$'\t' read -r field jq_expected; do
        if jq -e --arg id "$profile_id" --arg field "$field" \
            --argjson expected "$jq_expected" \
            '(.profiles[] | select(.id == $id)) as $profile |
             $profile | getpath($field | split(".")) == $expected' \
            "$profile_file" >/dev/null 2>&1; then
            hr_ok=1
            break
        fi
    done < <(jq -r '.week_profile.ten_minute_hr[] |
        [.path, (.value | tojson)] | @tsv' "$policy")
    ((hr_ok)) || error "profile '$profile_id' does not declare ten-minute HR"

    steps_ok=0
    while IFS=$'\t' read -r field jq_expected; do
        if jq -e --arg id "$profile_id" --arg field "$field" \
            --argjson expected "$jq_expected" \
            '(.profiles[] | select(.id == $id)) as $profile |
             $profile | getpath($field | split(".")) == $expected' \
            "$profile_file" >/dev/null 2>&1; then
            steps_ok=1
            break
        fi
    done < <(jq -r '.week_profile.dedicated_steps[] |
        [.path, (.value | tojson)] | @tsv' "$policy")
    ((steps_ok)) ||
        error "profile '$profile_id' does not declare dedicated hardware steps"

    if ((qualification)) &&
       [[ "$(jq -r '.active_profile // ""' "$profile_file")" != "$profile_id" ]]; then
        error "qualification image does not select '$profile_id' as its default"
    fi
}

check_revision_identity() {
    local row repo expected remote repo_dir actual state
    local status
    [[ -f "$revisions" ]] || {
        error "source revision file is missing: $revisions"
        return
    }
    while IFS=$'\t' read -r repo expected remote; do
        [[ "$repo" == "path" || -z "$repo" ]] && continue
        if ! check_safe_relative_path "$repo" || [[ "$repo" == *" "* ]]; then
            error "unsafe repository path in revision file: $repo"
            continue
        fi
        repo_dir="$source_dir/$repo"
        if ! git -C "$repo_dir" rev-parse --git-dir >/dev/null 2>&1; then
            error "revision repository is unavailable: $repo"
            continue
        fi
        actual="$(git -C "$repo_dir" rev-parse HEAD)"
        if [[ "$actual" != "$expected" ]]; then
            warning "base revision differs for $repo: expected $expected, got $actual"
        fi
        state="$(git -C "$repo_dir" status --porcelain --untracked-files=normal)"
        if [[ -n "$state" ]]; then
            warning "source tree is dirty (fenced content is authoritative): $repo"
            while IFS= read -r row; do
                [[ -n "$row" ]] && printf '  dirty  %-38s %s\n' "$repo" "$row"
            done <<<"$state"
        fi
    done < "$revisions"
}

check_external_sources() {
    local package repo expected actual
    while IFS=$'\t' read -r package repo; do
        expected="$source_dir/$repo"
        actual="$(jq -r --arg key "EXTERNALSRC:pn-$package" '.[$key] // ""' \
            "$testdata")"
        if [[ "$actual" != "$expected" ]]; then
            error "EXTERNALSRC for $package is '$actual', expected '$expected'"
        fi
    done < <(jq -r '.external_sources | to_entries[] |
        [.key, .value] | @tsv' "$policy")
}

check_source_contracts() {
    local path text source_file
    while IFS=$'\t' read -r path text; do
        if ! check_safe_relative_path "$path"; then
            error "unsafe source contract path: $path"
            continue
        fi
        source_file="$source_dir/$path"
        if [[ ! -f "$source_file" ]]; then
            error "source contract file is missing: $path"
            continue
        fi
        if ! grep -Fq -- "$text" "$source_file"; then
            error "source contract is missing in $path: $text"
        fi
    done < <(jq -r '.source_contracts.required_text[] |
        [.path, .text] | @tsv' "$policy")

    while IFS=$'\t' read -r path text; do
        if ! check_safe_relative_path "$path"; then
            error "unsafe forbidden source contract path: $path"
            continue
        fi
        source_file="$source_dir/$path"
        if [[ ! -f "$source_file" ]]; then
            error "source contract file is missing: $path"
            continue
        fi
        if grep -Fq -- "$text" "$source_file"; then
            error "source contract contains forbidden text in $path: $text"
        fi
    done < <(jq -r '.source_contracts.forbidden_text[] |
        [.path, .text] | @tsv' "$policy")
}

check_cyttsp_patch_scope() {
    local patch_rel patch_file text actual_paths expected_paths changed_lines
    patch_rel="$(jq -er '.cyttsp_0024_patch.path' "$policy")"
    if ! check_safe_relative_path "$patch_rel"; then
        error "unsafe CYTTSP5 patch path: $patch_rel"
        return
    fi
    patch_file="$source_dir/$patch_rel"
    if [[ ! -f "$patch_file" ]]; then
        error "CYTTSP5 0024 patch is missing: $patch_rel"
        return
    fi
    changed_lines="$tmpdir/cyttsp-0024-changes.txt"
    awk '{
        first = substr($0, 1, 1)
        header = substr($0, 1, 4)
        if ((first == "+" || first == "-") &&
            header != "+++ " && header != "--- ") {
            print
        }
    }' "$patch_file" >"$changed_lines"
    actual_paths="$(sed -n 's#^+++ b/##p' "$patch_file" | LC_ALL=C sort -u)"
    expected_paths="$(jq -r '.cyttsp_0024_patch.allowed_paths[]' "$policy" |
        LC_ALL=C sort -u)"
    if [[ "$actual_paths" != "$expected_paths" ]]; then
        error "CYTTSP5 0024 patch paths differ from the exact allowed set"
        while IFS= read -r text; do
            [[ -n "$text" ]] && printf '  0024 actual path: %s\n' "$text" >&2
        done <<<"$actual_paths"
    fi
    while IFS= read -r text; do
        if ! grep -Fq -- "$text" "$patch_file"; then
            error "CYTTSP5 0024 patch is missing required invariant: $text"
        fi
    done < <(jq -r '.cyttsp_0024_patch.required_text[]' "$policy")
    while IFS= read -r text; do
        if grep -Fiq -- "$text" "$changed_lines"; then
            error "CYTTSP5 0024 patch contains forbidden scope: $text"
        fi
    done < <(jq -r '.cyttsp_0024_patch.forbidden_text[]' "$policy")
}

check_shell_mce_absence() {
    local shell_source="$source_dir/bolide-shell/src"
    local pattern match
    [[ -d "$shell_source" ]] ||
        fatal "Bolide shell source is missing: $shell_source"
    pattern="$(jq -r '.shell_mce_forbidden_patterns | join("|")' "$policy")"
    if match="$(grep -RInE --include='*.cpp' --include='*.h' \
        --include='*.qml' "$pattern" "$shell_source" 2>/dev/null | head -20)"; then
        error "production shell still references MCE directly"
        printf '%s\n' "$match" >&2
    fi
}

check_source_fence() {
    local expected_hash actual_hash listed_name
    if [[ -n "$source_fence" ]]; then
        [[ -f "$source_fence" && ! -L "$source_fence" ]] ||
            fatal "source fence manifest is missing: $source_fence"
        [[ -f "$source_fence.sha256" && ! -L "$source_fence.sha256" ]] ||
            fatal "source fence checksum is missing: $source_fence.sha256"
        read -r expected_hash listed_name <"$source_fence.sha256"
        listed_name="${listed_name#\*}"
        [[ "$expected_hash" =~ ^[0-9a-f]{64}$ &&
           "$listed_name" == "$(basename "$source_fence")" ]] ||
            fatal "source fence checksum format is invalid"
        actual_hash="$(sha256sum "$source_fence" | awk '{print $1}')"
        [[ "$actual_hash" == "$expected_hash" ]] ||
            fatal "source fence checksum mismatch"
        "$script_dir/manifest-beluga-source-fence.sh" \
            --verify "$source_fence"
    elif ((qualification)); then
        error "qualification artifact is not paired with a source fence"
    else
        warning "artifact verification has no paired source fence"
    fi
}

check_rootfs_image_name() {
    local rootfs_image_name latest_rootfs_link
    rootfs_image_name="$(basename "$rootfs" .ext4)"
    if [[ "$rootfs_image_name" != "$image_name" ]]; then
        latest_rootfs_link="$deploy_dir/asteroid-image-beluga.rootfs.ext4"
        if [[ "$(basename "$rootfs")" != "$(jq -er '.rootfs_basename' "$policy")" ||
              ! -e "$latest_rootfs_link" ||
              ! "$rootfs" -ef "$latest_rootfs_link" ||
              "$(basename "$(readlink -f -- "$latest_rootfs_link")" .ext4)" != "$image_name" ]]; then
            error "rootfs basename does not match testdata IMAGE_NAME '$image_name'"
        fi
    fi
}

check_embedded_kernel_config() {
    local kernel=$1 config=$2 tool=$ikconfig_tool candidates=()
    if [[ -z "$tool" ]]; then
        candidates=("$asteroid_dir"/build/tmp/work-shared/*/kernel-source/scripts/extract-ikconfig)
        if ((${#candidates[@]} != 1)) || [[ ! -f "${candidates[0]}" ]]; then
            error "extract-ikconfig is missing or ambiguous; pass --extract-ikconfig"
            return
        fi
        tool=${candidates[0]}
    fi
    if [[ ! -f "$tool" ]]; then
        error "extract-ikconfig tool is missing: $tool"
        return
    fi
    if [[ ! -s "$kernel" ]]; then
        error "image kernel is missing; cannot verify its embedded config"
        return
    fi
    if ! sh "$tool" "$kernel" >"$tmpdir/embedded-config" 2>/dev/null ||
       [[ ! -s "$tmpdir/embedded-config" ]]; then
        error "could not extract embedded IKCONFIG from the image kernel"
        return
    fi
    if ! cmp -s "$tmpdir/embedded-config" "$config"; then
        error "kernel config differs from the IKCONFIG embedded in the image kernel"
    fi
}

parse_args() {
    while (($#)); do
        case "$1" in
            --rootfs|--boot|--initramfs|--manifest|--testdata|--kernel-config|--policy|--revisions|--source-fence|--source-root|--deploy-dir|--extract-ikconfig|--check-embedded-config-only)
                (($# >= 2)) || fatal "$1 requires a value"
                case "$1" in
                    --rootfs) rootfs=$2; rootfs_explicit=1 ;;
                    --boot) boot=$2; boot_explicit=1 ;;
                    --initramfs) initramfs=$2 ;;
                    --manifest) manifest=$2 ;;
                    --testdata) testdata=$2 ;;
                    --kernel-config) kernel_config=$2 ;;
                    --policy) policy=$2 ;;
                    --revisions) revisions=$2 ;;
                    --source-fence) source_fence=$2 ;;
                    --source-root) source_root=$2 ;;
                    --deploy-dir) deploy_dir_arg=$2 ;;
                    --extract-ikconfig) ikconfig_tool=$2 ;;
                    --check-embedded-config-only) embedded_config_only=$2 ;;
                esac
                shift 2
                ;;
            --qualification)
                qualification=1
                shift
                ;;
            --check-cyttsp-patch-only)
                cyttsp_patch_only=1
                shift
                ;;
            --check-deploy-link-only)
                deploy_link_only=1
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

if [[ -n "$deploy_dir_arg" ]]; then
    [[ -d "$deploy_dir_arg" ]] || fatal "deploy directory is missing: $deploy_dir_arg"
    deploy_dir="$(cd -- "$deploy_dir_arg" && pwd -P)"
    ((rootfs_explicit)) ||
        rootfs="$deploy_dir/asteroid-image-beluga.rootfs-current.ext4"
    ((boot_explicit)) ||
        boot="$deploy_dir/zImage-dtb-beluga.fastboot"
fi

for command_name in awk cmp debugfs dd find git grep jq mktemp od readlink \
    sed sha256sum stat tar tr; do
    need_command "$command_name"
done

[[ -f "$policy" ]] || fatal "policy file is missing: $policy"
jq -e '.format == 1 and .machine == "beluga"' "$policy" >/dev/null 2>&1 ||
    fatal "invalid Beluga image policy: $policy"
policy="$(absolute_file "$policy")"

if [[ -n "$source_root" ]]; then
    [[ -d "$source_root" ]] || fatal "source root is missing: $source_root"
    source_dir="$(cd -- "$source_root" && pwd -P)"
fi

if ((cyttsp_patch_only)); then
    tmpdir="$(mktemp -d)"
    check_cyttsp_patch_scope
    printf 'CYTTSP5 patch scope summary: %d error(s)\n' "$errors"
    ((errors == 0)) || exit 1
    exit 0
fi

if [[ -n "$embedded_config_only" ]]; then
    [[ -f "$kernel_config" ]] || fatal "--kernel-config must name an existing file"
    tmpdir="$(mktemp -d)"
    check_embedded_kernel_config "$embedded_config_only" "$kernel_config"
    printf 'Embedded config summary: %d error(s)\n' "$errors"
    ((errors == 0)) || exit 1
    exit 0
fi

if ((deploy_link_only)); then
    [[ -f "$rootfs" && -f "$testdata" ]] ||
        fatal "--check-deploy-link-only needs existing --rootfs and --testdata"
    jq -e . "$testdata" >/dev/null 2>&1 || fatal "testdata is not valid JSON"
    image_name="$(json_string '.IMAGE_NAME')"
    check_rootfs_image_name
    printf 'Deploy link rootfs: %s\n' "$rootfs"
    printf 'Deploy link summary: %d error(s)\n' "$errors"
    ((errors == 0)) || exit 1
    exit 0
fi

manifest=${manifest:-"${rootfs%.ext4}.manifest"}
testdata=${testdata:-"${rootfs%.ext4}.testdata.json"}
if [[ -z "$initramfs" ]]; then
    initramfs="$(dirname "$boot")/$(jq -er '.initramfs_basename' "$policy")"
fi

for artifact in "$rootfs" "$boot" "$manifest" "$testdata" "$initramfs"; do
    [[ -f "$artifact" ]] || fatal "required artifact is missing: $artifact"
done

rootfs="$(absolute_file "$rootfs")"
boot_dir="$(cd -- "$(dirname "$boot")" && pwd -P)"
boot="$boot_dir/$(basename "$boot")"
[[ -f "$boot" ]] || fatal "boot image is missing: $boot"
initramfs="$(absolute_file "$initramfs")"
manifest="$(absolute_file "$manifest")"
testdata="$(absolute_file "$testdata")"

tmpdir="$(mktemp -d)"

printf 'Verifying Beluga artifacts\n'
printf '  rootfs   %s\n' "$rootfs"
printf '  boot     %s\n' "$boot"
printf '  initramfs %s\n' "$initramfs"
printf '  mode     %s\n' "$([[ $qualification -eq 1 ]] && printf qualification || printf intermediate)"

for artifact in "$rootfs" "$boot" "$manifest" "$testdata" "$initramfs" "$policy"; do
    check_hash "$artifact"
done

[[ "$(basename "$rootfs")" == "$(jq -er '.rootfs_basename' "$policy")" ]] ||
    error "unexpected rootfs basename: $(basename "$rootfs")"
[[ "$(basename "$boot")" == "$(jq -er '.boot_basename' "$policy")" ]] ||
    error "unexpected boot basename: $(basename "$boot")"
[[ "$(basename "$initramfs")" == "$(jq -er '.initramfs_basename' "$policy")" ]] ||
    error "unexpected initramfs basename: $(basename "$initramfs")"

jq -e . "$testdata" >/dev/null 2>&1 || fatal "testdata is not valid JSON"
machine="$(json_string '.MACHINE')"
image_name="$(json_string '.IMAGE_NAME')"
[[ "$machine" == "$(jq -er '.machine' "$policy")" ]] ||
    error "testdata MACHINE is '$machine'"
check_rootfs_image_name

rootfs_mtime="$(stat -Lc '%Y' "$rootfs")"
max_skew="$(jq -er '.max_pair_skew_seconds' "$policy")"
# Boot and initramfs pairing are content-verified below. Their timestamps can
# legitimately differ when an unchanged deploy input is reused by a new build.
for paired in "$manifest" "$testdata"; do
    paired_mtime="$(stat -Lc '%Y' "$paired")"
    skew=$((rootfs_mtime - paired_mtime))
    ((skew < 0)) && skew=$((-skew))
    if ((skew > max_skew)); then
        error "artifact timestamp skew exceeds ${max_skew}s: $(basename "$paired")"
    fi
done

if ! debugfs -R 'stats' "$rootfs" >/dev/null 2>&1; then
    error "rootfs is not a readable ext filesystem"
fi

boot_link_output="$(rootfs_stat /boot/zImage-dtb)"
kernel_target="$(sed -n 's/^Fast link dest: "\([^"]*\)"/\1/p' <<<"$boot_link_output")"
if [[ "$kernel_target" == "" || "$kernel_target" == */* ]] ||
   [[ "$kernel_target" != zImage-dtb-* ]]; then
    error "rootfs /boot/zImage-dtb has an invalid target"
else
    rootfs_kernel="$tmpdir/rootfs-kernel"
    if ! rootfs_dump "/boot/$kernel_target" "$rootfs_kernel"; then
        error "could not extract $kernel_target from rootfs"
    else
        printf '  kernel   %s\n' "$kernel_target"
    fi
fi

boot_magic="$(dd if="$boot" bs=1 count=8 status=none | tr -d '\0')"
if [[ "$boot_magic" != "ANDROID!" ]]; then
    error "boot artifact is not an Android boot image"
else
    kernel_size="$(od -An -tu4 -j 8 -N 4 "$boot" | tr -d ' ')"
    ramdisk_size="$(od -An -tu4 -j 16 -N 4 "$boot" | tr -d ' ')"
    page_size="$(od -An -tu4 -j 36 -N 4 "$boot" | tr -d ' ')"
    if [[ ! "$kernel_size" =~ ^[0-9]+$ ||
          ! "$ramdisk_size" =~ ^[0-9]+$ ||
          ! "$page_size" =~ ^[0-9]+$ ]] ||
       ((kernel_size == 0 || ramdisk_size == 0 || page_size < 512)); then
        error "boot image has invalid size fields"
    else
        ramdisk_offset=$((( (kernel_size + page_size - 1) / page_size) * page_size + page_size))
        boot_size="$(stat -Lc '%s' "$boot")"
        if ((page_size + kernel_size > boot_size ||
             ramdisk_offset + ramdisk_size > boot_size)); then
            error "boot image payload exceeds its file size"
        else
            dd if="$boot" of="$tmpdir/boot-kernel" bs=1 \
                skip="$page_size" count="$kernel_size" status=none
            dd if="$boot" of="$tmpdir/boot-initramfs" bs=1 \
                skip="$ramdisk_offset" count="$ramdisk_size" status=none
            if [[ -f "$tmpdir/rootfs-kernel" ]] &&
               ! cmp -s "$tmpdir/rootfs-kernel" "$tmpdir/boot-kernel"; then
                error "boot kernel does not match the kernel packaged in rootfs"
            fi
            if ! cmp -s "$initramfs" "$tmpdir/boot-initramfs"; then
                error "boot ramdisk does not match the deployed initramfs"
            fi
            cmdline="$(dd if="$boot" bs=1 skip=64 count=512 status=none | tr -d '\0')"
            if [[ "$cmdline" != *"androidboot.hardware=beluga"* ]]; then
                error "boot cmdline is not for Beluga"
            fi
        fi
    fi
fi

if [[ -z "$kernel_config" ]]; then
    config_candidates=()
    if [[ -n "${kernel_target:-}" ]]; then
        release="${kernel_target#zImage-dtb-}"
        while IFS= read -r candidate; do
            config_candidates+=("$candidate")
        done < <(find "$asteroid_dir/build/tmp/work/beluga-oe-linux-gnueabi/linux-beluga" \
            -path "*/package/boot/config-$release" -type f -print 2>/dev/null)
    fi
    if ((${#config_candidates[@]} != 1)); then
        fatal "effective kernel config is ambiguous; pass --kernel-config"
    fi
    kernel_config="${config_candidates[0]}"
fi
kernel_config="$(absolute_file "$kernel_config")"
if [[ -n "${release:-}" &&
      "$(basename "$kernel_config")" != "config-$release" ]]; then
    error "kernel config version does not match $kernel_target"
fi
config_mtime="$(stat -Lc '%Y' "$kernel_config")"
config_skew=$((rootfs_mtime - config_mtime))
((config_skew < 0)) && config_skew=$((-config_skew))
if ((config_skew > max_skew)); then
    warning "reproducible kernel config timestamp skew exceeds ${max_skew}s"
fi
check_hash "$kernel_config"
check_embedded_kernel_config "${rootfs_kernel:-}" "$kernel_config"
check_kernel_symbols intermediate
if ((qualification)); then
    check_kernel_symbols qualification
fi

package_file="$tmpdir/manifest-packages"
awk 'NF >= 3 { print $1 }' "$manifest" >"$package_file"
while IFS= read -r package; do
    if ! grep -Fqx -- "$package" "$package_file"; then
        error "required package is absent: $package"
    fi
done < <(jq -r '.required_packages[]' "$policy")
while IFS= read -r package; do
    if grep -Fqx -- "$package" "$package_file"; then
        error "forbidden package is installed: $package"
    fi
done < <(jq -r '.forbidden_packages[]' "$policy")

while IFS= read -r unit; do
    check_mask system "$unit"
done < <(jq -r '.system_masks.intermediate[]' "$policy")
if ((qualification)); then
    while IFS= read -r unit; do
        check_mask system "$unit"
    done < <(jq -r '.system_masks.qualification[]' "$policy")
fi
while IFS= read -r unit; do
    check_mask user "$unit"
done < <(jq -r '.user_masks.intermediate[]' "$policy")
if ((qualification)); then
    while IFS= read -r unit; do
        check_mask user "$unit"
    done < <(jq -r '.user_masks.qualification[]' "$policy")
fi
check_only_permanent_masks system
check_only_permanent_masks user
while IFS= read -r unit; do
    check_enabled system "$unit"
done < <(jq -r '.system_enablement[]' "$policy")
while IFS= read -r unit; do
    check_enabled user "$unit"
done < <(jq -r '.user_enablement[]' "$policy")
while IFS=$'\t' read -r scope target unit; do
    check_not_enabled_at "$scope" "$target" "$unit"
    check_not_enabled_anywhere "$scope" "$unit"
done < <(jq -r '.disabled_enablement[] |
    [.scope, .target, .unit] | @tsv' "$policy")
check_rootfs_path_policy
check_rootfs_file_lines
check_android_init_policy

check_week_profile
check_external_sources
check_source_contracts
check_cyttsp_patch_scope
check_shell_mce_absence
check_source_fence
check_revision_identity

printf 'Verification summary: %d error(s), %d warning(s)\n' "$errors" "$warnings"
if ((errors > 0)); then
    exit 1
fi
