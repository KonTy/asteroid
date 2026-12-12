#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

adb_bin="${ADB_BIN:-adb}"
serial=""
expected_boot_id=""
candidate_id=""
run_id=""
output_base="$PWD"
timeout_seconds=8
dry_run=0
audit_dir=""
runtime_file=""
powerd_file=""
mce_file=""
verified_hw_id=""

usage() {
    cat <<'EOF'
Usage: assert-beluga-final-services.sh \
  --adb-serial 231aef53 --expected-boot-id BOOT_ID [options]

Run the read-only post-flash Beluga service gate only after the coordinator
has announced the exact boot ID for the restored final boot. The gate refuses
to contact ADB without that identity. It never starts, stops, restarts,
enables, disables, masks, or writes a service, wake, sensor, radio, display,
CPU or lifecycle control node.

Options:
  --adb-serial SERIAL       Exact watch serial; only 231aef53 is accepted
  --expected-boot-id UUID   Coordinator-announced final-boot identity
  --candidate-id ID         Candidate identity recorded by 168-hour boundaries
  --run-id ID               Run identity recorded by 168-hour boundaries
  --output-dir DIR          Parent for a 0700 evidence directory (default: cwd)
  --timeout SECONDS         Per-node ADB timeout (default: 8)
  --dry-run                 Print the bounded read plan; issue no ADB command
  -h, --help                Show this help
EOF
}

fatal() {
    printf 'FATAL: %s\n' "$*" >&2
    exit 1
}

need_command() {
    command -v "$1" >/dev/null 2>&1 ||
        fatal "required command is unavailable: $1"
}

adb_read() {
    local command=$1
    timeout --signal=TERM --kill-after=1 "$timeout_seconds" \
        "$adb_bin" -s "$serial" exec-out sh -c "$command"
}

preflight_target() {
    local rows product reported root hw boot_id cmdline token
    local -a tokens=() hw_args=()
    rows="$(
        timeout --signal=TERM --kill-after=1 "$timeout_seconds" \
            "$adb_bin" devices -l |
            awk -v serial="$serial" \
                'NR > 1 && $1 == serial { print $2 }'
    )"
    [[ "$rows" == "device" ]] ||
        fatal "serial 231aef53 is not the exact online ADB device"
    product="$(adb_read 'getprop ro.product.device')" || fatal "product read failed"
    reported="$(adb_read 'getprop ro.serialno')" || fatal "serial read failed"
    root="$(adb_read 'id -u')" || fatal "root read failed"
    hw="$(adb_read 'getprop oppo.hw_id')" || fatal "hardware ID read failed"
    if [[ -z "$hw" ]]; then
        cmdline="$(adb_read 'cat /proc/cmdline')" ||
            fatal "hardware ID property is empty and cmdline read failed"
        read -r -a tokens <<<"$cmdline"
        for token in "${tokens[@]}"; do
            case "$token" in
                oppo.hw_id=*) hw_args+=("${token#oppo.hw_id=}") ;;
            esac
        done
        ((${#hw_args[@]} == 1)) ||
            fatal "hardware ID property is empty and cmdline ID is missing or ambiguous"
        hw="${hw_args[0]}"
    fi
    boot_id="$(adb_read 'cat /proc/sys/kernel/random/boot_id')" ||
        fatal "boot identity read failed"
    [[ "$product" == "beluga" &&
       "$reported" == "$serial" &&
       "$root" == "0" &&
       ( "$hw" == "10" || "$hw" == "a" || "$hw" == "A" ) ]] ||
        fatal "Beluga product/serial/root/hardware identity failed"
    [[ "$boot_id" == "$expected_boot_id" ]] ||
        fatal "live boot identity '$boot_id' does not match '$expected_boot_id'"
    verified_hw_id=10
}

parse_dbus_string() {
    local raw literal decoded
    raw="$(cat)"
    literal="$(
        sed -n 's/^[[:space:]]*string[[:space:]]\+//p' <<<"$raw" |
            tail -n 1
    )"
    [[ -n "$literal" ]] ||
        fatal "D-Bus response has no returned string"
    if decoded="$(jq -Rr 'fromjson' <<<"$literal" 2>/dev/null)"; then
        jq -c . <<<"$decoded"
        return 0
    fi
    [[ "${literal:0:1}" == '"' && "${literal: -1}" == '"' ]] ||
        fatal "D-Bus string is neither quoted JSON nor raw JSON"
    jq -c . <<<"${literal:1:${#literal}-2}"
}

dbus_json() {
    local method=$1
    adb_read \
        "dbus-send --system --print-reply --reply-timeout=5000 \
--dest=org.bolideos.powerd /org/bolideos/powerd \
org.bolideos.powerd.ProfileManager.$method" |
        parse_dbus_string
}

runtime_value() {
    local file=$1 category=$2 name=$3 field=${4:-}
    awk -F '\t' -v category="$category" -v name="$name" -v field="$field" '
        $1 == category && $2 == name && (field == "" || $3 == field) {
            if (found++) exit 2
            print field == "" ? $3 : $4
            good = 1
        }
        END {
            if (!good || found != 1) exit 1
        }
    ' "$file"
}

assert_metric() {
    local name=$1 expected=$2 actual
    actual="$(runtime_value "$runtime_file" metric "$name")" ||
        fatal "metric '$name' is missing or ambiguous"
    [[ "$actual" == "$expected" ]] ||
        fatal "metric '$name' is '$actual', expected '$expected'"
}

assert_metric_choice() {
    local name=$1 actual
    shift
    actual="$(runtime_value "$runtime_file" metric "$name")" ||
        fatal "metric '$name' is missing or ambiguous"
    local choice
    for choice in "$@"; do
        [[ "$actual" == "$choice" ]] && return 0
    done
    fatal "metric '$name' is '$actual', expected one of: $*"
}

assert_unit() {
    local unit=$1 property=$2 expected=$3 actual
    actual="$(runtime_value "$runtime_file" unit "$unit" "$property")" ||
        fatal "unit '$unit' $property is missing or ambiguous"
    [[ "$actual" == "$expected" ]] ||
        fatal "unit '$unit' $property is '$actual', expected '$expected'"
}

assert_unit_not_active() {
    local unit=$1 actual
    actual="$(runtime_value "$runtime_file" unit "$unit" ActiveState)" ||
        fatal "unit '$unit' ActiveState is missing or ambiguous"
    [[ "$actual" == "inactive" || "$actual" == "failed" ]] ||
        fatal "unit '$unit' is active or ambiguous: '$actual'"
}

assert_state_pair() {
    local subsystem=$1 state=$2 reason=$3 actual
    actual="$(runtime_value "$runtime_file" state "$subsystem" state)" ||
        fatal "state '$subsystem' is missing or ambiguous"
    [[ "$actual" == "$state" ]] ||
        fatal "state '$subsystem' is '$actual', expected '$state'"
    actual="$(runtime_value "$runtime_file" state "$subsystem" reason)" ||
        fatal "reason '$subsystem' is missing or ambiguous"
    [[ "$actual" == "$reason" ]] ||
        fatal "reason '$subsystem' is '$actual', expected '$reason'"
}

assert_post_offline_pair() {
    local subsystem=$1 expected_verified=$2
    local state reason hardware_state hardware_reason
    state="$(runtime_value "$runtime_file" state "$subsystem" state)" ||
        fatal "$subsystem state is missing"
    reason="$(runtime_value "$runtime_file" state "$subsystem" reason)" ||
        fatal "$subsystem reason is missing"
    hardware_state="$(runtime_value "$runtime_file" state \
        "hardware-$subsystem" state)" ||
        fatal "hardware-$subsystem state is missing"
    hardware_reason="$(runtime_value "$runtime_file" state \
        "hardware-$subsystem" reason)" ||
        fatal "hardware-$subsystem reason is missing"
    if [[ "$state" == "inactive" && "$hardware_state" == "inactive" &&
          "$reason" == "consumers-stopped-hardware-stopped" &&
          "$hardware_reason" == "$expected_verified" ]]; then
        return 0
    fi
    [[ "$state" == "degraded" && "$hardware_state" == "degraded" &&
       "$hardware_reason" == "$subsystem-collapse-"* &&
       "$reason" == "consumers-stopped;hardware-degraded:$hardware_reason" ]] ||
        fatal "$subsystem state is not post-OFFLINE terminal truth"
}

assert_pil_pair() {
    local subsystem=$1 raw_metric=$2 raw_state pending_reason
    local expected_verified=$3
    raw_state="$(runtime_value "$runtime_file" metric "$raw_metric")" ||
        fatal "$raw_metric is missing"
    case "$raw_state" in
        OFFLINE)
            assert_post_offline_pair "$subsystem" "$expected_verified"
            ;;
        OFFLINING)
            pending_reason=${4:?}
            assert_state_pair "$subsystem" faulted \
                "hardware-faulted:$pending_reason"
            assert_state_pair "hardware-$subsystem" faulted \
                "$pending_reason"
            ;;
        *)
            fatal "$raw_metric is '$raw_state', not OFFLINE/OFFLINING"
            ;;
    esac
}

capture_remote_state() {
    local remote
    remote="$(cat <<'REMOTE'
# BOLIDE_FINAL_SERVICES_READ_ONLY
set -eu

emit_metric() {
    printf 'metric\t%s\t%s\n' "$1" "$2"
}

read_required() {
    path=$1
    [ -r "$path" ] || {
        printf 'required file is missing or unreadable: %s\n' "$path" >&2
        exit 70
    }
    value=$(cat "$path") || exit 71
    printf '%s' "$value" | tr '\n\t\r' '  '
}

emit_unit() {
    unit=$1
    for property in LoadState UnitFileState ActiveState SubState FragmentPath After; do
        value=$(systemctl --no-pager show "$unit" \
            --property="$property" --value) || exit 72
        value=$(printf '%s' "$value" | tr '\n\t\r' '  ')
        printf 'unit\t%s\t%s\t%s\n' "$unit" "$property" "$value"
    done
}

emit_state() {
    name=$1
    value=$(read_required "/run/bolide/subsystems/$name.state")
    reason=$(read_required "/run/bolide/subsystems/$name.reason")
    printf 'state\t%s\tstate\t%s\n' "$name" "$value"
    printf 'state\t%s\treason\t%s\n' "$name" "$reason"
}

emit_metric boot_id "$(read_required /proc/sys/kernel/random/boot_id)"
emit_metric captured_epoch_ms "$(( $(date +%s) * 1000 ))"
emit_metric uptime_seconds "$(cut -d" " -f1 /proc/uptime)"
emit_metric product "$(getprop ro.product.device)"
emit_metric serial "$(getprop ro.serialno)"
emit_metric autosleep "$(read_required /sys/power/autosleep)"
emit_metric osrelease "$(read_required /proc/sys/kernel/osrelease)"

for unit in \
    mce.service dsme.service android-init.service usb-moded.service \
    android-tools-adbd.service bolide-powerd.service suspend-helper.service \
    bolide-user-lifecycle-init.service bolide-user-warm.service \
    bolide-user-policy.path \
    bolide-user-policy.service bolide-user-restore.service \
    user@1000.service \
    bolide-subsystem@wifi.service bolide-hardware@wifi.service \
    bolide-subsystem@audio.service bolide-hardware@audio.service \
    bolide-subsystem@modem.service bolide-hardware@modem.service \
    bolide-subsystem@touch.service bolide-hardware@touch.service; do
    emit_unit "$unit"
done

for name in \
    wifi hardware-wifi audio hardware-audio modem hardware-modem \
    touch hardware-touch suspend; do
    emit_state "$name"
done

for key in desired applied mode reason; do
    emit_metric "lifecycle_$key" \
        "$(read_required "/run/bolide/user-lifecycle/$key")"
done
emit_metric user_linger "$(loginctl show-user ceres -p Linger --value)"
emit_metric user_unit_state "$(systemctl show user@1000.service \
    -p ActiveState --value)"
shell_path=$(
    timeout --signal=TERM --kill-after=1 2 \
        busctl --address=unix:path=/run/user/1000/bus --user call \
        org.freedesktop.systemd1 /org/freedesktop/systemd1 \
        org.freedesktop.systemd1.Manager \
        GetUnit s bolide-shell.service |
        sed -n 's/^o "\([^"]*\)"$/\1/p'
) || exit 80
[ -n "$shell_path" ] || exit 81
shell_state=$(
    timeout --signal=TERM --kill-after=1 2 \
        busctl --address=unix:path=/run/user/1000/bus --user get-property \
        org.freedesktop.systemd1 "$shell_path" \
        org.freedesktop.systemd1.Unit ActiveState
) || exit 82
emit_metric user_shell_state "$shell_state"
compositor_owner=$(
    dbus-send --system --print-reply --reply-timeout=2000 \
        --dest=org.freedesktop.DBus /org/freedesktop/DBus \
        org.freedesktop.DBus.NameHasOwner \
        string:org.nemomobile.compositor 2>/dev/null |
        grep -q 'boolean true' && printf 'true\n' || printf 'false\n'
)
emit_metric compositor_owner "$compositor_owner"
compositor_interface=$(
    dbus-send --system --print-reply --reply-timeout=2000 \
        --dest=org.nemomobile.compositor / \
        org.freedesktop.DBus.Introspectable.Introspect 2>/dev/null |
        grep -q 'org.nemomobile.compositor' &&
        grep -q 'org.bolideos.Compositor.Power1' &&
        printf 'true\n' || printf 'false\n'
)
emit_metric compositor_interface "$compositor_interface"
emit_metric rmt_storage "$(getprop init.svc.rmt_storage)"

path_fragment=$(systemctl show bolide-user-policy.path \
    -p FragmentPath --value)
[ -n "$path_fragment" ] && [ -r "$path_fragment" ] || exit 73
path_after_count=$(awk '/^[[:space:]]*After[[:space:]]*=/{ count++ }
    END { print count + 0 }' "$path_fragment")
emit_metric path_after_count "$path_after_count"
policy_after=$(systemctl show bolide-user-policy.service \
    -p After --value)
emit_metric policy_after "$policy_after"
powerd_after=$(systemctl show bolide-powerd.service -p After --value)
emit_metric powerd_after "$powerd_after"

audio_module_count=$(awk '$1 ~ /^audio_/ { count++ }
    END { print count + 0 }' /proc/modules)
audio_loader_count=$(awk '$1 == "audio_adsp_loader" { count++ }
    END { print count + 0 }' /proc/modules)
wlan_module_count=$(awk '$1 == "wlan" { count++ }
    END { print count + 0 }' /proc/modules)
emit_metric audio_module_count "$audio_module_count"
emit_metric audio_loader_count "$audio_loader_count"
emit_metric wlan_module_count "$wlan_module_count"
apr_driver_count=0
for driver in apr_audio_svc apr_voice_svc; do
    [ -d "/sys/bus/platform/drivers/$driver" ] &&
        apr_driver_count=$((apr_driver_count + 1))
done
emit_metric apr_driver_count "$apr_driver_count"
if [ -r /sys/kernel/boot_adsp/boot ]; then
    emit_metric adsp_loader_control \
        "$(read_required /sys/kernel/boot_adsp/boot)"
else
    emit_metric adsp_loader_control missing
fi

for core in wcnss modem; do
    count=0
    state=
    for device in /sys/bus/msm_subsys/devices/subsys*; do
        [ -r "$device/name" ] || continue
        [ "$(cat "$device/name")" = "$core" ] || continue
        count=$((count + 1))
        state=$(read_required "$device/state")
    done
    [ "$count" -eq 1 ] || exit 74
    emit_metric "${core}_state" "$state"
done

touch_device=/sys/bus/i2c/devices/3-0024
[ -r "$touch_device/uevent" ] || exit 75
driver=$(sed -n 's/^DRIVER=//p' "$touch_device/uevent")
[ "$driver" = cyttsp5_i2c_adapter ] || exit 76
resolved=$(readlink -f "$touch_device")
case "$resolved" in
    /sys/devices/*) ;;
    *) exit 77 ;;
esac
emit_metric touch_device "$resolved"
emit_metric touch_driver "$driver"
emit_metric touch_easy "$(read_required "$touch_device/easy_wakeup_enable")"
emit_metric touch_gesture \
    "$(read_required "$touch_device/easy_wakeup_gesture")"
emit_metric touch_sleep "$(read_required "$touch_device/sleep_status")"

wake_lock=$(read_required /sys/power/wake_lock)
wake_lock_count=$(printf '%s\n' "$wake_lock" | wc -w | tr -d ' ')
emit_metric wake_lock_count "$wake_lock_count"
emit_metric wake_locks "$(printf '%s' "$wake_lock" | sed 's/[[:space:]]\+/ /g')"
emit_metric mce_mux_present \
    "$(printf '%s\n' "$wake_lock" | awk '
        { for (i = 1; i <= NF; i++) if ($i == "mce_mux") count++ }
        END { print count + 0 }
    ')"
emit_metric cpu_online "$(read_required /sys/devices/system/cpu/online)"
cpu_count=0
for cpu in /sys/devices/system/cpu/cpu[0-9]*; do
    if [ -r "$cpu/online" ]; then
        online=$(read_required "$cpu/online")
    elif [ "${cpu##*/}" = cpu0 ]; then
        online=1
    else
        continue
    fi
    [ "$online" = 1 ] || continue
    cpu_count=$((cpu_count + 1))
    emit_metric "${cpu##*/}_governor" \
        "$(read_required "$cpu/cpufreq/scaling_governor")"
done
emit_metric online_cpu_count "$cpu_count"

# Beluga 4.9 exports the counters together in debugfs.
if [ -r /sys/kernel/debug/suspend_stats ]; then
    awk -F ':[[:space:]]*' '
        BEGIN {
            n = split("success fail failed_freeze failed_prepare failed_suspend failed_resume", names, " ")
            for (i = 1; i <= n; i++) required[names[i]] = 1
        }
        $1 in required {
            if (NF != 2 || $2 !~ /^[0-9]+$/ || seen[$1]++) invalid = 1
            value[$1] = $2
        }
        END {
            for (i = 1; i <= n; i++)
                if (!(names[i] in seen)) invalid = 1
            if (invalid) exit 1
            for (i = 1; i <= n; i++)
                printf "metric\tsuspend_%s\t%s\n", names[i], value[names[i]]
        }
    ' /sys/kernel/debug/suspend_stats || {
        printf 'Beluga suspend stats are incomplete or malformed\n' >&2
        exit 80
    }
else
    for counter in success fail failed_freeze failed_prepare failed_suspend \
        failed_resume; do
        value="$(read_required "/sys/power/suspend_stats/$counter")" || exit 80
        emit_metric "suspend_${counter}" "$value"
    done
fi
rpm_apss_ticks=$(
    awk '
        $0 == "APSS" { master=$0; next }
        master == "APSS" && /xo_accumulated_duration:/ {
            sub(/^.*:[[:space:]]*/, "")
            if (found++) exit 2
            print
            exit
        }
        /^[^[:space:]]+$/ &&
            $0 != "APSS" && $0 != "MPSS" && $0 != "PRONTO" {
            master=""
        }
    ' /sys/kernel/debug/rpm_master_stats
) || exit 78
[ -n "$rpm_apss_ticks" ] || exit 79
emit_metric rpm_apss_xo_ticks "$rpm_apss_ticks"
REMOTE
)"
    adb_read "$remote" >"$runtime_file"
    printf 'metric\thw_id\t%s\n' "$verified_hw_id" >>"$runtime_file"
    chmod 0600 "$runtime_file"
}

assert_units() {
    local unit
    for unit in \
        dsme.service android-init.service usb-moded.service \
        android-tools-adbd.service bolide-powerd.service \
        suspend-helper.service bolide-user-lifecycle-init.service \
        bolide-user-warm.service; do
        assert_unit "$unit" LoadState loaded
        assert_unit "$unit" UnitFileState enabled
        assert_unit "$unit" ActiveState active
    done
    assert_unit mce.service LoadState masked
    assert_unit mce.service UnitFileState masked
    assert_unit mce.service ActiveState inactive
    assert_unit bolide-user-policy.path LoadState loaded
    assert_unit bolide-user-policy.path UnitFileState enabled
    assert_unit bolide-user-policy.path ActiveState active
    assert_unit bolide-user-policy.path SubState waiting
    assert_unit user@1000.service ActiveState active
    assert_unit bolide-user-policy.service ActiveState inactive
    assert_unit bolide-user-restore.service ActiveState inactive
    for unit in \
        bolide-subsystem@wifi.service bolide-hardware@wifi.service \
        bolide-subsystem@audio.service bolide-hardware@audio.service \
        bolide-subsystem@modem.service bolide-hardware@modem.service; do
        assert_unit "$unit" LoadState loaded
        assert_unit_not_active "$unit"
    done
    for unit in \
        bolide-subsystem@touch.service bolide-hardware@touch.service; do
        assert_unit "$unit" LoadState loaded
        assert_unit "$unit" ActiveState inactive
    done
}

assert_powerd_state() {
    dbus_json GetCurrentState >"$powerd_file"
    chmod 0600 "$powerd_file"
    jq -e '
        .active_profile == "week" and
        (.battery.level | type == "number" and
            . == floor and . >= 0 and . <= 100) and
        .battery.charging == false and
        (.battery.hardware_revision == "A" or .battery.hardware_revision == 10) and
        .battery.design_capacity_mah == 300 and
        .battery.capacity_source == "beluga_hardware_revision" and
        .display.state_status == "applied" and
        .display.display_on == false and
        .subsystems.initialized == true and
        .subsystems.transitioning == false and
        .subsystems.sensor_startup_reset_complete == true and
        .subsystems.retry_pending == false and
        .subsystems.async_retry_pending == false and
        .subsystems.async_attempts == 0 and
        .subsystems.last_error == "" and
        ((.subsystems.states.wifi.state == "faulted" and
          .subsystems.states.wifi.hardware_state == "faulted" and
          .subsystems.states.wifi.hardware_reason ==
            "wcnss-state-not-offline:OFFLINING") or
         (.subsystems.states.wifi.state == "inactive" and
          .subsystems.states.wifi.hardware_state == "inactive") or
         (.subsystems.states.wifi.state == "degraded" and
          .subsystems.states.wifi.hardware_state == "degraded" and
          (.subsystems.states.wifi.hardware_reason |
            startswith("wifi-collapse-")))) and
        ((.subsystems.states.audio.state == "faulted" and
          .subsystems.states.audio.hardware_state == "faulted" and
          .subsystems.states.audio.hardware_reason ==
            "audio-modem-state-not-offline:OFFLINING") or
         (.subsystems.states.audio.state == "inactive" and
          .subsystems.states.audio.hardware_state == "inactive") or
         (.subsystems.states.audio.state == "degraded" and
          .subsystems.states.audio.hardware_state == "degraded" and
          (.subsystems.states.audio.hardware_reason |
            startswith("audio-collapse-")))) and
        ((.subsystems.states.modem.state == "faulted" and
          .subsystems.states.modem.hardware_state == "faulted" and
          .subsystems.states.modem.hardware_reason ==
            "modem-state-not-offline:OFFLINING") or
         (.subsystems.states.modem.state == "inactive" and
          .subsystems.states.modem.hardware_state == "inactive") or
         (.subsystems.states.modem.state == "degraded" and
          .subsystems.states.modem.hardware_state == "degraded" and
          (.subsystems.states.modem.hardware_reason |
            startswith("modem-collapse-")))) and
        .subsystems.states.touch.state == "inactive" and
        .subsystems.states.touch.hardware_state == "inactive" and
        .subsystems.states.touch.reason ==
            "consumers-stopped-hardware-stopped" and
        .subsystems.states.touch.hardware_reason == "stopped" and
        .user_lifecycle.started == true and
        .user_lifecycle.startup_reconstruction_pending == false and
        .user_lifecycle.system_wake_pending == false and
        .user_lifecycle.warmup_pending == false and
        .user_lifecycle.mce_retry_scheduled == false and
        .user_lifecycle.mode == "week" and
        .user_lifecycle.desired == "off" and
        .user_lifecycle.applied == "off" and
        .user_lifecycle.stop_lock_present == false
    ' "$powerd_file" >/dev/null ||
        fatal "powerd D-Bus state is not the converged final-boot truth"
}

assert_mce_compatibility() {
    local mce_owner powerd_owner display mce_unique powerd_unique
    mce_owner="$(adb_read \
        'dbus-send --system --print-reply --reply-timeout=3000 \
--dest=org.freedesktop.DBus /org/freedesktop/DBus \
org.freedesktop.DBus.GetNameOwner string:com.nokia.mce')" ||
        fatal "MCE compatibility owner query failed"
    powerd_owner="$(adb_read \
        'dbus-send --system --print-reply --reply-timeout=3000 \
--dest=org.freedesktop.DBus /org/freedesktop/DBus \
org.freedesktop.DBus.GetNameOwner string:org.bolideos.powerd')" ||
        fatal "powerd owner query failed"
    display="$(adb_read \
        'dbus-send --system --print-reply --reply-timeout=3000 \
--dest=com.nokia.mce /com/nokia/mce/request \
com.nokia.mce.request.get_display_status')" ||
        fatal "MCE display query failed"
    mce_unique="$(
        sed -n 's/.*string "\(:1\.[0-9][0-9]*\)".*/\1/p' <<<"$mce_owner"
    )"
    powerd_unique="$(
        sed -n 's/.*string "\(:1\.[0-9][0-9]*\)".*/\1/p' <<<"$powerd_owner"
    )"
    [[ -n "$mce_unique" && "$mce_unique" == "$powerd_unique" ]] ||
        fatal "MCE compatibility name is not owned by powerd"
    [[ -n "$display" ]] ||
        fatal "MCE display query returned no result"
    grep -Fq 'string "off"' <<<"$display" ||
        fatal "native MCE compatibility display is not exactly off"
    printf 'owner\n%s\npowerd-owner\n%s\ndisplay\n%s\n' \
        "$mce_owner" "$powerd_owner" "$display" >"$mce_file"
    chmod 0600 "$mce_file"
}

assert_runtime_truth() {
    assert_metric product beluga
    assert_metric serial "$serial"
    assert_metric hw_id 10
    assert_metric boot_id "$expected_boot_id"
    local numeric
    numeric="$(runtime_value "$runtime_file" metric captured_epoch_ms)" ||
        fatal "metric 'captured_epoch_ms' is missing or ambiguous"
    [[ "$numeric" =~ ^[0-9]+$ && "$numeric" -gt 0 ]] ||
        fatal "metric 'captured_epoch_ms' is invalid"
    numeric="$(runtime_value "$runtime_file" metric uptime_seconds)" ||
        fatal "metric 'uptime_seconds' is missing or ambiguous"
    [[ "$numeric" =~ ^[0-9]+([.][0-9]+)?$ ]] ||
        fatal "metric 'uptime_seconds' is invalid"
    for metric in suspend_success suspend_fail suspend_failed_freeze \
        suspend_failed_prepare suspend_failed_suspend suspend_failed_resume \
        rpm_apss_xo_ticks; do
        numeric="$(runtime_value "$runtime_file" metric "$metric")" ||
            fatal "metric '$metric' is missing or ambiguous"
        [[ "$numeric" =~ ^[0-9]+$ ]] ||
            fatal "metric '$metric' is not a nonnegative integer"
    done
    assert_metric autosleep mem
    assert_metric wake_lock_count 0
    assert_metric mce_mux_present 0
    assert_metric cpu_online 0
    assert_metric online_cpu_count 1
    assert_metric cpu0_governor schedutil
    assert_metric wlan_module_count 0
    assert_metric audio_module_count 0
    assert_metric audio_loader_count 0
    assert_metric_choice adsp_loader_control missing 0
    assert_metric rmt_storage stopped
    assert_metric touch_driver cyttsp5_i2c_adapter
    assert_metric touch_easy 0
    assert_metric touch_gesture 0x01
    assert_metric_choice touch_sleep on off
    assert_metric path_after_count 0
    assert_metric lifecycle_desired off
    assert_metric lifecycle_applied off
    assert_metric lifecycle_mode week
    assert_metric user_linger yes
    assert_metric user_unit_state active
    assert_metric user_shell_state 's "active"'
    assert_metric compositor_owner true
    assert_metric compositor_interface true
    local after
    after="$(runtime_value "$runtime_file" metric powerd_after)" ||
        fatal "powerd After= dependencies are missing"
    for dependency in dbus.service; do
        grep -qw "$dependency" <<<"$after" ||
            fatal "powerd lacks required After= dependency: $dependency"
    done
    if grep -qw bolide-user-lifecycle-init.service <<<"$after"; then
        fatal "powerd waits for lifecycle and can deadlock compositor startup"
    fi
    if grep -qw mce.service <<<"$after"; then
        fatal "powerd After= still depends on MCE"
    fi
    after="$(runtime_value "$runtime_file" metric policy_after)" ||
        fatal "policy service After= dependencies are missing"
    if grep -qw mce.service <<<"$after"; then
        fatal "powerd or policy After= still depends on MCE"
    fi
    for dependency in dbus.service systemd-logind.service \
        bolide-powerd.service; do
        grep -qw "$dependency" <<<"$after" ||
            fatal "policy service lacks required After= dependency: $dependency"
    done

    assert_pil_pair wifi wcnss_state \
        wcnss-pil-offline-collapse-verified \
        wcnss-state-not-offline:OFFLINING
    assert_pil_pair audio modem_state \
        adsp-pil-offline-collapse-verified \
        audio-modem-state-not-offline:OFFLINING
    assert_pil_pair modem modem_state \
        modem-pil-offline-collapse-verified \
        modem-state-not-offline:OFFLINING
    assert_state_pair touch inactive consumers-stopped-hardware-stopped
    assert_state_pair hardware-touch inactive stopped
    assert_state_pair suspend active \
        autosleep-native-powerd-compositor-ready
}

print_plan() {
    cat <<EOF
READ-ONLY FINAL SERVICE AUDIT (expected boot $expected_boot_id):
  - exact ADB row, Beluga/root/HW-ID/final boot identity
  - read required systemd unit facts; no systemctl start/stop/restart
  - read /run Bolide subsystem, suspend and lifecycle state files
  - read /proc/modules, MSM PIL state, touch attributes and ADSP loader control
  - read wake_lock/autosleep and CPU online/governor policy
  - query MCE compatibility/powerd owner equality, native display status,
    and powerd GetCurrentState,
    including on-watch battery percentage and charging state
  - cross-check D-Bus state against state files and unit facts
No write-capable service, display, radio, sysfs, lifecycle or database command
is present in this plan.

Evidence identity:
  plan_format=beluga-final-services-v1
  serial=231aef53
  candidate_id=${candidate_id:-UNANNOUNCED}
  run_id=${run_id:-UNANNOUNCED}
  expected_boot_id=$expected_boot_id
EOF
}

parse_args() {
    while (($#)); do
        case "$1" in
            --adb-serial|--expected-boot-id|--candidate-id|--run-id|\
            --output-dir|--timeout)
                (($# >= 2)) || fatal "$1 requires a value"
                case "$1" in
                    --adb-serial) serial=$2 ;;
                    --expected-boot-id) expected_boot_id=$2 ;;
                    --candidate-id) candidate_id=$2 ;;
                    --run-id) run_id=$2 ;;
                    --output-dir) output_base=$2 ;;
                    --timeout) timeout_seconds=$2 ;;
                esac
                shift 2
                ;;
            --dry-run)
                dry_run=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *) fatal "unknown argument: $1" ;;
        esac
    done
}

parse_args "$@"

[[ "$serial" == "231aef53" ]] ||
    fatal "--adb-serial must be the restored Beluga 231aef53"
[[ -n "$expected_boot_id" &&
   "$expected_boot_id" =~ ^[[:xdigit:]-]{20,64}$ ]] ||
    fatal "coordinator-announced --expected-boot-id is required"
[[ "$timeout_seconds" =~ ^[0-9]+$ ]] &&
    ((timeout_seconds > 0)) ||
    fatal "--timeout must be positive"
if [[ -n "$candidate_id" || -n "$run_id" ]]; then
    [[ -n "$candidate_id" && -n "$run_id" ]] ||
        fatal "--candidate-id and --run-id must be announced together"
    [[ "$candidate_id" =~ ^[A-Za-z0-9._:+/-]+$ &&
       "$run_id" =~ ^[A-Za-z0-9._:+/-]+$ ]] ||
        fatal "candidate/run identity contains unsafe characters"
fi

for command_name in awk date grep jq mktemp sed sha256sum sort \
    tail timeout tr wc; do
    need_command "$command_name"
done

if ((dry_run)); then
    print_plan
    exit 0
fi

need_command "$adb_bin"
[[ -d "$output_base" ]] || fatal "output parent is missing: $output_base"
audit_dir="$(mktemp -d "$output_base/beluga-final-services.XXXXXX")"
chmod 0700 "$audit_dir"
runtime_file="$audit_dir/10-runtime.tsv"
powerd_file="$audit_dir/11-powerd-state.json"
mce_file="$audit_dir/12-mce-display.txt"

print_plan >"$audit_dir/00-read-plan.txt"
chmod 0600 "$audit_dir/00-read-plan.txt"
preflight_target
capture_remote_state
assert_mce_compatibility
assert_powerd_state
assert_units
assert_runtime_truth

cat >"$audit_dir/assertions.txt" <<EOF
PASS boot_id exact
PASS required units loaded/active and optional units not active
PASS WCNSS/audio/modem terminal truth matches raw PIL state
PASS touch inactive with exact cyttsp driver/gesture
PASS suspend active and autosleep mem
PASS MCE unit is masked while the compatibility name is powerd-owned and off
PASS on-watch battery percentage is available and charging is false
PASS lifecycle Week display/input off with warm user residency and path ordering
PASS audio modules=0, wlan modules=0, loader=0-or-missing
PASS one online CPU0 using schedutil
PASS powerd subsystem reconciliation settled without retries
EOF
chmod 0600 "$audit_dir/assertions.txt"
(
    cd "$audit_dir"
    sha256sum -- 00-read-plan.txt 10-runtime.tsv 11-powerd-state.json \
        12-mce-display.txt assertions.txt >SHA256SUMS
)
chmod 0600 "$audit_dir/SHA256SUMS"
printf '%s\n' "$audit_dir"
