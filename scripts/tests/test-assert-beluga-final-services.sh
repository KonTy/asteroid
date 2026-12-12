#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
scripts_dir="$(cd -- "$script_dir/.." && pwd)"
runner="$scripts_dir/assert-beluga-final-services.sh"
tmpdir=""

cleanup() {
    if [[ -n "$tmpdir" && -d "$tmpdir" &&
          "${FINAL_SERVICES_KEEP_TEST_TMP:-0}" != "1" ]]; then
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

bash -n "$runner"
[[ -x "$runner" ]] ||
    fail "final service audit is not executable"

tmpdir="$(mktemp -d)"
mkdir -m 700 "$tmpdir/bin" "$tmpdir/output"
fake_adb="$tmpdir/bin/adb"
adb_log="$tmpdir/adb.log"
expected_boot_id=00000000-0000-4000-8000-000000000123
candidate_id=integrated-candidate
run_id=beluga-168h-test

cat >"$fake_adb" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail

printf '%q ' "$@" >>"$FINAL_ADB_LOG"
printf '\n' >>"$FINAL_ADB_LOG"

if [[ "${1:-}" == "devices" ]]; then
    printf 'List of devices attached\n'
    printf '231aef53\tdevice product:beluga model:OPPO_WATCH\n'
    exit 0
fi

[[ "${1:-}" == "-s" && "${2:-}" == "231aef53" ]] || exit 91
shift 2
[[ "${1:-}" == "exec-out" ]] || exit 92
shift
[[ "${1:-}" == "sh" && "${2:-}" == "-c" ]] || exit 93
shift 2
remote=${1:-}

mutation_pattern='systemctl[[:space:]]+(start|stop|restart|mask|unmask|enable|disable)|(^|[;|[:space:]])(setprop|modprobe|rmmod|reboot)([[:space:]]|$)|(^|[;|[:space:]])tee[[:space:]]+[^;|&]*/sys|wake_unlock|>[[:space:]]*/sys'
normalized_remote="$(printf '%s' "$remote" | tr '\n' ' ')"
if grep -Eiq "$mutation_pattern" <<<"$normalized_remote"; then
    printf 'mutation refused: %s\n' "$remote" >&2
    exit 94
fi

case "$remote" in
    "getprop ro.product.device") printf 'beluga\n' ;;
    "getprop ro.serialno") printf '231aef53\n' ;;
    "id -u") printf '0\n' ;;
    "getprop oppo.hw_id")
        case "${FINAL_FAULT:-}" in
            empty-hw-property|duplicate-hw) ;;
            wrong-hw-property) printf '11\n' ;;
            *) printf '10\n' ;;
        esac
        ;;
    "cat /proc/cmdline")
        printf 'androidboot.hardware=beluga oppo.hw_id=10'
        if [[ "${FINAL_FAULT:-}" == "duplicate-hw" ]]; then
            printf ' oppo.hw_id=10'
        fi
        printf '\n'
        ;;
    "cat /proc/sys/kernel/random/boot_id")
        if [[ "${FINAL_FAULT:-}" == "wrong-boot" ]]; then
            printf '00000000-0000-4000-8000-000000000999\n'
        else
            printf '00000000-0000-4000-8000-000000000123\n'
        fi
        ;;
    *"GetNameOwner string:com.nokia.mce"*)
        if [[ "${FINAL_FAULT:-}" == "mce-owner" ]]; then
            printf 'method return\n   string ":1.999"\n'
        else
            printf 'method return\n   string ":1.77"\n'
        fi
        ;;
    *"GetNameOwner string:org.bolideos.powerd"*)
        printf 'method return\n   string ":1.77"\n'
        ;;
    *"com.nokia.mce.request.get_display_status"*)
        if [[ "${FINAL_FAULT:-}" == "mce-display" ]]; then
            printf 'method return\n   string \"on\"\n'
        else
            printf 'method return\n   string \"off\"\n'
        fi
        ;;
    *"ProfileManager.GetCurrentState"*)
        fault=${FINAL_FAULT:-}
        wifi_state=faulted
        [[ "$fault" != "synthesized-active" ]] || wifi_state=active
        state=$(
            jq -cn \
                --arg wifi_state "$wifi_state" \
                '{
                    active_profile:"week",
                    battery:{
                        level:88,
                        charging:false,
                        charger_connected:true,
                        hardware_revision:"A",
                        design_capacity_mah:300,
                        capacity_source:"beluga_hardware_revision"
                    },
                    display:{
                        state_status:"applied",
                        display_on:false
                    },
                    subsystems:{
                        initialized:true,
                        sensor_startup_reset_complete:true,
                        transitioning:false,
                        retry_pending:false,
                        async_retry_pending:false,
                        async_attempts:0,
                        last_error:"",
                        states:{
                            wifi:{
                                state:$wifi_state,
                                reason:(if $wifi_state == "faulted" then
                                    "hardware-faulted:wcnss-state-not-offline:OFFLINING"
                                    else "ready" end),
                                hardware_state:(if $wifi_state == "faulted" then
                                    "faulted"
                                    else "active" end),
                                hardware_reason:(if $wifi_state == "faulted" then
                                    "wcnss-state-not-offline:OFFLINING"
                                    else "ready" end)
                            },
                            audio:{
                                state:"faulted",
                                reason:"hardware-faulted:audio-modem-state-not-offline:OFFLINING",
                                hardware_state:"faulted",
                                hardware_reason:"audio-modem-state-not-offline:OFFLINING"
                            },
                            modem:{
                                state:"faulted",
                                reason:"hardware-faulted:modem-state-not-offline:OFFLINING",
                                hardware_state:"faulted",
                                hardware_reason:"modem-state-not-offline:OFFLINING"
                            },
                            touch:{
                                state:"inactive",
                                reason:"consumers-stopped-hardware-stopped",
                                hardware_state:"inactive",
                                hardware_reason:"stopped",
                                sleep_status:"off",
                                gesture:"0x01"
                            }
                        }
                    },
                    user_lifecycle:{
                        started:true,
                        startup_reconstruction_pending:false,
                        system_wake_pending:false,
                        warmup_pending:false,
                        mce_retry_scheduled:false,
                        mode:"week",
                        desired:"off",
                        applied:"off",
                        stop_lock_present:false
                    }
                }'
        )
        printf 'method return\n   string %s\n' \
            "$(printf '%s' "$state" | jq -Rs .)"
        ;;
    *"BOLIDE_FINAL_SERVICES_READ_ONLY"*)
        [[ "${FINAL_FAULT:-}" != "composite-read-fail" ]] ||
            exit 95
        active_units='
            dsme.service
            android-init.service
            usb-moded.service
            android-tools-adbd.service
            bolide-powerd.service
            suspend-helper.service
            bolide-user-lifecycle-init.service
            bolide-user-warm.service
            user@1000.service
        '
        emit_unit() {
            unit=$1
            load=loaded
            file_state=disabled
            active=inactive
            sub=dead
            fragment="/usr/lib/systemd/system/$unit"
            after=
            for candidate in $active_units; do
                [[ "$candidate" != "$unit" ]] || {
                    active=active
                    file_state=enabled
                    sub=exited
                    [[ "$unit" != "mce.service" &&
                       "$unit" != "android-init.service" &&
                       "$unit" != "dsme.service" &&
                       "$unit" != "usb-moded.service" &&
                       "$unit" != "android-tools-adbd.service" &&
                       "$unit" != "bolide-powerd.service" ]] ||
                        sub=running
                }
            done
            [[ "$unit" != "bolide-user-policy.path" ]] || {
                active=active
                sub=waiting
                file_state=enabled
            }
            [[ "$unit" != "bolide-user-policy.service" ]] ||
                after="dbus.service systemd-logind.service bolide-powerd.service"
            [[ "$unit" != "bolide-powerd.service" ]] ||
                after="dbus.service"
            if [[ "$unit" == "mce.service" ]]; then
                load=masked
                file_state=masked
                active=inactive
                sub=dead
                fragment=/etc/systemd/system/mce.service
            fi
            printf 'unit\t%s\tLoadState\t%s\n' "$unit" "$load"
            printf 'unit\t%s\tUnitFileState\t%s\n' "$unit" "$file_state"
            printf 'unit\t%s\tActiveState\t%s\n' "$unit" "$active"
            printf 'unit\t%s\tSubState\t%s\n' "$unit" "$sub"
            printf 'unit\t%s\tFragmentPath\t%s\n' "$unit" "$fragment"
            printf 'unit\t%s\tAfter\t%s\n' "$unit" "$after"
        }
        emit_state() {
            name=$1 state=$2 reason=$3
            printf 'state\t%s\tstate\t%s\n' "$name" "$state"
            printf 'state\t%s\treason\t%s\n' "$name" "$reason"
        }
        emit_metric() {
            printf 'metric\t%s\t%s\n' "$1" "$2"
        }

        [[ "${FINAL_FAULT:-}" != "unit-active" ]] ||
            active_units="$active_units bolide-subsystem@wifi.service"
        for unit in \
            mce.service dsme.service android-init.service usb-moded.service \
            android-tools-adbd.service bolide-powerd.service \
            suspend-helper.service bolide-user-lifecycle-init.service \
            bolide-user-warm.service \
            bolide-user-policy.path bolide-user-policy.service \
            bolide-user-restore.service user@1000.service \
            bolide-subsystem@wifi.service bolide-hardware@wifi.service \
            bolide-subsystem@audio.service bolide-hardware@audio.service \
            bolide-subsystem@modem.service bolide-hardware@modem.service \
            bolide-subsystem@touch.service bolide-hardware@touch.service; do
            emit_unit "$unit"
        done

        emit_state wifi faulted \
            hardware-faulted:wcnss-state-not-offline:OFFLINING
        emit_state hardware-wifi faulted \
            wcnss-state-not-offline:OFFLINING
        emit_state audio faulted \
            hardware-faulted:audio-modem-state-not-offline:OFFLINING
        emit_state hardware-audio faulted \
            audio-modem-state-not-offline:OFFLINING
        emit_state modem faulted \
            hardware-faulted:modem-state-not-offline:OFFLINING
        emit_state hardware-modem faulted \
            modem-state-not-offline:OFFLINING
        emit_state touch inactive consumers-stopped-hardware-stopped
        emit_state hardware-touch inactive stopped
        emit_state suspend active autosleep-native-powerd-compositor-ready

        wake_count=0
        module_count=0
        loader=missing
        path_after=0
        governor=schedutil
        wcnss_state=OFFLINING
        modem_state=OFFLINING
        user_linger=yes
        user_unit_state=active
        user_shell_state='s "active"'
        compositor_owner=true
        compositor_interface=true
        [[ "${FINAL_FAULT:-}" != "wake" ]] || wake_count=1
        [[ "${FINAL_FAULT:-}" != "audio-modules" ]] || module_count=1
        [[ "${FINAL_FAULT:-}" != "loader" ]] || loader=1
        [[ "${FINAL_FAULT:-}" != "path-order" ]] || path_after=1
        [[ "${FINAL_FAULT:-}" != "cpu-policy" ]] || governor=performance
        [[ "${FINAL_FAULT:-}" != "wcnss-online" ]] || wcnss_state=ONLINE
        [[ "${FINAL_FAULT:-}" != "user-linger" ]] || user_linger=no
        [[ "${FINAL_FAULT:-}" != "user-unit" ]] || \
            user_unit_state=inactive
        [[ "${FINAL_FAULT:-}" != "user-shell" ]] || \
            user_shell_state='s "inactive"'
        [[ "${FINAL_FAULT:-}" != "compositor-owner" ]] || \
            compositor_owner=false
        [[ "${FINAL_FAULT:-}" != "compositor-interface" ]] || \
            compositor_interface=false

        emit_metric boot_id 00000000-0000-4000-8000-000000000123
        emit_metric captured_epoch_ms 1760604800000
        emit_metric uptime_seconds 604900.0
        emit_metric product beluga
        emit_metric serial 231aef53
        emit_metric autosleep mem
        emit_metric osrelease 4.9.112
        emit_metric lifecycle_desired off
        emit_metric lifecycle_applied off
        emit_metric lifecycle_mode week
        emit_metric lifecycle_reason week-idle-applied
        emit_metric user_linger "$user_linger"
        emit_metric user_unit_state "$user_unit_state"
        emit_metric user_shell_state "$user_shell_state"
        emit_metric compositor_owner "$compositor_owner"
        emit_metric compositor_interface "$compositor_interface"
        emit_metric rmt_storage stopped
        emit_metric path_after_count "$path_after"
        emit_metric policy_after \
            "dbus.service systemd-logind.service bolide-powerd.service"
        emit_metric powerd_after \
            "dbus.service"
        emit_metric audio_module_count "$module_count"
        emit_metric audio_loader_count 0
        emit_metric wlan_module_count 0
        emit_metric apr_driver_count 2
        emit_metric adsp_loader_control "$loader"
        emit_metric wcnss_state "$wcnss_state"
        emit_metric modem_state "$modem_state"
        emit_metric touch_device \
            /sys/devices/platform/soc/78b7000.i2c/i2c-3/3-0024
        emit_metric touch_driver cyttsp5_i2c_adapter
        emit_metric touch_easy 0
        emit_metric touch_gesture 0x01
        emit_metric touch_sleep off
        emit_metric wake_lock_count "$wake_count"
        emit_metric wake_locks "$([[ "$wake_count" == 0 ]] && printf '' ||
            printf 'mce_mux')"
        emit_metric mce_mux_present "$wake_count"
        emit_metric cpu_online 0
        emit_metric cpu0_governor "$governor"
        emit_metric online_cpu_count 1
        emit_metric suspend_success 1000
        emit_metric suspend_fail 0
        emit_metric suspend_failed_freeze 0
        emit_metric suspend_failed_prepare 0
        emit_metric suspend_failed_suspend 0
        emit_metric suspend_failed_resume 0
        emit_metric rpm_apss_xo_ticks 11614000000000
        ;;
    *) exit 96 ;;
esac
EOF
chmod 0755 "$fake_adb"

run_audit() {
    FINAL_ADB_LOG="$adb_log" ADB_BIN="$fake_adb" \
        "$runner" --adb-serial 231aef53 \
        --expected-boot-id "$expected_boot_id" \
        --candidate-id "$candidate_id" --run-id "$run_id" \
        --output-dir "$tmpdir/output"
}

: >"$adb_log"
expect_failure "missing final boot identity" env \
    FINAL_ADB_LOG="$adb_log" ADB_BIN="$fake_adb" \
    "$runner" --adb-serial 231aef53 --output-dir "$tmpdir/output"
[[ ! -s "$adb_log" ]] ||
    fail "missing identity guard contacted ADB"

dry_run="$tmpdir/dry-run.txt"
: >"$adb_log"
"$runner" --adb-serial 231aef53 \
    --expected-boot-id "$expected_boot_id" \
    --candidate-id "$candidate_id" --run-id "$run_id" \
    --dry-run >"$dry_run"
[[ ! -s "$adb_log" ]] ||
    fail "dry-run contacted ADB"
grep -Fq 'expected boot' "$dry_run" ||
    fail "dry-run omitted the final-boot gate"
grep -Fq 'No write-capable' "$dry_run" ||
    fail "dry-run omitted the read-only fence"

: >"$adb_log"
audit_result="$(run_audit)"
[[ -d "$audit_result" ]] ||
    fail "valid final-service audit did not produce evidence"
for artifact in 00-read-plan.txt 10-runtime.tsv 11-powerd-state.json \
    12-mce-display.txt assertions.txt SHA256SUMS; do
    [[ -f "$audit_result/$artifact" ]] ||
        fail "final-service audit omitted $artifact"
done
grep -Fq 'PASS boot_id exact' "$audit_result/assertions.txt" ||
    fail "final-service audit did not record boot identity assertion"
grep -Fq "candidate_id=$candidate_id" "$audit_result/00-read-plan.txt" ||
    fail "final-service audit omitted candidate identity"
grep -Fq "run_id=$run_id" "$audit_result/00-read-plan.txt" ||
    fail "final-service audit omitted run identity"
grep -Fq $'metric\tcaptured_epoch_ms\t' "$audit_result/10-runtime.tsv" ||
    fail "final-service audit omitted the boundary timestamp"
grep -Fq $'metric\trpm_apss_xo_ticks\t' "$audit_result/10-runtime.tsv" ||
    fail "final-service audit omitted the suspend residency counter"

fallback_result="$(FINAL_FAULT=empty-hw-property run_audit)"
grep -Fxq $'metric\thw_id\t10' "$fallback_result/10-runtime.tsv" ||
    fail "cmdline fallback did not record numeric hardware revision"

mutation_pattern='systemctl[[:space:]]+(start|stop|restart|mask|unmask|enable|disable)|(^|[;|[:space:]])(setprop|modprobe|rmmod|reboot)([[:space:]]|$)|wake_unlock|>[[:space:]]*/sys|autosleep[^;]*>'
if grep -Eiq "$mutation_pattern" "$adb_log"; then
    fail "final-service audit attempted a mutating command"
fi

for fault in \
    wrong-boot wrong-hw-property duplicate-hw unit-active wake audio-modules loader path-order \
    cpu-policy wcnss-online synthesized-active user-linger user-unit \
    user-shell compositor-owner compositor-interface mce-owner mce-display \
    composite-read-fail; do
    : >"$adb_log"
    expect_failure "$fault final-service truth" env \
        FINAL_ADB_LOG="$adb_log" ADB_BIN="$fake_adb" \
        FINAL_FAULT="$fault" \
        "$runner" --adb-serial 231aef53 \
        --expected-boot-id "$expected_boot_id" \
        --candidate-id "$candidate_id" --run-id "$run_id" \
        --output-dir "$tmpdir/output"
done

printf 'final service audit branch tests: ok\n'
