#!/usr/bin/env bash
set -Eeuo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
scripts_dir="$(cd -- "$script_dir/.." && pwd)"
tmpdir=""

cleanup() {
    if [[ -n "$tmpdir" && -d "$tmpdir" ]]; then
        rm -rf -- "$tmpdir"
    fi
}
trap cleanup EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

expect_failure() {
    local description=$1
    shift
    if "$@" >/dev/null 2>&1; then
        fail "$description unexpectedly succeeded"
    fi
}

printf '== syntax and policy checks ==\n'
for script in "$scripts_dir"/*.sh; do
    bash -n "$script"
done
jq -e . "$scripts_dir"/*.json >/dev/null
jq -e '
    ([.system_masks.intermediate[]] |
        sort == ["getty@tty1.service","mce.service","ofono.service",
                 "serial-getty@ttyHSL0.service","serial-getty@ttyMSM0.service",
                 "serial-getty@ttyS0.service","systemd-tmpfiles-clean.timer"]) and
    (.user_masks.intermediate == ["asteroid-btsyncd.service"]) and
    (.system_masks.intermediate | index("bluetooth.service") == null) and
    (.user_masks.intermediate | index("pulseaudio.service") == null) and
    ([.disabled_enablement[].unit] |
        (index("bluetooth.service") != null) and
        (index("pulseaudio.service") != null) and
        (index("sensorfwd.service") != null) and
        (index("obex.service") != null)) and
    (.forbidden_rootfs_paths |
        index("/usr/lib/systemd/system/disable-vendor-hals.service") != null) and
    (.required_packages | index("util-linux-flock") != null) and
    (.required_rootfs_paths | index("/usr/bin/flock") != null) and
    (.required_rootfs_file_lines |
        any(.path == "/usr/lib/systemd/system/bolide-powerd.service.d/10-no-boot-radio.conf"
            and .line == "Environment=BOLIDE_NATIVE_DISPLAY=1")) and
    (.cyttsp_0024_patch.allowed_paths |
        sort == ["drivers/input/touchscreen/cyttsp5/cyttsp5_core.c",
                 "drivers/input/touchscreen/cyttsp5/cyttsp5_platform.c"]) and
    ([.source_contracts.required_text[] | .text] |
        index("new PowerdDisplayAdapter") != null) and
    (.required_rootfs_file_lines |
        any(.line == "    <method name=\"GetDisplayState\">")) and
    (.shell_mce_forbidden_patterns | index("com\\.nokia\\.mce") != null)
' "$scripts_dir/beluga-image-policy.json" >/dev/null
if command -v shellcheck >/dev/null 2>&1; then
    shellcheck "$scripts_dir"/*.sh
else
    printf 'shellcheck unavailable; bash syntax checks used\n'
fi
if grep -Fq 'for paired in "$boot" "$manifest" "$testdata" "$initramfs"' \
    "$scripts_dir/verify-beluga-artifacts.sh"; then
    fail "artifact verifier still timestamp-pairs initramfs"
fi
grep -Fq 'cmp -s "$initramfs" "$tmpdir/boot-initramfs"' \
    "$scripts_dir/verify-beluga-artifacts.sh" ||
    fail "artifact verifier no longer compares initramfs content"

tmpdir="$(mktemp -d)"
printf '== touch sleep-status write assertion ==\n'
touch_sleep_write_pattern='[0-9]*>>?[[:space:]]*"?[$](TOUCH_SLEEP_STATUS|[{]TOUCH_SLEEP_STATUS[}])"?'
touch_policy_bbappend="$scripts_dir/../../meta-bolide/recipes-core/image/asteroid-image.bbappend"
touch_controller="$scripts_dir/../../meta-bolide/recipes-bolide/bolide-power-config/bolide-power-config/bolide-subsystemctl.sh"
grep -Fq "$touch_sleep_write_pattern" "$touch_policy_bbappend" ||
    fail "touch policy no longer uses the exact sleep-status write check"
if grep -Fq 'printf[^#]*sleep_status' "$touch_policy_bbappend"; then
    fail "touch policy still matches diagnostic printf output"
fi
if grep -Eq "$touch_sleep_write_pattern" "$touch_controller"; then
    fail "read-only touch controller matches the sleep-status write check"
fi
for touch_write in \
    'printf on > "$TOUCH_SLEEP_STATUS"' \
    'printf off >>"${TOUCH_SLEEP_STATUS}"'; do
    printf '%s\n' "$touch_write" | grep -Eq "$touch_sleep_write_pattern" ||
        fail "touch policy missed a sleep-status write: $touch_write"
done

printf '== lifecycle powerd display verification ==\n'
lifecycle_policy_bbappend="$scripts_dir/../../meta-bolide/recipes-core/image/asteroid-image.bbappend"
lifecycle_controller="$scripts_dir/../../meta-bolide/recipes-bolide/bolide-user-lifecycle/bolide-user-lifecycle/bolide-user-lifecyclectl.sh"
grep -Fq 'bolide-user-warm.service' "$lifecycle_policy_bbappend" ||
    fail "image policy no longer requires the Week warm service"
grep -Fq 'multi-user.target.wants/bolide-user-warm.service' \
    "$lifecycle_policy_bbappend" ||
    fail "image policy no longer verifies the Week warm boot link"
if grep -Fq "grep -Fq 'wait_mce_display_on'" "$lifecycle_policy_bbappend"; then
    fail "lifecycle policy still requires the removed MCE helper"
fi
for required in \
    ProfileManager.GetDisplayState \
    ProfileManager.RequestDisplayState \
    powerd_display_is_on \
    wait_powerd_display_on; do
    grep -Fq "$required" "$lifecycle_policy_bbappend" ||
        fail "lifecycle policy no longer checks $required"
    grep -Fq "$required" "$lifecycle_controller" ||
        fail "lifecycle controller no longer implements $required"
done
display_on_function=$(
    sed -n '/^powerd_display_is_on()/,/^}/p' "$lifecycle_controller"
)
printf '%s\n' "$display_on_function" |
    grep -Fq '"state_status":"applied"' ||
    fail "lifecycle display-on check accepts unapplied powerd state"
printf '%s\n' "$display_on_function" |
    grep -Fq '"display_on":true' ||
    fail "lifecycle display-on check accepts display-off state"
restore_display_function=$(
    sed -n '/^restore_display()/,/^}/p' "$lifecycle_controller"
)
printf '%s\n' "$restore_display_function" |
    grep -Fq 'powerd_display_on &&' ||
    fail "lifecycle restore does not request display on"
printf '%s\n' "$restore_display_function" |
    grep -Fq 'wait_powerd_display_on' ||
    fail "lifecycle restore does not wait for verified display on"

printf '== lifecycle alarm-generation ownership ==\n'
durable_alarm_write_pattern='(printf[^#]*>[[:space:]]*"?[$](DURABLE_ALARM_GENERATION_FILE|[{]DURABLE_ALARM_GENERATION_FILE[}])"?|mv[^#]*[$](DURABLE_ALARM_GENERATION_FILE|[{]DURABLE_ALARM_GENERATION_FILE[}]))'
if grep -Fq "(printf|mv)[^#]*ALARM_GENERATION_FILE" \
    "$lifecycle_policy_bbappend"; then
    fail "lifecycle policy conflates runtime and durable alarm generation"
fi
grep -Fq "$durable_alarm_write_pattern" "$lifecycle_policy_bbappend" ||
    fail "lifecycle policy no longer checks durable alarm writes"
if grep -Eq "$durable_alarm_write_pattern" "$lifecycle_controller"; then
    fail "lifecycle controller writes producer-owned alarm generation"
fi
runtime_alarm_restore=$(
    sed -n '/^restore_runtime_alarm_generation()/,/^}/p' \
        "$lifecycle_controller"
)
printf '%s\n' "$runtime_alarm_restore" |
    grep -Fq 'mv "$tmp" "$ALARM_GENERATION_FILE"' ||
    fail "lifecycle no longer reconstructs runtime alarm generation"
if printf '%s\n' "$runtime_alarm_restore" |
    grep -Fq 'DURABLE_ALARM_GENERATION_FILE'; then
    fail "lifecycle reconstruction targets durable alarm generation"
fi
for durable_write in \
    'printf durable > "$DURABLE_ALARM_GENERATION_FILE"' \
    'mv "$tmp" "${DURABLE_ALARM_GENERATION_FILE}"'; do
    printf '%s\n' "$durable_write" |
        grep -Eq "$durable_alarm_write_pattern" ||
        fail "lifecycle policy missed a durable alarm write: $durable_write"
done
for runtime_write in \
    'printf runtime > "$ALARM_GENERATION_FILE"' \
    'mv "$tmp" "${ALARM_GENERATION_FILE}"'; do
    if printf '%s\n' "$runtime_write" |
        grep -Eq "$durable_alarm_write_pattern"; then
        fail "lifecycle policy rejects runtime alarm reconstruction"
    fi
done

printf '== CYTTSP5 patch-line scope ==\n'
cyttsp_policy="$scripts_dir/beluga-image-policy.json"
cyttsp_policy_source="$tmpdir/cyttsp-policy-source"
cyttsp_patch_rel="$(jq -er '.cyttsp_0024_patch.path' "$cyttsp_policy")"
cyttsp_patch_file="$cyttsp_policy_source/$cyttsp_patch_rel"

write_cyttsp_policy_patch() {
    local marker=$1
    local forbidden_text=$2
    mkdir -p "$(dirname "$cyttsp_patch_file")"
    {
        printf '%s\n' \
            'diff --git a/drivers/input/touchscreen/cyttsp5/cyttsp5_core.c b/drivers/input/touchscreen/cyttsp5/cyttsp5_core.c' \
            '--- a/drivers/input/touchscreen/cyttsp5/cyttsp5_core.c' \
            '+++ b/drivers/input/touchscreen/cyttsp5/cyttsp5_core.c' \
            '@@ -1,6 +1,6 @@'
        printf ' %s\n' easy_wakeup_enable enable_irq_wake sleep_state \
            regulator_enable regulator_disable rollback
        printf '%s%s\n' "$marker" "$forbidden_text"
        printf '%s\n' \
            'diff --git a/drivers/input/touchscreen/cyttsp5/cyttsp5_platform.c b/drivers/input/touchscreen/cyttsp5/cyttsp5_platform.c' \
            '--- a/drivers/input/touchscreen/cyttsp5/cyttsp5_platform.c' \
            '+++ b/drivers/input/touchscreen/cyttsp5/cyttsp5_platform.c' \
            '@@ -1,1 +1,1 @@' \
            ' platform policy'
    } >"$cyttsp_patch_file"
}

while IFS= read -r forbidden_text; do
    write_cyttsp_policy_patch " " "$forbidden_text"
    "$scripts_dir/verify-beluga-artifacts.sh" \
        --policy "$cyttsp_policy" \
        --source-root "$cyttsp_policy_source" \
        --check-cyttsp-patch-only >/dev/null

    write_cyttsp_policy_patch "+" "$forbidden_text"
    cyttsp_failure_log="$tmpdir/cyttsp-change-rejection.log"
    if "$scripts_dir/verify-beluga-artifacts.sh" \
        --policy "$cyttsp_policy" \
        --source-root "$cyttsp_policy_source" \
        --check-cyttsp-patch-only >"$cyttsp_failure_log" 2>&1; then
        fail "CYTTSP5 forbidden added line was accepted: $forbidden_text"
    fi
    grep -Fq "CYTTSP5 0024 patch contains forbidden scope: $forbidden_text" \
        "$cyttsp_failure_log" ||
        fail "CYTTSP5 forbidden added-line error was not reported"
done < <(jq -r '.cyttsp_0024_patch.forbidden_text[]' "$cyttsp_policy")

write_cyttsp_policy_patch "-" "easy_wakeup_gesture"
if "$scripts_dir/verify-beluga-artifacts.sh" \
    --policy "$cyttsp_policy" \
    --source-root "$cyttsp_policy_source" \
    --check-cyttsp-patch-only >"$cyttsp_failure_log" 2>&1; then
    fail "CYTTSP5 forbidden removed line was accepted"
fi
grep -Fq 'CYTTSP5 0024 patch contains forbidden scope: easy_wakeup_gesture' \
    "$cyttsp_failure_log" ||
    fail "CYTTSP5 forbidden removed-line error was not reported"

printf '== Alternate deploy directory link ==\n'
alt_deploy="$tmpdir/alt-deploy"
other_deploy="$tmpdir/other-deploy"
mkdir -p "$alt_deploy" "$other_deploy"
printf image >"$alt_deploy/asteroid-image-beluga.rootfs-20260101.ext4"
printf image >"$other_deploy/asteroid-image-beluga.rootfs-20260202.ext4"
printf '{"IMAGE_NAME":"asteroid-image-beluga.rootfs-20260101"}\n' >"$alt_deploy/testdata.json"
ln -s asteroid-image-beluga.rootfs-20260101.ext4 \
    "$alt_deploy/asteroid-image-beluga.rootfs.ext4"
ln -s asteroid-image-beluga.rootfs-20260101.ext4 \
    "$alt_deploy/asteroid-image-beluga.rootfs-current.ext4"
deploy_link_check() {
    "$scripts_dir/verify-beluga-artifacts.sh" --check-deploy-link-only \
        --policy "$cyttsp_policy" --testdata "$alt_deploy/testdata.json" "$@"
}
deploy_link_check --rootfs "$alt_deploy/asteroid-image-beluga.rootfs-current.ext4" \
    --deploy-dir "$alt_deploy" >/dev/null ||
    fail "valid alternate deploy directory pair was rejected"
if deploy_link_check \
    --rootfs "$alt_deploy/asteroid-image-beluga.rootfs-current.ext4" \
    >/dev/null 2>&1; then
    fail "alternate deploy pair was accepted without --deploy-dir"
fi
ln -sf asteroid-image-beluga.rootfs-20260202.ext4 \
    "$other_deploy/asteroid-image-beluga.rootfs.ext4"
ln -s asteroid-image-beluga.rootfs-20260202.ext4 \
    "$other_deploy/asteroid-image-beluga.rootfs-current.ext4"
if deploy_link_check \
    --rootfs "$other_deploy/asteroid-image-beluga.rootfs-current.ext4" \
    --deploy-dir "$other_deploy" >/dev/null 2>&1; then
    fail "link whose IMAGE_NAME mismatches testdata was accepted"
fi
if deploy_link_check \
    --rootfs "$other_deploy/asteroid-image-beluga.rootfs-current.ext4" \
    --deploy-dir "$alt_deploy" >/dev/null 2>&1; then
    fail "rootfs outside the named deploy directory was accepted"
fi
if deploy_link_check --rootfs "$alt_deploy/asteroid-image-beluga.rootfs-current.ext4" \
    --deploy-dir "$tmpdir/missing" >/dev/null 2>&1; then
    fail "missing deploy directory was accepted"
fi

fake_asteroid="$tmpdir/fake-asteroid"
fake_default="$fake_asteroid/build/tmp/deploy/images/beluga"
mkdir -p "$fake_asteroid/scripts" "$fake_default"
cp "$scripts_dir/verify-beluga-artifacts.sh" "$fake_asteroid/scripts/"
cp "$scripts_dir/beluga-image-policy.json" "$fake_asteroid/scripts/" 2>/dev/null || true
printf image >"$fake_default/asteroid-image-beluga.rootfs-20260303.ext4"
ln -s asteroid-image-beluga.rootfs-20260303.ext4 \
    "$fake_default/asteroid-image-beluga.rootfs-current.ext4"
ln -s asteroid-image-beluga.rootfs-20260303.ext4 \
    "$fake_default/asteroid-image-beluga.rootfs.ext4"
printf '{"IMAGE_NAME":"asteroid-image-beluga.rootfs-20260303"}\n' >"$tmpdir/fake-testdata.json"
explicit_out="$("$fake_asteroid/scripts/verify-beluga-artifacts.sh" \
    --check-deploy-link-only --policy "$cyttsp_policy" \
    --testdata "$tmpdir/fake-testdata.json" \
    --rootfs "$fake_default/asteroid-image-beluga.rootfs-current.ext4" \
    --deploy-dir "$alt_deploy" 2>&1 || true)"
grep -q "rootfs: $fake_default/" <<<"$explicit_out" ||
    fail "explicit --rootfs equal to the default was rewritten by --deploy-dir: $explicit_out"

printf '== Embedded kernel config binding ==\n'
ik_tool="$scripts_dir/../build/tmp/work-shared/beluga/kernel-source/scripts/extract-ikconfig"
ik_dir="$tmpdir/ikconfig"
mkdir -p "$ik_dir"
printf 'CONFIG_A=y\n# CONFIG_B is not set\n' >"$ik_dir/config-on"
printf '# CONFIG_A is not set\n# CONFIG_B is not set\n' >"$ik_dir/config-off"
{ printf 'padding'; printf 'IKCFG_ST'; gzip -n -c "$ik_dir/config-on"; printf 'IKCFG_ED'; } >"$ik_dir/kernel-on"
printf 'kernel without embedded config\n' >"$ik_dir/kernel-none"
ik_cp() {
    "$scripts_dir/verify-beluga-artifacts.sh" --policy "$cyttsp_policy" \
        --check-embedded-config-only "$1" --kernel-config "$2" "${@:3}"
}
if [[ -f "$ik_tool" ]]; then
    cp "$ik_tool" "$ik_dir/extract-ikconfig"
    ik_cp "$ik_dir/kernel-on" "$ik_dir/config-on" \
        --extract-ikconfig "$ik_dir/extract-ikconfig" >/dev/null ||
        fail "matching embedded config was rejected"
    ik_cp "$ik_dir/kernel-on" "$ik_dir/config-off" \
        --extract-ikconfig "$ik_dir/extract-ikconfig" >/dev/null 2>&1 &&
        fail "mismatching external config was accepted"
    ik_cp "$ik_dir/kernel-none" "$ik_dir/config-on" \
        --extract-ikconfig "$ik_dir/extract-ikconfig" >/dev/null 2>&1 &&
        fail "kernel without embedded config was accepted"
    ik_cp "$ik_dir/kernel-on" "$ik_dir/config-on" \
        --extract-ikconfig "$ik_dir/missing-tool" >/dev/null 2>&1 &&
        fail "missing extractor tool was accepted"
    ik_cp "$ik_dir/missing-kernel" "$ik_dir/config-on" \
        --extract-ikconfig "$ik_dir/extract-ikconfig" >/dev/null 2>&1 &&
        fail "missing kernel was accepted"
else
    printf 'extract-ikconfig unavailable; embedded config tests skipped\n'
fi
fake_ik="$fake_asteroid/build/tmp/work-shared/beluga/kernel-source/scripts"
fake_ik_cp() {
    "$fake_asteroid/scripts/verify-beluga-artifacts.sh" --policy "$cyttsp_policy" \
        --check-embedded-config-only "$ik_dir/kernel-on" --kernel-config "$1"
}
fake_ik_cp "$ik_dir/config-on" >/dev/null 2>&1 &&
    fail "default lookup succeeded without a kernel source tree"
if [[ -f "$ik_dir/extract-ikconfig" ]]; then
    mkdir -p "$fake_ik"
    cp "$ik_dir/extract-ikconfig" "$fake_ik/"
    fake_ik_cp "$ik_dir/config-on" >/dev/null ||
        fail "default extractor lookup rejected a matching config"
    fake_ik_cp "$ik_dir/config-off" >/dev/null 2>&1 &&
        fail "default extractor lookup accepted a mismatching config"
fi

printf '== IPK maintainer-script contracts ==\n'
write_fake_prerm_ipk() {
    local output_dir=$1
    local package=$2
    local mode=$3
    local stage="$tmpdir/prerm-${output_dir##*/}-$package"
    local ipk="$output_dir/${package}_1.0-r0_armv7.ipk"
    mkdir -p "$output_dir" "$stage/control" "$stage/data"
    case "$mode" in
        good)
            cat >"$stage/control/prerm" <<'EOF'
#!/bin/sh
set -e
if type systemctl >/dev/null 2>/dev/null; then
    if [ -z "$D" ] && systemctl >/dev/null 2>/dev/null; then
        systemctl stop demo.service
        systemctl disable demo.service
    fi
fi
exit 0
EOF
            ;;
        false-tail)
            cat >"$stage/control/prerm" <<'EOF'
#!/bin/sh
set -e
if type systemctl >/dev/null 2>/dev/null; then
    if [ -z "$D" ] && systemctl >/dev/null 2>/dev/null; then
        systemctl stop demo.service
        systemctl disable demo.service
        [ -n "" ] && systemctl --global disable
    fi
fi
EOF
            ;;
        missing-set-e)
            cat >"$stage/control/prerm" <<'EOF'
#!/bin/sh
if type systemctl >/dev/null 2>/dev/null; then
    if [ -z "$D" ] && systemctl >/dev/null 2>/dev/null; then
        systemctl stop demo.service
        systemctl disable demo.service
    fi
fi
exit 0
EOF
            ;;
        swallowed-failure)
            cat >"$stage/control/prerm" <<'EOF'
#!/bin/sh
set -e
if type systemctl >/dev/null 2>/dev/null; then
    if [ -z "$D" ] && systemctl >/dev/null 2>/dev/null; then
        systemctl stop demo.service || true
        systemctl disable demo.service || true
    fi
fi
exit 0
EOF
            ;;
        lifecycle)
            cat >"$stage/control/prerm" <<'EOF'
#!/bin/sh
set -e
if type systemctl >/dev/null 2>/dev/null; then
    if [ -z "$D" ] && systemctl >/dev/null 2>/dev/null; then
        if ! systemctl stop demo.service; then
            echo "warning: demo.service busy" >&2
        fi
        systemctl disable demo.service
    fi
fi
exit 0
EOF
            ;;
        *)
            fail "unknown fake prerm mode: $mode"
            ;;
    esac
    chmod 755 "$stage/control/prerm"
    printf '2.0\n' >"$stage/debian-binary"
    tar -czf "$stage/control.tar.gz" -C "$stage/control" ./prerm
    tar -czf "$stage/data.tar.gz" -C "$stage/data" .
    ar rcs "$ipk" \
        "$stage/debian-binary" "$stage/control.tar.gz" "$stage/data.tar.gz"
}

good_prerm_ipks="$tmpdir/ipk-prerm-good"
false_tail_prerm_ipks="$tmpdir/ipk-prerm-false-tail"
missing_set_e_prerm_ipks="$tmpdir/ipk-prerm-missing-set-e"
swallowed_prerm_ipks="$tmpdir/ipk-prerm-swallowed"
write_fake_prerm_ipk "$good_prerm_ipks" bolide-powerd good
write_fake_prerm_ipk "$good_prerm_ipks" bolide-power-config good
write_fake_prerm_ipk "$good_prerm_ipks" bolide-user-lifecycle lifecycle
"$scripts_dir/verify-beluga-ipk-maintainerscripts.sh" \
    --ipk-dir "$good_prerm_ipks" >/dev/null

write_fake_prerm_ipk "$false_tail_prerm_ipks" bolide-powerd false-tail
write_fake_prerm_ipk "$false_tail_prerm_ipks" bolide-power-config good
write_fake_prerm_ipk \
    "$false_tail_prerm_ipks" bolide-user-lifecycle lifecycle
expect_failure "IPK prerm false success tail" \
    "$scripts_dir/verify-beluga-ipk-maintainerscripts.sh" \
    --ipk-dir "$false_tail_prerm_ipks"

write_fake_prerm_ipk "$missing_set_e_prerm_ipks" \
    bolide-powerd missing-set-e
write_fake_prerm_ipk "$missing_set_e_prerm_ipks" \
    bolide-power-config good
write_fake_prerm_ipk \
    "$missing_set_e_prerm_ipks" bolide-user-lifecycle lifecycle
expect_failure "IPK prerm without standalone set -e" \
    "$scripts_dir/verify-beluga-ipk-maintainerscripts.sh" \
    --ipk-dir "$missing_set_e_prerm_ipks"

write_fake_prerm_ipk "$swallowed_prerm_ipks" bolide-powerd good
write_fake_prerm_ipk "$swallowed_prerm_ipks" \
    bolide-power-config swallowed-failure
write_fake_prerm_ipk \
    "$swallowed_prerm_ipks" bolide-user-lifecycle lifecycle
expect_failure "IPK prerm swallowed systemctl failure" \
    "$scripts_dir/verify-beluga-ipk-maintainerscripts.sh" \
    --ipk-dir "$swallowed_prerm_ipks"

printf '== shared adaptive UI scale ==\n'
bash "$scripts_dir/../../meta-bolide/recipes-bolide/bolide-ui/tests/test-bolide-ui.sh"

fence_source="$tmpdir/fence-source"
mkdir -p "$fence_source/component/src" "$fence_source/component/build/cache"
printf 'tracked source\n' >"$fence_source/component/src/main.cpp"
printf 'untracked source\n' >"$fence_source/component/generated-contract.json"
printf 'discarded build cache\n' >"$fence_source/component/build/cache/output.bin"
ln -s src/main.cpp "$fence_source/component/current.cpp"
fence_before="$tmpdir/source-fence-before.tsv"
"$scripts_dir/manifest-beluga-source-fence.sh" \
    --source-root "$fence_source" \
    --canonical-root component \
    --output "$fence_before"
"$scripts_dir/manifest-beluga-source-fence.sh" \
    --source-root "$fence_source" \
    --canonical-root component \
    --verify "$fence_before"
grep -Fq 'component/generated-contract.json' "$fence_before" ||
    fail "source fence omitted an untracked file"
if grep -Fq 'component/build/cache/output.bin' "$fence_before"; then
    fail "source fence included a build cache"
fi
printf 'mutated during gate\n' >>"$fence_source/component/src/main.cpp"
expect_failure "mid-gate source mutation" \
    "$scripts_dir/manifest-beluga-source-fence.sh" \
    --source-root "$fence_source" \
    --canonical-root component \
    --verify "$fence_before"

symlink_fence_source="$tmpdir/symlink-fence-source"
mkdir -p "$symlink_fence_source/asteroid/src" \
    "$symlink_fence_source/asteroid/build/conf" \
    "$symlink_fence_source/meta-smartwatch"
printf 'layer input\n' \
    >"$symlink_fence_source/meta-smartwatch/0018-usb.patch"
ln -s ../../meta-smartwatch \
    "$symlink_fence_source/asteroid/src/meta-smartwatch"
cat >"$symlink_fence_source/source-revisions.tsv" <<'EOF'
path	commit	remote
asteroid	aaa	https://example.invalid/asteroid
meta-smartwatch	bbb	https://example.invalid/meta-smartwatch
asteroid/src/meta-smartwatch	bbb	https://example.invalid/meta-smartwatch
EOF
printf 'fake roadmap\n' >"$symlink_fence_source/BATTERY_PLAN.md"
printf 'MACHINE = "beluga"\n' \
    >"$symlink_fence_source/asteroid/build/conf/local.conf"
printf 'BBLAYERS = "test"\n' \
    >"$symlink_fence_source/asteroid/build/conf/bblayers.conf"
symlink_fence="$tmpdir/source-fence-symlink.tsv"
"$scripts_dir/manifest-beluga-source-fence.sh" \
    --source-root "$symlink_fence_source" \
    --revisions "$symlink_fence_source/source-revisions.tsv" \
    --output "$symlink_fence"
grep -Fq $'asteroid/src/meta-smartwatch\tsymlink' "$symlink_fence" ||
    fail "source fence omitted the build symlink mapping"
grep -Fq $'meta-smartwatch/0018-usb.patch\tfile' "$symlink_fence" ||
    fail "source fence omitted the canonical symlink target contents"
grep -Fq $'metadata\tasteroid/build/conf/local.conf\tfile' "$symlink_fence" ||
    fail "source fence omitted explicit build configuration metadata"
mkdir -p "$symlink_fence_source/asteroid/build/tmp"
printf 'generated output\n' \
    >"$symlink_fence_source/asteroid/build/tmp/generated.bin"
"$scripts_dir/manifest-beluga-source-fence.sh" \
    --source-root "$symlink_fence_source" \
    --revisions "$symlink_fence_source/source-revisions.tsv" \
    --verify "$symlink_fence"
cp "$symlink_fence_source/asteroid/build/conf/local.conf" \
    "$tmpdir/local.conf.before"
printf 'MACHINE = "changed"\n' \
    >"$symlink_fence_source/asteroid/build/conf/local.conf"
expect_failure "local.conf fence mutation" \
    "$scripts_dir/manifest-beluga-source-fence.sh" \
    --source-root "$symlink_fence_source" \
    --revisions "$symlink_fence_source/source-revisions.tsv" \
    --verify "$symlink_fence"
cp "$tmpdir/local.conf.before" \
    "$symlink_fence_source/asteroid/build/conf/local.conf"
printf 'changed layer input\n' \
    >>"$symlink_fence_source/meta-smartwatch/0018-usb.patch"
expect_failure "meta-smartwatch fence mutation" \
    "$scripts_dir/manifest-beluga-source-fence.sh" \
    --source-root "$symlink_fence_source" \
    --revisions "$symlink_fence_source/source-revisions.tsv" \
    --verify "$symlink_fence"

printf '== current artifact publication ==\n'
publish_deploy="$tmpdir/publish-deploy"
mkdir -p "$publish_deploy"
publish_files=(
    asteroid-image-beluga.rootfs-20261130.ext4
    asteroid-image-beluga.rootfs-20261130.manifest
    asteroid-image-beluga.rootfs-20261130.testdata.json
    initramfs-android-image-beluga-20261130.cpio.gz
)
publish_links=(
    asteroid-image-beluga.rootfs.ext4
    asteroid-image-beluga.rootfs.manifest
    asteroid-image-beluga.rootfs.testdata.json
    initramfs-android-image-beluga.cpio.gz
)
publish_current=(
    asteroid-image-beluga.rootfs-current.ext4
    asteroid-image-beluga.rootfs-current.manifest
    asteroid-image-beluga.rootfs-current.testdata.json
    initramfs-android-image-beluga-current.cpio.gz
)
for index in "${!publish_files[@]}"; do
    printf 'first-%s\n' "$index" >"$publish_deploy/${publish_files[index]}"
    ln -s "${publish_files[index]}" \
        "$publish_deploy/${publish_links[index]}"
done
"$scripts_dir/publish-beluga-current-artifacts.sh" "$publish_deploy" >/dev/null
for index in "${!publish_files[@]}"; do
    [[ -f "$publish_deploy/${publish_current[index]}" &&
       ! -L "$publish_deploy/${publish_current[index]}" &&
       "$publish_deploy/${publish_links[index]}" -ef \
           "$publish_deploy/${publish_current[index]}" ]] ||
        fail "publisher did not create a current hard link: ${publish_current[index]}"
done
"$scripts_dir/publish-beluga-current-artifacts.sh" "$publish_deploy" >/dev/null
for index in "${!publish_files[@]}"; do
    [[ -f "$publish_deploy/${publish_current[index]}" &&
       ! -L "$publish_deploy/${publish_current[index]}" &&
       "$publish_deploy/${publish_links[index]}" -ef \
           "$publish_deploy/${publish_current[index]}" ]] ||
        fail "publisher was not idempotent: ${publish_current[index]}"
done
for index in "${!publish_files[@]}"; do
    replacement="${publish_files[index]/20261130/20261201}"
    printf 'second-%s\n' "$index" >"$publish_deploy/$replacement"
    ln -sfn "$replacement" "$publish_deploy/${publish_links[index]}"
done
"$scripts_dir/publish-beluga-current-artifacts.sh" "$publish_deploy" >/dev/null
for index in "${!publish_files[@]}"; do
    expected="second-$index"
    actual="$(cat "$publish_deploy/${publish_current[index]}")"
    [[ "$actual" == "$expected" &&
       "$publish_deploy/${publish_links[index]}" -ef \
           "$publish_deploy/${publish_current[index]}" ]] ||
        fail "publisher did not atomically refresh: ${publish_current[index]}"
done
"$scripts_dir/publish-beluga-current-artifacts.sh" "$publish_deploy" >/dev/null

"$scripts_dir/verify-beluga-build-entrypoints.sh"
"$scripts_dir/verify-beluga-build-entrypoints.sh" --source-frozen \
    --evidence-file "$tmpdir/source-provenance.tsv"
grep -Eq $'^asteroid\t[0-9a-f]{40}\t[0-9a-f]{40}\t(true|false)\t(dirty|clean)\t' \
    "$tmpdir/source-provenance.tsv" ||
    fail "source dirty/clean provenance was not recorded"
awk 'BEGIN { FS=OFS="\t" } $1 == "asteroid" {
    $2="0000000000000000000000000000000000000000"
} { print }' /mnt/code/sources/bolideos/source-revisions.tsv \
    >"$tmpdir/revisions-mismatch.tsv"
"$scripts_dir/verify-beluga-build-entrypoints.sh" --source-frozen \
    --revisions "$tmpdir/revisions-mismatch.tsv" \
    --evidence-file "$tmpdir/source-provenance-mismatch.tsv" \
    >/dev/null
grep -Fq $'asteroid\t0000000000000000000000000000000000000000\t' \
    "$tmpdir/source-provenance-mismatch.tsv" ||
    fail "base revision mismatch evidence was not recorded"
grep -Eq $'^asteroid\t.*\tfalse\t' \
    "$tmpdir/source-provenance-mismatch.tsv" ||
    fail "base revision mismatch was treated as exact evidence"
final_gate_plan="$tmpdir/final-gate-plan.txt"
"$scripts_dir/beluga-final-gate.sh" --print-plan >"$final_gate_plan"
grep -Fq 'SOURCE_FROZEN' "$final_gate_plan" ||
    fail "final gate plan lacks the SOURCE_FROZEN trigger"
grep -Fq '3. ./scripts/tests/test-beluga-tools.sh' "$final_gate_plan" ||
    fail "final gate plan uses the wrong tools test path"
grep -Fq 'run_logged "$script_dir/tests/test-beluga-tools.sh"' \
    "$scripts_dir/beluga-final-gate.sh" ||
    fail "final gate executes the wrong tools test path"
grep -Eq 'apt install .*([[:space:]]|^)systemd([[:space:]\\]|$)' \
    "$scripts_dir/../Dockerfile" ||
    fail "build container no longer installs systemd-analyze"
grep -Fq '17. podman build the declared build container' \
    "$final_gate_plan" ||
    fail "final gate plan does not refresh the build container"
grep -Fq 'run_logged podman build --jobs 2' \
    "$scripts_dir/beluga-final-gate.sh" ||
    fail "final gate no longer refreshes the build container"
grep -Fq 'container_context="$gate_tmp/container-context"' \
    "$scripts_dir/beluga-final-gate.sh" ||
    fail "final gate no longer uses an isolated container context"
grep -Fq '"$container_context"' "$scripts_dir/beluga-final-gate.sh" ||
    fail "final gate still builds with the repository as container context"
if grep -Fq 'if ! podman image exists' \
    "$scripts_dir/beluga-final-gate.sh"; then
    fail "final gate can reuse a stale build container"
fi
image_policy_bbappend="$scripts_dir/../../meta-bolide/recipes-core/image/asteroid-image.bbappend"
grep -Fq 'systemd_analyze=/usr/bin/systemd-analyze' \
    "$image_policy_bbappend" ||
    fail "image policy no longer binds the host systemd-analyze path"
if grep -Eq '=\$?\(systemd-analyze[[:space:]]' \
    "$image_policy_bbappend"; then
    fail "image policy still depends on bare systemd-analyze PATH lookup"
fi
grep -Fq 'bitbake linux-beluga -c patch -f' "$final_gate_plan" ||
    fail "final gate plan lacks forced kernel patch"
grep -Fq 'bitbake asteroid-image -c clean' "$final_gate_plan" ||
    fail "final gate plan lacks clean image task"
grep -Fq 'bolide-shell/tests/tst_powerddisplayadapter' \
    "$final_gate_plan" ||
    fail "final gate plan lacks shell C++ adapter test"
for policy_test in \
    test-subsystemctl.sh \
    test-suspend-helper.sh \
    test-systemd-policy.sh \
    test-kernel-power-candidates.sh; do
    grep -Fq "$policy_test" "$final_gate_plan" ||
        fail "final gate plan lacks $policy_test"
done
grep -Fq 'test-qualify-beluga-runtime.sh' "$final_gate_plan" ||
    fail "final gate plan lacks fake runtime qualification test"
grep -Fq 'real powerd XML -> shell display parser' "$final_gate_plan" ||
    fail "final gate plan lacks the real XML display-contract test"
grep -Fq '31. enforce NEW_FILE age, then transition 231aef53' \
    "$final_gate_plan" ||
    fail "final gate plan lacks ADB-to-Fastboot transition"
grep -Fq '33. transition 231aef53 from verified Fastboot back to ADB' \
    "$final_gate_plan" ||
    fail "final gate plan lacks Fastboot-to-ADB recovery"
grep -Fq '27. ./scripts/publish-beluga-current-artifacts.sh' \
    "$final_gate_plan" ||
    fail "final gate plan lacks stable current-artifact publication"
grep -Fq -- '--source-fence FENCE' "$final_gate_plan" ||
    fail "final gate plan lacks source-fence pairing"
grep -Fq 'flash-beluga-data-safe.sh --serial' \
    "$final_gate_plan" ||
    fail "final gate plan lacks serial-bound flash dry-run"
if grep -Eq 'flash-beluga-data-safe\\.sh.*--execute' "$final_gate_plan"; then
    fail "final gate plan contains an executing flash"
fi
grep -Fq 'bolide-power-config bolide-user-lifecycle -c compile -f' \
    "$final_gate_plan" ||
    fail "final gate plan does not force bolide-power-config"
grep -Fq '20. ./scripts/verify-beluga-ipk-maintainerscripts.sh' \
    "$final_gate_plan" ||
    fail "final gate plan lacks IPK maintainer-script verification"
grep -Fq 'run_logged "$script_dir/verify-beluga-ipk-maintainerscripts.sh"' \
    "$scripts_dir/beluga-final-gate.sh" ||
    fail "final gate does not execute IPK maintainer-script verification"
ipk_verify_line="$(grep -n \
    'run_logged "\$script_dir/verify-beluga-ipk-maintainerscripts.sh"' \
    "$scripts_dir/beluga-final-gate.sh" | cut -d: -f1)"
kernel_patch_line="$(grep -n \
    'run_logged run_bitbake linux-beluga -c patch -f' \
    "$scripts_dir/beluga-final-gate.sh" | cut -d: -f1)"
[[ -n "$ipk_verify_line" && -n "$kernel_patch_line" &&
   "$ipk_verify_line" -lt "$kernel_patch_line" ]] ||
    fail "IPK maintainer scripts are not checked before the kernel build"
artifact_line="$(grep -n 'run_logged "\$script_dir/verify-beluga-artifacts.sh"' \
    "$scripts_dir/beluga-final-gate.sh" | head -1 | cut -d: -f1)"
publish_line="$(grep -n \
    'run_logged "\$script_dir/publish-beluga-current-artifacts.sh"' \
    "$scripts_dir/beluga-final-gate.sh" | head -1 | cut -d: -f1)"
export_line="$(grep -n 'run_logged "\$script_dir/export-beluga-data-adb.sh"' \
    "$scripts_dir/beluga-final-gate.sh" | cut -d: -f1)"
flash_line="$(grep -n 'run_logged "\$script_dir/flash-beluga-data-safe.sh"' \
    "$scripts_dir/beluga-final-gate.sh" | cut -d: -f1)"
enter_fastboot_line="$(grep -n -- '--to-fastboot --execute' \
    "$scripts_dir/beluga-final-gate.sh" | tail -1 | cut -d: -f1)"
leave_fastboot_line="$(grep -n -- '--to-android --execute' \
    "$scripts_dir/beluga-final-gate.sh" | tail -1 | cut -d: -f1)"
[[ -n "$publish_line" && -n "$artifact_line" && -n "$export_line" &&
   -n "$enter_fastboot_line" && -n "$flash_line" &&
   -n "$leave_fastboot_line" &&
   "$publish_line" -lt "$artifact_line" &&
   "$artifact_line" -lt "$export_line" &&
   "$export_line" -lt "$enter_fastboot_line" &&
   "$enter_fastboot_line" -lt "$flash_line" &&
   "$flash_line" -lt "$leave_fastboot_line" ]] ||
    fail "final gate transport order is not export -> fastboot -> dry-run -> ADB"
occupied_archive="$tmpdir/occupied-archive.tar"
printf 'occupied\n' >"$occupied_archive"
expect_failure "occupied final-gate archive path" \
    "$scripts_dir/beluga-final-gate.sh" SOURCE_FROZEN \
    --serial 231aef53 --archive "$occupied_archive"
expect_failure "wrong final-gate serial" \
    "$scripts_dir/beluga-final-gate.sh" SOURCE_FROZEN \
    --serial OTHER --archive "$tmpdir/new-gate-archive.tar"
expect_failure "gate ran without SOURCE_FROZEN" \
    "$scripts_dir/beluga-final-gate.sh" \
    --serial TEST-123 --archive "$tmpdir/not-created.tar"

export_root="$tmpdir/export"
data_file="$export_root/home/ceres/.config/bolide-powerd/health.db"
mkdir -p "$(dirname "$data_file")"
printf 'test database payload\n' >"$data_file"
chmod 0600 "$data_file"
ln -s health.db "$(dirname "$data_file")/health-link.db"
mkdir -p "$export_root/home/ceres/.cache"
printf 'regenerable cache\n' >"$export_root/home/ceres/.cache/cache.bin"
mkdir -p "$export_root/root/.ssh" "$export_root/etc/ssh" \
    "$export_root/etc/ssh/ssh_config.d" \
    "$export_root/etc/ssh/sshd_config.d" \
    "$export_root/data/local" "$export_root/persist" \
    "$export_root/var/lib/bluetooth"
printf 'ssh client config\n' >"$export_root/root/.ssh/config"
printf 'watch-local ssh daemon config\n' >"$export_root/etc/ssh/sshd_config"
printf 'test-only host private placeholder\n' \
    >"$export_root/etc/ssh/ssh_host_ed25519_key"
printf 'test-only host public placeholder\n' \
    >"$export_root/etc/ssh/ssh_host_ed25519_key.pub"
chmod 0600 "$export_root/etc/ssh/ssh_host_ed25519_key"
printf 'package-managed data\n' >"$export_root/etc/ssh/moduli"
printf 'package-managed snapshot\n' \
    >"$export_root/etc/ssh/sshd_config_readonly"
ln -s /usr/lib/systemd/ssh_config.d/20-systemd-ssh-proxy.conf \
    "$export_root/etc/ssh/ssh_config.d/20-systemd-ssh-proxy.conf"
ln -s /usr/lib/systemd/sshd_config.d/20-systemd-userdb.conf \
    "$export_root/etc/ssh/sshd_config.d/20-systemd-userdb.conf"
printf 'local data\n' >"$export_root/data/local/state"
printf 'persistent data\n' >"$export_root/persist/state"
printf 'bluetooth data\n' >"$export_root/var/lib/bluetooth/settings"
bt_mac_dir="$export_root/var/lib/bluetooth/22:22:2F:6C:C6:F3"
mkdir -p "$bt_mac_dir"
printf 'bluetooth peer data\n' >"$bt_mac_dir/settings:primary"
ln -s 'settings:primary' "$bt_mac_dir/current:settings"

archive="$tmpdir/userdata.tar"
"$scripts_dir/create-beluga-data-archive.sh" \
    --source-root "$export_root" \
    --archive "$archive" \
    --serial TEST-123 >/dev/null
"$scripts_dir/verify-beluga-data-archive.sh" \
    --archive "$archive" --serial TEST-123 --quiet
[[ "$(stat -c '%a' "$archive")" == "600" &&
   "$(stat -c '%a' "$archive.sha256")" == "600" ]] ||
    fail "created archive or sidecar is not mode 0600"
archive_members="$tmpdir/userdata.members"
tar -tf "$archive" >"$archive_members"
if grep -Fq 'home/ceres/.cache' "$archive_members"; then
    fail "cache path was included in the archive"
fi
for included_ssh_path in \
    etc/ssh/sshd_config \
    etc/ssh/ssh_host_ed25519_key \
    etc/ssh/ssh_host_ed25519_key.pub; do
    if ! grep -Fq "$included_ssh_path" "$archive_members"; then
        fail "watch-owned SSH path was not included: $included_ssh_path"
    fi
done
for excluded_ssh_path in \
    etc/ssh/moduli \
    etc/ssh/sshd_config_readonly \
    etc/ssh/ssh_config.d \
    etc/ssh/sshd_config.d; do
    if grep -Fq "$excluded_ssh_path" "$archive_members"; then
        fail "package-managed SSH path was included: $excluded_ssh_path"
    fi
done
if ! grep -Fq 'var/lib/bluetooth/22:22:2F:6C:C6:F3/current:settings' \
    "$archive_members"; then
    fail "colon Bluetooth member was not included in the archive"
fi
expect_failure "wrong archive serial" \
    "$scripts_dir/verify-beluga-data-archive.sh" \
    --archive "$archive" --serial OTHER
printf 'not persistent data\n' >"$export_root/unexpected-file"
expect_failure "unapproved source path" \
    "$scripts_dir/create-beluga-data-archive.sh" \
    --source-root "$export_root" \
    --archive "$tmpdir/unexpected.tar" \
    --serial TEST-123
rm "$export_root/unexpected-file"

package_link_root="$tmpdir/package-link-not-excluded"
mkdir -p "$package_link_root/etc/ssh"
ln -s /usr/lib/systemd/ssh_config.d/20-systemd-ssh-proxy.conf \
    "$package_link_root/etc/ssh/local-link"
expect_failure "non-excluded package symlink" \
    "$scripts_dir/create-beluga-data-archive.sh" \
    --source-root "$package_link_root" \
    --archive "$tmpdir/package-link-not-excluded.tar" \
    --serial TEST-123

traversal_root="$tmpdir/traversal-link"
mkdir -p "$traversal_root/var/lib/bluetooth/22:22:2F:6C:C6:F3"
printf 'peer data\n' >"$traversal_root/var/lib/bluetooth/secret"
ln -s '../secret' \
    "$traversal_root/var/lib/bluetooth/22:22:2F:6C:C6:F3/escape"
expect_failure "traversing symlink target" \
    "$scripts_dir/create-beluga-data-archive.sh" \
    --source-root "$traversal_root" \
    --archive "$tmpdir/traversal-link.tar" \
    --serial TEST-123

metachar_path_root="$tmpdir/metachar-path"
mkdir -p "$metachar_path_root/var/lib/bluetooth"
printf 'unsafe\n' \
    >"$metachar_path_root/var/lib/bluetooth/peer;name"
expect_failure "shell metacharacter in member path" \
    "$scripts_dir/create-beluga-data-archive.sh" \
    --source-root "$metachar_path_root" \
    --archive "$tmpdir/metachar-path.tar" \
    --serial TEST-123

metachar_link_root="$tmpdir/metachar-link"
mkdir -p "$metachar_link_root/var/lib/bluetooth"
ln -s 'settings;false' \
    "$metachar_link_root/var/lib/bluetooth/current"
expect_failure "shell metacharacter in symlink target" \
    "$scripts_dir/create-beluga-data-archive.sh" \
    --source-root "$metachar_link_root" \
    --archive "$tmpdir/metachar-link.tar" \
    --serial TEST-123

colon_policy="$tmpdir/colon-policy.json"
cat >"$colon_policy" <<'EOF'
{
  "format": 1,
  "product": "beluga",
  "allowed_roots": ["var/lib/bluetooth/AA:BB"],
  "excluded_roots": []
}
EOF
expect_failure "colon in policy root" \
    "$scripts_dir/create-beluga-data-archive.sh" \
    --source-root "$export_root" \
    --archive "$tmpdir/colon-policy.tar" \
    --serial TEST-123 \
    --policy "$colon_policy"
expect_failure "colon in verifier policy root" \
    "$scripts_dir/verify-beluga-data-archive.sh" \
    --archive "$archive" \
    --serial TEST-123 \
    --policy "$colon_policy"

printf '== malicious member-name rejection ==\n'
for unsafe_case in traversal shell-meta; do
    unsafe_stage="$tmpdir/unsafe-$unsafe_case"
    mkdir -p "$unsafe_stage/BELUGA-DATA"
    printf 'payload\n' >"$unsafe_stage/payload"
    unsafe_path="var/lib/bluetooth/peer;evil"
    if [[ "$unsafe_case" == "traversal" ]]; then
        unsafe_path="var/lib/bluetooth/../escape"
    fi
    payload_hash="$(sha256sum "$unsafe_stage/payload" | awk '{print $1}')"
    payload_mode="0$(stat -c '%a' "$unsafe_stage/payload")"
    payload_uid="$(stat -c '%u' "$unsafe_stage/payload")"
    payload_gid="$(stat -c '%g' "$unsafe_stage/payload")"
    payload_size="$(stat -c '%s' "$unsafe_stage/payload")"
    printf '# bolide-beluga-data-v1\nPRODUCT\tbeluga\nSERIAL\tTEST-123\nCREATED_UTC\t2026-11-19T08:00:00Z\n%s\tfile\t%s\t%s\t%s\t%s\t%s\t\n' \
        "$unsafe_path" "$payload_mode" "$payload_uid" "$payload_gid" \
        "$payload_size" "$payload_hash" \
        >"$unsafe_stage/BELUGA-DATA/manifest.tsv"
    unsafe_archive="$tmpdir/unsafe-$unsafe_case.tar"
    tar --format=posix -C "$unsafe_stage" -cf "$unsafe_archive" \
        BELUGA-DATA/manifest.tsv
    tar --format=posix -C "$unsafe_stage" \
        --transform="s|^payload$|$unsafe_path|" \
        -rf "$unsafe_archive" payload 2>/dev/null
    unsafe_hash="$(sha256sum "$unsafe_archive" | awk '{print $1}')"
    printf '%s  %s\n' "$unsafe_hash" "$(basename "$unsafe_archive")" \
        >"$unsafe_archive.sha256"
    expect_failure "$unsafe_case archive member" \
        "$scripts_dir/verify-beluga-data-archive.sh" \
        --archive "$unsafe_archive" --serial TEST-123
done

link_stage="$tmpdir/unsafe-link-target"
link_path="var/lib/bluetooth/22:22:2F:6C:C6:F3/current:settings"
mkdir -p "$link_stage/BELUGA-DATA" \
    "$link_stage/var/lib/bluetooth/22:22:2F:6C:C6:F3"
ln -s '../secret' "$link_stage/$link_path"
link_mode="0$(stat -c '%a' "$link_stage/$link_path")"
link_uid="$(stat -c '%u' "$link_stage/$link_path")"
link_gid="$(stat -c '%g' "$link_stage/$link_path")"
printf '# bolide-beluga-data-v1\nPRODUCT\tbeluga\nSERIAL\tTEST-123\nCREATED_UTC\t2026-11-19T08:00:00Z\n%s\tsymlink\t%s\t%s\t%s\t0\t-\t../secret\n' \
    "$link_path" "$link_mode" "$link_uid" "$link_gid" \
    >"$link_stage/BELUGA-DATA/manifest.tsv"
link_archive="$tmpdir/unsafe-link-target.tar"
tar --format=posix -C "$link_stage" -cf "$link_archive" \
    BELUGA-DATA/manifest.tsv \
    "$link_path"
link_hash="$(sha256sum "$link_archive" | awk '{print $1}')"
printf '%s  %s\n' "$link_hash" "$(basename "$link_archive")" \
    >"$link_archive.sha256"
expect_failure "traversing symlink target manifest" \
    "$scripts_dir/verify-beluga-data-archive.sh" \
    --archive "$link_archive" --serial TEST-123

printf 'corrupted\n' >>"$archive"
expect_failure "archive checksum failure" \
    "$scripts_dir/verify-beluga-data-archive.sh" \
    --archive "$archive" --serial TEST-123

printf '== content integrity checks ==\n'
archive="$tmpdir/content-source.tar"
"$scripts_dir/create-beluga-data-archive.sh" \
    --source-root "$export_root" \
    --archive "$archive" \
    --serial TEST-123 >/dev/null
tampered_root="$tmpdir/tampered"
mkdir -p "$tampered_root"
tar -C "$tampered_root" -xf "$archive"
printf 'changed after manifest\n' \
    >"$tampered_root/home/ceres/.config/bolide-powerd/health.db"
tampered="$tmpdir/tampered.tar"
tar --format=posix -C "$tampered_root" \
    -cf "$tampered" BELUGA-DATA/manifest.tsv home/ceres
sha256sum "$tampered" |
    sed "s#  $tampered#  $(basename "$tampered")#" >"$tampered.sha256"
expect_failure "manifest content mismatch" \
    "$scripts_dir/verify-beluga-data-archive.sh" \
    --archive "$tampered" --serial TEST-123

printf '== serial-bound flash allowlist ==\n'
transport_case="$tmpdir/transport-case"
mkdir -p "$transport_case"
cp "$scripts_dir/transition-beluga-transport.sh" "$transport_case/"
chmod +x "$transport_case/transition-beluga-transport.sh"
cat >"$transport_case/adb" <<'EOF'
#!/usr/bin/env bash
set -eu
printf 'adb %s\n' "$*" >>"$TRANSPORT_LOG"
case " $* " in
    *" devices -l "*)
        printf 'List of devices attached\n231aef53 device product:beluga model:beluga transport_id:1\n'
        ;;
    *" getprop ro.product.device "*)
        printf 'beluga\n'
        ;;
    *" getprop ro.serialno "*)
        printf '231aef53\n'
        ;;
    *" reboot bootloader "*)
        : >"$TRANSPORT_FASTBOOT_MARKER"
        ;;
    *)
        exit 1
        ;;
esac
EOF
cat >"$transport_case/fastboot" <<'EOF'
#!/usr/bin/env bash
set -eu
printf 'fastboot %s\n' "$*" >>"$TRANSPORT_LOG"
case " $* " in
    *" devices "*)
        if [ -e "$TRANSPORT_FASTBOOT_MARKER" ]; then
            printf '231aef53\tfastboot\n'
        fi
        ;;
    *" getvar product "*)
        printf '(bootloader) product: beluga\nOKAY\n'
        ;;
    *" getvar serialno "*)
        printf '(bootloader) serialno: 231aef53\nOKAY\n'
        ;;
    *" reboot "*)
        rm -f "$TRANSPORT_FASTBOOT_MARKER"
        ;;
    *)
        exit 1
        ;;
esac
EOF
chmod +x "$transport_case/adb" "$transport_case/fastboot"
export TRANSPORT_LOG="$tmpdir/transport.log"
export TRANSPORT_FASTBOOT_MARKER="$tmpdir/transport.fastboot"
: >"$TRANSPORT_LOG"
env ADB_BIN="$transport_case/adb" FASTBOOT_BIN="$transport_case/fastboot" \
    "$transport_case/transition-beluga-transport.sh" \
    --serial 231aef53 --to-fastboot >/dev/null
if [ -e "$TRANSPORT_FASTBOOT_MARKER" ] ||
    grep -Fq 'reboot bootloader' "$TRANSPORT_LOG"; then
    fail "transport dry-run rebooted the authorized watch"
fi
env ADB_BIN="$transport_case/adb" FASTBOOT_BIN="$transport_case/fastboot" \
    BELUGA_TRANSPORT_WAIT_SECONDS=2 \
    "$transport_case/transition-beluga-transport.sh" \
    --serial 231aef53 --to-fastboot --execute >/dev/null
[ -e "$TRANSPORT_FASTBOOT_MARKER" ] ||
    fail "transport did not enter verified Fastboot mode"
env ADB_BIN="$transport_case/adb" FASTBOOT_BIN="$transport_case/fastboot" \
    BELUGA_TRANSPORT_WAIT_SECONDS=2 \
    "$transport_case/transition-beluga-transport.sh" \
    --serial 231aef53 --to-android --execute >/dev/null
[ ! -e "$TRANSPORT_FASTBOOT_MARKER" ] ||
    fail "transport did not return to verified ADB mode"
[[ "$(grep -c 'adb .*reboot bootloader' "$TRANSPORT_LOG")" -eq 1 ]] ||
    fail "transport did not reboot to bootloader exactly once"
[[ "$(grep -c 'fastboot .* reboot' "$TRANSPORT_LOG")" -eq 1 ]] ||
    fail "transport did not reboot from bootloader exactly once"
expect_failure "wrong transport serial" env \
    ADB_BIN="$transport_case/adb" FASTBOOT_BIN="$transport_case/fastboot" \
    "$transport_case/transition-beluga-transport.sh" \
    --serial PMA110 --to-fastboot --execute

flash_case="$tmpdir/flash-case"
mkdir -p "$flash_case"
cp "$scripts_dir/flash-beluga-data-safe.sh" "$flash_case/"
cat >"$flash_case/verify-beluga-artifacts.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FLASH_VERIFIER_LOG"
exit 0
EOF
cat >"$flash_case/verify-beluga-data-archive.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$flash_case"/*.sh
printf 'rootfs\n' >"$flash_case/rootfs.ext4"
printf 'boot\n' >"$flash_case/boot.fastboot"
printf 'data\n' >"$flash_case/data.tar"
printf '%064d  data.tar\n' 0 >"$flash_case/data.tar.sha256"
printf 'fake-source-fence\n' >"$flash_case/source-fence.tsv"
fence_hash="$(sha256sum "$flash_case/source-fence.tsv" | awk '{print $1}')"
printf '%s  source-fence.tsv\n' "$fence_hash" \
    >"$flash_case/source-fence.tsv.sha256"

cat >"$flash_case/fastboot" <<'EOF'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >>"$FASTBOOT_LOG"
case " $* " in
    *" getvar product "*)
        if [ "${FAKE_FASTBOOT_HANG:-0}" -eq 1 ]; then
            sleep 30
        fi
        echo "(bootloader) product: ${FAKE_FASTBOOT_PRODUCT:-beluga}"
        echo "OKAY"
        ;;
    *" getvar serialno "*) echo "(bootloader) serialno: ${FAKE_FASTBOOT_SERIALNO:-TEST-123}"; echo "OKAY";;
    *" getvar unlocked "*) echo "(bootloader) unlocked: ${FAKE_FASTBOOT_UNLOCKED:-yes}"; echo "OKAY";;
    *" getvar partition-size:boot "*) printf '(bootloader) partition-size:boot:\t %s\n' "${FAKE_FASTBOOT_BOOT_SIZE:-0x1000}"; echo "OKAY";;
    *" getvar partition-size:userdata "*) printf '(bootloader) partition-size:userdata:  %s  \n' '0x10000'; echo "OKAY";;
    *) echo "OKAY";;
esac
EOF
chmod +x "$flash_case/fastboot"
export FASTBOOT_LOG="$tmpdir/fastboot.log"
export FASTBOOT_BIN="$flash_case/fastboot"
export FLASH_VERIFIER_LOG="$tmpdir/flash-verifier.log"

: >"$FASTBOOT_LOG"
: >"$FLASH_VERIFIER_LOG"
"$flash_case/flash-beluga-data-safe.sh" \
    --serial TEST-123 \
    --archive "$flash_case/data.tar" \
    --source-fence "$flash_case/source-fence.tsv" \
    --rootfs "$flash_case/rootfs.ext4" \
    --boot "$flash_case/boot.fastboot" >/dev/null
if grep -Eq ' flash (userdata|boot) ' "$FASTBOOT_LOG"; then
    fail "dry-run invoked a flash command"
fi

mkdir -p "$flash_case/alt-deploy"
: >"$FLASH_VERIFIER_LOG"
"$flash_case/flash-beluga-data-safe.sh" \
    --serial TEST-123 \
    --archive "$flash_case/data.tar" \
    --source-fence "$flash_case/source-fence.tsv" \
    --rootfs "$flash_case/rootfs.ext4" \
    --boot "$flash_case/boot.fastboot" >/dev/null
grep -Fq -- '--deploy-dir' "$FLASH_VERIFIER_LOG" &&
    fail "deploy-dir forwarded although not requested"
: >"$FLASH_VERIFIER_LOG"
"$flash_case/flash-beluga-data-safe.sh" \
    --serial TEST-123 \
    --archive "$flash_case/data.tar" \
    --source-fence "$flash_case/source-fence.tsv" \
    --rootfs "$flash_case/rootfs.ext4" \
    --boot "$flash_case/boot.fastboot" \
    --deploy-dir "$flash_case/alt-deploy" >/dev/null
grep -Fq -- "--deploy-dir $(cd "$flash_case/alt-deploy" && pwd -P)" \
    "$FLASH_VERIFIER_LOG" || fail "deploy-dir was not forwarded to the verifier"
expect_failure "missing deploy dir" \
    "$flash_case/flash-beluga-data-safe.sh" \
    --serial TEST-123 \
    --archive "$flash_case/data.tar" \
    --source-fence "$flash_case/source-fence.tsv" \
    --rootfs "$flash_case/rootfs.ext4" \
    --boot "$flash_case/boot.fastboot" \
    --deploy-dir "$flash_case/nope"
: >"$FASTBOOT_LOG"
"$flash_case/flash-beluga-data-safe.sh" --help | grep -Fq -- '--deploy-dir' ||
    fail "flash helper help does not document --deploy-dir"

: >"$FASTBOOT_LOG"
expect_failure "wrong fastboot product" env \
    FASTBOOT_BIN="$flash_case/fastboot" \
    FASTBOOT_LOG="$FASTBOOT_LOG" \
    FAKE_FASTBOOT_PRODUCT=unknown \
    "$flash_case/flash-beluga-data-safe.sh" \
    --serial TEST-123 \
    --archive "$flash_case/data.tar" \
    --source-fence "$flash_case/source-fence.tsv" \
    --rootfs "$flash_case/rootfs.ext4" \
    --boot "$flash_case/boot.fastboot"
if grep -Fq ' flash ' "$FASTBOOT_LOG"; then
    fail "wrong product reached a flash command"
fi

: >"$FASTBOOT_LOG"
timeout_output="$tmpdir/fastboot-timeout.log"
if env \
    FASTBOOT_BIN="$flash_case/fastboot" \
    FASTBOOT_LOG="$FASTBOOT_LOG" \
    FASTBOOT_PREFLIGHT_TIMEOUT_SECONDS=1 \
    FAKE_FASTBOOT_HANG=1 \
    "$flash_case/flash-beluga-data-safe.sh" \
    --serial TEST-123 \
    --archive "$flash_case/data.tar" \
    --source-fence "$flash_case/source-fence.tsv" \
    --rootfs "$flash_case/rootfs.ext4" \
    --boot "$flash_case/boot.fastboot" >"$timeout_output" 2>&1; then
    fail "hung fastboot preflight unexpectedly succeeded"
fi
grep -Fq 'timed out after 1s' "$timeout_output" ||
    fail "hung fastboot preflight was not bounded clearly"
if grep -Fq ' flash ' "$FASTBOOT_LOG"; then
    fail "hung fastboot preflight reached a flash command"
fi

: >"$FASTBOOT_LOG"
expect_failure "wrong fastboot serial" env \
    FASTBOOT_BIN="$flash_case/fastboot" \
    FASTBOOT_LOG="$FASTBOOT_LOG" \
    FAKE_FASTBOOT_SERIALNO=OTHER-DEVICE \
    "$flash_case/flash-beluga-data-safe.sh" \
    --serial TEST-123 \
    --archive "$flash_case/data.tar" \
    --source-fence "$flash_case/source-fence.tsv" \
    --rootfs "$flash_case/rootfs.ext4" \
    --boot "$flash_case/boot.fastboot"
if grep -Fq ' flash ' "$FASTBOOT_LOG"; then
    fail "wrong serial reached a flash command"
fi

: >"$FASTBOOT_LOG"
expect_failure "locked bootloader" env \
    FASTBOOT_BIN="$flash_case/fastboot" \
    FASTBOOT_LOG="$FASTBOOT_LOG" \
    FAKE_FASTBOOT_UNLOCKED=no \
    "$flash_case/flash-beluga-data-safe.sh" \
    --serial TEST-123 \
    --archive "$flash_case/data.tar" \
    --source-fence "$flash_case/source-fence.tsv" \
    --rootfs "$flash_case/rootfs.ext4" \
    --boot "$flash_case/boot.fastboot"
if grep -Fq ' flash ' "$FASTBOOT_LOG"; then
    fail "locked bootloader reached a flash command"
fi

: >"$FASTBOOT_LOG"
expect_failure "boot partition fit check" env \
    FASTBOOT_BIN="$flash_case/fastboot" \
    FASTBOOT_LOG="$FASTBOOT_LOG" \
    FAKE_FASTBOOT_BOOT_SIZE=0x1 \
    "$flash_case/flash-beluga-data-safe.sh" \
    --serial TEST-123 \
    --archive "$flash_case/data.tar" \
    --source-fence "$flash_case/source-fence.tsv" \
    --rootfs "$flash_case/rootfs.ext4" \
    --boot "$flash_case/boot.fastboot"
if grep -Fq ' flash ' "$FASTBOOT_LOG"; then
    fail "oversized boot reached a flash command"
fi

: >"$FASTBOOT_LOG"
"$flash_case/flash-beluga-data-safe.sh" \
    --serial TEST-123 \
    --archive "$flash_case/data.tar" \
    --source-fence "$flash_case/source-fence.tsv" \
    --rootfs "$flash_case/rootfs.ext4" \
    --boot "$flash_case/boot.fastboot" \
    --execute >/dev/null
grep -Fq -- '--qualification' "$FLASH_VERIFIER_LOG" ||
    fail "default flash did not invoke strict qualification"
[[ "$(grep -c -- 'flash userdata' "$FASTBOOT_LOG")" -eq 1 ]] ||
    fail "userdata was not flashed exactly once"
[[ "$(grep -c -- 'flash boot' "$FASTBOOT_LOG")" -eq 1 ]] ||
    fail "boot was not flashed exactly once"
if grep -Eq -- '(^| )(erase|-w)( |$)| flash (bootloader|system|vendor|recovery|persist|cache) ' \
    "$FASTBOOT_LOG"; then
    fail "a forbidden fastboot operation reached the fake device"
fi

: >"$FASTBOOT_LOG"
: >"$FLASH_VERIFIER_LOG"
"$flash_case/flash-beluga-data-safe.sh" \
    --intermediate \
    --serial TEST-123 \
    --archive "$flash_case/data.tar" \
    --source-fence "$flash_case/source-fence.tsv" \
    --rootfs "$flash_case/rootfs.ext4" \
    --boot "$flash_case/boot.fastboot" \
    --execute >/dev/null
if grep -Fq -- '--qualification' "$FLASH_VERIFIER_LOG"; then
    fail "intermediate flash invoked qualification mode"
fi
[[ "$(grep -c -- 'flash userdata' "$FASTBOOT_LOG")" -eq 1 &&
   "$(grep -c -- 'flash boot' "$FASTBOOT_LOG")" -eq 1 ]] ||
    fail "intermediate flash did not use exactly two allowlisted targets"

printf '== ADB export identity and writer quiesce ==\n'
export_stage="$tmpdir/adb-export-stage"
mkdir -p "$export_stage"
tar -C "$export_stage" -xf "$archive"
fake_manifest="$tmpdir/adb-manifest.tsv"
tar -xOf "$archive" BELUGA-DATA/manifest.tsv >"$fake_manifest"
fake_members="$tmpdir/adb-members.list"
awk -F '\t' 'NR > 1 && $1 !~ /^(PRODUCT|SERIAL|CREATED_UTC)$/ &&
             $1 != "" { print $1 }' "$fake_manifest" >"$fake_members"
fake_data_tar="$tmpdir/adb-data.tar"
tar --format=posix --no-recursion -C "$export_stage" \
    -cf "$fake_data_tar" -T "$fake_members"

cat >"$tmpdir/adb" <<'EOF'
#!/usr/bin/env bash
set -eu
printf '%s' "$*" | tr '\n' ' ' >>"$ADB_LOG"
printf '\n' >>"$ADB_LOG"
writer_state_file="${FAKE_WRITER_STATE_FILE:?}"
if [[ ! -f "$writer_state_file" ]]; then
    : >"$writer_state_file"
    for active_unit in ${FAKE_ACTIVE_UNITS:-}; do
        printf '%s\n' "$active_unit" >>"$writer_state_file"
    done
fi

fake_unit_active()
{
    grep -Fqx "$1" "$writer_state_file"
}

fake_set_unit_active()
{
    if ! fake_unit_active "$1"; then
        printf '%s\n' "$1" >>"$writer_state_file"
    fi
}

fake_set_unit_inactive()
{
    local tmp="$writer_state_file.$$"
    grep -Fvx "$1" "$writer_state_file" >"$tmp" || true
    mv "$tmp" "$writer_state_file"
}

if [[ "${1:-}" == "devices" ]]; then
    printf 'List of devices attached\n'
    if [[ "${FAKE_ADB_OMIT_TARGET:-0}" != "1" ]]; then
        printf '%s\t%s product:beluga model:OPPO_WATCH\n' \
            "${FAKE_ADB_DEVICE_SERIAL:-TEST-123}" \
            "${FAKE_ADB_DEVICE_STATE:-device}"
    fi
    if [[ "${FAKE_ADB_MULTIPLE:-0}" == "1" ]]; then
        printf 'OTHER\tdevice product:phone model:UNRELATED\n'
    fi
    exit 0
fi
[[ "${1:-}" == "-s" ]] || exit 1
[[ "${2:-}" == "${FAKE_ADB_EXPECTED_SERIAL:-TEST-123}" ]] || exit 1
shift 2
command_name="${1:-}"
shift || true
command_text="$*"
case "$command_name" in
    shell)
        case "$command_text" in
            getprop\ ro.product.device*) echo "${FAKE_ADB_PRODUCT:-beluga}" ;;
            getprop\ ro.serialno*) echo "${FAKE_ADB_SERIALNO:-TEST-123}" ;;
            "id -u") echo "${FAKE_ADB_UID:-0}" ;;
            *"for c in awk bash busctl chmod date find readlink rm sha256sum stat sync systemctl tar"*) echo ok ;;
            *"for c in awk bash busctl id sha256sum stat sync systemctl tar"*) echo ok ;;
            *"systemctl show "*"--property=ActiveState --value"*)
                unit="${command_text#*systemctl show }"
                unit="${unit%% *}"
                if [[ "$unit" == "bolide-powerd.service" &&
                      -f "$FAKE_WRITER_STATE_FILE.transition" ]]; then
                    rm -f -- "$FAKE_WRITER_STATE_FILE.transition"
                    echo activating
                elif fake_unit_active "$unit"; then
                    echo active
                else
                    echo inactive
                fi
                ;;
            *"busctl --address=unix:path=/run/user/1000/bus --user get-property "*)
                if [[ "${FAKE_TIMED_BUS_UNAVAILABLE_WHEN_USER_INACTIVE:-0}" == "1" ]] &&
                   ! fake_unit_active user@1000.service; then
                    exit 1
                fi
                if [[ "${FAKE_TIMED_BUS_EMPTY_AFTER_USER_STOP:-0}" == "1" ]] &&
                   ! fake_unit_active user@1000.service; then
                    exit 0
                fi
                if fake_unit_active timed-qt5.service; then
                    echo 's "active"'
                else
                    echo 's "inactive"'
                fi
                ;;
            *"busctl --address=unix:path=/run/user/1000/bus --user call "*StopUnit*"timed-qt5.service "*)
                [[ "${FAKE_FAIL_STOP_UNIT:-}" != "timed-qt5.service" ]] ||
                    exit 1
                fake_set_unit_inactive timed-qt5.service
                echo 'o "/org/freedesktop/systemd1/job/1"'
                ;;
            *"busctl --address=unix:path=/run/user/1000/bus --user call "*StartUnit*"timed-qt5.service "*)
                [[ "${FAKE_FAIL_START_UNIT:-}" != "timed-qt5.service" ]] ||
                    exit 1
                fake_set_unit_active timed-qt5.service
                echo 'o "/org/freedesktop/systemd1/job/1"'
                ;;
            *"systemctl is-active --quiet "*)
                unit="${command_text##*systemctl is-active --quiet }"
                unit="${unit%%;*}"
                if fake_unit_active "$unit"; then
                    if [[ "$command_text" == "systemctl is-active"* ]]; then
                        exit 0
                    fi
                    echo active
                else
                    if [[ "$command_text" == "systemctl is-active"* ]]; then
                        exit 1
                    fi
                    echo inactive
                fi
                exit 0
                ;;
            *"systemctl stop "*)
                unit="${command_text#*systemctl stop }"
                unit="${unit%% *}"
                [[ "${FAKE_FAIL_STOP_UNIT:-}" != "$unit" ]] || exit 1
                fake_set_unit_inactive "$unit"
                if [[ "$unit" == "user@1000.service" &&
                      "${FAKE_REACTIVATE_TIMED_AFTER_USER_STOP:-0}" == "1" ]];
                then
                    fake_set_unit_active timed-qt5.service
                fi
                ;;
            *"systemctl start "*)
                unit="${command_text#*systemctl start }"
                unit="${unit%% *}"
                [[ "${FAKE_FAIL_START_UNIT:-}" != "$unit" ]] || exit 1
                fake_set_unit_active "$unit"
                ;;
            "sync") exit 0 ;;
            chmod\ 0600\ /dev/shm/*) exit 0 ;;
            rm\ -f\ /dev/shm/*)
                for remote_path in $command_text; do
                    case "$remote_path" in
                        /dev/shm/*)
                            rm -f "$FAKE_ADB_REMOTE_DIR/$(basename "$remote_path")"
                            ;;
                    esac
                done
                exit 0
                ;;
            *) exit 0 ;;
        esac
        ;;
    push)
        source_path="${1:-}"
        remote_path="${2:-}"
        mkdir -p "$FAKE_ADB_REMOTE_DIR"
        cp "$source_path" "$FAKE_ADB_REMOTE_DIR/$(basename "$remote_path")"
        ;;
    exec-out)
        if [[ "${1:-}" == "sh" ]]; then
            remote_command="${3:-}"
            if [[ "$remote_command" == "getprop ro.product.device" ]]; then
                echo "${FAKE_ADB_PRODUCT:-beluga}"
            elif [[ "$remote_command" == "getprop ro.serialno" ]]; then
                echo "${FAKE_ADB_SERIALNO:-TEST-123}"
            elif [[ "$remote_command" == "id -u" ]]; then
                echo "${FAKE_ADB_UID:-0}"
            elif [[ "$remote_command" == *"for p do"* ]]; then
                printf '%s\n' "$FAKE_ADB_ROOTS"
            else
                mutation_pattern='systemctl[[:space:]]+(stop|start|restart|mask|unmask)|(^|[;|[:space:]])tee([[:space:]]|$)|(^|[;|[:space:]])(mount|modprobe|rmmod|setprop|fastboot)([[:space:]]|$)|wake_unlock|autosleep|adb[[:space:]]+reboot|sqlite|(^|[;|[:space:]])(SELECT|INSERT)([[:space:]]|$)|echo[^;|&]* /sys|>[[:space:]]*/sys|echo[^;|&]*input_suspend|>[[:space:]]*/sys/[^[:space:];]*input_suspend'
                if [[ "$remote_command" =~ $mutation_pattern ]]; then
                    printf 'MUTATING_COMMAND %s\n' "$remote_command" >&2
                    exit 97
                fi
                if [[ "$remote_command" == *"systemctl --no-pager show"* ]]; then
                    printf 'LoadState=loaded\nUnitFileState=enabled\nActiveState=active\nSubState=running\n'
                else
                    printf 'MISSING /fake/node\nFAKE_READ_ONLY=%s\n' "$remote_command"
                fi
            fi
        elif [[ "${1:-}" == "bash" ]]; then
            remote_path="${2:-}"
            [[ -f "$FAKE_ADB_REMOTE_DIR/$(basename "$remote_path")" ]] ||
                exit 1
            if [[ "${FAKE_REACTIVATE_TIMED_BEFORE_TAR:-0}" == "1" ]]; then
                fake_set_unit_active timed-qt5.service
            fi
            cat "$FAKE_ADB_MANIFEST"
        elif [[ "${1:-}" == "tar" ]]; then
            remote_path=""
            while (($#)); do
                if [[ "$1" == "-T" ]]; then
                    shift
                    remote_path="${1:-}"
                    break
                fi
                shift
            done
            [[ -n "$remote_path" &&
               -f "$FAKE_ADB_REMOTE_DIR/$(basename "$remote_path")" ]] ||
                exit 1
            [[ "${FAKE_ADB_TAR_FAIL:-0}" != "1" ]] || exit 1
            if [[ "${FAKE_WRITER_TRANSITION_DURING_TAR:-0}" == "1" ]]; then
                : >"$FAKE_WRITER_STATE_FILE.transition"
            fi
            cat "$FAKE_ADB_DATA_TAR"
        fi
        ;;
    exec-in)
        [[ "${FAKE_ADB_REJECT_EXEC_IN:-0}" != "1" ]] ||
            exit 1
        if [[ "${1:-}" == "bash" && "${2:-}" != "-c" ]]; then
            cat >/dev/null
            cat "$FAKE_ADB_MANIFEST"
        elif [[ "${1:-}" == "tar" ]]; then
            if [[ " $* " == *" -cf - "* ]]; then
                cat >/dev/null
                cat "$FAKE_ADB_DATA_TAR"
            else
                cat >/dev/null
            fi
        elif [[ "${1:-}" == "bash" && "${2:-}" == "-c" ]]; then
            cat >/dev/null
            [[ "${FAKE_ADB_VERIFY_FAIL:-0}" != "1" ]] || exit 1
        fi
        ;;
    *)
        exit 1
        ;;
esac
EOF
chmod +x "$tmpdir/adb"
export ADB_BIN="$tmpdir/adb"
export ADB_LOG="$tmpdir/adb.log"
export FAKE_ADB_MANIFEST="$fake_manifest"
export FAKE_ADB_DATA_TAR="$fake_data_tar"
export FAKE_ADB_ROOTS=$'home/ceres\nroot/.ssh\netc/ssh\ndata/local\npersist\nvar/lib/bluetooth'
export FAKE_ACTIVE_UNITS='timed-qt5.service user@1000.service bolide-powerd.service systemd-journald-dev-log.socket systemd-journald.socket systemd-journald.service'
export FAKE_WRITER_STATE_FILE="$tmpdir/fake-writer-state"
export FAKE_ADB_REMOTE_DIR="$tmpdir/adb-remote"
mkdir -p "$FAKE_ADB_REMOTE_DIR"

reset_fake_writers()
{
    local desired=${1:-$FAKE_ACTIVE_UNITS}
    local unit
    rm -f -- "$FAKE_WRITER_STATE_FILE.transition"
    : >"$FAKE_WRITER_STATE_FILE"
    for unit in $desired; do
        printf '%s\n' "$unit" >>"$FAKE_WRITER_STATE_FILE"
    done
}

reset_fake_writers

for failure in missing offline wrong-serial wrong-property-serial wrong-product non-root; do
    : >"$ADB_LOG"
    failure_archive="$tmpdir/adb-$failure.tar"
    case "$failure" in
        missing)
            expect_failure "missing selected ADB device" env \
                ADB_BIN="$ADB_BIN" ADB_LOG="$ADB_LOG" FAKE_ADB_OMIT_TARGET=1 \
                FAKE_ADB_MULTIPLE=1 \
                FAKE_ADB_MANIFEST="$fake_manifest" FAKE_ADB_DATA_TAR="$fake_data_tar" \
                "$scripts_dir/export-beluga-data-adb.sh" \
                --adb-serial TEST-123 --archive "$failure_archive" --execute
            ;;
        offline)
            expect_failure "offline selected ADB device" env \
                ADB_BIN="$ADB_BIN" ADB_LOG="$ADB_LOG" \
                FAKE_ADB_DEVICE_STATE=offline FAKE_ADB_MULTIPLE=1 \
                FAKE_ADB_MANIFEST="$fake_manifest" FAKE_ADB_DATA_TAR="$fake_data_tar" \
                "$scripts_dir/export-beluga-data-adb.sh" \
                --adb-serial TEST-123 --archive "$failure_archive" --execute
            ;;
        wrong-serial)
            expect_failure "wrong ADB serial" env \
                ADB_BIN="$ADB_BIN" ADB_LOG="$ADB_LOG" \
                FAKE_ADB_DEVICE_SERIAL=OTHER \
                FAKE_ADB_MANIFEST="$fake_manifest" FAKE_ADB_DATA_TAR="$fake_data_tar" \
                "$scripts_dir/export-beluga-data-adb.sh" \
                --adb-serial TEST-123 --archive "$failure_archive" --execute
            ;;
        wrong-property-serial)
            expect_failure "wrong ADB serial property" env \
                ADB_BIN="$ADB_BIN" ADB_LOG="$ADB_LOG" \
                FAKE_ADB_SERIALNO=OTHER \
                FAKE_ADB_MANIFEST="$fake_manifest" FAKE_ADB_DATA_TAR="$fake_data_tar" \
                "$scripts_dir/export-beluga-data-adb.sh" \
                --adb-serial TEST-123 --archive "$failure_archive" --execute
            ;;
        wrong-product)
            expect_failure "wrong ADB product" env \
                ADB_BIN="$ADB_BIN" ADB_LOG="$ADB_LOG" FAKE_ADB_PRODUCT=other \
                FAKE_ADB_MANIFEST="$fake_manifest" FAKE_ADB_DATA_TAR="$fake_data_tar" \
                "$scripts_dir/export-beluga-data-adb.sh" \
                --adb-serial TEST-123 --archive "$failure_archive" --execute
            ;;
        non-root)
            expect_failure "non-root ADB" env \
                ADB_BIN="$ADB_BIN" ADB_LOG="$ADB_LOG" FAKE_ADB_UID=1000 \
                FAKE_ADB_MANIFEST="$fake_manifest" FAKE_ADB_DATA_TAR="$fake_data_tar" \
                "$scripts_dir/export-beluga-data-adb.sh" \
                --adb-serial TEST-123 --archive "$failure_archive" --execute
            ;;
    esac
    [[ ! -e "$failure_archive" && ! -e "$failure_archive.sha256" ]] ||
        fail "$failure left an archive behind"
done

: >"$ADB_LOG"
expect_failure "colon in ADB export policy root" \
    "$scripts_dir/export-beluga-data-adb.sh" \
    --adb-serial TEST-123 \
    --archive "$tmpdir/adb-colon-policy.tar" \
    --policy "$colon_policy" \
    --execute

: >"$ADB_LOG"
dry_archive="$tmpdir/adb-export-dry.tar"
reset_fake_writers
FAKE_ADB_MULTIPLE=1 "$scripts_dir/export-beluga-data-adb.sh" \
    --adb-serial TEST-123 \
    --archive "$dry_archive" >/dev/null
[[ ! -e "$dry_archive" && ! -e "$dry_archive.sha256" ]] ||
    fail "ADB export dry-run created an archive"
if grep -Eq 'systemctl (stop|start) |Manager (StopUnit|StartUnit)' "$ADB_LOG"; then
    fail "ADB export dry-run changed writer state"
fi

: >"$ADB_LOG"
adb_archive="$tmpdir/adb-export.tar"
reset_fake_writers
FAKE_ADB_MULTIPLE=1 FAKE_ADB_REJECT_EXEC_IN=1 \
FAKE_TIMED_BUS_EMPTY_AFTER_USER_STOP=1 \
"$scripts_dir/export-beluga-data-adb.sh" \
    --adb-serial TEST-123 \
    --archive "$adb_archive" \
    --execute >/dev/null
"$scripts_dir/verify-beluga-data-archive.sh" \
    --archive "$adb_archive" --serial TEST-123 --quiet
[[ "$(stat -c '%a' "$adb_archive")" == "600" &&
   "$(stat -c '%a' "$adb_archive.sha256")" == "600" ]] ||
    fail "ADB archive or sidecar is not mode 0600"
for unit in user@1000.service bolide-powerd.service systemd-journald.service; do
    [[ "$(grep -c -- "systemctl stop $unit" "$ADB_LOG")" -eq 1 ]] ||
        fail "$unit was not stopped exactly once during export"
    [[ "$(grep -c -- "systemctl start $unit" "$ADB_LOG")" -eq 1 ]] ||
        fail "$unit was not restored exactly once after export"
done
for unit in systemd-journald-dev-log.socket systemd-journald.socket; do
    [[ "$(grep -c -- "systemctl stop $unit" "$ADB_LOG")" -eq 1 ]] ||
        fail "$unit trigger was not stopped exactly once during export"
    [[ "$(grep -c -- "systemctl start $unit" "$ADB_LOG")" -eq 1 ]] ||
        fail "$unit trigger was not restored exactly once after export"
done
timed_stop='StopUnit ss timed-qt5.service replace'
timed_start='StartUnit ss timed-qt5.service replace'
[[ "$(grep -cF "$timed_stop" "$ADB_LOG")" -eq 1 ]] ||
    fail "timed-qt5 was not stopped exactly once during export"
[[ "$(grep -cF "$timed_start" "$ADB_LOG")" -eq 1 ]] ||
    fail "timed-qt5 was not restored exactly once after export"
grep -Fq \
    'busctl --address=unix:path=/run/user/1000/bus --user get-property org.freedesktop.systemd1 /org/freedesktop/systemd1/unit/timed_2dqt5_2eservice org.freedesktop.systemd1.Unit ActiveState' \
    "$ADB_LOG" ||
    fail "timed-qt5 state was not queried on its direct user bus"
if grep -Eq 'systemctl (stop|start) timed-qt5\\.service' "$ADB_LOG"; then
    fail "timed-qt5 was controlled through root systemctl"
fi
stop_timed_line="$(grep -nF "$timed_stop" "$ADB_LOG" |
    head -1 | cut -d: -f1)"
stop_user_line="$(grep -nF 'systemctl stop user@1000.service' "$ADB_LOG" |
    head -1 | cut -d: -f1)"
stop_powerd_line="$(grep -nF 'systemctl stop bolide-powerd.service' "$ADB_LOG" |
    head -1 | cut -d: -f1)"
stop_journal_line="$(grep -nF \
    'systemctl stop systemd-journald.service' "$ADB_LOG" |
    head -1 | cut -d: -f1)"
[[ -n "$stop_timed_line" && -n "$stop_user_line" &&
   -n "$stop_powerd_line" && -n "$stop_journal_line" &&
   "$stop_timed_line" -lt "$stop_user_line" &&
   "$stop_user_line" -lt "$stop_powerd_line" &&
   "$stop_powerd_line" -lt "$stop_journal_line" ]] ||
    fail "ADB export did not stop writers in dependency-safe order"
start_journal_line="$(grep -nF \
    'systemctl start systemd-journald.service' "$ADB_LOG" |
    head -1 | cut -d: -f1)"
start_powerd_line="$(grep -nF \
    'systemctl start bolide-powerd.service' "$ADB_LOG" |
    head -1 | cut -d: -f1)"
start_user_line="$(grep -nF 'systemctl start user@1000.service' "$ADB_LOG" |
    head -1 | cut -d: -f1)"
start_timed_line="$(grep -nF "$timed_start" "$ADB_LOG" |
    head -1 | cut -d: -f1)"
[[ -n "$start_journal_line" && -n "$start_powerd_line" &&
   -n "$start_user_line" && -n "$start_timed_line" &&
   "$start_journal_line" -lt "$start_powerd_line" &&
   "$start_powerd_line" -lt "$start_user_line" &&
   "$start_user_line" -lt "$start_timed_line" ]] ||
    fail "ADB export did not restart writers in dependency-safe order"
[[ -z "$(find "$FAKE_ADB_REMOTE_DIR" -mindepth 1 -print -quit)" ]] ||
    fail "successful ADB export left remote temp files"
[[ "$(grep -c -- 'shell chmod 0600 /dev/shm/' "$ADB_LOG")" -eq 2 ]] ||
    fail "ADB export did not set both remote handoff files to 0600"

: >"$ADB_LOG"
inactive_archive="$tmpdir/adb-export-inactive-writers.tar"
reset_fake_writers 'bolide-powerd.service'
FAKE_ACTIVE_UNITS='bolide-powerd.service' \
FAKE_TIMED_BUS_UNAVAILABLE_WHEN_USER_INACTIVE=1 \
FAKE_ADB_REJECT_EXEC_IN=1 \
"$scripts_dir/export-beluga-data-adb.sh" \
    --adb-serial TEST-123 \
    --archive "$inactive_archive" \
    --execute >/dev/null
[[ "$(grep -c -- 'systemctl stop bolide-powerd.service' "$ADB_LOG")" -eq 1 ]] ||
    fail "active powerd was not stopped"
if grep -Eq 'systemctl (stop|start) (user@1000|systemd-journald)\\.service' \
    "$ADB_LOG" ||
   grep -Eq 'Manager (StopUnit|StartUnit).*timed-qt5.service' "$ADB_LOG";
then
    fail "an inactive writer was changed during export"
fi
[[ -z "$(find "$FAKE_ADB_REMOTE_DIR" -mindepth 1 -print -quit)" ]] ||
    fail "inactive-writer export left remote temp files"

: >"$ADB_LOG"
tar_failure_archive="$tmpdir/adb-export-tar-failure.tar"
reset_fake_writers
expect_failure "ADB tar stream failure" env \
    ADB_BIN="$ADB_BIN" ADB_LOG="$ADB_LOG" \
    FAKE_ADB_MANIFEST="$fake_manifest" FAKE_ADB_DATA_TAR="$fake_data_tar" \
    FAKE_ADB_REJECT_EXEC_IN=1 FAKE_ADB_TAR_FAIL=1 \
    "$scripts_dir/export-beluga-data-adb.sh" \
    --adb-serial TEST-123 --archive "$tar_failure_archive" --execute
[[ ! -e "$tar_failure_archive" &&
   ! -e "$tar_failure_archive.sha256" ]] ||
    fail "failed ADB tar stream left a local archive"
[[ -z "$(find "$FAKE_ADB_REMOTE_DIR" -mindepth 1 -print -quit)" ]] ||
    fail "failed ADB tar stream left remote temp files"
for unit in timed-qt5.service user@1000.service bolide-powerd.service \
    systemd-journald.service; do
    grep -Fxq "$unit" "$FAKE_WRITER_STATE_FILE" ||
        fail "$unit was not restored after export cleanup failure"
done

: >"$ADB_LOG"
reactivation_archive="$tmpdir/adb-export-reactivation.tar"
reactivation_error="$tmpdir/adb-export-reactivation.err"
reset_fake_writers
if FAKE_ADB_REJECT_EXEC_IN=1 \
   FAKE_REACTIVATE_TIMED_AFTER_USER_STOP=1 \
   "$scripts_dir/export-beluga-data-adb.sh" \
       --adb-serial TEST-123 \
       --archive "$reactivation_archive" \
       --execute > /dev/null 2>"$reactivation_error"; then
    fail "reactivated timed writer was accepted during export"
fi
grep -Fq 'writer reactivated or failed to stop: timed-qt5.service (active)' \
    "$reactivation_error" ||
    fail "timed reactivation assertion did not report the exact writer"
[[ ! -e "$reactivation_archive" &&
   ! -e "$reactivation_archive.sha256" ]] ||
    fail "reactivated timed writer left an archive"
for unit in timed-qt5.service user@1000.service bolide-powerd.service \
    systemd-journald.service; do
    grep -Fxq "$unit" "$FAKE_WRITER_STATE_FILE" ||
        fail "$unit was not restored after reactivation failure"
done

: >"$ADB_LOG"
before_tar_archive="$tmpdir/adb-export-before-tar-reactivation.tar"
before_tar_error="$tmpdir/adb-export-before-tar-reactivation.err"
reset_fake_writers
if FAKE_ADB_REJECT_EXEC_IN=1 \
   FAKE_REACTIVATE_TIMED_BEFORE_TAR=1 \
   "$scripts_dir/export-beluga-data-adb.sh" \
       --adb-serial TEST-123 \
       --archive "$before_tar_archive" \
       --execute > /dev/null 2>"$before_tar_error"; then
    fail "timed reactivation before tar was accepted during export"
fi
grep -Fq 'writer reactivated or failed to stop: timed-qt5.service (active)' \
    "$before_tar_error" ||
    fail "pre-tar timed reactivation assertion was not reported"
[[ ! -e "$before_tar_archive" &&
   ! -e "$before_tar_archive.sha256" ]] ||
    fail "pre-tar timed reactivation left an archive"
for unit in timed-qt5.service user@1000.service bolide-powerd.service \
    systemd-journald.service; do
    grep -Fxq "$unit" "$FAKE_WRITER_STATE_FILE" ||
        fail "$unit was not restored after pre-tar reactivation failure"
done

transition_archive="$tmpdir/adb-export-transition-during-tar.tar"
transition_error="$tmpdir/adb-export-transition-during-tar.err"
reset_fake_writers
if FAKE_WRITER_TRANSITION_DURING_TAR=1 \
   "$scripts_dir/export-beluga-data-adb.sh" \
       --adb-serial TEST-123 --archive "$transition_archive" \
       --execute >/dev/null 2>"$transition_error"; then
    fail "writer activation during tar left a successful export"
fi
grep -Fq 'writer reactivated or failed to stop: bolide-powerd.service (activating)' \
    "$transition_error" ||
    fail "writer activation during tar was not reported"
[[ ! -e "$transition_archive" && ! -e "$transition_archive.sha256" ]] ||
    fail "writer activation during tar left an archive"
grep -Fxq bolide-powerd.service "$FAKE_WRITER_STATE_FILE" ||
    fail "powerd was not restored after the export rejected its transition"

printf '== ADB restore streaming preflight ==\n'
: >"$ADB_LOG"
FAKE_ACTIVE_UNITS='timed-qt5.service user@1000.service bolide-powerd.service systemd-journald.service'
export FAKE_ACTIVE_UNITS
reset_fake_writers
FAKE_ADB_MULTIPLE=1 "$scripts_dir/restore-beluga-data.sh" \
    --transport adb \
    --adb-serial TEST-123 \
    --archive "$adb_archive" \
    --stop-writers \
    --execute >/dev/null
grep -Fq 'exec-in tar -xpf' "$ADB_LOG" ||
    fail "ADB restore did not use exec-in tar streaming"
grep -Fq 'exec-in bash -c' "$ADB_LOG" ||
    fail "ADB restore did not use exec-in manifest verification"
for unit in user@1000.service bolide-powerd.service systemd-journald.service; do
    [[ "$(grep -c -- "systemctl stop $unit" "$ADB_LOG")" -eq 1 ]] ||
        fail "$unit was not stopped exactly once during restore"
    [[ "$(grep -c -- "systemctl start $unit" "$ADB_LOG")" -eq 1 ]] ||
        fail "$unit was not restored exactly once after restore"
done
[[ "$(grep -cF "$timed_stop" "$ADB_LOG")" -eq 1 ]] ||
    fail "timed-qt5 was not stopped exactly once during restore"
[[ "$(grep -cF "$timed_start" "$ADB_LOG")" -eq 1 ]] ||
    fail "timed-qt5 was not restored exactly once after restore"
restore_timed_stop_line="$(grep -nF "$timed_stop" "$ADB_LOG" |
    head -1 | cut -d: -f1)"
restore_user_stop_line="$(grep -nF \
    'systemctl stop user@1000.service' "$ADB_LOG" |
    head -1 | cut -d: -f1)"
restore_user_start_line="$(grep -nF \
    'systemctl start user@1000.service' "$ADB_LOG" |
    head -1 | cut -d: -f1)"
restore_timed_start_line="$(grep -nF "$timed_start" "$ADB_LOG" |
    head -1 | cut -d: -f1)"
[[ -n "$restore_timed_stop_line" && -n "$restore_user_stop_line" &&
   -n "$restore_user_start_line" && -n "$restore_timed_start_line" &&
   "$restore_timed_stop_line" -lt "$restore_user_stop_line" &&
   "$restore_user_start_line" -lt "$restore_timed_start_line" ]] ||
    fail "restore did not order timed around the user manager"

: >"$ADB_LOG"
reset_fake_writers
expect_failure "ADB restore verification cleanup" env \
    ADB_BIN="$ADB_BIN" ADB_LOG="$ADB_LOG" \
    FAKE_ADB_MANIFEST="$fake_manifest" FAKE_ADB_DATA_TAR="$fake_data_tar" \
    FAKE_ADB_VERIFY_FAIL=1 \
    "$scripts_dir/restore-beluga-data.sh" \
    --transport adb --adb-serial TEST-123 \
    --archive "$adb_archive" \
    --stop-writers \
    --execute
for unit in timed-qt5.service user@1000.service bolide-powerd.service \
    systemd-journald.service; do
    grep -Fxq "$unit" "$FAKE_WRITER_STATE_FILE" ||
        fail "$unit was not restored after restore verification failure"
done

expect_failure "mixed restore transports" \
    "$scripts_dir/restore-beluga-data.sh" \
    --transport adb --adb-serial TEST-123 --host root@watch.test \
    --archive "$adb_archive"

: >"$ADB_LOG"
expect_failure "missing ADB restore target" env \
    ADB_BIN="$ADB_BIN" ADB_LOG="$ADB_LOG" FAKE_ADB_OMIT_TARGET=1 \
    FAKE_ADB_MULTIPLE=1 FAKE_ADB_MANIFEST="$fake_manifest" \
    FAKE_ADB_DATA_TAR="$fake_data_tar" \
    "$scripts_dir/restore-beluga-data.sh" \
    --transport adb --adb-serial TEST-123 --archive "$adb_archive" --execute

: >"$ADB_LOG"
expect_failure "offline ADB restore target" env \
    ADB_BIN="$ADB_BIN" ADB_LOG="$ADB_LOG" FAKE_ADB_DEVICE_STATE=offline \
    FAKE_ADB_MULTIPLE=1 FAKE_ADB_MANIFEST="$fake_manifest" \
    FAKE_ADB_DATA_TAR="$fake_data_tar" \
    "$scripts_dir/restore-beluga-data.sh" \
    --transport adb --adb-serial TEST-123 --archive "$adb_archive" --execute

: >"$ADB_LOG"
expect_failure "non-root ADB restore" env \
    ADB_BIN="$ADB_BIN" ADB_LOG="$ADB_LOG" FAKE_ADB_UID=1000 \
    FAKE_ADB_MANIFEST="$fake_manifest" FAKE_ADB_DATA_TAR="$fake_data_tar" \
    "$scripts_dir/restore-beluga-data.sh" \
    --transport adb --adb-serial TEST-123 --archive "$adb_archive" --execute

printf '== read-only power snapshot ==\n'
capture_parent="$tmpdir/captures"
mkdir -m 700 "$capture_parent"
host_image_manifest="$tmpdir/host-image.manifest"
printf 'test-only image manifest\n' >"$host_image_manifest"
: >"$ADB_LOG"
capture_result="$(FAKE_ADB_MULTIPLE=1 \
    "$scripts_dir/capture-beluga-power-state.sh" \
    --adb-serial TEST-123 \
    --output-dir "$capture_parent" \
    --image-manifest "$host_image_manifest" 2>/dev/null)"
capture_dir="${capture_result##* }"
[[ -d "$capture_dir" ]] ||
    fail "power-state capture directory was not created"
[[ "$(stat -c '%a' "$capture_dir")" == "700" ]] ||
    fail "power-state capture directory is not mode 0700"
if find "$capture_dir" -maxdepth 1 -type f ! -perm 0600 -print -quit |
    grep -q .; then
    fail "power-state capture contains a non-0600 file"
fi
for required_capture in \
    00-preflight.txt \
    04-usb-udc-gadget.txt \
    08-touch-cyttsp.txt \
    11-regulators.txt \
    12-rpm-stats.txt \
    13-clocks-selected.txt \
    15-gpu-venus-runtime.txt \
    capture-manifest.tsv \
    SHA256SUMS \
    SHA256SUMS.sha256; do
    [[ -f "$capture_dir/$required_capture" ]] ||
        fail "power-state capture is missing $required_capture"
done
(cd "$capture_dir" &&
    sha256sum -c SHA256SUMS >/dev/null &&
    sha256sum -c SHA256SUMS.sha256 >/dev/null)
grep -Fq 'MISSING /fake/node' "$capture_dir/04-usb-udc-gadget.txt" ||
    fail "missing-node output did not remain nonfatal"
grep -Fq '78d9000.usb' "$capture_dir/00-read-commands.txt" ||
    fail "USB electrical node was not planned"
grep -Fq 'dual_role_usb' "$capture_dir/00-read-commands.txt" ||
    fail "USB role state was not planned"
grep -Fq '3-0024' "$capture_dir/00-read-commands.txt" ||
    fail "cyttsp electrical node was not planned"
grep -Fq 'rpm_master_stats' "$capture_dir/00-read-commands.txt" ||
    fail "RPM evidence node was not planned"
grep -Fq 'regulator_summary' "$capture_dir/00-read-commands.txt" ||
    fail "regulator evidence node was not planned"
grep -Fq 'image-manifest' "$capture_dir/17-host-artifacts.txt" ||
    fail "host image hash was not recorded"

mutation_pattern='systemctl[[:space:]]+(stop|start|restart|mask|unmask)|(^|[;|[:space:]])tee([[:space:]]|$)|(^|[;|[:space:]])(mount|modprobe|rmmod|setprop|fastboot)([[:space:]]|$)|wake_unlock|adb[[:space:]]+reboot|sqlite|(^|[[:space:]])(SELECT|INSERT)([[:space:]]|$)|echo[^;|&]* /sys|>[[:space:]]*/sys|echo[^;|&]*input_suspend|>[[:space:]]*/sys/[^[:space:];]*input_suspend'
if grep -REiq "$mutation_pattern" "$ADB_LOG" "$capture_dir"; then
    grep -REin "$mutation_pattern" "$ADB_LOG" "$capture_dir" >&2 || true
    fail "read-only capture issued or recorded a mutating command"
fi
while IFS= read -r adb_call; do
    [[ "$adb_call" == "devices -l" || "$adb_call" == "-s TEST-123 "* ]] ||
        fail "capture used an unbound or unexpected ADB command: $adb_call"
done <"$ADB_LOG"

: >"$ADB_LOG"
expect_failure "missing power-state target" env \
    ADB_BIN="$ADB_BIN" ADB_LOG="$ADB_LOG" FAKE_ADB_OMIT_TARGET=1 \
    FAKE_ADB_MULTIPLE=1 \
    "$scripts_dir/capture-beluga-power-state.sh" \
    --adb-serial TEST-123 --output-dir "$capture_parent"
: >"$ADB_LOG"
expect_failure "offline power-state target" env \
    ADB_BIN="$ADB_BIN" ADB_LOG="$ADB_LOG" \
    FAKE_ADB_DEVICE_STATE=offline FAKE_ADB_MULTIPLE=1 \
    "$scripts_dir/capture-beluga-power-state.sh" \
    --adb-serial TEST-123 --output-dir "$capture_parent"
: >"$ADB_LOG"
expect_failure "wrong power-state product" env \
    ADB_BIN="$ADB_BIN" ADB_LOG="$ADB_LOG" FAKE_ADB_PRODUCT=other \
    "$scripts_dir/capture-beluga-power-state.sh" \
    --adb-serial TEST-123 --output-dir "$capture_parent"
: >"$ADB_LOG"
expect_failure "non-root power-state shell" env \
    ADB_BIN="$ADB_BIN" ADB_LOG="$ADB_LOG" FAKE_ADB_UID=1000 \
    "$scripts_dir/capture-beluga-power-state.sh" \
    --adb-serial TEST-123 --output-dir "$capture_parent"

: >"$ADB_LOG"
dry_run_output="$tmpdir/capture-dry-run.txt"
"$scripts_dir/capture-beluga-power-state.sh" \
    --adb-serial TEST-123 --dry-run >"$dry_run_output"
[[ ! -s "$ADB_LOG" ]] ||
    fail "capture dry-run issued an ADB command"
grep -Fq '78d9000.usb' "$dry_run_output" ||
    fail "capture dry-run omitted the USB electrical plan"

: >"$ADB_LOG"
attribution_dry_run="$tmpdir/capture-attribution-dry-run.txt"
"$scripts_dir/capture-beluga-power-state.sh" \
    --adb-serial TEST-123 --attribution --dry-run >"$attribution_dry_run"
[[ ! -s "$ADB_LOG" ]] ||
    fail "attribution dry-run issued an ADB command"
for required in GetCurrentState GetBatteryHealth GetNameOwner \
    org.nemomobile.compositor native-suspend-service-state \
    /sys/power/autosleep /sys/power/state; do
    grep -Fq "$required" "$attribution_dry_run" ||
        fail "native attribution omitted $required"
done
if grep -Eiq "$mutation_pattern" "$attribution_dry_run"; then
    fail "native attribution planned a mutating command"
fi
grep -Fq -- '--auto-start=no' "$attribution_dry_run" ||
    fail "native attribution omitted its no-activation guard"

: >"$ADB_LOG"
capture_stdout="$tmpdir/capture-stdout.txt"
FAKE_ADB_MULTIPLE=1 \
"$scripts_dir/capture-beluga-power-state.sh" \
    --adb-serial TEST-123 --stdout >"$capture_stdout"
grep -Fq '=== SHA256SUMS ===' "$capture_stdout" ||
    fail "stdout capture did not include its checksum manifest"

printf '== restore streaming preflight ==\n'
cat >"$tmpdir/ssh" <<'EOF'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >>"$SSH_LOG"
command_text="${!#}"
case "$command_text" in
    *"getprop ro.product.device"*) echo beluga ;;
    *"getprop ro.serialno"*) echo TEST-123 ;;
    *"id -u"*) echo 0 ;;
    *"for c in awk bash busctl id sha256sum stat sync systemctl tar"*) echo ok ;;
    *"busctl "*"get-property"*|*"systemctl show "*"ActiveState"*)
        if [[ "$command_text" == *busctl* ]]; then
            echo 's "inactive"'
        else
            echo inactive
        fi
        ;;
    *"tar -xpf"*|*'first=1'*) cat >/dev/null ;;
esac
EOF
chmod +x "$tmpdir/ssh"
export SSH_LOG="$tmpdir/ssh.log"
export SSH_BIN="$tmpdir/ssh"

: >"$SSH_LOG"
"$scripts_dir/restore-beluga-data.sh" \
    --archive "$archive" \
    --serial TEST-123 \
    --host root@watch.test \
    --execute >/dev/null
grep -Fq 'tar -xpf' "$SSH_LOG" ||
    fail "restore did not stream through the allowlisted tar command"

printf '== post-flash final service gate ==\n'
"$script_dir/test-assert-beluga-final-services.sh"

printf '== host-only 168-hour proof ==\n'
"$script_dir/test-verify-beluga-168h-evidence.sh"

printf '== offline power attribution ==\n'
python3 "$script_dir/test-compare-beluga-power-state.py"

printf 'All local Beluga tooling tests passed.\n'
