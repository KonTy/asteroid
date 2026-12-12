#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

adb_bin="${ADB_BIN:-adb}"
serial=""
phase=""
state_dir=""
timeout_seconds=8
display_off_min_seconds=60
display_off_max_seconds=900
reboot_max_seconds=1800
hr_window_min_seconds=600
hr_window_max_seconds=780
human_contact_confirmed=0

usage() {
    cat <<'EOF'
Usage: assert-beluga-sensorfw-acceptance.sh \
  --adb-serial 231aef53 --state-dir DIR \
  --phase preflight|display-off|post-reboot|hr-window

This is a read-only, phased SensorFW acceptance gate for one exact Beluga.
The caller owns and verifies every display-off/reboot action before invoking
the corresponding phase. This script never calls adb shell mutations.

Options:
  --adb-serial SERIAL       Exact watch serial; only 231aef53 is accepted
  --state-dir DIR           0700 evidence directory retained across phases
  --phase NAME              preflight, display-off, post-reboot, hr-window
  --human-contact-confirmed Explicit human skin-contact gate for live hr-window
  --timeout SECONDS         Fixed compatibility option; only 8 is accepted
  --dry-run                 Print exact bounded assertions; do not call ADB
  -h, --help                Show this help

Required external sequence:
  1. Fresh image is deployed and verified by the parent.
  2. Run preflight while no HR burst is active.
  3. Walk normally with the display off between preflight and display-off.
     Capture display-off after 60-900 seconds, once steps have been sampled.
  4. Parent reboots and restores ADB; run post-reboot.
  5. After 600-780 seconds from post-reboot, run hr-window.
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
    timeout --kill-after=1 "$timeout_seconds" "$adb_bin" -s "$serial" \
        exec-out sh -c "$command"
}

parse_dbus_string() {
    local raw literal decoded
    raw="$(cat)"
    if jq -e 'type == "object" or type == "array"' \
        <<<"$raw" >/dev/null 2>&1; then
        jq -c . <<<"$raw"
        return 0
    fi
    literal="$(sed -n \
        's/^[[:space:]]*string[[:space:]]\+//p' \
        <<<"$raw" | tail -n 1)"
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
    shift
    local arguments="" argument
    for argument in "$@"; do
        arguments+=" $(printf '%q' "$argument")"
    done
    adb_read \
        "dbus-send --system --print-reply --reply-timeout=5000 \
--dest=org.bolideos.powerd /org/bolideos/powerd \
org.bolideos.powerd.ProfileManager.$method$arguments" |
        parse_dbus_string
}

dbus_text() {
    local method=$1 raw
    raw="$(adb_read \
        "dbus-send --system --print-reply --reply-timeout=5000 \
--dest=org.bolideos.powerd /org/bolideos/powerd \
org.bolideos.powerd.ProfileManager.$method")"
    sed -n \
        's/^[[:space:]]*string[[:space:]]\+\"\(.*\)\"$/\1/p' \
        <<<"$raw" | tail -n 1
}

runtime_value() {
    local file=$1 key=$2
    awk -F '\t' -v key="$key" \
        '$1 == key { print $2; exit }' "$file"
}

preflight_target() {
    local rows product reported root hw cmdline token hw_tokens=0
    local -a tokens
    rows="$(
        timeout --kill-after=1 "$timeout_seconds" \
            "$adb_bin" devices -l |
            awk -v serial="$serial" \
                'NR > 1 && $1 == serial { print $2 }'
    )"
    [[ "$rows" == "device" ]] ||
        fatal "exact serial 231aef53 is not the single ADB device"
    product="$(adb_read 'getprop ro.product.device')"
    reported="$(adb_read 'getprop ro.serialno')"
    root="$(adb_read 'id -u')"
    hw="$(adb_read 'getprop oppo.hw_id 2>/dev/null || true')"
    if [[ -z "$hw" ]]; then
        cmdline="$(adb_read 'cat /proc/cmdline')"
        read -r -a tokens <<<"$cmdline"
        for token in "${tokens[@]}"; do
            case "$token" in
                oppo.hw_id=*)
                    hw=${token#oppo.hw_id=}
                    hw_tokens=$((hw_tokens + 1))
                    ;;
            esac
        done
        ((hw_tokens == 1)) ||
            fatal "missing or ambiguous Beluga hardware boot argument"
    fi
    [[ "$product" == "beluga" && "$reported" == "$serial" &&
       "$root" == "0" &&
       ( "$hw" == "10" || "$hw" == "a" || "$hw" == "A" ) ]] ||
        fatal "target product/serial/root/HW-ID preflight failed"
}

capture_runtime() {
    local output=$1
    adb_read '
printf "epoch_ms\t%s\n" "$(( $(date +%s) * 1000 ))"
printf "boot_id\t"; cat /proc/sys/kernel/random/boot_id
awk "\$1 == \"btime\" {printf \"boot_epoch_s\\t%s\\n\", \$2}" /proc/stat
printf "uptime\t"; cut -d" " -f1 /proc/uptime
printf "sensor_subsystem\t"; systemctl is-active bolide-subsystem@sensors.service 2>/dev/null || true
printf "sensorfw_owner\t"; dbus-send --system --print-reply --reply-timeout=3000 --dest=org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus.NameHasOwner string:com.nokia.SensorService 2>/dev/null | grep -q "boolean true" && echo true || echo false
for unit in bolide-powerd.service sensorfwd.service; do
    printf "invocation_%s\t" "$unit"
    systemctl show "$unit" -p InvocationID --value 2>/dev/null || echo unavailable
done
printf "snshub_data\t"; [ -e /dev/snshub_data ] && echo present || echo missing
printf "sns_batch\t"; [ -e /dev/sns_batch ] && echo present || echo missing
printf "raw_step_counter\t"
busctl --system --auto-start=no --timeout=2s call \
    com.nokia.SensorService /SensorManager/stepcountersensor \
    local.StepCounterSensor steps 2>/dev/null || echo unavailable
for d in /sys/bus/iio/devices/iio:device*; do
    [ -d "$d" ] || continue
    name=$(cat "$d/name" 2>/dev/null || true)
    case "$name" in
        *accelerometer*|*accel*|*gyroscope*|*gyro*)
            enabled=missing
            [ -r "$d/buffer/enable" ] &&
                enabled=$(tr -d "\r\n" <"$d/buffer/enable")
            printf "raw_buffer\t%s\t%s\t%s\n" "$d" "$name" "$enabled"
            ;;
    esac
done
' >"$output"
    chmod 0600 "$output"
}

capture_phase() {
    local prefix="$state_dir/$1"
    dbus_json GetCurrentState >"$prefix-state.json"
    dbus_json GetSensorDiagnostics >"$prefix-sensors.json"
    dbus_json GetHealthSettings >"$prefix-health-settings.json"
    dbus_json GetProfile "string:week" >"$prefix-week-profile.json"
    dbus_json GetDisplayState >"$prefix-display.json"
    dbus_text GetActiveProfile >"$prefix-active-profile.txt"
    capture_runtime "$prefix-runtime.tsv"
}

require_file() {
    local file=$1 description=$2
    [[ -f "$file" && ! -L "$file" && -s "$file" ]] ||
        fatal "$description is missing or unsafe"
}

require_phase_prerequisite() {
    local prefix=$1 description=$2 suffix
    for suffix in state.json sensors.json health-settings.json \
        week-profile.json display.json active-profile.txt runtime.tsv; do
        require_file "$state_dir/$prefix-$suffix" \
            "$description $suffix evidence"
    done
}

require_phase_output_absent() {
    local prefix=$1 artifact
    for artifact in "$state_dir/$prefix-"*; do
        [[ ! -e "$artifact" && ! -L "$artifact" ]] ||
            fatal "phase evidence already exists: $artifact"
    done
}

assert_runtime_backend() {
    local runtime=$1 unit invocation
    [[ "$(runtime_value "$runtime" sensor_subsystem)" == "active" ]] ||
        fatal "bolide-subsystem@sensors is not active"
    [[ "$(runtime_value "$runtime" sensorfw_owner)" == "true" ]] ||
        fatal "com.nokia.SensorService has no system-bus owner"
    for unit in bolide-powerd.service sensorfwd.service; do
        invocation="$(runtime_value "$runtime" "invocation_$unit")"
        [[ "$invocation" =~ ^[0-9a-f]{32}$ && "$invocation" != 00000000000000000000000000000000 ]] ||
            fatal "$unit invocation is missing or invalid"
    done
    [[ "$(runtime_value "$runtime" snshub_data)" == "present" &&
       "$(runtime_value "$runtime" sns_batch)" == "present" ]] ||
        fatal "Beluga SensorFW MCU transport nodes are missing"
    while IFS=$'\t' read -r key path name enabled; do
        [[ "$key" == "raw_buffer" ]] || continue
        [[ "$enabled" == "0" || "$enabled" == "missing" ]] ||
            fatal "raw accel/gyro IIO buffer is enabled: $path=$enabled"
    done < <(awk -F '\t' '$1=="raw_buffer"' "$runtime")
}

assert_backend_policy() {
    local prefix=$1
    jq -e '
        .backend == "sensorfw" and
        .backend_ready == true and
        (.available_sensors | type == "array") and
        (.available_sensors | index("heart_rate") != null) and
        (.available_sensors | index("step_count") != null) and
        (.pending_sensor_states | type == "array" and length == 0) and
        (.leases | type == "array" and length == 1) and
        (.leases[0] |
            .lease_id != "" and
            .sensor == "step_count" and
            .caller == "bolide-powerd-health" and
            .purpose == "daily-hardware-step-counter" and
            .interval_ms == 600000 and
            .ttl_ms == 900000 and
            .acquired_at_ms > 0 and
            .expires_at_ms > .acquired_at_ms)
    ' "$state_dir/$prefix-sensors.json" >/dev/null ||
        fatal "SensorFW backend, discovery, or lease state is invalid"

    jq -e '
        .active_profile == "week" and
        .workout.active == false and
        .workout.paused == false and
        .subsystems.transitioning == false and
        .subsystems.states.sensors.state == "active" and
        .subsystems.states.sensors.hardware_state == "active" and
        .health.running == true and
        .health.workout_active == false and
        .health.hr_sampling_mode == "ten_minute_burst" and
        .health.hr_burst_active == false and
        .health.hr_cadence_seconds == 600 and
        .health.hr_wake_alarm_armed == true and
        .health.hr_wake_alarm_fault == "" and
        .health.step_recovery_cadence_seconds == 600 and
        .health.step_recovery_coalesced == true and
        (.health.step_source == "stepcountersensor" or
         .health.step_source == "sensorfw") and
        (.health.last_step_counter |
            type == "number" and . >= 0 and . == floor) and
        (.sensors.backend == "sensorfw") and
        (.sensors.backend_ready == true) and
        (.sensors.pending_sensor_states |
            type == "array" and length == 0) and
        (.sensors.leases | type == "array" and length == 1) and
        (.sensors.leases[0] |
            .lease_id != "" and
            .sensor == "step_count" and
            .caller == "bolide-powerd-health" and
            .purpose == "daily-hardware-step-counter" and
            .interval_ms == 600000 and
            .ttl_ms == 900000)
    ' "$state_dir/$prefix-state.json" >/dev/null ||
        fatal "GetCurrentState SensorFW/health truth is invalid"

    jq -e '
        .enabled == true and
        .steps.enabled == true and
        .steps.minimum_mode == "low" and
        .steps.sampling_mode == "profile" and
        .heart_rate.enabled == true and
        .heart_rate.minimum_mode == "low" and
        .heart_rate.sampling_mode == "ten_minute_burst" and
        .heart_rate.cadence_seconds == 600 and
        .hrv.enabled == false and
        .spo2.enabled == false
    ' "$state_dir/$prefix-health-settings.json" >/dev/null ||
        fatal "health policy is not steps + one ten-minute HR burst"

    jq -e '
        .id == "week" and
        (.sensors | type == "object") and
        all(.sensors[]; . == "off") and
        .sampling.heart_rate.mode == "ten_minute_burst" and
        .sampling.heart_rate.interval_minutes == 10 and
        .sampling.step_counter.mode == "profile" and
        .sampling.step_counter.interval_minutes == 10 and
        .features.dedicated_step_counter == true
    ' "$state_dir/$prefix-week-profile.json" >/dev/null ||
        fatal "Week profile grants a raw sensor or lacks exact health policy"
    [[ "$(cat "$state_dir/$prefix-active-profile.txt")" == "week" ]] ||
        fatal "$prefix active profile is not week"
    assert_runtime_backend "$state_dir/$prefix-runtime.tsv"
}

snapshot_step() {
    jq -er '
        .health.last_step_counter as $counter |
        if ($counter | type) == "number" and
           $counter >= 0 and $counter == ($counter | floor)
        then $counter
        else error("invalid last_step_counter")
        end
    ' "$1"
}

snapshot_raw_steps() {
    local raw
    raw="$(runtime_value "$1" raw_step_counter)"
    if [[ ! "$raw" =~ ^\(tu\)[[:space:]]+([0-9]{1,18})[[:space:]]+([0-9]{1,10})$ ]] ||
       ((10#${BASH_REMATCH[1]} == 0 || 10#${BASH_REMATCH[2]} > 4294967295)); then
        fatal "SensorFW step counter has no valid hardware observation"
    fi
    printf '%s %s\n' "$((10#${BASH_REMATCH[1]}))" "$((10#${BASH_REMATCH[2]}))"
}

assert_committed_step_count() {
    local prefix=$1 count=$2 accepted
    accepted="$(snapshot_step "$state_dir/$prefix-state.json")"
    ((count == accepted)) ||
        fatal "$prefix raw SensorFW count $count does not match powerd's count $accepted"
    jq -e '.health.step_state_dirty == false' \
        "$state_dir/$prefix-state.json" >/dev/null ||
        fatal "$prefix powerd step counter is not durably committed"
}

snapshot_committed_raw_steps() {
    local prefix=$1 raw count
    raw="$(snapshot_raw_steps "$state_dir/$prefix-runtime.tsv")"
    read -r _ count <<<"$raw"
    assert_committed_step_count "$prefix" "$count"
    printf '%s\n' "$raw"
}

snapshot_boot() {
    local boot_id
    boot_id="$(runtime_value "$1" boot_id)"
    [[ -n "$boot_id" && "$boot_id" != *$'\n'* ]] ||
        fatal "runtime boot ID is missing or ambiguous"
    printf '%s\n' "$boot_id"
}

snapshot_epoch() {
    local epoch_ms
    epoch_ms="$(runtime_value "$1" epoch_ms)"
    [[ "$epoch_ms" =~ ^[0-9]+$ ]] ||
        fatal "runtime epoch_ms is invalid"
    printf '%s\n' "$epoch_ms"
}

snapshot_uptime_cs() {
    local uptime
    uptime="$(runtime_value "$1" uptime)"
    [[ "$uptime" =~ ^([0-9]{1,14})[.]([0-9]{2})$ ]] ||
        fatal "runtime uptime is invalid"
    printf '%s\n' "$((10#${BASH_REMATCH[1]} * 100 + 10#${BASH_REMATCH[2]}))"
}

snapshot_counter() {
    local file=$1 field=$2
    jq -er --arg field "$field" '
        .health[$field] as $counter |
        if ($counter | type) == "number" and
           $counter >= 0 and $counter == ($counter | floor)
        then $counter
        else error("invalid health counter: " + $field)
        end
    ' "$file"
}

assert_display_off() {
    local prefix=$1
    jq -e '
        .state_status == "applied" and
        .display_on == false and
        .display.on == false
    ' "$state_dir/$prefix-display.json" >/dev/null ||
        fatal "$prefix display state is not applied off"
}

print_assertions() {
    cat <<'EOF'
Bounded D-Bus assertions:
  - NameHasOwner(com.nokia.SensorService) == true within 8s.
  - GetCurrentState.active_profile == "week".
  - GetSensorDiagnostics.backend == "sensorfw", backend_ready == true.
  - available_sensors contains heart_rate and step_count.
  - pending_sensor_states == [].
  - exactly one lease exists: sensor=step_count,
    caller=bolide-powerd-health,
    purpose=daily-hardware-step-counter.
  - the lease interval/TTL are exactly 600000/900000 ms.
  - no accelerometer, gyroscope or heart_rate lease exists outside a burst.
  - health step_source identifies stepcountersensor or sensorfw;
    last_step_counter >= 0.
  - HR policy is ten_minute_burst with cadence_seconds=600.
  - the ten-minute BOOTTIME alarm is armed with no wake-alarm fault.
  - every raw Week-profile sensor is off; the dedicated step counter is on.
Sysfs assertions:
  - /dev/snshub_data and /dev/sns_batch exist.
  - no accelerometer/gyroscope IIO buffer/enable reads as 1.
Phase assertions:
  - preflight: raw SensorFW step counter reports a nonzero event timestamp
    and matches a durably committed powerd counter.
  - display-off: after 60-900s of boot uptime, applied display_off, same boot,
    same powerd/SensorFW invocations and the same dedicated step lease.
    Raw SensorFW timestamp and matching committed count advance while walking.
  - post-reboot: after 1-1800s, changed boot and SensorFW ready. A timestamped
    raw step count matches a monotonic powerd observation from the new boot.
  - hr-window: 600-780 seconds, exactly one quality-0 sensorfw HR sample,
    one correlated completion, at most two attempts/one retry, sensors released,
    no heart-rate lease and no hr_miss; step remains monotonic.
  - live hr-window is blocked without explicit human contact confirmation.
  - no_contact is retained as a miss and is never promoted to HR success.
No simulated or sysfs backend sample/diagnostic is accepted.
EOF
}

phase_preflight() {
    require_phase_output_absent 00-preflight
    capture_phase 00-preflight
    assert_backend_policy 00-preflight
    snapshot_committed_raw_steps 00-preflight >/dev/null
}

phase_display_off() {
    require_phase_prerequisite 00-preflight preflight
    require_phase_output_absent 10-display-off
    capture_phase 10-display-off
    assert_backend_policy 10-display-off
    assert_display_off 10-display-off
    local elapsed_cs start_uptime_cs end_uptime_cs start_boot end_boot
    local start_raw end_raw start_time end_time start_count end_count unit
    start_boot="$(snapshot_boot "$state_dir/00-preflight-runtime.tsv")"
    end_boot="$(snapshot_boot "$state_dir/10-display-off-runtime.tsv")"
    [[ "$end_boot" == "$start_boot" ]] ||
        fatal "boot changed before the reboot phase"
    start_uptime_cs="$(snapshot_uptime_cs "$state_dir/00-preflight-runtime.tsv")"
    end_uptime_cs="$(snapshot_uptime_cs "$state_dir/10-display-off-runtime.tsv")"
    elapsed_cs=$((end_uptime_cs - start_uptime_cs))
    ((elapsed_cs >= display_off_min_seconds * 100 &&
      elapsed_cs <= display_off_max_seconds * 100)) ||
        fatal "display-off elapsed $elapsed_cs centiseconds is outside 60..900s"
    assert_runtime_backend "$state_dir/00-preflight-runtime.tsv"
    for unit in bolide-powerd.service sensorfwd.service; do
        [[ "$(runtime_value "$state_dir/00-preflight-runtime.tsv" "invocation_$unit")" == \
           "$(runtime_value "$state_dir/10-display-off-runtime.tsv" "invocation_$unit")" ]] ||
            fatal "$unit restarted during the display-off phase"
    done
    local start_lease end_lease
    start_lease="$(jq -er '.leases[0].lease_id | select(type == "string" and length > 0)' \
        "$state_dir/00-preflight-sensors.json")" || fatal "missing initial step lease"
    end_lease="$(jq -er '.leases[0].lease_id | select(type == "string" and length > 0)' \
        "$state_dir/10-display-off-sensors.json")" || fatal "missing final step lease"
    [[ "$start_lease" == "$end_lease" ]] || fatal "step lease changed during the display-off phase"
    start_raw="$(snapshot_committed_raw_steps 00-preflight)"
    end_raw="$(snapshot_raw_steps "$state_dir/10-display-off-runtime.tsv")"
    read -r start_time start_count <<<"$start_raw"
    read -r end_time end_count <<<"$end_raw"
    ((end_time > start_time && end_count > start_count)) ||
        fatal "raw SensorFW step timestamp or count did not advance while the display was off"
    assert_committed_step_count 10-display-off "$end_count"
}

phase_post_reboot() {
    require_phase_prerequisite 10-display-off display-off
    require_phase_output_absent 20-post-reboot
    capture_phase 20-post-reboot
    assert_backend_policy 20-post-reboot
    assert_display_off 20-post-reboot
    local elapsed before_ms after_ms before_boot after_boot boot_epoch_s boot_ms
    local before_step after_step observed_ms
    before_ms="$(snapshot_epoch "$state_dir/10-display-off-runtime.tsv")"
    after_ms="$(snapshot_epoch "$state_dir/20-post-reboot-runtime.tsv")"
    elapsed=$(((after_ms - before_ms) / 1000))
    ((elapsed > 0 && elapsed <= reboot_max_seconds)) ||
        fatal "post-reboot observation elapsed is outside 1..1800s"
    before_boot="$(snapshot_boot "$state_dir/10-display-off-runtime.tsv")"
    after_boot="$(snapshot_boot "$state_dir/20-post-reboot-runtime.tsv")"
    [[ "$after_boot" != "$before_boot" ]] ||
        fatal "post-reboot boot ID did not change"
    boot_epoch_s="$(runtime_value "$state_dir/20-post-reboot-runtime.tsv" boot_epoch_s)"
    [[ "$boot_epoch_s" =~ ^[0-9]{1,10}$ ]] ||
        fatal "post-reboot boot time is missing or invalid"
    boot_ms=$((10#$boot_epoch_s * 1000))
    ((boot_ms >= before_ms && boot_ms <= after_ms)) ||
        fatal "post-reboot boot time is outside the observation window"
    before_step="$(snapshot_step "$state_dir/10-display-off-state.json")"
    after_step="$(snapshot_step "$state_dir/20-post-reboot-state.json")"
    ((after_step >= before_step)) ||
        fatal "step counter regressed across reboot"
    snapshot_committed_raw_steps 20-post-reboot >/dev/null
    observed_ms="$(snapshot_counter "$state_dir/20-post-reboot-state.json" \
        last_step_source_ts_ms)"
    # Boot and capture times are both truncated to whole seconds.
    ((observed_ms >= boot_ms + 1000 && observed_ms <= after_ms + 999)) ||
        fatal "post-reboot powerd step observation is stale or outside the boundary"
}

phase_hr_window() {
    require_phase_prerequisite 20-post-reboot post-reboot
    require_phase_output_absent 30-hr-window
    local elapsed start_ms current
    start_ms="$(snapshot_epoch "$state_dir/20-post-reboot-runtime.tsv")"
    for _ in $(seq 1 18); do
        current="$(dbus_json GetCurrentState)"
        if jq -e '.health.hr_burst_active == false and
                  (.sensors.leases |
                       all(.sensor != "heart_rate"))' \
            <<<"$current" >/dev/null; then
            break
        fi
        sleep 5
    done
    current="$(dbus_json GetCurrentState)"
    if jq -e '.health.hr_burst_active == true or
              (.sensors.leases |
                   any(.sensor == "heart_rate"))' \
        <<<"$current" >/dev/null; then
        fatal "HR burst did not settle inside the bounded completion wait"
    fi
    capture_phase 30-hr-window
    assert_backend_policy 30-hr-window
    assert_display_off 30-hr-window
    local end_ms expected_attempts start_step final_step \
        start_misses final_misses start_duplicates final_duplicates
    end_ms="$(snapshot_epoch "$state_dir/30-hr-window-runtime.tsv")"
    elapsed=$(( (end_ms - start_ms) / 1000 ))
    ((elapsed >= hr_window_min_seconds &&
      elapsed <= hr_window_max_seconds)) ||
        fatal "HR observation is ${elapsed}s, expected 600..780s"

    dbus_json GetHealthData "string:hr" \
        "int64:$start_ms" "int64:$end_ms" \
        >"$state_dir/30-hr-window-hr.json"
    dbus_json GetHealthData "string:hr_miss" \
        "int64:$start_ms" "int64:$end_ms" \
        >"$state_dir/30-hr-window-hr-miss.json"

    jq -e --argjson start "$start_ms" --argjson end "$end_ms" '
        type == "array" and length == 1 and
        all(.[];
            .ts >= $start and .ts <= $end and
            .value > 0 and .quality == 0 and
            .source == "sensorfw" and
            .source_ts >= $start and .source_ts <= $end)
    ' "$state_dir/30-hr-window-hr.json" >/dev/null ||
        fatal "expected exactly one valid SensorFW HR sample"
    jq -e 'type == "array" and length == 0' \
        "$state_dir/30-hr-window-hr-miss.json" >/dev/null ||
        fatal "the ten-minute HR burst recorded an explicit miss"
    jq -e --argjson start "$start_ms" --argjson end "$end_ms" '
        .audit as $audit |
        [ $audit[] | select(
            .sensor == "heart_rate" and .ts_ms >= $start and
            .ts_ms <= $end and .event == "hr_burst_started"
          ) ] as $starts |
        [ $audit[] | select(
            .sensor == "heart_rate" and .ts_ms >= $start and
            .ts_ms <= $end and .event == "hr_burst_retry"
          ) ] as $retries |
        [ $audit[] | select(
            .sensor == "heart_rate" and .ts_ms >= $start and
            .ts_ms <= $end and .event == "hr_burst_complete"
          ) ] as $completions |
        [ $audit[] | select(
            .sensor == "heart_rate" and .ts_ms >= $start and
            .ts_ms <= $end and .event == "hr_sample_accepted"
          ) ] as $accepted |
        ($starts | length) as $attempts |
        ($attempts >= 1 and $attempts <= 2) and
        (($retries | length) == ($attempts - 1)) and
        (($completions | length) == 1) and
        (($accepted | length) == 1) and
        ([$starts[].details.attempt] ==
            [range(1; $attempts + 1)]) and
        all($starts[]; (.details.lease_id | type == "string" and length > 0)) and
        all($retries[];
            .details.attempt >= 1 and
            .details.attempt < 2 and
            .details.success == false and
            .details.sensor_released == true) and
        ($completions[0].details.success == true and
         $completions[0].details.sensor_released == true and
         $completions[0].details.attempt == $attempts) and
        ($accepted[0].details.source == "sensorfw" and
         $accepted[0].details.quality == 0 and
         $accepted[0].details.source_ts_ms >= $start and
         $accepted[0].details.source_ts_ms <= $end) and
        ([ $audit[] | select(
             .sensor == "heart_rate" and .ts_ms >= $start and
             .ts_ms <= $end and
             (.event == "hr_burst_stop_pending" or
              .event == "hr_burst_missed")
           ) ] | length == 0)
    ' "$state_dir/30-hr-window-sensors.json" >/dev/null ||
        fatal "HR burst completion/retry/release audit is not bounded"

    expected_attempts="$(jq -er --argjson start "$start_ms" \
        --argjson end "$end_ms" '
        [ .audit[] | select(
            .sensor == "heart_rate" and .ts_ms >= $start and
            .ts_ms <= $end and .event == "hr_burst_started"
          ) ] | length
    ' "$state_dir/30-hr-window-sensors.json")"
    jq -e --argjson start "$start_ms" --argjson end "$end_ms" \
        --argjson attempts "$expected_attempts" '
        .health.hr_burst_active == false and
        .health.hr_attempt == $attempts and
        .health.last_hr_quality == 0 and
        .health.last_hr_source_ts_ms >= $start and
        .health.last_hr_source_ts_ms <= $end and
        (.sensors.leases | type == "array" and length == 1) and
        (.sensors.leases[0].sensor == "step_count")
    ' "$state_dir/30-hr-window-state.json" \
        >/dev/null ||
        fatal "HR burst or heart-rate lease remained after the window"
    start_misses="$(snapshot_counter \
        "$state_dir/20-post-reboot-state.json" hr_misses)"
    final_misses="$(snapshot_counter \
        "$state_dir/30-hr-window-state.json" hr_misses)"
    start_duplicates="$(snapshot_counter \
        "$state_dir/20-post-reboot-state.json" hr_duplicates_rejected)"
    final_duplicates="$(snapshot_counter \
        "$state_dir/30-hr-window-state.json" hr_duplicates_rejected)"
    ((final_misses == start_misses)) ||
        fatal "HR miss counter increased during the valid window"
    ((final_duplicates == start_duplicates)) ||
        fatal "HR duplicate counter increased during the valid window"
    start_step="$(snapshot_step \
        "$state_dir/20-post-reboot-state.json")"
    final_step="$(snapshot_step \
        "$state_dir/30-hr-window-state.json")"
    ((final_step >= start_step)) ||
        fatal "step counter regressed during the HR window"
    assert_runtime_backend \
        "$state_dir/30-hr-window-runtime.tsv"
}

dry_run=0
while (($#)); do
    case "$1" in
        --adb-serial)
            [[ $# -ge 2 && -n "${2:-}" ]] ||
                fatal "--adb-serial requires a value"
            serial=${2:-}
            shift 2
            ;;
        --state-dir)
            [[ $# -ge 2 && -n "${2:-}" ]] ||
                fatal "--state-dir requires a value"
            state_dir=${2:-}
            shift 2
            ;;
        --phase)
            [[ $# -ge 2 && -n "${2:-}" ]] ||
                fatal "--phase requires a value"
            phase=${2:-}
            shift 2
            ;;
        --timeout)
            [[ $# -ge 2 && -n "${2:-}" ]] ||
                fatal "--timeout requires a value"
            timeout_seconds=${2:-}
            shift 2
            ;;
        --human-contact-confirmed)
            human_contact_confirmed=1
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

[[ "$serial" == "231aef53" ]] ||
    fatal "only watch serial 231aef53 is accepted"
[[ "$phase" == "preflight" || "$phase" == "display-off" ||
   "$phase" == "post-reboot" || "$phase" == "hr-window" ]] ||
    fatal "--phase is required and invalid"
[[ -n "$state_dir" ]] ||
    fatal "--state-dir is required"
[[ "$timeout_seconds" == "8" ]] ||
    fatal "per-read timeout is fixed at exactly 8 seconds"
if ((human_contact_confirmed)) && [[ "$phase" != "hr-window" ]]; then
    fatal "--human-contact-confirmed is valid only for hr-window"
fi
if (( ! dry_run )) && [[ "$phase" == "hr-window" ]] &&
   (( ! human_contact_confirmed )); then
    fatal "live hr-window requires explicit human skin-contact confirmation"
fi

if ((dry_run)); then
    printf 'phase=%s serial=%s state_dir=%s timeout=%ss human_contact=%s\n' \
        "$phase" "$serial" "$state_dir" "$timeout_seconds" \
        "$human_contact_confirmed"
    print_assertions
    exit 0
fi

for command in "$adb_bin" timeout jq sed awk; do
    need_command "$command"
done
umask 077
[[ ! -L "$state_dir" ]] ||
    fatal "--state-dir must not be a symbolic link"
mkdir -p -m 700 "$state_dir"
[[ -d "$state_dir" && ! -L "$state_dir" ]] ||
    fatal "--state-dir is not a safe directory"
chmod 700 "$state_dir"
preflight_target

case "$phase" in
    preflight) phase_preflight ;;
    display-off) phase_display_off ;;
    post-reboot) phase_post_reboot ;;
    hr-window) phase_hr_window ;;
esac

printf 'SensorFW acceptance %s assertions passed for %s\n' \
    "$phase" "$serial"
