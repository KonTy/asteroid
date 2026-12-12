#!/usr/bin/env bash
set -Eeuo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
scripts_dir="$(cd -- "$script_dir/.." && pwd)"
runner="$scripts_dir/qualify-beluga-runtime.sh"
tmpdir=""

cleanup() {
    if [[ -n "$tmpdir" && -d "$tmpdir" &&
          "${QUAL_KEEP_TEST_TMP:-0}" != "1" ]]; then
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

printf '== runtime qualifier syntax and serial guard ==\n'
bash -n "$runner"
[[ -x "$runner" ]] || fail "runtime qualifier is not executable"
if grep -Eqi 'printf[^;]*(>|tee).*easy_wakeup_enable|echo[^;]*(>|tee).*easy_wakeup_enable' \
    "$runner"; then
    fail "runtime qualifier directly writes the touch sysfs node"
fi

tmpdir="$(mktemp -d)"
case_dir="$tmpdir/candidate"
mkdir -m 700 "$case_dir" "$case_dir/bin"
for artifact in rootfs.ext4 boot.fastboot image.manifest kernel.config \
    source-revisions.tsv; do
    printf 'fake %s\n' "$artifact" >"$case_dir/$artifact"
done
printf '0\n' >"$case_dir/input-suspend"
printf '1\n' >"$case_dir/easy-wakeup"
printf 'active\n' >"$case_dir/touch-unit"
printf '0\n' >"$case_dir/usb-poll"
printf '0\n' >"$case_dir/reboot-count"
printf '0\n' >"$case_dir/counter-count"
printf '0\n' >"$case_dir/lease-active"
printf '0\n' >"$case_dir/sensor-read-count"
printf '0\n' >"$case_dir/hike-active"
printf '1\n' >"$case_dir/fitness-ui-active"
printf '0\n' >"$case_dir/hike-cycle"

cat >"$case_dir/recovery.token" <<EOF
version=1
product=beluga
serial=231aef53
candidate_id=integrated-candidate
candidate_deployed=1
collector=fake-external-collector
watchdog=armed
no_adb_recovery=1
expires_unix=$(( $(date +%s) + 7200 ))
EOF
chmod 0600 "$case_dir/recovery.token"

cat >"$case_dir/manual-touch.ini" <<'EOF'
serial=231aef53
candidate_id=integrated-candidate
button_wake=pass
alarm_wake=pass
touch_recovery=pass
EOF

cat >"$case_dir/manual-short-drain.ini" <<'EOF'
serial=231aef53
candidate_id=integrated-candidate
ui_visible=pass
shell_visible_accepted=pass
fitness_visible_accepted=pass
charging_control=disconnected
charger_disconnected=true
connection_mode=detached
wake_on_seconds=60
interaction_seconds=60
interval_seconds=900
workload_duration_seconds=3600
adb_polling_status=none-during-run
timer_behavior=none
timer_notes=none
completed_interaction_windows=4
EOF

cat >"$case_dir/health.json" <<'EOF'
{"enabled":true,"heart_rate":{"enabled":true,"minimum_mode":"low","sampling_mode":"ten_minute_burst","cadence_seconds":600},"steps":{"enabled":true,"minimum_mode":"low","sampling_mode":"profile","cadence_seconds":0},"hrv":{"enabled":false,"minimum_mode":"medium","sampling_mode":"profile","cadence_seconds":0},"spo2":{"enabled":false,"minimum_mode":"low","sampling_mode":"profile","cadence_seconds":0},"retention_days":30}
EOF
cat >"$case_dir/state.json" <<'EOF'
{
  "active_profile": "week",
  "battery": {
    "level": 88,
    "charging": false,
    "charger_connected": true,
    "hardware_revision": 10,
    "design_capacity_mah": 300
  },
  "workout": {"active": false, "paused": false, "session_id": "", "workout_type": "", "lease_ids": {}},
  "health": {
    "hr_misses": 0,
    "hr_duplicates_rejected": 0,
    "last_step_counter": 100
  },
  "sensors": {"backend_ready": true, "leases": []},
  "subsystems": {
    "transitioning": false,
    "states": {
      "wifi": {"state": "inactive"},
      "bluetooth": {"state": "inactive"},
      "audio": {"state": "inactive"},
      "gnss": {"state": "inactive"},
      "sensors": {"state": "active"}
    }
  }
}
EOF
cat >"$case_dir/profile.json" <<'EOF'
{"id":"week","radios":{"ble":{"state":"off"},"wifi":{"state":"off"},"lte":{"state":"off"},"nfc":{"state":"off"}},"system":{"always_on_display":false,"tilt_to_wake":false},"cpu":{"governor":"schedutil","max_cores":1,"screen_boost":true}}
EOF
cat >"$case_dir/workout.json" <<'EOF'
{"active":false,"paused":false,"session_id":"","workout_type":"","lease_ids":{}}
EOF
cat >"$case_dir/sensors.json" <<'EOF'
{"backend":"sensorfw","backend_ready":true,"leases":[],"pending_sensor_states":[],"available_sensors":["heart_rate","step_count"]}
EOF
cat >"$case_dir/display-state.json" <<'EOF'
{"state_status":"applied","generation":1,"display_on":true,"blank_policy":"profile","leases":[],"display":{"on":true,"state":"on"},"touch_diagnostics":"ready"}
EOF

cat >"$case_dir/bin/sleep" <<'EOF'
#!/usr/bin/env bash
if [[ "${QUAL_ALREADY_DETACHED:-0}" == "1" ]]; then
    printf '1\n' >"$QUAL_COUNTER_FILE"
fi
if [[ "${1:-0}" =~ ^[0-9]+$ ]] && (( ${1:-0} >= 2 )); then
    exit 0
fi
/bin/sleep "${1:-0}"
EOF
chmod +x "$case_dir/bin/sleep"

cat >"$case_dir/adb" <<'EOF'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >>"$QUAL_ADB_LOG"

if [[ "${1:-}" == "devices" ]]; then
    printf 'List of devices attached\n'
    if [[ "${BELUGA_RUNTIME_STAGE:-}" == "short-drain" ]]; then
        if [[ "${QUAL_ALREADY_DETACHED:-0}" == "1" &&
              "$(cat "$QUAL_COUNTER_FILE")" -eq 0 ]]; then
            exit 0
        fi
        if [[ "${QUAL_ALREADY_DETACHED:-0}" != "1" &&
              "$(cat "$QUAL_COUNTER_FILE")" -gt 0 &&
              "$(cat "$QUAL_USB_FILE")" -eq 0 ]]; then
            printf '1\n' >"$QUAL_USB_FILE"
            exit 0
        fi
    fi
    if [[ "${BELUGA_RUNTIME_STAGE:-}" == "usb-loop" ]]; then
        count=$(cat "$QUAL_USB_FILE")
        count=$((count + 1))
        printf '%s\n' "$count" >"$QUAL_USB_FILE"
        if [[ "${QUAL_USB_ALWAYS_CONNECTED:-0}" != "1" &&
              $((count % 4)) -eq 1 ]]; then
            exit 0
        fi
    fi
    printf '231aef53\tdevice product:beluga model:OPPO_WATCH\n'
    exit 0
fi

[[ "${1:-}" == "-s" && "${2:-}" == "231aef53" ]] || exit 91
shift 2
transport="${1:-}"
shift || true
command_text="$*"

reply_file() {
    if [[ "${QUAL_DISPLAY_XML_MODE:-valid}" == "native-dbus" ]]; then
        printf 'method return\n   string "%s"\n' "$(jq -c . "$1")"
    else
        printf 'method return\n   string %s\n' "$(jq -Rs . "$1")"
    fi
}

hike_state_json() {
    local active cycle
    active="$(cat "$QUAL_HIKE_ACTIVE_FILE")"
    cycle="$(cat "$QUAL_HIKE_CYCLE_FILE")"
    if ((active)); then
        cycle=$((cycle + 1))
        printf '%s\n' "$cycle" >"$QUAL_HIKE_CYCLE_FILE"
        jq -nc --argjson cycle "$cycle" '{
          active:true,
          paused:false,
          status:"active",
          recoverable:true,
          session_id:"workout-hike-integration",
          workout_type:"hike",
          profile_id:"hike_balanced",
          start_timestamp_ms:1760000000000,
          elapsed_ms:($cycle * 5000),
          elapsed_seconds:($cycle * 5),
          last_heartbeat:(1760000000000 + ($cycle * 5000)),
          persistence_authoritative:true,
          source:"powerd",
          sensor_backend:"sensorfw",
          lease_ids:{
            step_count:"step-lease",
            heart_rate:"hr-lease",
            gps:"gps-lease",
            barometer:"baro-lease"
          },
          metrics:{
            heart_rate:120,
            distance_m:($cycle * 10),
            elevation_gain_m:($cycle * 0.2),
            steps:($cycle * 20)
          },
          sampling_policy:{
            step_interval_ms:1000,
            heart_rate_required:true,
            heart_rate_moving_ms:15000,
            heart_rate_stationary_ms:60000,
            gps_required:true,
            gps_moving_ms:60000,
            gps_stationary_ms:300000,
            barometer_required:true,
            barometer_ms:600000,
            lease_ttl_ms:120000
          },
          faults:{}
        }'
    else
        jq -nc '{
          active:false,
          paused:false,
          status:"completed",
          recoverable:false,
          session_id:"workout-hike-integration",
          workout_type:"hike",
          profile_id:"hike_balanced",
          start_timestamp_ms:1760000000000,
          end_timestamp_ms:1760001000000,
          elapsed_ms:120000,
          elapsed_seconds:120,
          last_heartbeat:1760001000000,
          persistence_authoritative:true,
          source:"powerd",
          sensor_backend:"sensorfw",
          lease_ids:{},
          metrics:{
            heart_rate:120,distance_m:1000,elevation_gain_m:42,steps:1200
          },
          sampling_policy:{
            step_interval_ms:1000,
            heart_rate_required:true,
            heart_rate_moving_ms:15000,
            heart_rate_stationary_ms:60000,
            gps_required:true,
            gps_moving_ms:60000,
            gps_stationary_ms:300000,
            barometer_required:true,
            barometer_ms:600000,
            lease_ttl_ms:120000
          },
          faults:{}
        }'
    fi
}

hike_sensor_diagnostics_json() {
    if [[ "$(cat "$QUAL_HIKE_ACTIVE_FILE")" == "1" ]]; then
        jq -nc '{
          backend:"sensorfw",
          backend_ready:true,
          leases:[
            {lease_id:"step-lease",caller:"bolide-powerd-workout",purpose:"workout:workout-hike-integration:step_count",sensor:"step_count",interval_ms:1000},
            {lease_id:"hr-lease",caller:"bolide-powerd-workout",purpose:"workout:workout-hike-integration:heart_rate",sensor:"heart_rate",interval_ms:60000},
            {lease_id:"gps-lease",caller:"bolide-powerd-workout",purpose:"workout:workout-hike-integration:gps",sensor:"gps",interval_ms:300000},
            {lease_id:"baro-lease",caller:"bolide-powerd-workout",purpose:"workout:workout-hike-integration:barometer",sensor:"barometer",interval_ms:600000}
          ],
          pending_sensor_states:[],
          available_sensors:["step_count","heart_rate","gps","barometer"],
          subsystems:{
            transitioning:false,
            intended:{
              "sensor-lease:step-lease":["sensors"],
              "sensor-lease:hr-lease":["sensors"],
              "sensor-lease:gps-lease":["sensors","gnss"],
              "sensor-lease:baro-lease":["sensors"]
            },
            applied:{
              "sensor-lease:step-lease":["sensors"],
              "sensor-lease:hr-lease":["sensors"],
              "sensor-lease:gps-lease":["sensors","gnss"],
              "sensor-lease:baro-lease":["sensors"]
            },
            states:{gnss:{state:"active"}}
          }
        }'
    else
        jq -nc '{
          backend:"sensorfw",
          backend_ready:true,
          leases:[],
          pending_sensor_states:[],
          available_sensors:["step_count","heart_rate","gps","barometer"],
          subsystems:{
            transitioning:false,
            intended:{},
            applied:{},
            states:{gnss:{state:"inactive"}}
          }
        }'
    fi
}

case "$transport" in
    exec-out)
        remote="${3:-}"
        if [[ "${QUAL_HIKE_GATE:-0}" == "1" &&
              "$remote" == *"/proc/"*"/maps"* ]]; then
            if [[ "$(cat "$QUAL_FITNESS_UI_ACTIVE_FILE")" == "1" ]]; then
                printf '4242\n'
            fi
            exit 0
        fi
        if [[ "$remote" == *"input_suspend"* &&
              "$remote" == *"otg_state"* ]]; then
            printf 'input_suspend\t%s\n' "$(cat "$QUAL_INPUT_FILE")"
            printf 'touch_easy_wakeup\t%s\n' "$(cat "$QUAL_EASY_WAKE_FILE")"
            printf 'boot_id\tboot-%s\n' "$(cat "$QUAL_REBOOT_FILE")"
            printf 'uptime_seconds\t700.0\n'
            printf 'udc_state\tconfigured\n'
            printf 'otg_state\tB_PERIPHERAL\n'
            printf 'otg_dbg\tUSB in low power mode\n'
            printf 'adb_active\tactive\n'
            printf 'wcnss_subsystem\tOFFLINE\n'
            printf 'modem_subsystem\tOFFLINE\n'
            exit 0
        fi
        if [[ "$remote" == *"/sys/bus/i2c/drivers/cyttsp5_i2c_adapter"* &&
              "$remote" == *"DRIVER=cyttsp5_i2c_adapter"* ]]; then
            case "${QUAL_TOUCH_DISCOVERY:-valid}" in
                missing) exit 72 ;;
                multiple)
                    printf '/sys/devices/a\t/sys/devices/a/easy_wakeup_enable\t/sys/devices/a/easy_wakeup_gesture\t/sys/devices/a/sleep_status\t1\t0x01\ton\tcyttsp5_i2c_adapter\n'
                    printf '/sys/devices/b\t/sys/devices/b/easy_wakeup_enable\t/sys/devices/b/easy_wakeup_gesture\t/sys/devices/b/sleep_status\t1\t0x01\ton\tcyttsp5_i2c_adapter\n'
                    exit 0
                    ;;
                mismatch)
                    printf '/sys/devices/a\t/sys/devices/a/easy_wakeup_enable\t/sys/devices/a/easy_wakeup_gesture\t/sys/devices/a/sleep_status\t1\t0x01\ton\tother\n'
                    exit 0
                    ;;
                *)
                    printf '/sys/devices/a\t/sys/devices/a/easy_wakeup_enable\t/sys/devices/a/easy_wakeup_gesture\t/sys/devices/a/sleep_status\t%s\t0x01\ton\tcyttsp5_i2c_adapter\n' \
                        "$(tr -d '\r\n' <"$QUAL_EASY_WAKE_FILE")"
                    exit 0
                    ;;
            esac
        fi
        case "$remote" in
            "getprop ro.product.device") echo beluga ;;
            "getprop ro.serialno") echo 231aef53 ;;
            "id -u") echo 0 ;;
            "getprop oppo.hw_id 2>/dev/null || true")
                case "${QUAL_HW_PROPERTY:-valid}" in
                    valid) printf '10\n' ;;
                    empty) ;;
                    wrong) printf '11\n' ;;
                    *) exit 98 ;;
                esac
                ;;
            "cat /proc/cmdline")
                case "${QUAL_HW_CMDLINE:-valid}" in
                    valid)
                        printf 'androidboot.hardware=beluga oppo.hw_id=10\n'
                        ;;
                    wrong)
                        printf 'androidboot.hardware=beluga oppo.hw_id=11\n'
                        ;;
                    missing)
                        printf 'androidboot.hardware=beluga\n'
                        ;;
                    duplicate)
                        printf 'androidboot.hardware=beluga oppo.hw_id=10 oppo.hw_id=10\n'
                        ;;
                    conflicting)
                        printf 'androidboot.hardware=beluga oppo.hw_id=10 oppo.hw_id=11\n'
                        ;;
                    *) exit 99 ;;
                esac
                ;;
            "cat /proc/sys/kernel/random/boot_id")
                printf 'boot-%s\n' "$(cat "$QUAL_REBOOT_FILE")"
                ;;
            "cut -d\" \" -f1 /proc/uptime") echo 700.0 ;;
            "cat /sys/class/power_supply/battery/input_suspend")
                cat "$QUAL_INPUT_FILE"
                ;;
            *easy_wakeup_enable*)
                cat "$QUAL_EASY_WAKE_FILE"
                ;;
            *"systemctl is-active android-tools-adbd.service"*) echo active ;;
            *"com.nokia.mce.request.get_display_status"*)
                printf 'method return\n   string "on"\n'
                ;;
            *"systemctl is-active bolide-subsystem@touch.service"*)
                cat "$QUAL_TOUCH_UNIT_FILE"
                ;;
            *"systemctl is-active bolide-subsystem@"*) echo inactive ;;
            *"org.freedesktop.DBus.Introspectable.Introspect"*)
                if [[ "${QUAL_DISPLAY_CONTRACT:-0}" == "1" ]]; then
                    interface="${QUAL_DISPLAY_INTERFACE:-org.bolideos.powerd.DisplayManager}"
                    methods='<method name="GetDisplayState"><arg type="s" direction="out"/></method><method name="SetDisplayPolicy"><arg type="s"/><arg type="s" direction="out"/></method><method name="RequestDisplayState"><arg type="b"/><arg type="s" direction="out"/></method><method name="AcquireDisplayInputLease"><arg type="s"/><arg type="i"/><arg type="s" direction="out"/></method><method name="RenewDisplayInputLease"><arg type="s"/><arg type="i"/><arg type="s" direction="out"/></method><method name="ReleaseDisplayInputLease"><arg type="s"/><arg type="s" direction="out"/></method><signal name="DisplayStateChanged"><arg type="s"/></signal>'
                    if [[ "${QUAL_DISPLAY_XML_MODE:-valid}" == "split" ]]; then
                        xml="<node><interface name=\"$interface\"><method name=\"GetDisplayState\"><arg type=\"s\" direction=\"out\"/></method></interface><interface name=\"org.bolideos.powerd.Split\"><method name=\"SetDisplayPolicy\"><arg type=\"s\"/><arg type=\"s\" direction=\"out\"/></method></interface></node>"
                    elif [[ "${QUAL_DISPLAY_XML_MODE:-valid}" == "request-string" ]]; then
                        wrong_methods='<method name="GetDisplayState"><arg type="s" direction="out"/></method><method name="SetDisplayPolicy"><arg type="s"/><arg type="s" direction="out"/></method><method name="RequestDisplayState"><arg type="s"/><arg type="s" direction="out"/></method><method name="AcquireDisplayInputLease"><arg type="s"/><arg type="i"/><arg type="s" direction="out"/></method><method name="RenewDisplayInputLease"><arg type="s"/><arg type="i"/><arg type="s" direction="out"/></method><method name="ReleaseDisplayInputLease"><arg type="s"/><arg type="s" direction="out"/></method><signal name="DisplayStateChanged"><arg type="s"/></signal>'
                        xml="<node><interface name=\"$interface\">$wrong_methods</interface></node>"
                    else
                        xml="<node><interface name=\"$interface\">$methods</interface></node>"
                    fi
                    if [[ "${QUAL_DISPLAY_XML_MODE:-valid}" == "native-dbus" ]]; then
                        xml="$(sed 's#<arg type="s"/></signal>#<arg type="s" direction="out"/></signal>#; s/></>\n</g' <<<"$xml")"
                        printf 'method return\n   string "<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN"\n"http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">\n%s\n"\n' "$xml"
                    else
                        printf 'method return\n   string %s\n' \
                            "$(printf '%s' "$xml" | jq -Rs .)"
                    fi
                else
                    printf 'method return\n   string "<node/>"\n'
                fi
                ;;
            *".GetDisplayState"*)
                if [[ -s "$QUAL_DISPLAY_LEASE_READS_FILE" ]]; then
                    reads="$(cat "$QUAL_DISPLAY_LEASE_READS_FILE")"
                    if ((reads > 0)) || [[ "${QUAL_DISPLAY_LEASE_STUCK:-0}" == "1" ]]; then
                        if ((reads > 0)); then
                            printf '%s\n' "$((reads - 1))" >"$QUAL_DISPLAY_LEASE_READS_FILE"
                        fi
                        reply="$(jq -c '.blank_policy="inhibit" | .leases=[{
                            lease_id:"display-lease", purpose:"beluga-runtime-touch-qualification"}]' \
                            "$QUAL_DISPLAY_STATE_FILE")"
                        printf 'method return\n   string %s\n' \
                            "$(printf '%s' "$reply" | jq -Rs .)"
                        exit 0
                    fi
                    : >"$QUAL_DISPLAY_LEASE_READS_FILE"
                    read -r original <"$QUAL_DISPLAY_TOUCH_BASELINE_FILE"
                    printf '%s\n' "$original" >"$QUAL_TOUCH_UNIT_FILE"
                    if [[ "$original" == "active" ]]; then
                        printf '1\n' >"$QUAL_EASY_WAKE_FILE"
                    else
                        printf '0\n' >"$QUAL_EASY_WAKE_FILE"
                    fi
                fi
                reply_file "$QUAL_DISPLAY_STATE_FILE"
                ;;
            *"ProfileManager.GetCurrentState"*)
                if [[ "${QUAL_HIKE_GATE:-0}" == "1" ]]; then
                    workout="$(hike_state_json)"
                    current="$(
                        jq -nc \
                            --argjson workout "$workout" \
                            --arg profile "$(
                                if [[ "$(cat "$QUAL_HIKE_ACTIVE_FILE")" == "1" ]]; then
                                    printf hike_balanced
                                else
                                    printf week
                                fi
                            )" \
                            --argjson sensors \
                                "$(hike_sensor_diagnostics_json)" '{
                            active_profile:$profile,
                            battery:{
                              level:88,
                              charging:false,
                              charger_connected:true,
                              hardware_revision:10,
                              design_capacity_mah:300
                            },
                            workout:$workout,
                            health:{
                              hr_misses:0,
                              hr_duplicates_rejected:0,
                              last_step_counter:100
                            },
                            sensors:$sensors,
                            subsystems:$sensors.subsystems
                          }'
                    )"
                    printf 'method return\n   string %s\n' \
                        "$(printf '%s' "$current" | jq -Rs .)"
                else
                    if [[ -n "${QUAL_END_BATTERY_LEVEL:-}" &&
                          "$(cat "$QUAL_COUNTER_FILE")" -ge 2 ]]; then
                        printf 'method return\n   string %s\n' \
                            "$(jq -c \
                                --argjson level "$QUAL_END_BATTERY_LEVEL" \
                                '.battery.level=$level' \
                                "$QUAL_STATE_FILE" | jq -Rs .)"
                    else
                        reply_file "$QUAL_STATE_FILE"
                    fi
                fi
                ;;
            *"ProfileManager.GetHealthSettings"*)
                reply_file "$QUAL_HEALTH_FILE"
                ;;
            *"ProfileManager.GetSensorDiagnostics"*)
                if [[ "${QUAL_HIKE_GATE:-0}" == "1" ]]; then
                    printf 'method return\n   string %s\n' \
                        "$(hike_sensor_diagnostics_json | jq -Rs .)"
                elif [[ "$(cat "$QUAL_LEASE_ACTIVE_FILE")" == "1" ]]; then
                    sensor_reads=$(cat "$QUAL_SENSOR_READ_FILE")
                    if ((sensor_reads == 0)); then
                        printf '1\n' >"$QUAL_SENSOR_READ_FILE"
                        printf 'method return\n   string %s\n' \
                            "$(printf '%s' '{"backend":"sensorfw","backend_ready":true,"leases":[{"lease_id":"qual-lease","sensor":"step_count","purpose":"beluga-runtime-qualification","interval_ms":5000}],"pending_sensor_states":[],"available_sensors":["step_count"]}' | jq -Rs .)"
                    else
                        printf '0\n' >"$QUAL_LEASE_ACTIVE_FILE"
                        reply_file "$QUAL_SENSOR_FILE"
                    fi
                else
                    reply_file "$QUAL_SENSOR_FILE"
                fi
                ;;
            *"ProfileManager.GetWorkoutState"*)
                if [[ "${QUAL_HIKE_GATE:-0}" == "1" ]]; then
                    printf 'method return\n   string %s\n' \
                        "$(hike_state_json | jq -Rs .)"
                else
                    reply_file "$QUAL_WORKOUT_FILE"
                fi
                ;;
            *"ProfileManager.GetWorkout "*)
                source_name="sensorfw"
                if [[ "${QUAL_HIKE_INVALID_READBACK:-}" == "synthetic" ]]; then
                    source_name="simulated"
                fi
                printf 'method return\n   string %s\n' \
                    "$(jq -nc --arg source_name "$source_name" \
                        --arg invalid "${QUAL_HIKE_INVALID_READBACK:-}" \
                        --argjson workout "$(hike_state_json)" '{
                          found:true,
                          workout:$workout,
                          samples:{
                            heart_rate:[{
                              ts:1760000005000,value:120,quality:0,
                              source:$source_name,
                              source_ts:1760000005000
                            }] + (if $invalid == "duplicate-sample"
                                  then [{
                                    ts:1760000005000,value:120,quality:0,
                                    source:$source_name,
                                    source_ts:1760000005000
                                  }] else [] end),
                            steps:[],
                            raw:[]
                          },
                          truncated:false,
                          max_results:1000
                        }' | jq -Rs .)"
                ;;
            *"ProfileManager.GetRecentWorkouts "*)
                printf 'method return\n   string %s\n' \
                    "$(jq -nc --arg invalid \
                        "${QUAL_HIKE_INVALID_READBACK:-}" \
                        --argjson workout "$(hike_state_json)" \
                        '[$workout] + (if $invalid == "duplicate-session"
                                      then [$workout] else [] end)' |
                        jq -Rs .)"
                ;;
            *"ProfileManager.GetProfile"*)
                reply_file "$QUAL_PROFILE_FILE"
                ;;
            *"ProfileManager.GetActiveProfile"*)
                if [[ "${QUAL_HIKE_GATE:-0}" == "1" &&
                      "$(cat "$QUAL_HIKE_ACTIVE_FILE")" == "1" ]]; then
                    printf 'method return\n   string "hike_balanced"\n'
                else
                    printf 'method return\n   string "week"\n'
                fi
                ;;
            *"ProfileManager.GetHealthData"*)
                printf 'method return\n   string "[{\\"ts\\":1760000600000,\\"value\\":70,\\"quality\\":0,\\"source\\":\\"sensorfw\\",\\"source_ts\\":1760000599000}]"\n'
                ;;
            *"ProfileManager.GetBatteryHistory "*)
                history_start_ms=${QUAL_ALREADY_START_MS:-1760000000000}
                printf 'method return\n   string %s\n' \
                    "$(jq -nc --argjson start_ms "$history_start_ms" '[
                        {
                          timestamp:(($start_ms/1000|floor)+15),
                          level:88, charging:false,
                          charger_connected:false, screen_on:false,
                          workout_active:false, profile:"week"
                        },
                        {
                          timestamp:(($start_ms/1000|floor)+900),
                          level:88, charging:false,
                          charger_connected:false, screen_on:true,
                          workout_active:false, profile:"week"
                        },
                        {
                          timestamp:(($start_ms/1000|floor)+3590),
                          level:84, charging:false,
                          charger_connected:false, screen_on:true,
                          workout_active:false, profile:"week"
                        },
                        {
                          timestamp:(($start_ms/1000|floor)+3600),
                          level:95, charging:true,
                          charger_connected:true, screen_on:true,
                          workout_active:false, profile:"week"
                        }
                    ]' | jq -Rs .)"
                ;;
            *"epoch_ms"*)
                count=$(cat "$QUAL_COUNTER_FILE")
                count=$((count + 1))
                printf '%s\n' "$count" >"$QUAL_COUNTER_FILE"
                if ((count == 1)); then
                    printf 'epoch_ms\t1760000000000\nuptime\t100.0\n'
                    printf 'boot_id\tboot-%s\n' "$(cat "$QUAL_REBOOT_FILE")"
                    printf 'suspend:success\t10\nsuspend:fail\t0\n'
                    printf 'rpm:APSS\t0\n'
                else
                    span_ms=${QUAL_COUNTER_SPAN_MS:-600000}
                    end_start_ms=${QUAL_ALREADY_START_MS:-1760000000000}
                    printf 'epoch_ms\t%s\nuptime\t%s\n' \
                        "$((end_start_ms + span_ms))" \
                        "$((100 + span_ms / 1000))"
                    printf 'boot_id\tboot-%s\n' "$(cat "$QUAL_REBOOT_FILE")"
                    printf 'suspend:success\t11\nsuspend:fail\t0\n'
                    printf 'rpm:APSS\t11520000000\n'
                fi
                printf 'wake:alarmtimer\t1\nwake:touch\t0\n'
                ;;
            *"/sys/bus/msm_subsys/devices/subsys"*)
                printf 'wcnss\tOFFLINE\nmodem\tOFFLINE\n'
                ;;
            *"/run/bolide/subsystems/touch."*|*"/run/bolide/subsystems/hardware-touch."*)
                case "$remote" in
                    *.state*) cat "$QUAL_TOUCH_UNIT_FILE" ;;
                    *.reason*) echo easy-wake-ready ;;
                esac
                ;;
            *) printf 'MISSING /fake/node\nFAKE_READ_ONLY=%s\n' "$remote" ;;
        esac
        ;;
    shell)
        if [[ "${QUAL_HIKE_GATE:-0}" == "1" &&
              "$command_text" == *"ProfileManager.StartWorkout"* ]]; then
            printf '1\n' >"$QUAL_HIKE_ACTIVE_FILE"
            printf '0\n' >"$QUAL_HIKE_CYCLE_FILE"
            printf 'method return\n   boolean true\n'
        elif [[ "${QUAL_HIKE_GATE:-0}" == "1" &&
                "$command_text" == *"ProfileManager.StopWorkout"* ]]; then
            printf '0\n' >"$QUAL_HIKE_ACTIVE_FILE"
            printf 'method return\n   boolean true\n'
        elif [[ "${QUAL_HIKE_GATE:-0}" == "1" &&
                "$command_text" == *"kill -TERM"*4242* ]]; then
            printf '0\n' >"$QUAL_FITNESS_UI_ACTIVE_FILE"
        elif [[ "$command_text" == *"ProfileManager.SetActiveProfile"* ||
              "$command_text" == *"ProfileManager.SetHealthSettings"* ||
              "$command_text" == *"ProfileManager.StartWorkout"* ||
              "$command_text" == *"ProfileManager.StopWorkout"* ]]; then
            printf 'method return\n   boolean true\n'
        elif [[ "$command_text" == *"ProfileManager.ReleaseSensorLease"* ]]; then
            exit 97
        elif [[ "$command_text" == *"ProfileManager.AcquireSensorLease"* ]]; then
            printf '1\n' >"$QUAL_LEASE_ACTIVE_FILE"
            printf '0\n' >"$QUAL_SENSOR_READ_FILE"
            if [[ "${QUAL_SENSOR_MISSING_ACK:-0}" == "1" ]]; then
                printf 'method return\n   string ""\n'
            else
                printf 'method return\n   string "qual-lease"\n'
            fi
        elif [[ "$command_text" == *".AcquireDisplayInputLease"* ]]; then
            case "${QUAL_DISPLAY_ACQUIRE_REPLY:-applied}" in
                applied)
                    cat "$QUAL_TOUCH_UNIT_FILE" >"$QUAL_DISPLAY_TOUCH_BASELINE_FILE"
                    printf '3\n' >"$QUAL_DISPLAY_LEASE_READS_FILE"
                    printf 'active\n' >"$QUAL_TOUCH_UNIT_FILE"
                    printf '1\n' >"$QUAL_EASY_WAKE_FILE"
                    reply="{\"outcome\":\"applied\",\"lease_id\":\"display-lease\",\"expires_at_ms\":$(( $(date +%s) * 1000 + 20000 )),\"retryable\":false,\"state\":{\"display_on\":true}}"
                    ;;
                unknown)
                    reply='{"outcome":"unknown","lease_id":"display-lease","retryable":true,"error":"timeout-after-accept","state":{"display_on":true}}'
                    ;;
                rejected)
                    reply='{"outcome":"rejected","retryable":false,"error":"display-not-ready","state":{"display_on":true}}'
                    ;;
                bare)
                    printf 'method return\n   string "display-lease"\n'
                    exit 0
                    ;;
            esac
            printf 'method return\n   string %s\n' \
                "$(printf '%s' "$reply" | jq -Rs .)"
        elif [[ "$command_text" == *".ReleaseDisplayInputLease"* ]]; then
            exit 97
        elif [[ "$command_text" == *">"*easy_wakeup_enable* ]]; then
            exit 97
        elif [[ "$command_text" == *"input_suspend"* ]]; then
            if [[ "$command_text" == *"printf '1"* ]]; then
                printf '1\n' >"$QUAL_INPUT_FILE"
            else
                printf '0\n' >"$QUAL_INPUT_FILE"
            fi
        elif [[ "$command_text" == *"easy_wakeup_enable"* ]]; then
            if [[ "$command_text" == *"printf '0"* ]]; then
                printf '0\n' >"$QUAL_EASY_WAKE_FILE"
            else
                printf '1\n' >"$QUAL_EASY_WAKE_FILE"
            fi
        elif [[ "$command_text" == *"systemctl start bolide-subsystem@touch.service"* ]]; then
            printf 'active\n' >"$QUAL_TOUCH_UNIT_FILE"
            printf '1\n' >"$QUAL_EASY_WAKE_FILE"
        elif [[ "$command_text" == *"systemctl stop bolide-subsystem@touch.service"* ]]; then
            printf 'inactive\n' >"$QUAL_TOUCH_UNIT_FILE"
            printf '0\n' >"$QUAL_EASY_WAKE_FILE"
        elif [[ "$command_text" == *"systemctl reboot"* ]]; then
            reboot=$(cat "$QUAL_REBOOT_FILE")
            printf '%s\n' "$((reboot + 1))" >"$QUAL_REBOOT_FILE"
        elif [[ "$command_text" == *"systemctl stop android-tools-adbd"* ||
              "$command_text" == *"kill adbd"* ]]; then
            exit 97
        fi
        ;;
    *)
        exit 92
        ;;
esac
EOF
chmod +x "$case_dir/adb"

export ADB_BIN="$case_dir/adb"
export QUAL_ADB_LOG="$case_dir/adb.log"
export QUAL_INPUT_FILE="$case_dir/input-suspend"
export QUAL_EASY_WAKE_FILE="$case_dir/easy-wakeup"
export QUAL_TOUCH_UNIT_FILE="$case_dir/touch-unit"
export QUAL_USB_FILE="$case_dir/usb-poll"
export QUAL_REBOOT_FILE="$case_dir/reboot-count"
export QUAL_COUNTER_FILE="$case_dir/counter-count"
export QUAL_LEASE_ACTIVE_FILE="$case_dir/lease-active"
export QUAL_SENSOR_READ_FILE="$case_dir/sensor-read-count"
export QUAL_HIKE_ACTIVE_FILE="$case_dir/hike-active"
export QUAL_FITNESS_UI_ACTIVE_FILE="$case_dir/fitness-ui-active"
export QUAL_HIKE_CYCLE_FILE="$case_dir/hike-cycle"
export QUAL_STATE_FILE="$case_dir/state.json"
export QUAL_HEALTH_FILE="$case_dir/health.json"
export QUAL_SENSOR_FILE="$case_dir/sensors.json"
export QUAL_WORKOUT_FILE="$case_dir/workout.json"
export QUAL_PROFILE_FILE="$case_dir/profile.json"
export QUAL_DISPLAY_STATE_FILE="$case_dir/display-state.json"
export QUAL_DISPLAY_LEASE_READS_FILE="$case_dir/display-lease-reads"
export QUAL_DISPLAY_TOUCH_BASELINE_FILE="$case_dir/display-touch-baseline"
export PATH="$case_dir/bin:$PATH"

artifacts=(
    --rootfs "$case_dir/rootfs.ext4"
    --boot "$case_dir/boot.fastboot"
    --image-manifest "$case_dir/image.manifest"
    --kernel-config "$case_dir/kernel.config"
    --source-revisions "$case_dir/source-revisions.tsv"
)

printf '== dry-run never issues ADB ==\n'
: >"$QUAL_ADB_LOG"
dry_parent="$tmpdir/dry"
mkdir "$dry_parent"
"$runner" --adb-serial 231aef53 --scenario usb-reconnect \
    --cycles 100 --duration-seconds 1 --dry-run \
    --output-dir "$dry_parent" >/dev/null
[[ ! -s "$QUAL_ADB_LOG" ]] || fail "dry-run issued ADB"
dry_file="$(find "$dry_parent" -name 01-dry-run.txt -print -quit)"
grep -Fq 'observe exactly 100 physical' "$dry_file" ||
    fail "dry-run did not record 100-cycle plan"

printf '== exact Beluga HW-ID property/cmdline identity ==\n'
hw_parent="$tmpdir/hw-identity"
mkdir "$hw_parent"

: >"$QUAL_ADB_LOG"
printf '0\n' >"$QUAL_COUNTER_FILE"
QUAL_HW_PROPERTY=valid QUAL_HW_CMDLINE=wrong \
    "$runner" --adb-serial 231aef53 --scenario daily \
    --duration-seconds 1 --output-dir "$hw_parent" >/dev/null
if grep -Fq 'cat /proc/cmdline' "$QUAL_ADB_LOG"; then
    fail "valid HW property did not remain authoritative"
fi

: >"$QUAL_ADB_LOG"
printf '0\n' >"$QUAL_COUNTER_FILE"
QUAL_HW_PROPERTY=empty QUAL_HW_CMDLINE=valid \
    "$runner" --adb-serial 231aef53 --scenario daily \
    --duration-seconds 1 --output-dir "$hw_parent" >/dev/null
grep -Fq 'cat /proc/cmdline' "$QUAL_ADB_LOG" ||
    fail "empty HW property did not use exact cmdline fallback"

expect_failure "wrong HW property overridden by cmdline" \
    env QUAL_HW_PROPERTY=wrong QUAL_HW_CMDLINE=valid \
    "$runner" --adb-serial 231aef53 --scenario daily \
    --duration-seconds 1 --output-dir "$hw_parent"
for cmdline_fault in wrong missing duplicate conflicting; do
    expect_failure "$cmdline_fault cmdline HW fallback" \
        env QUAL_HW_PROPERTY=empty QUAL_HW_CMDLINE="$cmdline_fault" \
        "$runner" --adb-serial 231aef53 --scenario daily \
        --duration-seconds 1 --output-dir "$hw_parent"
done

printf '== hike integration dry-run and fake execution ==\n'
: >"$QUAL_ADB_LOG"
hike_parent="$tmpdir/hike-dry"
mkdir -m 700 "$hike_parent"
"$runner" --adb-serial 231aef53 --scenario hike-integration \
    --duration-seconds 120 --candidate-id integrated-candidate \
    --rootfs "$case_dir/rootfs.ext4" \
    --boot "$case_dir/boot.fastboot" \
    --image-manifest "$case_dir/image.manifest" \
    --kernel-config "$case_dir/kernel.config" \
    --source-revisions "$case_dir/source-revisions.tsv" \
    --dry-run --output-dir "$hike_parent"
[[ ! -s "$QUAL_ADB_LOG" ]] ||
    fail "hike integration dry-run issued ADB"
hike_dry="$(find "$hike_parent" -name 01-dry-run.txt -print -quit)"
grep -Fq 'StartWorkout(hike)' "$hike_dry" ||
    fail "hike integration dry-run omitted production StartWorkout"
grep -Fq 'GetWorkout readback' "$hike_dry" ||
    fail "hike integration dry-run omitted persisted readback"
grep -Fq 'terminate only fitness UI PIDs' "$hike_dry" ||
    fail "hike integration dry-run omitted exact PID close plan"

: >"$QUAL_ADB_LOG"
printf '0\n' >"$QUAL_HIKE_ACTIVE_FILE"
printf '1\n' >"$QUAL_FITNESS_UI_ACTIVE_FILE"
printf '0\n' >"$QUAL_HIKE_CYCLE_FILE"
hike_execute_parent="$tmpdir/hike-execute"
mkdir -m 700 "$hike_execute_parent"
QUAL_HIKE_GATE=1 "$runner" \
    --adb-serial 231aef53 --scenario hike-integration \
    --duration-seconds 1 --candidate-id integrated-candidate \
    --rootfs "$case_dir/rootfs.ext4" \
    --boot "$case_dir/boot.fastboot" \
    --image-manifest "$case_dir/image.manifest" \
    --kernel-config "$case_dir/kernel.config" \
    --source-revisions "$case_dir/source-revisions.tsv" \
    --recovery-file "$case_dir/recovery.token" \
    --execute --output-dir "$hike_execute_parent"
hike_evidence="$(find "$hike_execute_parent" \
    -name 37-hike-readback.txt -print -quit)"
[[ -n "$hike_evidence" ]] ||
    fail "hike integration did not persist readback evidence"
grep -Fq 'hike_persisted_readback=pass' "$hike_evidence" ||
    fail "hike integration readback did not pass"
grep -Fq 'ProfileManager.StartWorkout' "$QUAL_ADB_LOG" ||
    fail "hike integration did not start through powerd D-Bus"
grep -Fq 'ProfileManager.StopWorkout' "$QUAL_ADB_LOG" ||
    fail "hike integration did not stop through powerd D-Bus"
grep -Fq "kill -TERM '4242'" "$QUAL_ADB_LOG" ||
    fail "hike integration did not close the exact fitness UI PID"
[[ "$(tr -d '\r\n' <"$QUAL_HIKE_ACTIVE_FILE")" == "0" ]] ||
    fail "hike integration left the workout active"
[[ "$(tr -d '\r\n' <"$QUAL_FITNESS_UI_ACTIVE_FILE")" == "0" ]] ||
    fail "hike integration left the fitness UI process open"

for invalid in duplicate-session duplicate-sample synthetic; do
    : >"$QUAL_ADB_LOG"
    printf '0\n' >"$QUAL_HIKE_ACTIVE_FILE"
    printf '1\n' >"$QUAL_FITNESS_UI_ACTIVE_FILE"
    printf '0\n' >"$QUAL_HIKE_CYCLE_FILE"
    invalid_parent="$tmpdir/hike-invalid-$invalid"
    mkdir -m 700 "$invalid_parent"
    QUAL_HIKE_GATE=1 \
    QUAL_HIKE_INVALID_READBACK="$invalid" \
        expect_failure "hike invalid readback $invalid" \
        "$runner" --adb-serial 231aef53 \
        --scenario hike-integration --duration-seconds 1 \
        --candidate-id integrated-candidate \
        --rootfs "$case_dir/rootfs.ext4" \
        --boot "$case_dir/boot.fastboot" \
        --image-manifest "$case_dir/image.manifest" \
        --kernel-config "$case_dir/kernel.config" \
        --source-revisions "$case_dir/source-revisions.tsv" \
        --recovery-file "$case_dir/recovery.token" \
        --execute --output-dir "$invalid_parent"
done

for forbidden in 3B PMA110; do
    : >"$QUAL_ADB_LOG"
    expect_failure "forbidden serial $forbidden" \
        "$runner" --adb-serial "$forbidden" --scenario strict \
        --dry-run --output-dir "$dry_parent"
    [[ ! -s "$QUAL_ADB_LOG" ]] ||
        fail "forbidden serial $forbidden reached ADB"
done

: >"$QUAL_ADB_LOG"
expect_failure "execute without independent recovery" \
    "$runner" --adb-serial 231aef53 --scenario charger-restore \
    --candidate-id integrated-candidate --duration-seconds 1 \
    "${artifacts[@]}" --execute --output-dir "$tmpdir"
[[ ! -s "$QUAL_ADB_LOG" ]] ||
    fail "execute without recovery token reached ADB"

printf '== read-only state and residency evidence ==\n'
: >"$QUAL_ADB_LOG"
printf '0\n' >"$QUAL_COUNTER_FILE"
read_parent="$tmpdir/read"
mkdir "$read_parent"
"$runner" --adb-serial 231aef53 --scenario daily \
    --duration-seconds 600 --output-dir "$read_parent" >/dev/null
if grep -Eqi \
    'ProfileManager\\.(Set|Start|Stop)|systemctl (start|stop)|> /sys' \
    "$QUAL_ADB_LOG"; then
    fail "read-only runtime qualification mutated state"
fi
read_dir="$(find "$read_parent" -maxdepth 1 -type d \
    -name 'beluga-runtime-daily-*' -print -quit)"
awk -F '\t' '
    $1 == "APSS" && $2+0 == 11520000000 && $3+0 == 100 { found=1 }
    END { exit !found }
' "$read_dir/51-rpm-residency.tsv" ||
    fail "APSS residency did not use delta column/value"
[[ -f "$read_dir/53-hr-window-quality.txt" ]] ||
    fail "ten-minute HR quality evidence missing"
[[ -f "$read_dir/PARTIAL" ]] ||
    fail "short read-only run was not marked partial"

printf '== qualification preserves health-data retention ==\n'
saved_fixture_health="$case_dir/health-original.json"
cp -- "$QUAL_HEALTH_FILE" "$saved_fixture_health"
jq '.retention_days = 90' "$saved_fixture_health" >"$QUAL_HEALTH_FILE"
: >"$QUAL_ADB_LOG"
printf '0\n' >"$QUAL_COUNTER_FILE"
"$runner" --adb-serial 231aef53 --scenario daily \
    --candidate-id integrated-candidate --duration-seconds 1 \
    --recovery-file "$case_dir/recovery.token" \
    "${artifacts[@]}" --execute --output-dir "$tmpdir" >/dev/null
awk '/ProfileManager.SetHealthSettings/ {
    writes++
    gsub(/\\/, "")
    if ($0 !~ /"retention_days":90[,}]/) wrong=1
}
END { exit (writes < 1 || wrong) }' "$QUAL_ADB_LOG" ||
    fail "qualification sent a health policy with changed retention"

jq '.retention_days = 0' "$saved_fixture_health" >"$QUAL_HEALTH_FILE"
: >"$QUAL_ADB_LOG"
printf '0\n' >"$QUAL_COUNTER_FILE"
expect_failure "invalid original retention accepted" \
    "$runner" --adb-serial 231aef53 --scenario daily \
    --candidate-id integrated-candidate --duration-seconds 1 \
    --recovery-file "$case_dir/recovery.token" \
    "${artifacts[@]}" --execute --output-dir "$tmpdir"
if grep -Eq 'ProfileManager\.(SetHealthSettings|SetActiveProfile)' "$QUAL_ADB_LOG"; then
    fail "invalid original retention reached a policy mutation"
fi
mv -- "$saved_fixture_health" "$QUAL_HEALTH_FILE"

printf '== charger restoration and execute allowlist ==\n'
: >"$QUAL_ADB_LOG"
printf '0\n' >"$QUAL_COUNTER_FILE"
exec_parent="$tmpdir/execute"
mkdir "$exec_parent"
"$runner" --adb-serial 231aef53 --scenario charger-restore \
    --candidate-id integrated-candidate --duration-seconds 1 \
    --recovery-file "$case_dir/recovery.token" \
    "${artifacts[@]}" --execute --output-dir "$exec_parent" >/dev/null
[[ "$(tr -d '\r\n' <"$QUAL_INPUT_FILE")" == "0" ]] ||
    fail "input_suspend was not restored"
if grep -Eqi \
    'systemctl stop android-tools-adbd|kill adbd|wake_unlock|fastboot|erase|format' \
    "$QUAL_ADB_LOG"; then
    fail "execute path used a forbidden action"
fi

printf '== sensor lease expiry ==\n'
: >"$QUAL_ADB_LOG"
printf '0\n' >"$QUAL_COUNTER_FILE"
lease_parent="$tmpdir/lease"
mkdir "$lease_parent"
"$runner" --adb-serial 231aef53 --scenario lease-expiry \
    --candidate-id integrated-candidate --duration-seconds 1 \
    --recovery-file "$case_dir/recovery.token" \
    "${artifacts[@]}" --execute --output-dir "$lease_parent" >/dev/null
lease_dir="$(find "$lease_parent" -maxdepth 1 -type d \
    -name 'beluga-runtime-lease-expiry-*' -print -quit)"
jq -e '.leases | length == 0' \
    "$lease_dir/31-expired-lease-state.json" >/dev/null ||
    fail "expired qualification lease remained active"
[[ "$(cat "$QUAL_LEASE_ACTIVE_FILE")" == "0" ]] ||
    fail "fake sensor lease did not expire"
expect_failure "sensor acquisition without acknowledgement cannot pass" \
    env QUAL_SENSOR_MISSING_ACK=1 "$runner" \
    --adb-serial 231aef53 --scenario lease-expiry \
    --candidate-id integrated-candidate --duration-seconds 1 \
    --recovery-file "$case_dir/recovery.token" \
    "${artifacts[@]}" --execute --output-dir "$lease_parent"
[[ "$(cat "$QUAL_LEASE_ACTIVE_FILE")" == "0" ]] ||
    fail "cleanup did not verify expiry after ambiguous sensor acquisition"
if grep -Fq 'ProfileManager.ReleaseSensorLease' "$QUAL_ADB_LOG"; then
    fail "sensor expiry runner tried to release another sender's lease"
fi

printf '== WCNSS/modem PIL bundle transition ==\n'
: >"$QUAL_ADB_LOG"
printf '0\n' >"$QUAL_COUNTER_FILE"
pil_parent="$tmpdir/pil"
mkdir "$pil_parent"
"$runner" --adb-serial 231aef53 --scenario pil-offline \
    --candidate-id integrated-candidate --duration-seconds 1 \
    --recovery-file "$case_dir/recovery.token" \
    "${artifacts[@]}" --execute --output-dir "$pil_parent" >/dev/null
grep -Fq 'systemctl start bolide-subsystem@wifi.service' "$QUAL_ADB_LOG" ||
    fail "PIL test did not use the complete Wi-Fi bundle"
grep -Fq 'systemctl start bolide-subsystem@audio.service' "$QUAL_ADB_LOG" ||
    fail "PIL test did not use the complete audio bundle"
if grep -Eqi 'modprobe|rmmod|boot_adsp|shutdown' "$QUAL_ADB_LOG"; then
    fail "PIL test bypassed the complete dependency bundles"
fi

printf '== touch driver discovery and display lease ==\n'
: >"$QUAL_ADB_LOG"
printf 'active\n' >"$QUAL_TOUCH_UNIT_FILE"
printf '1\n' >"$QUAL_EASY_WAKE_FILE"
touch_parent="$tmpdir/touch"
mkdir "$touch_parent"
QUAL_DISPLAY_CONTRACT=1 \
"$runner" --adb-serial 231aef53 --scenario touch-recovery \
    --candidate-id integrated-candidate --duration-seconds 1 \
    --recovery-file "$case_dir/recovery.token" \
    --manual-result "$case_dir/manual-touch.ini" \
    "${artifacts[@]}" --execute --output-dir "$touch_parent" >/dev/null
[[ "$(tr -d '\r\n' <"$QUAL_TOUCH_UNIT_FILE")" == "active" &&
   "$(tr -d '\r\n' <"$QUAL_EASY_WAKE_FILE")" == "1" ]] ||
    fail "touch bundle did not restore its exact prior state"
if grep -Ei '>[^;]*easy_wakeup_enable' "$QUAL_ADB_LOG"; then
    fail "touch scenario directly wrote easy_wakeup_enable"
fi
grep -Fq 'bolide-subsystem@touch.service' "$QUAL_ADB_LOG" ||
    fail "touch scenario did not use the production touch bundle"
touch_dir="$(find "$touch_parent" -maxdepth 1 -type d \
    -name 'beluga-runtime-touch-recovery-*' -print -quit)"
for touch_evidence in \
    30-touch-original-touch-discovery.tsv \
    30-touch-original-touch-bundle.tsv \
    30-touch-original-touch-display-state.json \
    31-touch-input-lease-active-touch-bundle.tsv \
    32-touch-input-lease-expired-touch-bundle.tsv \
    34-touch-bundle-stopped-touch-bundle.tsv; do
    [[ -f "$touch_dir/$touch_evidence" ]] ||
        fail "touch recovery is missing $touch_evidence"
done
if grep -Fq '.ReleaseDisplayInputLease' "$QUAL_ADB_LOG"; then
    fail "touch runner used a different sender to release the lease"
fi

for discovery_fault in missing multiple mismatch; do
    : >"$QUAL_ADB_LOG"
    expect_failure "touch discovery $discovery_fault" \
        env QUAL_TOUCH_DISCOVERY="$discovery_fault" \
        "$runner" --adb-serial 231aef53 --scenario daily \
        --duration-seconds 1 --output-dir "$tmpdir"
done

profile_contract_parent="$tmpdir/touch-profile-contract"
mkdir "$profile_contract_parent"
QUAL_DISPLAY_CONTRACT=1 \
QUAL_DISPLAY_INTERFACE=org.bolideos.powerd.ProfileManager \
"$runner" --adb-serial 231aef53 --scenario touch-recovery \
    --candidate-id integrated-candidate --duration-seconds 1 \
    --recovery-file "$case_dir/recovery.token" \
    --manual-result "$case_dir/manual-touch.ini" \
    "${artifacts[@]}" --execute \
    --output-dir "$profile_contract_parent" >/dev/null
profile_contract_dir="$(find "$profile_contract_parent" -maxdepth 1 -type d \
    -name 'beluga-runtime-touch-recovery-*' -print -quit)"
grep -Fxq 'available	org.bolideos.powerd.ProfileManager' \
    "$profile_contract_dir/12-powerd-display-contract.tsv" ||
    fail "runner rejected a complete ProfileManager display contract"

: >"$QUAL_ADB_LOG"
for acquire_reply in unknown rejected bare; do
    expect_failure "display acquire $acquire_reply rejected" \
        env QUAL_DISPLAY_CONTRACT=1 \
        QUAL_DISPLAY_ACQUIRE_REPLY="$acquire_reply" \
        "$runner" --adb-serial 231aef53 --scenario touch-recovery \
        --candidate-id integrated-candidate --duration-seconds 1 \
        --recovery-file "$case_dir/recovery.token" \
        --manual-result "$case_dir/manual-touch.ini" \
        "${artifacts[@]}" --execute --output-dir "$tmpdir"
done

: >"$QUAL_ADB_LOG"
expect_failure "unexpired display lease cannot certify recovery" \
    env QUAL_DISPLAY_CONTRACT=1 QUAL_DISPLAY_LEASE_STUCK=1 \
    "$runner" --adb-serial 231aef53 --scenario touch-recovery \
    --candidate-id integrated-candidate --duration-seconds 1 --transition-timeout 2 \
    --recovery-file "$case_dir/recovery.token" \
    --manual-result "$case_dir/manual-touch.ini" \
    "${artifacts[@]}" --execute --output-dir "$tmpdir"
: >"$QUAL_DISPLAY_LEASE_READS_FILE"

: >"$QUAL_ADB_LOG"
expect_failure "touch requires complete display contract" \
    env QUAL_DISPLAY_CONTRACT=0 \
    "$runner" --adb-serial 231aef53 --scenario touch-recovery \
    --candidate-id integrated-candidate --duration-seconds 1 \
    --recovery-file "$case_dir/recovery.token" \
    --manual-result "$case_dir/manual-touch.ini" \
    "${artifacts[@]}" --execute --output-dir "$tmpdir"
if grep -Eq 'systemctl (start|stop) bolide-subsystem@touch' "$QUAL_ADB_LOG"; then
    fail "touch bundle changed before the display contract gate"
fi

: >"$QUAL_ADB_LOG"
expect_failure "split display methods rejected" \
    env QUAL_DISPLAY_CONTRACT=1 QUAL_DISPLAY_XML_MODE=split \
    "$runner" --adb-serial 231aef53 --scenario touch-recovery \
    --candidate-id integrated-candidate --duration-seconds 1 \
    --recovery-file "$case_dir/recovery.token" \
    --manual-result "$case_dir/manual-touch.ini" \
    "${artifacts[@]}" --execute --output-dir "$tmpdir"

: >"$QUAL_ADB_LOG"
expect_failure "RequestDisplayState string signature rejected" \
    env QUAL_DISPLAY_CONTRACT=1 QUAL_DISPLAY_XML_MODE=request-string \
    "$runner" --adb-serial 231aef53 --scenario touch-recovery \
    --candidate-id integrated-candidate --duration-seconds 1 \
    --recovery-file "$case_dir/recovery.token" \
    --manual-result "$case_dir/manual-touch.ini" \
    "${artifacts[@]}" --execute --output-dir "$tmpdir"

: >"$QUAL_ADB_LOG"
expect_failure "final requires display contract" \
    env QUAL_DISPLAY_CONTRACT=0 \
    "$runner" --adb-serial 231aef53 --scenario final \
    --duration-seconds 1 --output-dir "$tmpdir"
[[ ! -s "$QUAL_ADB_LOG" ]] ||
    if ! grep -Eq 'Introspectable.Introspect' "$QUAL_ADB_LOG"; then
        fail "final display gate did not use only read-only introspection"
    fi

printf '== staged detached short-drain estimate ==\n'
short_parent="$tmpdir/short-drain"
mkdir "$short_parent"
: >"$QUAL_ADB_LOG"
printf '0\n' >"$QUAL_COUNTER_FILE"
printf '0\n' >"$QUAL_USB_FILE"
env BELUGA_RUNTIME_STAGE=short-drain \
    QUAL_DISPLAY_CONTRACT=1 QUAL_DISPLAY_XML_MODE=native-dbus \
    QUAL_COUNTER_SPAN_MS=3600000 \
    QUAL_END_BATTERY_LEVEL=95 \
    "$runner" --adb-serial 231aef53 --scenario short-drain \
    --connection-mode detached \
    --candidate-id integrated-candidate --duration-seconds 3600 \
    --manual-result "$case_dir/manual-short-drain.ini" \
    "${artifacts[@]}" --output-dir "$short_parent" >/dev/null
short_dir="$(find "$short_parent" -maxdepth 1 -type d \
    -name 'beluga-runtime-short-drain-*' -print -quit)"
grep -Fq 'Start the prepared command without --already-detached' \
    "$short_dir/70-manual-checklist.txt" ||
    fail "connected-start checklist incorrectly requires detached launch"
grep -Fxq $'claim_type\testimate-non-proof' \
    "$short_dir/54-short-drain-estimate.tsv" ||
    fail "short drain omitted its estimate-only label"
grep -Fxq $'proof\tfalse' "$short_dir/54-short-drain-estimate.tsv" ||
    fail "short drain was presented as proof"
grep -Fxq \
    $'projection_uncertainty\thigh-short-sample-coarse-gauge-nonlinear' \
    "$short_dir/54-short-drain-estimate.tsv" ||
    fail "short drain omitted projection uncertainty"
grep -Fxq $'battery_drop_percent\t4' \
    "$short_dir/54-short-drain-estimate.tsv" ||
    fail "short drain did not use the last unplugged battery reading"
grep -Fxq $'duration_seconds\t3575' \
    "$short_dir/54-short-drain-estimate.tsv" ||
    fail "short drain did not use the elapsed time between unplugged readings"
grep -Fxq $'adb_polling_status\tnone-during-run' \
    "$short_dir/54-short-drain-estimate.tsv" ||
    fail "short drain did not record no in-window ADB polling"
grep -Fxq $'battery_claim\tseparate-from-drain-estimate' \
    "$short_dir/55-short-drain-timers.tsv" ||
    fail "timer behavior was mixed into battery extrapolation"
grep -Fq 'SHORT-DRAIN-DISCONNECT' "$short_dir/30-actions.tsv" ||
    fail "short drain did not prove exact serial disconnection"
grep -Fxq $'disconnected_uncharged_entries\t3' \
    "$short_dir/57-short-drain-history-summary.tsv" ||
    fail "short drain omitted persisted disconnected history truth"
grep -Fxq $'first_reconnect_unix_seconds\t1760003600' \
    "$short_dir/57-short-drain-history-summary.tsv" ||
    fail "short drain omitted persisted reconnect history truth"
if grep -Eq "printf '1\\\\n' > /sys/class/power_supply/battery/input_suspend" \
    "$QUAL_ADB_LOG"; then
    fail "detached short drain attempted to suspend charger input"
fi

manual_already="$case_dir/manual-short-drain-already.ini"
cp "$case_dir/manual-short-drain.ini" "$manual_already"
already_start_ms=$(( $(date +%s) * 1000 ))
printf 'start_battery_percent=88\nstart_unix_ms=%s\n' \
    "$already_start_ms" >>"$manual_already"
already_parent="$tmpdir/short-drain-already"
mkdir "$already_parent"
: >"$QUAL_ADB_LOG"
printf '0\n' >"$QUAL_COUNTER_FILE"
printf '0\n' >"$QUAL_USB_FILE"
env BELUGA_RUNTIME_STAGE=short-drain QUAL_ALREADY_DETACHED=1 \
    QUAL_ALREADY_START_MS="$already_start_ms" \
    QUAL_COUNTER_SPAN_MS=3600000 QUAL_END_BATTERY_LEVEL=95 \
    "$runner" --adb-serial 231aef53 --scenario short-drain \
    --connection-mode detached --already-detached \
    --candidate-id integrated-candidate --duration-seconds 3600 \
    --manual-result "$manual_already" \
    "${artifacts[@]}" --output-dir "$already_parent" >/dev/null
already_dir="$(find "$already_parent" -maxdepth 1 -type d \
    -name 'beluga-runtime-short-drain-*' -print -quit)"
grep -Fxq $'start_boundary_source\tmanual-pre-disconnect' \
    "$already_dir/54-short-drain-estimate.tsv" ||
    fail "already-detached short drain lost its manual start record"
grep -Fq 'already-disconnected-exact-serial-absent' \
    "$already_dir/30-actions.tsv" ||
    fail "already-detached short drain skipped the start absence gate"
if grep -Fq 'GetDisplayState' "$QUAL_ADB_LOG"; then
    fail "already-detached short drain polled the watch before timing"
fi

jq '.display_on=false | .display.on=false | .display.state="off"' \
    "$case_dir/display-state.json" >"$case_dir/display-state.off"
mv "$case_dir/display-state.off" "$case_dir/display-state.json"
printf '0\n' >"$QUAL_COUNTER_FILE"
printf '0\n' >"$QUAL_USB_FILE"
expect_failure "short drain accepted invisible UI" \
    env BELUGA_RUNTIME_STAGE=short-drain \
    QUAL_DISPLAY_CONTRACT=1 QUAL_COUNTER_SPAN_MS=3600000 \
    "$runner" --adb-serial 231aef53 --scenario short-drain \
    --connection-mode detached \
    --candidate-id integrated-candidate --duration-seconds 3600 \
    --manual-result "$case_dir/manual-short-drain.ini" \
    "${artifacts[@]}" --output-dir "$tmpdir"
printf '%s\n' \
    '{"state_status":"applied","generation":1,"display_on":true,"display":{"on":true,"state":"on"},"touch_diagnostics":"ready"}' \
    >"$case_dir/display-state.json"

printf '== USB disconnect observation ==\n'
always_parent="$tmpdir/always-connected"
mkdir "$always_parent"
QUAL_USB_ALWAYS_CONNECTED=1 expect_failure "always-connected USB cycle" \
    "$runner" --adb-serial 231aef53 --scenario usb-reconnect --cycles 1 \
    --candidate-id integrated-candidate --duration-seconds 1 \
    --disconnect-timeout 1 --reconnect-timeout 1 \
    --recovery-file "$case_dir/recovery.token" \
    "${artifacts[@]}" --execute --output-dir "$always_parent"

: >"$QUAL_ADB_LOG"
printf '0\n' >"$QUAL_USB_FILE"
printf '0\n' >"$QUAL_COUNTER_FILE"
usb_parent="$tmpdir/usb"
mkdir "$usb_parent"
"$runner" --adb-serial 231aef53 --scenario usb-reconnect --cycles 2 \
    --candidate-id integrated-candidate --duration-seconds 1 \
    --disconnect-timeout 2 --reconnect-timeout 2 \
    --recovery-file "$case_dir/recovery.token" \
    "${artifacts[@]}" --execute --output-dir "$usb_parent" >/dev/null
usb_dir="$(find "$usb_parent" -maxdepth 1 -type d \
    -name 'beluga-runtime-usb-reconnect-*' -print -quit)"
[[ "$(( $(wc -l <"$usb_dir/41-usb-reconnects.tsv") - 1 ))" -eq 2 ]] ||
    fail "USB reconnect rows are incomplete"
grep -Fq 'PARTIAL:' "$usb_dir/PARTIAL" ||
    fail "two-cycle smoke run was not marked partial"

printf '== bounded two-reboot continuity ==\n'
: >"$QUAL_ADB_LOG"
printf '0\n' >"$QUAL_COUNTER_FILE"
reboot_parent="$tmpdir/reboot"
mkdir "$reboot_parent"
"$runner" --adb-serial 231aef53 --scenario reboot \
    --candidate-id integrated-candidate --duration-seconds 1 \
    --recovery-file "$case_dir/recovery.token" \
    "${artifacts[@]}" --execute --output-dir "$reboot_parent" >/dev/null
reboot_dir="$(find "$reboot_parent" -maxdepth 1 -type d \
    -name 'beluga-runtime-reboot-*' -print -quit)"
[[ "$(( $(wc -l <"$reboot_dir/42-reboots.tsv") - 1 ))" -eq 2 ]] ||
    fail "reboot qualification did not record both bounded cycles"

printf 'All isolated Beluga runtime qualification tests passed.\n'
