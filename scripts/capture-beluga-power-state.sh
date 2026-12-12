#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
serial=""
output_base="$PWD"
stdout=0
dry_run=0
attribution=0
battery_history_hours=""
node_timeout=6
capture_date=""
adb_bin="${ADB_BIN:-adb}"
work_dir=""
output_dir=""
remove_work_dir=0

declare -a capture_labels=()
declare -a capture_commands=()
declare -a host_artifact_labels=()
declare -a host_artifact_paths=()

usage() {
    cat <<'EOF'
Usage: capture-beluga-power-state.sh --adb-serial SERIAL [options]

Take one bounded, read-only Beluga power-state snapshot. The selected
--adb-serial must be the exact one device row in 'adb devices -l' and must
report product beluga, matching ro.serialno and root ADB. Other devices are
ignored. No service is stopped or restarted and no sysfs/control node is
written.

Options:
  --adb-serial SERIAL   Exact selected ADB serial
  --output-dir DIR      Parent for a timestamped capture directory (default: cwd)
  --stdout              Print the captured text bundle instead of keeping a directory
  --timeout SECONDS     Per-node ADB timeout (default: 6)
  --attribution         Include Linux and powerd boundary accounting
  --battery-history-hours HOURS
                        With --attribution, retrieve 1-72 hours of battery history
  --rootfs PATH         Hash an image rootfs on the host
  --boot PATH           Hash an image boot artifact on the host
  --image-manifest PATH Hash an image package manifest on the host
  --kernel-config PATH  Hash an effective kernel config on the host
  --dry-run             Print planned read-only commands; issue no ADB command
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

cleanup() {
    if ((remove_work_dir)) && [[ -n "$work_dir" && -d "$work_dir" ]]; then
        rm -rf -- "$work_dir"
    fi
}
trap cleanup EXIT

adb_device() {
    "$adb_bin" -s "$serial" "$@"
}

parse_adb_devices() {
    local output row device state selected_count=0 selected_state=""
    output="$(timeout "$node_timeout" "$adb_bin" devices -l 2>/dev/null)" ||
        fatal "adb devices failed"
    mapfile -t adb_devices < <(awk '
        NR > 1 && NF >= 2 &&
        $2 ~ /^(device|offline|unauthorized|recovery|sideload|bootloader)$/ {
            print $1 "\t" $2
        }' <<<"$output")
    for row in "${adb_devices[@]}"; do
        IFS=$'\t' read -r device state <<<"$row"
        if [[ "$device" == "$serial" ]]; then
            selected_count=$((selected_count + 1))
            selected_state="$state"
        fi
    done
    ((selected_count == 1)) ||
        fatal "selected ADB serial '$serial' is missing or duplicated"
    [[ "$selected_state" == "device" ]] ||
        fatal "ADB device '$serial' is '$selected_state', expected 'device'"
}

adb_read_value() {
    local command=$1
    local value
    value="$(timeout "$node_timeout" "$adb_bin" -s "$serial" exec-out \
        sh -c "$command" 2>/dev/null)" ||
        fatal "ADB preflight read failed: $command"
    printf '%s' "$value" | tr -d '\r\n'
}

add_capture() {
    capture_labels+=("$1")
    capture_commands+=("$2")
}

register_capture_catalog() {
    local node_reader
    node_reader='
read_node() {
    p="$1"
    if [ -e "$p" ] || [ -L "$p" ]; then
        printf "=== %s ===\n" "$p"
        if command -v timeout >/dev/null 2>&1; then
            timeout "${NODE_READ_TIMEOUT:-6}" cat -- "$p" 2>/dev/null
            rc=$?
        else
            cat -- "$p" 2>/dev/null
            rc=$?
        fi
        if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
            printf "TIMEOUT %s\n" "$p"
        elif [ "$rc" -ne 0 ]; then
            printf "READ_ERROR %s rc=%s\n" "$p" "$rc"
        fi
    else
        if [ "$ATTRIBUTION" -eq 1 ]; then
            printf "=== %s ===\n" "$p"
        fi
        printf "MISSING %s\n" "$p"
    fi
}'

    if ((attribution)); then
        local kernel_accounting powerd_accounting
        kernel_accounting="$(cat <<'REMOTE'
printf "=== attribution-format ===\n1\n"
read_node /proc/sys/kernel/random/boot_id
read_node /proc/uptime
printf "=== device-epoch-seconds ===\n"
date +%s
for p in /proc/stat /proc/interrupts /proc/softirqs /proc/diskstats \
    /proc/vmstat /proc/net/dev /proc/pressure/cpu /proc/pressure/io \
    /proc/pressure/memory; do
    read_node "$p"
done
found=0
for p in /sys/devices/system/cpu/cpufreq/policy*/stats/time_in_state; do
    [ -e "$p" ] || continue
    read_node "$p"
    found=1
done
if [ "$found" -eq 0 ]; then
    for p in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/stats/time_in_state; do
        [ -e "$p" ] || continue
        read_node "$p"
    done
fi
printf "=== process-cpu-ticks ===\n"
for p in /proc/[0-9]*/stat; do
    if { IFS= read -r stat_line <"$p"; } 2>/dev/null; then
        printf "%s\n" "$stat_line"
    fi
done | awk '
    /^[0-9]+ \(/ && /\) [A-Za-z] / {
        pid = $1
        name = $0
        sub(/^[0-9]+ \(/, "", name)
        sub(/\) [A-Za-z] [^)]*$/, "", name)
        gsub(/[[:cntrl:]]/, "?", name)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", name)
        sub(/^.*\) /, "")
        if (NF >= 20 && $12 ~ /^[0-9]+$/ && $13 ~ /^[0-9]+$/ &&
            $20 ~ /^[0-9]+$/)
            printf "%s\t%s\t%s\t%s\t%s\n", pid, $20, $12, $13, name
    }
'
printf "=== attribution-complete-uptime ===\n"
cut -d" " -f1 /proc/uptime
REMOTE
)"
        powerd_accounting="$(cat <<'REMOTE'
read_powerd() {
    printf "=== %s ===\n" "$1"
    busctl --system --auto-start=no --json=short \
        --timeout="${NODE_READ_TIMEOUT}s" call \
        org.bolideos.powerd /org/bolideos/powerd \
        "org.bolideos.powerd.ProfileManager" "$@" 2>/dev/null ||
        printf "UNAVAILABLE %s\n" "$1"
}
read_powerd GetActiveProfile
read_powerd GetDisplayState
read_powerd GetCurrentState
read_powerd GetBatteryHealth
read_powerd GetHealthSettings
read_powerd GetSensorDiagnostics
read_powerd GetProfile s week
printf "=== raw-step-counter ===\n"
busctl --system --auto-start=no --timeout="${NODE_READ_TIMEOUT}s" call \
    com.nokia.SensorService /SensorManager/stepcountersensor \
    local.StepCounterSensor steps 2>/dev/null || printf "UNAVAILABLE\n"
printf "=== sensor-service-invocations ===\n"
for unit in bolide-powerd.service sensorfwd.service user@1000.service; do
    printf "%s " "$unit"
    systemctl --no-pager show "$unit" --property=InvocationID --value 2>/dev/null ||
        printf "UNAVAILABLE\n"
done
printf "user:bolide-shell.service "
systemctl --machine=ceres@.host --user --no-pager \
    show bolide-shell.service --property=InvocationID --value 2>/dev/null ||
    printf "UNAVAILABLE\n"
printf "=== runtime-payload-sha256 ===\n"
for path in /usr/bin/bolide-powerd /usr/bin/bolide-shell \
    /usr/lib/libbolide-fitness.so.1.0.0 /usr/libexec/bolide-subsystemctl \
    /usr/sbin/mce /usr/sbin/sensorfwd /usr/lib/libhybrissensorfw-qt5.so.1.0.0; do
    sha256sum -- "$path" 2>/dev/null || printf "UNAVAILABLE %s\n" "$path"
done
for path in /usr/lib/sensord-qt5/libstepcountersensor-qt5.so \
    /usr/lib/sensord-qt5/libhybrisstepcounteradaptor-qt5.so \
    /usr/lib/sensord-qt5/libhrmsensor-qt5.so \
    /usr/lib/sensord-qt5/libhybrishrmadaptor-qt5.so; do
    sha256sum -- "$path" 2>/dev/null || printf "UNAVAILABLE %s\n" "$path"
done
printf "=== optional-consumers ===\n"
for unit in bolide-subsystem@wifi.service bolide-subsystem@bluetooth.service \
    bolide-subsystem@modem.service bolide-subsystem@audio.service \
    bolide-subsystem@gnss.service connman.service wpa_supplicant.service \
    bluebinder.service bluetooth.service; do
    state=$(systemctl --no-pager show "$unit" -p ActiveState --value 2>/dev/null) ||
        state=unavailable
    printf "%s\t%s\n" "$unit" "${state:-unavailable}"
done
for unit in pulseaudio.service ngfd.service geoclue-providers-hybris.service; do
    state=$(systemctl --machine=ceres@.host --user --no-pager show "$unit" \
        -p ActiveState --value 2>/dev/null) || state=unavailable
    printf "user:%s\t%s\n" "$unit" "${state:-unavailable}"
done
for name in vendor.bluetooth-1-0 gnss_service_becurx rmt_storage; do
    state=$(getprop "init.svc.$name" 2>/dev/null) || state=unavailable
    printf "android:%s\t%s\n" "$name" "${state:-not_reported}"
done
if modules=$(awk '$1 ~ /^(wlan$|btfm_slim($|_)|audio_)/ {print $1}' /proc/modules); then
    printf "optional-modules\t%s\n" "$(printf "%s" "${modules:-none}" | tr "\n" ",")"
else
    printf "optional-modules\tunavailable\n"
fi
if [ "$BATTERY_HISTORY_HOURS" -gt 0 ]; then
    read_powerd GetBatteryHistory i "$BATTERY_HISTORY_HOURS"
    printf "=== history-read-epoch-seconds ===\n"
    date +%s
fi
REMOTE
)"
        add_capture "18-linux-attribution" "$node_reader"$'\n'"$kernel_accounting"
        add_capture "19-powerd-attribution" \
            "BATTERY_HISTORY_HOURS=${battery_history_hours:-0}"$'\n'"$powerd_accounting"
    fi

    add_capture "01-system-identity" "$node_reader"'
printf "utc=%s\n" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
read_node /proc/uptime
read_node /proc/sys/kernel/osrelease
read_node /proc/cmdline
read_node /proc/device-tree/model
read_node /etc/os-release
printf "ro.product.device="
getprop ro.product.device
printf "ro.product.model="
getprop ro.product.model
printf "ro.build.fingerprint="
getprop ro.build.fingerprint
'

    if ((attribution)); then
        # Do not activate the legacy backend on an image with another owner.
        add_capture "02-mce-display" '
systemctl --no-pager show mce.service \
    -p LoadState -p ActiveState -p SubState -p UnitFileState
printf "=== power-service-owners ===\n"
for name in org.bolideos.powerd com.nokia.mce org.nemomobile.compositor; do
    printf "%s " "$name"
    busctl --system --auto-start=no --timeout="${NODE_READ_TIMEOUT}s" call \
        org.freedesktop.DBus /org/freedesktop/DBus \
        org.freedesktop.DBus GetNameOwner s "$name" 2>/dev/null ||
        printf "UNAVAILABLE\n"
done
printf "=== native-suspend-service-state ===\n"
systemctl --no-pager show bolide-powerd.service \
    bolide-suspend-init.service suspend-helper.service \
    -p Id -p LoadState -p ActiveState -p SubState -p InvocationID -p NRestarts
busctl --system --auto-start=no --timeout="${NODE_READ_TIMEOUT}s" call \
    com.nokia.mce /com/nokia/mce/request \
    com.nokia.mce.request get_display_status 2>/dev/null ||
    printf "UNAVAILABLE D-Bus com.nokia.mce display status\n"
'
    else
        add_capture "02-mce-display" "$node_reader"'
read_node /var/lib/mce/builtin-gconf.values
systemctl --no-pager show mce.service \
    -p LoadState -p ActiveState -p SubState -p UnitFileState
busctl --system --auto-start=no --timeout="${NODE_READ_TIMEOUT}s" call \
    com.nokia.mce /com/nokia/mce/request \
    com.nokia.mce.request get_display_status \
    2>/dev/null || printf "MISSING D-Bus com.nokia.mce display status\n"
'
    fi

    add_capture "03-power-supplies" "$node_reader"'
found=0
for d in /sys/class/power_supply/*; do
    [ -e "$d" ] || [ -L "$d" ] || continue
    found=1
    printf "SUPPLY %s\n" "$d"
    readlink "$d" 2>/dev/null || true
    for n in type status present online health capacity charge_full \
        charge_full_design charge_now cycle_count current_now current_avg \
        voltage_now voltage_avg temp temp_ambient technology \
        input_current_limit constant_charge_current constant_charge_voltage \
        wakeup; do
        read_node "$d/$n"
    done
    if [ "$ATTRIBUTION" -eq 1 ]; then
        read_node "$d/charge_counter"
    fi
    for n in control runtime_status runtime_active_time \
        runtime_suspended_time autosuspend_delay_ms; do
        read_node "$d/power/$n"
    done
done
[ "$found" -eq 1 ] || printf "MISSING /sys/class/power_supply/*\n"
'

    add_capture "04-usb-udc-gadget" "$node_reader"'
for p in \
    /sys/devices/platform/soc/78d9000.usb/power/control \
    /sys/devices/platform/soc/78d9000.usb/power/runtime_status \
    /sys/devices/platform/soc/78d9000.usb/power/runtime_active_time \
    /sys/devices/platform/soc/78d9000.usb/power/runtime_suspended_time \
    /sys/devices/platform/soc/78d9000.usb/power/runtime_usage \
    /sys/devices/platform/soc/78d9000.usb/power/autosuspend_delay_ms \
    /sys/class/android_usb/android0/state \
    /sys/class/android_usb/android0/enable \
    /sys/class/android_usb/android0/functions \
    /sys/class/android_usb/android0/idVendor \
    /sys/class/android_usb/android0/idProduct \
    /sys/devices/platform/soc/78d9000.usb/msm_otg/otg_state \
    /sys/kernel/debug/usb/devices; do
    read_node "$p"
done
found=0
for d in /sys/class/udc/*; do
    [ -e "$d" ] || [ -L "$d" ] || continue
    found=1
    printf "UDC %s\n" "$d"
    readlink "$d" 2>/dev/null || true
    for n in state function current_speed speed soft_connect device; do
        read_node "$d/$n"
    done
    for n in control runtime_status runtime_active_time \
        runtime_suspended_time wakeup; do
        read_node "$d/device/power/$n"
    done
done
[ "$found" -eq 1 ] || printf "MISSING /sys/class/udc/*\n"
found=0
for d in /sys/class/dual_role_usb/* /sys/class/typec/*; do
    [ -e "$d" ] || [ -L "$d" ] || continue
    found=1
    printf "USB_ROLE %s\n" "$d"
    for n in mode power_role data_role supported_modes state; do
        read_node "$d/$n"
    done
done
[ "$found" -eq 1 ] || printf "MISSING /sys/class/dual_role_usb/* and /sys/class/typec/*\n"
'

    add_capture "05-usb-debug" "$node_reader"'
grep -Ei "78d9000|dwc3|usb|otg|udc" /proc/interrupts 2>/dev/null | head -n 120
if [ "$ATTRIBUTION" -eq 0 ]; then
    find /sys/kernel/debug/78d9000.usb -maxdepth 2 -type f 2>/dev/null |
        sort | head -n 120 |
        while IFS= read -r p; do read_node "$p"; done
fi
for p in \
    /sys/kernel/debug/usb/otg/state \
    /sys/kernel/debug/dwc3/host \
    /sys/kernel/debug/dwc3/device \
    /sys/kernel/debug/78d9000.usb/state; do
    read_node "$p"
done
'

    add_capture "06-msm-subsystems" "$node_reader"'
found=0
for d in /sys/bus/msm_subsys/devices/*; do
    [ -e "$d" ] || [ -L "$d" ] || continue
    found=1
    printf "SUBSYSTEM %s\n" "$d"
    readlink "$d" 2>/dev/null || true
    for n in name state firmware_name firmware_version crash_count \
        crash_reason last_crash_reason; do
        read_node "$d/$n"
    done
    for n in control runtime_status runtime_active_time \
        runtime_suspended_time; do
        read_node "$d/power/$n"
    done
done
[ "$found" -eq 1 ] || printf "MISSING /sys/bus/msm_subsys/devices/*\n"
'

    add_capture "07-modules-wcnss" "$node_reader"'
sed -n "1,1200p" /proc/modules
for m in wlan btfm_slim btfm_slim_wcn3990 audio_adsp_loader audio_q6 \
    audio_q6_notifier audio_platform audio_machine_msm8909; do
    read_node "/sys/module/$m/refcnt"
    read_node "/sys/module/$m/initstate"
done
for p in \
    /sys/class/net/wlan0/operstate \
    /sys/class/net/wlan0/carrier \
    /sys/class/net/wlan0/device/power/control \
    /sys/class/net/wlan0/device/power/runtime_status \
    /sys/class/net/wlan0/device/power/wakeup; do
    read_node "$p"
done
'

    add_capture "08-touch-cyttsp" "$node_reader"'
for n in easy_wakeup_enable gesture sleep_status hw_irq; do
    read_node "/sys/bus/i2c/devices/3-0024/$n"
done
for n in control runtime_status runtime_active_time runtime_suspended_time \
    runtime_usage autosuspend_delay_ms wakeup wakeup_count; do
    read_node "/sys/bus/i2c/devices/3-0024/power/$n"
done
readlink /sys/bus/i2c/devices/3-0024 2>/dev/null || true
'

    add_capture "09-wakeup-suspend" "$node_reader"'
if [ "$ATTRIBUTION" -eq 0 ]; then
    read_node /sys/power/wakeup_count
fi
for p in \
    /sys/power/autosleep \
    /sys/power/state \
    /sys/power/wake_lock \
    /sys/kernel/debug/wakeup_sources \
    /sys/power/suspend_stats/success \
    /sys/power/suspend_stats/fail \
    /sys/power/suspend_stats/failed_freeze \
    /sys/power/suspend_stats/failed_prepare \
    /sys/power/suspend_stats/failed_suspend \
    /sys/power/suspend_stats/failed_resume \
    /sys/power/suspend_stats/last_failed_dev \
    /sys/power/suspend_stats/last_failed_errno \
    /sys/power/suspend_stats/last_failed_step; do
    read_node "$p"
done
suspend_debug_snapshot=
suspend_debug_snapshot_ok=0
if [ -r /sys/kernel/debug/suspend_stats ]; then
    if suspend_debug_snapshot="$(timeout "${NODE_READ_TIMEOUT:-6}" \
        cat /sys/kernel/debug/suspend_stats 2>/dev/null)"; then
        suspend_debug_snapshot_ok=1
        printf "=== %s ===\n%s\n" \
            /sys/kernel/debug/suspend_stats "$suspend_debug_snapshot"
    else
        suspend_debug_rc=$?
        printf "=== /sys/kernel/debug/suspend_stats ===\n"
        if [ "$suspend_debug_rc" -eq 124 ] ||
            [ "$suspend_debug_rc" -eq 137 ]; then
            printf "TIMEOUT /sys/kernel/debug/suspend_stats\n"
        else
            printf "READ_ERROR /sys/kernel/debug/suspend_stats rc=%s\n" \
                "$suspend_debug_rc"
        fi
    fi
elif [ "$ATTRIBUTION" -eq 0 ]; then
    printf "MISSING /sys/kernel/debug/suspend_stats\n"
fi
find /sys/kernel/debug/suspend_stats -maxdepth 1 -type f \
    ! -path /sys/kernel/debug/suspend_stats 2>/dev/null |
    sort | head -n 120 |
    while IFS= read -r p; do read_node "$p"; done
if [ "$ATTRIBUTION" -eq 1 ]; then
    printf "=== suspend-attribution-pinned ===\n"
    pin_source=missing
    pin_dev=
    pin_errno=
    pin_step=
    if [ "$suspend_debug_snapshot_ok" -eq 1 ]; then
        pin_source=debugfs
        pin_dev="$(printf "%s\n" "$suspend_debug_snapshot" | awk "
            /^[[:space:]]+last_failed_dev:/ {
                sub(/^[^:]*:[[:space:]]*/, \"\")
                sub(/[[:space:]]+$/, \"\")
                print
                exit
            }
        ")"
        pin_errno="$(printf "%s\n" "$suspend_debug_snapshot" | awk "
            /^[[:space:]]+last_failed_errno:/ {
                sub(/^[^:]*:[[:space:]]*/, \"\")
                sub(/[[:space:]]+$/, \"\")
                print
                exit
            }
        ")"
        pin_step="$(printf "%s\n" "$suspend_debug_snapshot" | awk "
            /^[[:space:]]+last_failed_step:/ {
                sub(/^[^:]*:[[:space:]]*/, \"\")
                sub(/[[:space:]]+$/, \"\")
                print
                exit
            }
        ")"
    elif [ -r /sys/power/suspend_stats/last_failed_dev ] &&
        [ -r /sys/power/suspend_stats/last_failed_errno ] &&
        [ -r /sys/power/suspend_stats/last_failed_step ]; then
        pin_source=sysfs
        pin_dev="$(cat /sys/power/suspend_stats/last_failed_dev 2>/dev/null)"
        pin_errno="$(cat /sys/power/suspend_stats/last_failed_errno 2>/dev/null)"
        pin_step="$(cat /sys/power/suspend_stats/last_failed_step 2>/dev/null)"
    fi
    printf "source=%s\n" "$pin_source"
    printf "last_failed_dev=%s\n" "$pin_dev"
    printf "last_failed_errno=%s\n" "$pin_errno"
    printf "last_failed_step=%s\n" "$pin_step"
fi
'

    add_capture "10-cpu-idle" "$node_reader"'
read_node /sys/devices/system/cpu/online
read_node /sys/devices/system/cpu/offline
for d in /sys/devices/system/cpu/cpu[0-9]*; do
    [ -d "$d/cpufreq" ] || [ -d "$d/cpuidle" ] || continue
    printf "CPU %s\n" "$d"
    for n in cpufreq/scaling_governor cpufreq/scaling_cur_freq \
        cpufreq/scaling_min_freq cpufreq/scaling_max_freq cpufreq/cpuinfo_min_freq \
        cpufreq/cpuinfo_max_freq online; do
        read_node "$d/$n"
    done
    for state in "$d"/cpuidle/state[0-9]*; do
        [ -d "$state" ] || continue
        for n in name desc latency residency usage time; do
            read_node "$state/$n"
        done
    done
done
'

    add_capture "11-regulators" "$node_reader"'
read_node /sys/kernel/debug/regulator/regulator_summary
grep -Ei "wcnss|modem|vreg|sdc|pm660|touch|cyttsp|18|usb|kgsl" \
    /sys/kernel/debug/regulator/regulator_summary 2>/dev/null |
    head -n 600
for d in /sys/class/regulator/regulator.*; do
    [ -e "$d" ] || continue
    for n in name state status microvolts num_users open_count; do
        read_node "$d/$n"
    done
done
'

    add_capture "12-rpm-stats" "$node_reader"'
if [ "$ATTRIBUTION" -eq 1 ]; then
    printf "=== rpm-sample-uptime ===\n"
    cut -d" " -f1 /proc/uptime
fi
for p in \
    /sys/kernel/debug/rpm_master_stats \
    /sys/kernel/debug/msm_rpm_master_stats \
    /sys/kernel/debug/rpm_stats \
    /sys/kernel/debug/msm_rpm_stats; do
    read_node "$p"
done
find /sys/kernel/debug -maxdepth 2 -type f \
    \( -name "*rpm*stats*" -o -name "rpm_master_stats" \) 2>/dev/null |
    sort | head -n 80 |
    while IFS= read -r p; do read_node "$p"; done
'

    add_capture "13-clocks-selected" "$node_reader"'
if [ -r /sys/kernel/debug/clk/clk_summary ]; then
    grep -Ei "78d9000|usb|otg|dwc3|wcnss|modem|rpm|mmc|sdcc|emmc|kgsl|gpu|\
venus|mdss|dsi|qcom|xo|gpll" \
        /sys/kernel/debug/clk/clk_summary 2>/dev/null | head -n 800
else
    printf "MISSING /sys/kernel/debug/clk/clk_summary\n"
fi
'

    add_capture "14-storage-runtime" "$node_reader"'
for d in /sys/class/mmc_host/* /sys/class/mmc_host/*/device \
    /sys/class/block/mmcblk* /sys/class/block/mmcblk*/device; do
    [ -e "$d" ] || [ -L "$d" ] || continue
    printf "MMC %s\n" "$d"
    for n in power/control power/runtime_status power/runtime_active_time \
        power/runtime_suspended_time power/autosuspend_delay_ms \
        clock power_ro_lock name type; do
        read_node "$d/$n"
    done
done
'

    add_capture "15-gpu-venus-runtime" "$node_reader"'
for d in /sys/class/kgsl/kgsl-3d0 /sys/class/kgsl/kgsl-3d0/devfreq \
    /sys/class/kgsl/kgsl-3d0/device; do
    [ -e "$d" ] || [ -L "$d" ] || continue
    printf "KGSL %s\n" "$d"
    for n in num_pwrlevels default_pwrlevel gpuclk bus_speed \
        force_no_nap force_rail_on force_clk_on force_bus_on idle_timer \
        available_governors governor power/control power/runtime_status \
        power/runtime_active_time power/runtime_suspended_time; do
        read_node "$d/$n"
    done
    # On Beluga gpubusy can clear the saved sample when the bus is off.
    if [ "$ATTRIBUTION" -eq 0 ]; then
        read_node "$d/gpubusy"
    fi
done
find /sys/devices -maxdepth 5 -type f \
    \( -name runtime_status -o -name control \) 2>/dev/null |
    grep -Ei "venus|video|kgsl" | sort | head -n 100 |
    while IFS= read -r p; do read_node "$p"; done
'

    add_capture "16-service-state" '
for unit in mce.service bolide-powerd.service suspend-helper.service \
    android-init.service; do
    printf "UNIT %s\n" "$unit"
    systemctl --no-pager show "$unit" -p LoadState -p UnitFileState \
        -p ActiveState -p SubState
done
'
}

parse_args() {
    while (($#)); do
        case "$1" in
            --adb-serial|--output-dir|--timeout|--rootfs|--boot|--image-manifest|\
            --kernel-config|--battery-history-hours)
                (($# >= 2)) || fatal "$1 requires a value"
                case "$1" in
                    --adb-serial) serial=$2 ;;
                    --output-dir) output_base=$2 ;;
                    --timeout) node_timeout=$2 ;;
                    --battery-history-hours)
                        [[ "$2" =~ ^[1-9][0-9]?$ ]] && (($2 <= 72)) ||
                            fatal "--battery-history-hours must be between 1 and 72"
                        battery_history_hours=$2
                        ;;
                    --rootfs)
                        host_artifact_labels+=(rootfs)
                        host_artifact_paths+=("$2")
                        ;;
                    --boot)
                        host_artifact_labels+=(boot)
                        host_artifact_paths+=("$2")
                        ;;
                    --image-manifest)
                        host_artifact_labels+=(image-manifest)
                        host_artifact_paths+=("$2")
                        ;;
                    --kernel-config)
                        host_artifact_labels+=(kernel-config)
                        host_artifact_paths+=("$2")
                        ;;
                esac
                shift 2
                ;;
            --stdout)
                stdout=1
                shift
                ;;
            --attribution)
                attribution=1
                shift
                ;;
            --dry-run)
                dry_run=1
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

[[ -n "$serial" ]] || fatal "--adb-serial is required"
[[ "$serial" =~ ^[A-Za-z0-9._-]+$ ]] ||
    fatal "ADB serial contains unsafe characters"
[[ "$node_timeout" =~ ^[0-9]+$ ]] && ((node_timeout > 0)) ||
    fatal "--timeout must be a positive integer"
if [[ -n "$battery_history_hours" ]]; then
    ((attribution)) || fatal "--battery-history-hours requires --attribution"
fi

for command_name in awk date find grep head mktemp readlink sha256sum sort \
    stat tail timeout tr wc; do
    need_command "$command_name"
done
need_command "$adb_bin"
register_capture_catalog
group_timeout=$((node_timeout * 30))

if ((dry_run)); then
    printf 'DRY RUN: no ADB command will be issued.\n'
    printf 'adb devices -l\n'
    printf 'timeout %ss %q -s %q exec-out sh -c %q\n' \
        "$node_timeout" "$adb_bin" "$serial" "getprop ro.product.device"
    printf 'timeout %ss %q -s %q exec-out sh -c %q\n' \
        "$node_timeout" "$adb_bin" "$serial" "getprop ro.serialno"
    printf 'timeout %ss %q -s %q exec-out sh -c %q\n' \
        "$node_timeout" "$adb_bin" "$serial" "id -u"
    for i in "${!capture_labels[@]}"; do
        remote_command="NODE_READ_TIMEOUT=$node_timeout ATTRIBUTION=$attribution
${capture_commands[$i]}"
        printf 'timeout %ss %q -s %q exec-out sh -c %q  # %s\n' \
            "$group_timeout" "$adb_bin" "$serial" "$remote_command" \
            "${capture_labels[$i]}"
    done
    exit 0
fi

parse_adb_devices
product="$(adb_read_value 'getprop ro.product.device')"
[[ "$product" == "beluga" ]] ||
    fatal "ADB product '$product' is not beluga"
reported_serial="$(adb_read_value 'getprop ro.serialno')"
[[ "$reported_serial" == "$serial" ]] ||
    fatal "ADB serial '$reported_serial' does not match '$serial'"
remote_uid="$(adb_read_value 'id -u')"
[[ "$remote_uid" == "0" ]] ||
    fatal "ADB shell is not root"

capture_date="$(date -u '+%Y%m%dT%H%M%SZ')"
if ((stdout)); then
    work_dir="$(mktemp -d)"
    remove_work_dir=1
else
    [[ -d "$output_base" ]] || fatal "--output-dir parent does not exist: $output_base"
    output_dir="$output_base/beluga-power-state-$capture_date"
    if [[ -e "$output_dir" ]]; then
        output_dir="$output_base/beluga-power-state-$capture_date-$$"
    fi
    mkdir -m 700 "$output_dir"
    work_dir="$output_dir"
fi

preflight_file="$work_dir/00-preflight.txt"
{
    printf 'utc=%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    printf 'adb_serial=%s\n' "$serial"
    printf 'product=%s\n' "$product"
    printf 'root_uid=%s\n' "$remote_uid"
    printf 'node_timeout_seconds=%s\n' "$node_timeout"
    printf 'attribution=%s\n' "$attribution"
} >"$preflight_file"
chmod 0600 "$preflight_file"

commands_file="$work_dir/00-read-commands.txt"
: >"$commands_file"
for i in "${!capture_labels[@]}"; do
    remote_command="NODE_READ_TIMEOUT=$node_timeout ATTRIBUTION=$attribution
${capture_commands[$i]}"
    {
        printf '%s\t' "${capture_labels[$i]}"
        printf 'timeout %ss %q -s %q exec-out sh -c %q\n' \
            "$group_timeout" "$adb_bin" "$serial" "$remote_command"
    } >>"$commands_file"
done
chmod 0600 "$commands_file"

for i in "${!capture_labels[@]}"; do
    output_file="$work_dir/${capture_labels[$i]}.txt"
    remote_command="NODE_READ_TIMEOUT=$node_timeout ATTRIBUTION=$attribution
${capture_commands[$i]}"
    rc=0
    if timeout "$group_timeout" "$adb_bin" -s "$serial" exec-out sh -c \
        "$remote_command" >"$output_file" 2>&1; then
        :
    else
        rc=$?
        if ((rc == 124 || rc == 137)); then
            printf '\nTIMEOUT %s after %ss\n' \
                "${capture_labels[$i]}" "$group_timeout" >>"$output_file"
        else
            printf '\nCAPTURE_ERROR %s rc=%s\n' \
                "${capture_labels[$i]}" "$rc" >>"$output_file"
        fi
    fi
    chmod 0600 "$output_file"
done

host_file="$work_dir/17-host-artifacts.txt"
: >"$host_file"
for i in "${!host_artifact_labels[@]}"; do
    label="${host_artifact_labels[$i]}"
    path="${host_artifact_paths[$i]}"
    [[ -f "$path" ]] || fatal "host artifact is missing: $path"
    hash="$(sha256sum "$path" | awk '{print $1}')"
    size="$(stat -Lc '%s' "$path")"
    printf '%s\t%s\t%s\t%s\n' "$label" "$hash" "$size" "$path" >>"$host_file"
done
chmod 0600 "$host_file"

manifest_file="$work_dir/capture-manifest.tsv"
sums_file="$work_dir/SHA256SUMS"
: >"$manifest_file"
: >"$sums_file"
while IFS= read -r file_name; do
    size="$(stat -Lc '%s' "$work_dir/$file_name")"
    hash="$(sha256sum "$work_dir/$file_name" | awk '{print $1}')"
    printf '%s\t%s\t%s\n' "$file_name" "$size" "$hash" >>"$manifest_file"
    printf '%s  %s\n' "$hash" "$file_name" >>"$sums_file"
done < <(find "$work_dir" -maxdepth 1 -type f -name '*.txt' \
    -printf '%f\n' | LC_ALL=C sort)
chmod 0600 "$manifest_file" "$sums_file"
(cd "$work_dir" && sha256sum SHA256SUMS >SHA256SUMS.sha256)
chmod 0600 "$sums_file.sha256"

if ((stdout)); then
    while IFS= read -r file_name; do
        printf '=== %s ===\n' "$file_name"
        cat "$work_dir/$file_name"
    done < <(find "$work_dir" -maxdepth 1 -type f \
        \( -name '*.txt' -o -name '*.tsv' -o -name 'SHA256SUMS' -o -name 'SHA256SUMS.sha256' \) \
        -printf '%f\n' | LC_ALL=C sort)
    printf '=== END CAPTURE %s ===\n' "$capture_date"
else
    printf 'Read-only Beluga capture written to %s\n' "$output_dir"
fi
