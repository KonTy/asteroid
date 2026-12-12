#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
scripts_dir="$(cd -- "$script_dir/.." && pwd)"
runner="$scripts_dir/assert-beluga-sensorfw-acceptance.sh"
tmpdir=""

cleanup() {
    if [[ -n "$tmpdir" && -d "$tmpdir" &&
          "${SFW_ACCEPT_KEEP_TEST_TMP:-0}" != "1" ]]; then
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
    fail "SensorFW acceptance script is not executable"

tmpdir="$(mktemp -d)"
mkdir -m 700 "$tmpdir/bin"
fake_adb="$tmpdir/bin/adb"
adb_log="$tmpdir/adb.log"

cat >"$fake_adb" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail

printf '%q ' "$@" >>"$SFW_ADB_LOG"
printf '\n' >>"$SFW_ADB_LOG"

reply_json() {
    local value=$1
    if [[ "${SFW_FAULT:-}" == "dbus-unescaped" ]]; then
        printf 'method return\n   string "%s"\n' "$value"
    else
        printf 'method return\n   string %s\n' \
            "$(printf '%s' "$value" | jq -Rs .)"
    fi
}

if [[ "${1:-}" == "devices" ]]; then
    printf 'List of devices attached\n'
    printf '231aef53\tdevice product:beluga model:OPPO_WATCH\n'
    exit 0
fi

[[ "${1:-}" == "-s" && "${2:-}" == "231aef53" ]] ||
    exit 91
shift 2
[[ "${1:-}" == "exec-out" ]] ||
    exit 92
shift
[[ "${1:-}" == "sh" && "${2:-}" == "-c" ]] ||
    exit 93
shift 2
remote=${1:-}

case "$remote" in
    *"ProfileManager.Set"*|*"ProfileManager.Start"*|\
    *"ProfileManager.Pause"*|*"ProfileManager.Stop"*|\
    *"ProfileManager.Release"*|*"systemctl start"*|\
    *"systemctl stop"*|*"systemctl reboot"*|*"reboot"* )
        printf 'mutation refused: %s\n' "$remote" >&2
        exit 94
        ;;
esac

case "$remote" in
    "getprop ro.product.device") printf 'beluga\n' ;;
    "getprop ro.serialno") printf '231aef53\n' ;;
    "id -u") printf '0\n' ;;
    "getprop oppo.hw_id 2>/dev/null || true")
        case "${SFW_FAULT:-}" in
            hw-property-empty|wrong-hw|duplicate-hw) ;;
            wrong-hw-property) printf '11\n' ;;
            *) printf '10\n' ;;
        esac
        ;;
    "cat /proc/cmdline")
        case "${SFW_FAULT:-}" in
            wrong-hw) printf 'androidboot.hardware=beluga oppo.hw_id=11\n' ;;
            duplicate-hw) printf 'androidboot.hardware=beluga oppo.hw_id=10 oppo.hw_id=10\n' ;;
            *) printf 'androidboot.hardware=beluga oppo.hw_id=10\n' ;;
        esac
        ;;
    *'printf "epoch_ms\t'*)
        uptime=700.00
        case "$SFW_PHASE" in
            preflight)
                epoch_ms=1760000000000
                boot_id=boot-a
                ;;
            display-off)
                epoch_ms=1760000060000
                boot_id=boot-a
                uptime=760.00
                case "${SFW_FAULT:-}" in
                    wall-clock-backward) epoch_ms=1759999960000 ;;
                    uptime-short) uptime=759.99 ;;
                    uptime-long) uptime=1600.01 ;;
                esac
                ;;
            post-reboot)
                epoch_ms=1760000120000
                if [[ "${SFW_FAULT:-}" == "same-boot" ]]; then
                    boot_id=boot-a
                else
                    boot_id=boot-b
                fi
                ;;
            hr-window)
                epoch_ms=1760000720000
                [[ "${SFW_FAULT:-}" != "hr-short" ]] ||
                    epoch_ms=1760000719000
                boot_id=boot-b
                ;;
            *) exit 95 ;;
        esac
        printf 'epoch_ms\t%s\n' "$epoch_ms"
        printf 'boot_id\t%s\n' "$boot_id"
        case "$boot_id" in
            boot-a) printf 'boot_epoch_s\t1759999300\n' ;;
            boot-b) printf 'boot_epoch_s\t1760000068\n' ;;
        esac
        printf 'uptime\t%s\n' "$uptime"
        printf 'sensor_subsystem\tactive\n'
        printf 'sensorfw_owner\ttrue\n'
        printf 'invocation_bolide-powerd.service\taaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n'
        case "${SFW_FAULT:-}" in
            missing-invocation) : ;;
            sensor-restarted) printf 'invocation_sensorfwd.service\tcccccccccccccccccccccccccccccccc\n' ;;
            *) printf 'invocation_sensorfwd.service\tbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n' ;;
        esac
        printf 'snshub_data\tpresent\n'
        printf 'sns_batch\tpresent\n'
        case "${SFW_FAULT:-}" in
            raw-step-absent) printf 'raw_step_counter\t(tu) 0 0\n' ;;
            raw-step-malformed) printf 'raw_step_counter\t(u) 105\n' ;;
            raw-step-stale) printf 'raw_step_counter\t(tu) 10000000 105\n' ;;
            raw-step-unchanged) printf 'raw_step_counter\t(tu) 70000000 100\n' ;;
            raw-step-mismatch)
                case "$SFW_PHASE" in
                    preflight) printf 'raw_step_counter\t(tu) 10000000 101\n' ;;
                    *) printf 'raw_step_counter\t(tu) 70000000 106\n' ;;
                esac
                ;;
            *)
                case "$SFW_PHASE" in
                    preflight) printf 'raw_step_counter\t(tu) 10000000 100\n' ;;
                    *) printf 'raw_step_counter\t(tu) 70000000 105\n' ;;
                esac
                ;;
        esac
        if [[ "${SFW_FAULT:-}" == "raw-buffer" ]]; then
            printf 'raw_buffer\t/sys/bus/iio/devices/iio:device0\taccel\t1\n'
        else
            printf 'raw_buffer\t/sys/bus/iio/devices/iio:device0\taccel\t0\n'
        fi
        printf 'raw_buffer\t/sys/bus/iio/devices/iio:device1\tgyro\t0\n'
        ;;
    *"ProfileManager.GetCurrentState"*)
        case "$SFW_PHASE" in
            preflight)
                step=100; step_ts=1759999999000; last_hr=0; hr_attempt=1
                ;;
            display-off)
                step=105; step_ts=1760000059000; last_hr=0; hr_attempt=1
                ;;
            post-reboot)
                step=105; step_ts=1760000119000; last_hr=0; hr_attempt=1
                [[ "${SFW_FAULT:-}" != "post-reboot-stale-read" ]] ||
                    step_ts=1760000067000
                ;;
            hr-window)
                step=110
                step_ts=1760000719999
                last_hr=1760000716000
                hr_attempt=2
                ;;
            *) exit 96 ;;
        esac
        misses=0
        duplicates=0
        step_source=sensorfw
        [[ "${SFW_FAULT:-}" != "step-regression" ||
           "$SFW_PHASE" != "hr-window" ]] || step=104
        [[ "${SFW_FAULT:-}" != "step-unchanged" ||
           "$SFW_PHASE" != "display-off" ]] || step=100
        [[ "${SFW_FAULT:-}" != "duplicates" ||
           "$SFW_PHASE" != "hr-window" ]] || duplicates=1
        [[ "${SFW_FAULT:-}" != "step-source" ]] || step_source=sysfs
        lease="$(jq -cn '{
            lease_id:"step-lease",
            caller:"bolide-powerd-health",
            purpose:"daily-hardware-step-counter",
            sensor:"step_count",
            interval_ms:600000,
            ttl_ms:900000,
            acquired_at_ms:1760000000000,
            expires_at_ms:1760000900000
        }')"
        if [[ "${SFW_FAULT:-}" == "extra-lease" ]]; then
            extra="$(jq -cn '{
                lease_id:"hr-lease",
                caller:"bolide-powerd-health",
                purpose:"daily-10m-hr-burst",
                sensor:"heart_rate",
                interval_ms:1000,
                ttl_ms:60000,
                acquired_at_ms:1760000715000,
                expires_at_ms:1760000775000
            }')"
            leases="$(jq -cn --argjson step "$lease" \
                --argjson extra "$extra" '[$step,$extra]')"
        else
            leases="$(jq -cn --argjson step "$lease" '[$step]')"
        fi
        state="$(jq -cn \
            --argjson step "$step" \
            --argjson stepTs "$step_ts" \
            --argjson lastHr "$last_hr" \
            --argjson attempt "$hr_attempt" \
            --argjson misses "$misses" \
            --argjson duplicates "$duplicates" \
            --arg stepSource "$step_source" \
            --arg fault "${SFW_FAULT:-}" \
            --argjson leases "$leases" \
            '{
                active_profile:"week",
                workout:{active:false,paused:false},
                subsystems:{
                    transitioning:false,
                    states:{sensors:{state:"active",hardware_state:"active"}}
                },
                health:{
                    running:true,
                    workout_active:false,
                    hr_sampling_mode:"ten_minute_burst",
                    hr_burst_active:false,
                    hr_cadence_seconds:600,
                    hr_wake_alarm_armed:true,
                    hr_wake_alarm_fault:"",
                    step_recovery_cadence_seconds:600,
                    step_recovery_coalesced:true,
                    hr_attempt:$attempt,
                    hr_misses:$misses,
                    hr_duplicates_rejected:$duplicates,
                    last_hr_source_ts_ms:$lastHr,
                    last_hr_quality:0,
                    step_source:$stepSource,
                    step_state_dirty:($fault == "step-state-dirty"),
                    last_step_counter:$step,
                    last_step_source_ts_ms:$stepTs
                },
                sensors:{
                    backend:"sensorfw",
                    backend_ready:true,
                    pending_sensor_states:[],
                    leases:$leases
                }
            }')"
        reply_json "$state"
        ;;
    *"ProfileManager.GetSensorDiagnostics"*)
        lease_id=step-lease
        [[ "${SFW_FAULT:-}" != "new-step-lease" ]] || lease_id=other-step-lease
        lease="$(jq -cn --arg id "$lease_id" '{
            lease_id:$id,
            caller:"bolide-powerd-health",
            purpose:"daily-hardware-step-counter",
            sensor:"step_count",
            interval_ms:600000,
            ttl_ms:900000,
            acquired_at_ms:1760000000000,
            expires_at_ms:1760000900000
        }')"
        leases="$(jq -cn --argjson step "$lease" '[$step]')"
        if [[ "${SFW_FAULT:-}" == "extra-lease" ]]; then
            leases="$(jq -cn --argjson step "$lease" '[ $step, {
                lease_id:"hr-lease",
                caller:"bolide-powerd-health",
                purpose:"daily-10m-hr-burst",
                sensor:"heart_rate",
                interval_ms:1000,
                ttl_ms:60000,
                acquired_at_ms:1760000715000,
                expires_at_ms:1760000775000
            }]')"
        fi
        audit='[]'
        if [[ "$SFW_PHASE" == "hr-window" ]]; then
            audit="$(jq -cn '[
                {
                    ts_ms:1760000710000,
                    event:"hr_burst_started",
                    sensor:"heart_rate",
                    details:{attempt:1,lease_id:"hr-lease-1"}
                },
                {
                    ts_ms:1760000711000,
                    event:"hr_burst_retry",
                    sensor:"heart_rate",
                    details:{
                        attempt:1,success:false,sensor_released:true,
                        reason:"timeout"
                    }
                },
                {
                    ts_ms:1760000715000,
                    event:"hr_burst_started",
                    sensor:"heart_rate",
                    details:{attempt:2,lease_id:"hr-lease-2"}
                },
                {
                    ts_ms:1760000716000,
                    event:"hr_sample_accepted",
                    sensor:"heart_rate",
                    details:{
                        source:"sensorfw",quality:0,
                        source_ts_ms:1760000716000
                    }
                },
                {
                    ts_ms:1760000717000,
                    event:"hr_burst_complete",
                    sensor:"heart_rate",
                    details:{attempt:2,success:true,sensor_released:true}
                }
            ]')"
            if [[ "${SFW_FAULT:-}" == "audit-uncorrelated" ]]; then
                audit="$(jq -c 'del(.[] | select(.event == "hr_burst_retry"))' \
                    <<<"$audit")"
            elif [[ "${SFW_FAULT:-}" == "audit-unreleased" ]]; then
                audit="$(jq -c 'map(if .event == "hr_burst_complete"
                    then .details.sensor_released = false else . end)' \
                    <<<"$audit")"
            fi
        fi
        backend=sensorfw
        [[ "${SFW_FAULT:-}" != "backend" ]] || backend=sysfs
        diagnostics="$(jq -cn \
            --arg backend "$backend" \
            --argjson leases "$leases" \
            --argjson audit "$audit" \
            '{
                backend:$backend,
                backend_ready:true,
                available_sensors:["heart_rate","step_count"],
                pending_sensor_states:[],
                leases:$leases,
                audit:$audit
            }')"
        reply_json "$diagnostics"
        ;;
    *"ProfileManager.GetHealthSettings"*)
        reply_json '{"enabled":true,"heart_rate":{"enabled":true,"minimum_mode":"low","sampling_mode":"ten_minute_burst","cadence_seconds":600},"steps":{"enabled":true,"minimum_mode":"low","sampling_mode":"profile","cadence_seconds":0},"hrv":{"enabled":false},"spo2":{"enabled":false}}'
        ;;
    *"ProfileManager.GetProfile"*)
        reply_json '{"id":"week","sensors":{"accelerometer":"off","gyroscope":"off","heart_rate":"off","hrv":"off","spo2":"off","barometer":"off","compass":"off","ambient_light":"off","gps":"off"},"sampling":{"heart_rate":{"mode":"ten_minute_burst","interval_minutes":10},"step_counter":{"mode":"profile","interval_minutes":10}},"features":{"dedicated_step_counter":true}}'
        ;;
    *"ProfileManager.GetActiveProfile"*)
        printf 'method return\n   string "week"\n'
        ;;
    *"ProfileManager.GetDisplayState"*)
        if [[ "${SFW_FAULT:-}" == "display-on" &&
              "$SFW_PHASE" != "preflight" ]]; then
            reply_json '{"state_status":"applied","display_on":true,"display":{"on":true,"state":"on"}}'
        else
            reply_json '{"state_status":"applied","display_on":false,"display":{"on":false,"state":"off"}}'
        fi
        ;;
    *"ProfileManager.GetHealthData"*string:hr_miss*)
        if [[ "${SFW_FAULT:-}" == "hr-miss" ]]; then
            reply_json '[{"ts":1760000716000,"value":0,"quality":2,"source":"sensorfw","source_ts":1760000716000}]'
        else
            reply_json '[]'
        fi
        ;;
    *"ProfileManager.GetHealthData"*string:hr*)
        source=sensorfw
        [[ "${SFW_FAULT:-}" != "hr-simulated" ]] ||
            source=simulated
        reply_json "$(jq -cn --arg source "$source" '[{
            ts:1760000716000,
            value:70,
            quality:0,
            source:$source,
            source_ts:1760000716000
        }]')"
        ;;
    *)
        printf 'unhandled fake ADB command: %s\n' "$remote" >&2
        exit 97
        ;;
esac
EOF
chmod 700 "$fake_adb"

run_gate() {
    local phase=$1 evidence=$2 fault=${3:-}
    local -a contact_args=()
    if [[ "$phase" == "hr-window" ]]; then
        contact_args=(--human-contact-confirmed)
    fi
    env \
        ADB_BIN="$fake_adb" \
        SFW_ADB_LOG="$adb_log" \
        SFW_PHASE="$phase" \
        SFW_FAULT="$fault" \
        "$runner" \
        --adb-serial 231aef53 \
        --state-dir "$evidence" \
        --phase "$phase" \
        "${contact_args[@]}"
}

copy_prefix() {
    local source=$1 destination=$2 prefix=$3
    mkdir -p -m 700 "$destination"
    cp "$source/$prefix-"* "$destination/"
}

printf '== exact dry-run and argument guards ==\n'
: >"$adb_log"
dry_state="$tmpdir/dry-state"
ADB_BIN="$fake_adb" SFW_ADB_LOG="$adb_log" \
    "$runner" --adb-serial 231aef53 --state-dir "$dry_state" \
    --phase hr-window --dry-run >"$tmpdir/dry-run.txt"
[[ ! -s "$adb_log" ]] || fail "dry-run issued an ADB command"
[[ ! -e "$dry_state" ]] || fail "dry-run created evidence"
grep -Fq 'timeout=8s' "$tmpdir/dry-run.txt" ||
    fail "dry-run omitted the exact 8-second bound"
grep -Fq 'at most two attempts/one retry' "$tmpdir/dry-run.txt" ||
    fail "dry-run omitted the bounded HR attempt plan"
expect_failure "non-8-second timeout accepted" \
    env ADB_BIN="$fake_adb" SFW_ADB_LOG="$adb_log" \
    "$runner" --adb-serial 231aef53 --state-dir "$dry_state" \
    --phase preflight --timeout 9 --dry-run
expect_failure "forbidden serial accepted" \
    env ADB_BIN="$fake_adb" SFW_ADB_LOG="$adb_log" \
    "$runner" --adb-serial 3B --state-dir "$dry_state" \
    --phase preflight --dry-run
expect_failure "contact flag accepted outside HR phase" \
    env ADB_BIN="$fake_adb" SFW_ADB_LOG="$adb_log" \
    "$runner" --adb-serial 231aef53 --state-dir "$dry_state" \
    --phase preflight --human-contact-confirmed --dry-run
: >"$adb_log"
expect_failure "live HR window without human contact confirmation accepted" \
    env ADB_BIN="$fake_adb" SFW_ADB_LOG="$adb_log" \
    "$runner" --adb-serial 231aef53 --state-dir "$tmpdir/no-contact" \
    --phase hr-window
[[ ! -s "$adb_log" ]] ||
    fail "HR contact guard reached ADB"

printf '== complete phased SensorFW acceptance ==\n'
: >"$adb_log"
positive="$tmpdir/positive"
mkdir -m 700 "$positive"
for phase in preflight display-off post-reboot hr-window; do
    run_gate "$phase" "$positive" >/dev/null
done
expect_failure "wrong bootarg HW ID accepted" \
    run_gate preflight "$tmpdir/wrong-hw" wrong-hw
expect_failure "wrong HW property overridden by boot argument" \
    run_gate preflight "$tmpdir/wrong-hw-property" wrong-hw-property
expect_failure "duplicate HW boot arguments accepted" \
    run_gate preflight "$tmpdir/duplicate-hw" duplicate-hw
run_gate preflight "$tmpdir/hw-property-empty" hw-property-empty >/dev/null
run_gate preflight "$tmpdir/dbus-unescaped" dbus-unescaped >/dev/null
[[ "$(stat -c %a "$positive")" == "700" ]] ||
    fail "evidence directory is not mode 0700"
for evidence in "$positive"/*; do
    [[ "$(stat -c %a "$evidence")" == "600" ]] ||
        fail "evidence file is not mode 0600: $evidence"
done
[[ -s "$positive/30-hr-window-hr.json" &&
   -s "$positive/30-hr-window-sensors.json" ]] ||
    fail "positive HR evidence is incomplete"
if grep -Eqi \
    'ProfileManager\\.(Set|Start|Pause|Stop|Release)|systemctl (start|stop|reboot)|reboot' \
    "$adb_log"; then
    fail "acceptance gate issued a mutating command"
fi

printf '== fail-closed phase and backend gates ==\n'
expect_failure "display-off without preflight evidence" \
    run_gate display-off "$tmpdir/no-preflight"
incomplete="$tmpdir/incomplete-preflight"
mkdir -m 700 "$incomplete"
cp "$positive/00-preflight-state.json" "$incomplete/"
expect_failure "incomplete preflight evidence accepted" \
    run_gate display-off "$incomplete"
expect_failure "backend fallback accepted" \
    run_gate preflight "$tmpdir/backend" backend
expect_failure "enabled raw IIO buffer accepted" \
    run_gate preflight "$tmpdir/raw-buffer" raw-buffer
expect_failure "non-SensorFW step source accepted" \
    run_gate preflight "$tmpdir/step-source" step-source
expect_failure "uninitialized hardware counter accepted" \
    run_gate preflight "$tmpdir/step-absent" raw-step-absent
expect_failure "malformed hardware counter accepted" \
    run_gate preflight "$tmpdir/step-malformed" raw-step-malformed
expect_failure "uncommitted step baseline accepted" \
    run_gate preflight "$tmpdir/step-dirty" step-state-dirty
expect_failure "mismatched step baseline accepted" \
    run_gate preflight "$tmpdir/step-mismatch" raw-step-mismatch
expect_failure "missing SensorFW invocation accepted" \
    run_gate preflight "$tmpdir/no-invocation" missing-invocation
expect_failure "phase replay accepted" \
    run_gate preflight "$positive"

display_negative="$tmpdir/display-negative"
copy_prefix "$positive" "$display_negative" 00-preflight
expect_failure "display-on state accepted" \
    run_gate display-off "$display_negative" display-on
clock_jump="$tmpdir/display-clock-jump"
copy_prefix "$positive" "$clock_jump" 00-preflight
run_gate display-off "$clock_jump" wall-clock-backward >/dev/null
for fault in uptime-short uptime-long step-unchanged raw-step-stale raw-step-unchanged raw-step-mismatch step-state-dirty; do
    destination="$tmpdir/display-$fault"
    copy_prefix "$positive" "$destination" 00-preflight
    case "$fault" in
        uptime-*) reason="outside 60..900s" ;;
        raw-step-stale|raw-step-unchanged) reason="raw SensorFW step timestamp or count did not advance" ;;
        step-unchanged|raw-step-mismatch) reason="does not match powerd's count" ;;
        step-state-dirty) reason="not durably committed" ;;
    esac
    if output="$(run_gate display-off "$destination" "$fault" 2>&1)"; then
        fail "display-off accepted invalid evidence: $fault"
    fi
    [[ "$output" == *"$reason"* ]] ||
        fail "display-off did not distinguish $fault: $output"
done
for fault in sensor-restarted new-step-lease; do
    destination="$tmpdir/display-$fault"
    copy_prefix "$positive" "$destination" 00-preflight
    expect_failure "different live step session accepted: $fault" \
        run_gate display-off "$destination" "$fault"
done

post_negative="$tmpdir/post-negative"
copy_prefix "$positive" "$post_negative" 00-preflight
copy_prefix "$positive" "$post_negative" 10-display-off
expect_failure "unchanged reboot identity accepted" \
    run_gate post-reboot "$post_negative" same-boot

for fault in raw-step-absent raw-step-unchanged post-reboot-stale-read; do
    destination="$tmpdir/post-$fault"
    copy_prefix "$positive" "$destination" 00-preflight
    copy_prefix "$positive" "$destination" 10-display-off
    expect_failure "unverified post-reboot step observation accepted: $fault" \
        run_gate post-reboot "$destination" "$fault"
done

printf '== fail-closed HR evidence gates ==\n'
new_hr_negative() {
    local destination=$1
    copy_prefix "$positive" "$destination" 00-preflight
    copy_prefix "$positive" "$destination" 10-display-off
    copy_prefix "$positive" "$destination" 20-post-reboot
}

for fault in hr-simulated hr-miss duplicates audit-uncorrelated \
    audit-unreleased step-regression hr-short; do
    destination="$tmpdir/hr-$fault"
    new_hr_negative "$destination"
    expect_failure "HR fault $fault accepted" \
        run_gate hr-window "$destination" "$fault"
done

printf 'All SensorFW acceptance gate tests passed.\n'
