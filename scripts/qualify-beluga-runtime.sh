#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
capture_bin="$script_dir/capture-beluga-power-state.sh"
adb_bin="${ADB_BIN:-adb}"

target_serial=231aef53
target_hw_id=10
minimum_suspend_percent=97
preferred_suspend_percent=99
minimum_hr_valid_percent=90
preferred_hr_valid_percent=95
minimum_wake_cadence_seconds=600
required_usb_cycles=100
hwid10_current_limit_ma=1.79
hwid10_reserve_ma=1.50

serial=""
scenario=""
output_base="$PWD"
candidate_id=""
duration_seconds=""
execute=0
dry_run=0
node_timeout=8
transition_timeout=120
disconnect_timeout=30
reconnect_timeout=120
usb_cycles=$required_usb_cycles
recovery_file=""
manual_result=""
collector_result=""
connection_mode=""
start_detached=0
rootfs=""
boot=""
image_manifest=""
kernel_config=""
source_revisions=""

run_dir=""
run_id=""
capture_parent=""
actions_file=""
original_profile=""
original_health=""
original_workout=""
original_input_suspend=""
original_easy_wakeup=""
original_touch_service_state=""
original_wifi_state=""
original_audio_state=""
active_lease_id=""
hike_session_id=""
hike_ui_pids=""
start_state=""
end_state=""
start_counters=""
end_counters=""
start_boot_id=""
end_boot_id=""
start_epoch_ms=""
end_epoch_ms=""

restore_needed_profile=0
restore_needed_health=0
restore_needed_workout=0
restore_needed_input=0
restore_needed_touch=0
restore_needed_pil=0
restore_needed_lease=0
sensor_lease_purpose="beluga-runtime-qualification"
display_contract_available=0
display_interface=""
original_touch_blank_policy=""
display_lease_purpose="beluga-runtime-touch-qualification"
display_lease_id=""
display_lease_pending=0
wake_review_required=0
restoration_done=0

usage() {
    cat <<'EOF'
Usage: qualify-beluga-runtime.sh --adb-serial 231aef53 --scenario NAME [options]

Serial-bound Beluga runtime qualification. By default this is an ADB
read-only assertion plus start/end capture. --execute permits only the
policy-allowlisted reversible runtime actions and requires an armed,
independent recovery token. --dry-run prints the plan and performs no ADB
command.

Scenarios:
  strict, daily, steps, steps-10m-hr, hike, hike-integration, reboot,
  lease-expiry, pil-offline, touch-recovery, charger-restore,
  suspend-residency, usb-reconnect, short-drain, final

Options:
  --adb-serial SERIAL          Exact target; only 231aef53 is accepted
  --scenario NAME              Qualification scenario
  --output-dir DIR             Parent for a 0700 evidence directory
  --candidate-id ID            Verified integrated candidate identity
  --duration-seconds SECONDS   Observation time (policy default if omitted)
  --cycles COUNT               USB cable cycles (100 is the qualification value)
  --rootfs PATH                Candidate rootfs artifact
  --boot PATH                  Candidate boot artifact
  --image-manifest PATH        Candidate package manifest
  --kernel-config PATH         Candidate effective kernel config
  --source-revisions PATH      Candidate source revision manifest
  --recovery-file PATH         Armed external collector/watchdog token
  --manual-result PATH         Structured physical button/alarm/UI results
  --collector-result PATH      Optional calibrated laboratory result for final run
  --connection-mode MODE       short-drain requires detached
  --already-detached           Start short-drain only after verified cable removal
  --timeout SECONDS            Per-read ADB timeout (default: 8)
  --transition-timeout SECONDS Bounded mutation timeout (default: 120)
  --disconnect-timeout SECONDS Bounded cable-disconnect wait (default: 30)
  --reconnect-timeout SECONDS  Bounded exact-serial ADB return (default: 120)
  --execute                    Permit guarded state transitions and restoration
  --dry-run                    Print plan; issue no ADB command
  -h, --help                   Show this help
EOF
}

record_restore_value() {
    local key=$1 value=$2
    printf '%s=%s\n' "$key" "$value" \
        >>"$run_dir/21-original-restore-values.txt"
    chmod 0600 "$run_dir/21-original-restore-values.txt"
}

fatal() {
    printf 'FATAL: %s\n' "$*" >&2
    exit 1
}

need_command() {
    command -v "$1" >/dev/null 2>&1 ||
        fatal "required command is unavailable: $1"
}

now_epoch() {
    date +%s
}

utc_now() {
    date -u +%Y-%m-%dT%H:%M:%SZ
}

record_action() {
    local phase=$1 detail=$2
    [[ -n "$actions_file" ]] || return 0
    printf '%s\t%s\t%s\n' "$(utc_now)" "$phase" "$detail" >>"$actions_file"
}

adb_read() {
    local command=$1
    timeout "$node_timeout" "$adb_bin" -s "$serial" exec-out \
        sh -c "$command"
}

adb_value() {
    local command=$1 value
    value="$(adb_read "$command" 2>/dev/null)" ||
        fatal "bounded ADB read failed: $command"
    printf '%s' "$value" | tr -d '\r\n'
}

adb_mutate() {
    local description=$1 command=$2
    record_action "MUTATION" "$description"
    timeout "$transition_timeout" "$adb_bin" -s "$serial" shell \
        sh -c "$command" >/dev/null
}

device_rows() {
    timeout "$node_timeout" "$adb_bin" devices -l 2>/dev/null
}

selected_adb_state() {
    device_rows |
        awk -v serial="$serial" 'NR > 1 && $1 == serial {
            print $2; found=1
        }
        END { if (!found) exit 1 }'
}

preflight_target() {
    local output row count=0 state product reported root hw cmdline
    local token cmdline_hw="" cmdline_hw_count=0
    output="$(device_rows)" || fatal "adb devices failed"
    while IFS=$'\t' read -r row state; do
        [[ -n "$row" && "$row" == "$serial" ]] || continue
        ((count += 1))
    done < <(awk 'NR > 1 && NF >= 2 &&
        $2 ~ /^(device|offline|unauthorized|recovery|sideload|bootloader)$/ {
            print $1 "\t" $2
        }' <<<"$output")
    ((count == 1)) ||
        fatal "selected serial '$serial' is missing or duplicated"
    state="$(selected_adb_state)" || fatal "cannot read selected ADB state"
    [[ "$state" == "device" ]] ||
        fatal "selected serial '$serial' is '$state', expected device"
    product="$(adb_value 'getprop ro.product.device')"
    [[ "$product" == "beluga" ]] ||
        fatal "target product '$product' is not beluga"
    reported="$(adb_value 'getprop ro.serialno')"
    [[ "$reported" == "$serial" ]] ||
        fatal "target ro.serialno '$reported' does not match '$serial'"
    root="$(adb_value 'id -u')"
    [[ "$root" == "0" ]] || fatal "target shell is not root"
    hw="$(adb_value 'getprop oppo.hw_id 2>/dev/null || true')"
    case "$hw" in
        10|a|A)
            ;;
        "")
            cmdline="$(adb_value 'cat /proc/cmdline')" ||
                fatal "empty HW property and /proc/cmdline read failed"
            for token in $cmdline; do
                case "$token" in
                    oppo.hw_id=*)
                        cmdline_hw="${token#oppo.hw_id=}"
                        cmdline_hw_count=$((cmdline_hw_count + 1))
                        ;;
                esac
            done
            [[ "$cmdline_hw_count" -eq 1 ]] ||
                fatal "target HW property is empty and /proc/cmdline has $cmdline_hw_count oppo.hw_id tokens"
            case "$cmdline_hw" in
                10|a|A) hw="$cmdline_hw" ;;
                *)
                    fatal "target cmdline HW ID '$cmdline_hw' is not HW ID 10/A"
                    ;;
            esac
            ;;
        *)
            fatal "target HW property '$hw' is not HW ID 10/A"
            ;;
    esac
    [[ "$(adb_value \
        'systemctl is-active android-tools-adbd.service 2>/dev/null || true')" == \
       "active" ]] ||
        fatal "android-tools-adbd.service is not active"
}

wait_for_exact_adb() {
    local deadline=$(( $(now_epoch) + reconnect_timeout )) state
    while (( $(now_epoch) < deadline )); do
        state="$(selected_adb_state 2>/dev/null || true)"
        if [[ "$state" == "device" ]]; then
            preflight_target
            return 0
        fi
        sleep 1
    done
    fatal "exact ADB serial $serial did not return in ${reconnect_timeout}s; use independent recovery"
}

wait_for_exact_adb_disconnect() {
    local deadline=$(( $(now_epoch) + disconnect_timeout )) rows
    printf 'Detach the USB cable and charging now; waiting at most %ss.\n' \
        "$disconnect_timeout" >&2
    while (( $(now_epoch) < deadline )); do
        if rows="$(device_rows)" &&
           [[ -z "$(awk -v serial="$serial" '$1 == serial { print $1 }' \
               <<<"$rows")" ]]; then
            return 0
        fi
        sleep 1
    done
    fatal "short-drain requires exact ADB serial $serial to disconnect"
}

unwrap_dbus_string() {
    local literal decoded
    literal="$(sed -n '/^[[:space:]]*string[[:space:]]\+"/,$p' |
        sed '1s/^[[:space:]]*string[[:space:]]\+//')"
    [[ "$literal" == \"*\" ]] || return 1
    # dbus-send prints embedded quotes and newlines without escaping them.
    if decoded="$(jq -er 'strings' <<<"$literal" 2>/dev/null)"; then
        printf '%s\n' "$decoded"
    else
        printf '%s\n' "${literal:1:${#literal}-2}"
    fi
}

parse_dbus_string() {
    local raw
    raw="$(cat)"
    if jq -e 'type == "object" or type == "array"' \
        <<<"$raw" >/dev/null 2>&1; then
        jq -c . <<<"$raw"
        return 0
    fi
    unwrap_dbus_string <<<"$raw" | jq -c .
}

dbus_json() {
    local method=$1
    shift
    local arguments="" argument
    for argument in "$@"; do
        arguments+=" $(printf '%q' "$argument")"
    done
    adb_read \
        "dbus-send --system --print-reply --dest=org.bolideos.powerd /org/bolideos/powerd org.bolideos.powerd.ProfileManager.$method$arguments" |
        parse_dbus_string
}

dbus_interface_json() {
    local interface=$1 method=$2
    shift 2
    local arguments="" argument
    for argument in "$@"; do
        arguments+=" $(printf '%q' "$argument")"
    done
    adb_read \
        "dbus-send --system --print-reply --dest=org.bolideos.powerd /org/bolideos/powerd $interface.$method$arguments" |
        parse_dbus_string
}

dbus_text() {
    local method=$1 raw
    raw="$(adb_read \
        "dbus-send --system --print-reply --dest=org.bolideos.powerd /org/bolideos/powerd org.bolideos.powerd.ProfileManager.$method")"
    sed -n 's/^[[:space:]]*string[[:space:]]\+\"\(.*\)\"$/\1/p' \
        <<<"$raw" | tail -n 1
}

dbus_bool() {
    local method=$1
    shift
    local arguments="" argument raw
    for argument in "$@"; do
        arguments+=" $(printf '%q' "$argument")"
    done
    raw="$(timeout "$transition_timeout" "$adb_bin" -s "$serial" shell \
        sh -c "dbus-send --system --print-reply --dest=org.bolideos.powerd /org/bolideos/powerd org.bolideos.powerd.ProfileManager.$method$arguments")"
    grep -q 'boolean true' <<<"$raw"
}

dbus_interface_string() {
    local interface=$1 method=$2
    shift 2
    local arguments="" argument raw
    for argument in "$@"; do
        arguments+=" $(printf '%q' "$argument")"
    done
    raw="$(timeout "$transition_timeout" "$adb_bin" -s "$serial" shell \
        sh -c "dbus-send --system --print-reply --dest=org.bolideos.powerd /org/bolideos/powerd $interface.$method$arguments")"
    unwrap_dbus_string <<<"$raw"
}

dbus_interface_bool() {
    local interface=$1 method=$2
    shift 2
    local arguments="" argument raw
    for argument in "$@"; do
        arguments+=" $(printf '%q' "$argument")"
    done
    raw="$(timeout "$transition_timeout" "$adb_bin" -s "$serial" shell \
        sh -c "dbus-send --system --print-reply --dest=org.bolideos.powerd /org/bolideos/powerd $interface.$method$arguments")"
    grep -q 'boolean true' <<<"$raw"
}

dbus_string() {
    local method=$1
    shift
    local arguments="" argument raw
    for argument in "$@"; do
        arguments+=" $(printf '%q' "$argument")"
    done
    raw="$(timeout "$transition_timeout" "$adb_bin" -s "$serial" shell \
        sh -c "dbus-send --system --print-reply --dest=org.bolideos.powerd /org/bolideos/powerd org.bolideos.powerd.ProfileManager.$method$arguments")"
    sed -n 's/^[[:space:]]*string[[:space:]]\+\"\(.*\)\"$/\1/p' \
        <<<"$raw" | tail -n 1
}

set_profile() {
    local profile=$1
    record_action "MUTATION" "SetActiveProfile:$profile"
    dbus_bool SetActiveProfile "string:$profile"
}

set_health() {
    local json=$1
    record_action "MUTATION" "SetHealthSettings"
    dbus_bool SetHealthSettings "string:$json"
}

powerd_display_contract() {
    local raw introspection matches complete candidate
    raw="$(adb_read \
        'dbus-send --system --print-reply --dest=org.bolideos.powerd /org/bolideos/powerd org.freedesktop.DBus.Introspectable.Introspect' \
        2>/dev/null || true)"
    introspection="$(unwrap_dbus_string <<<"$raw")" || return 1
    matches="$(
        sed 's/></>\n</g' <<<"$introspection" |
            awk '
                function attr(text, key, needle, pos, value) {
                    needle=" " key "=\""
                    pos=index(text, needle)
                    if (pos == 0) return ""
                    value=substr(text, pos + length(needle))
                    sub("\".*$", "", value)
                    return value
                }
                /<interface name="/ {
                    iface=attr($0, "name")
                    saw_display=0
                    in_method=0
                    in_signal=0
                    for (key in good) delete good[key]
                }
                /<method name="/ {
                    method=attr($0, "name")
                    method_in=""
                    method_out=""
                    in_method=1
                    if (method == "GetDisplayState") saw_display=1
                }
                /<signal name="/ {
                    signal=attr($0, "name")
                    signal_args=""
                    invalid_signal_direction=0
                    in_signal=1
                }
                in_method && /<arg / {
                    direction=attr($0, "direction")
                    type=attr($0, "type")
                    if (direction == "out") method_out=method_out type
                    else method_in=method_in type
                }
                in_signal && /<arg / {
                    direction=attr($0, "direction")
                    type=attr($0, "type")
                    if (direction != "" && direction != "out")
                        invalid_signal_direction=1
                    signal_args=signal_args type
                }
                in_method && /<\/method>/ {
                    if ((method == "GetDisplayState" &&
                         method_in == "" && method_out == "s") ||
                        ((method == "SetDisplayPolicy" ||
                          method == "ReleaseDisplayInputLease") &&
                         method_in == "s" && method_out == "s") ||
                        (method == "RequestDisplayState" &&
                         method_in == "b" && method_out == "s") ||
                        ((method == "AcquireDisplayInputLease" ||
                          method == "RenewDisplayInputLease") &&
                         method_in == "si" && method_out == "s"))
                        good[method]=1
                    in_method=0
                }
                in_signal && /<\/signal>/ {
                    if (signal == "DisplayStateChanged" &&
                        signal_args == "s" && !invalid_signal_direction)
                        good["DisplayStateChanged"]=1
                    in_signal=0
                }
                /<\/interface>/ {
                    if (saw_display) print "candidate\t" iface
                    if (good["GetDisplayState"] &&
                        good["SetDisplayPolicy"] &&
                        good["RequestDisplayState"] &&
                        good["AcquireDisplayInputLease"] &&
                        good["RenewDisplayInputLease"] &&
                        good["ReleaseDisplayInputLease"] &&
                        good["DisplayStateChanged"])
                        print "complete\t" iface
                }
            '
    )"
    complete="$(awk -F '\t' '$1=="complete"{print $2}' <<<"$matches")"
    candidate="$(awk -F '\t' '$1=="candidate"{print $2}' <<<"$matches")"
    if [[ "$(grep -c '^complete' <<<"$matches")" -gt 1 ||
          "$(grep -c '^candidate' <<<"$matches")" -gt 1 ]]; then
        fatal "multiple or ambiguous powerd display contracts were advertised"
    fi
    if [[ -n "$complete" ]]; then
        [[ "$complete" =~ ^([A-Za-z_][A-Za-z0-9_]*\.)+[A-Za-z_][A-Za-z0-9_]*$ ]] ||
            fatal "powerd advertised an invalid display interface name"
        display_interface="$complete"
        display_contract_available=1
        return 0
    fi
    display_contract_available=0
    display_interface=""
    [[ -z "$candidate" ]] ||
        fatal "powerd display contract is incomplete or split across interfaces"
    return 1
}

display_state_json() {
    [[ -n "$display_interface" ]] || return 1
    dbus_interface_json "$display_interface" GetDisplayState
}

display_verified_on() {
    local state
    ((display_contract_available)) || return 1
    state="$(display_state_json)" || return 1
    jq -e '
        .state_status == "applied" and
        ((.display_on == true) or (.display.on == true))
    ' <<<"$state" >/dev/null
}

acquire_display_input_lease() {
    local reply outcome error lease_id expires_at_ms
    ((display_contract_available)) || return 1
    display_lease_pending=1
    reply="$(dbus_interface_string "$display_interface" \
        AcquireDisplayInputLease "string:$display_lease_purpose" \
        "int32:20000")" || return 1
    if ! jq -e 'type == "object"' <<<"$reply" >/dev/null 2>&1; then
        record_action "DISPLAY-LEASE" "invalid-acquire-reply"
        printf 'Display input lease acquire returned non-object reply\n' >&2
        return 1
    fi
    lease_id="$(jq -r '.lease_id // empty' <<<"$reply")"
    [[ "$lease_id" =~ ^[A-Za-z0-9._:@-]+$ &&
       "${#lease_id}" -le 256 ]] ||
        lease_id=""
    if [[ -n "$lease_id" ]]; then
        display_lease_id="$lease_id"
        record_restore_value display_input_lease "$display_lease_id"
    fi
    outcome="$(jq -r '.outcome // "invalid"' <<<"$reply")"
    error="$(jq -r '.error // empty' <<<"$reply" |
        tr '\r\n\t' '   ' | head -c 240)"
    expires_at_ms="$(jq -r '.expires_at_ms // 0' <<<"$reply")"
    if [[ "$outcome" != "applied" ]]; then
        record_action "DISPLAY-LEASE" \
            "acquire-$outcome${error:+:$error}"
        printf 'Display input lease acquire outcome=%s%s\n' \
            "$outcome" "${error:+ error=$error}" >&2
        return 1
    fi
    [[ -n "$lease_id" && "$expires_at_ms" =~ ^[0-9]+$ &&
       "$expires_at_ms" -gt 0 ]] || {
        record_action "DISPLAY-LEASE" "applied-acquire-missing-lease"
        printf 'Display input lease acquire applied without lease_id/expires_at_ms\n' \
            >&2
        return 1
    }
    jq -e '.state | type == "object"' <<<"$reply" >/dev/null || {
        record_action "DISPLAY-LEASE" "applied-acquire-missing-state"
        printf 'Display input lease acquire applied without state\n' >&2
        return 1
    }
    display_lease_id="$lease_id"
}

wait_for_display_input_lease_expiry() {
    local reply deadline=$(( $(now_epoch) + transition_timeout ))
    # Each dbus-send gets a new sender, so it cannot release the old sender's lease.
    while (( $(now_epoch) <= deadline )); do
        if reply="$(display_state_json)" &&
           jq -e --arg blank "$original_touch_blank_policy" '
               .state_status == "applied" and .blank_policy == $blank and .leases == []
           ' <<<"$reply" >/dev/null; then
            display_lease_id=""
           display_lease_pending=0
            return 0
        fi
        sleep 1
    done
    record_action "DISPLAY-LEASE" "expiry-unverified"
    return 1
}

record_display_state() {
    local prefix=$1
    if ((display_contract_available)); then
        display_state_json >"$run_dir/$prefix-display-state.json"
    else
        {
            printf 'source=powerd\n'
            printf 'display=unknown-contract-unavailable\n'
        } >"$run_dir/$prefix-display-state.txt"
    fi
    chmod 0600 "$run_dir/$prefix-display-state."* 2>/dev/null || true
}

powerd_display_state_verified() {
    local state
    ((display_contract_available)) || return 1
    state="$(display_state_json)" || return 1
    jq -e '
        .state_status == "applied" and
        (.generation | type == "number") and
        ((.display_on | type == "boolean") or
         (.display.on | type == "boolean"))
    ' <<<"$state" >/dev/null
}

subsystem_snapshot() {
    adb_read '
for d in /sys/bus/msm_subsys/devices/subsys*; do
    [ -e "$d" ] || continue
    name=$(cat "$d/name" 2>/dev/null || true)
    state=$(cat "$d/state" 2>/dev/null || true)
    printf "%s\t%s\n" "$name" "$state"
done
'
}

subsystem_state() {
    local wanted=$1
    subsystem_snapshot |
        awk -F '\t' -v wanted="$wanted" \
            '$1 == wanted { print toupper($2); found=1; exit }
             END { if (!found) exit 1 }'
}

touch_discovery() {
    local output line device easy gesture sleep easy_value gesture_value \
        sleep_value driver count=0
    output="$(adb_read '
driver_root=/sys/bus/i2c/drivers/cyttsp5_i2c_adapter
[ -d "$driver_root" ] || exit 71
candidate_count=0
bound_count=0
faults=0
selected=
for device in "$driver_root"/*; do
    resolved=$(readlink -f "$device" 2>/dev/null || true)
    case "$resolved" in
        /sys/devices/*) ;;
        *) continue ;;
    esac
    bound_count=$((bound_count + 1))
    [ -e "$device/easy_wakeup_enable" ] || {
        faults=$((faults + 1))
        continue
    }
    candidate_count=$((candidate_count + 1))
    selected=$device
    for required in easy_wakeup_enable easy_wakeup_gesture sleep_status uevent; do
        [ -e "$device/$required" ] || faults=$((faults + 1))
    done
    grep -Fxq "DRIVER=cyttsp5_i2c_adapter" "$device/uevent" ||
        faults=$((faults + 1))
done
[ "$bound_count" -eq 1 ] || exit 70
[ "$candidate_count" -eq 1 ] || exit 72
[ "$faults" -eq 0 ] || exit 73
resolved_device=$(readlink -f "$selected") || exit 74
case "$resolved_device" in
    /sys/devices/*) ;;
    *) exit 75 ;;
esac
easy=$(readlink -f "$selected/easy_wakeup_enable") || exit 76
gesture=$(readlink -f "$selected/easy_wakeup_gesture") || exit 77
sleep=$(readlink -f "$selected/sleep_status") || exit 78
for attribute in "$easy" "$gesture" "$sleep"; do
    case "$attribute" in
        "$resolved_device"/*) ;;
        *) exit 79 ;;
    esac
done
[ -r "$easy" ] && [ -r "$gesture" ] && [ -r "$sleep" ] || exit 80
printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" \
    "$resolved_device" "$easy" "$gesture" "$sleep" \
    "$(cat "$easy")" "$(cat "$gesture")" "$(cat "$sleep")" \
    cyttsp5_i2c_adapter
')" || fatal "touch driver discovery failed"
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        ((count += 1))
        [[ "$count" -le 1 ]] ||
            fatal "touch driver discovery returned multiple devices"
        IFS=$'\t' read -r device easy gesture sleep easy_value gesture_value \
            sleep_value driver <<<"$line"
    done <<<"$output"
    ((count == 1)) ||
        fatal "touch driver discovery returned no verified device"
    [[ "$device" == /sys/devices/* &&
       "$easy" == "$device/"* &&
       "$gesture" == "$device/"* &&
       "$sleep" == "$device/"* &&
       "$driver" == "cyttsp5_i2c_adapter" ]] ||
        fatal "touch driver discovery response mismatch"
    [[ "$gesture_value" == "0x01" ]] ||
        fatal "touch easy_wake gesture is not canonical 0x01"
    [[ "$sleep_value" == "on" || "$sleep_value" == "off" ]] ||
        fatal "touch sleep_status is invalid"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$device" "$easy" "$gesture" "$sleep" \
        "$easy_value" "$gesture_value" "$sleep_value"
}

read_runtime_state() {
    local output=$1 touch_fields device easy gesture sleep easy_value \
        gesture_value sleep_value
    touch_fields="$(touch_discovery)"
    IFS=$'\t' read -r device easy gesture sleep easy_value \
        gesture_value sleep_value <<<"$touch_fields"
    {
        printf 'touch_device\t%s\n' "$device"
        printf 'touch_easy_path\t%s\n' "$easy"
        printf 'touch_gesture_path\t%s\n' "$gesture"
        printf 'touch_sleep_path\t%s\n' "$sleep"
        printf 'touch_gesture_discovered\t%s\n' "$gesture_value"
        printf 'touch_sleep_discovered\t%s\n' "$sleep_value"
        adb_read "touch=$easy
printf 'input_suspend\t'; cat /sys/class/power_supply/battery/input_suspend 2>/dev/null || true
printf 'touch_easy_wakeup\t'; cat \"\$touch\" 2>/dev/null || true
printf 'boot_id\t'; cat /proc/sys/kernel/random/boot_id
printf 'uptime_seconds\t'; cut -d' ' -f1 /proc/uptime
printf 'udc_state\t'
for d in /sys/class/udc/*; do
    [ -r \"\$d/state\" ] && { cat \"\$d/state\"; break; }
done
printf 'otg_state\t'; cat /sys/kernel/debug/msm_otg/otg_state 2>/dev/null || true
printf 'otg_dbg\t'; tr '\\n' ' ' </sys/kernel/debug/msm_otg/dbg_buff 2>/dev/null || true
printf '\n'
printf 'adb_active\t'; systemctl is-active android-tools-adbd.service 2>/dev/null || true
printf 'wcnss_subsystem\t'; name=wcnss; for d in /sys/bus/msm_subsys/devices/subsys*; do [ \"\$(cat \"\$d/name\" 2>/dev/null)\" = \"\$name\" ] && { cat \"\$d/state\"; break; }; done
printf 'modem_subsystem\t'; name=modem; for d in /sys/bus/msm_subsys/devices/subsys*; do [ \"\$(cat \"\$d/name\" 2>/dev/null)\" = \"\$name\" ] && { cat \"\$d/state\"; break; }; done
"
    } >"$output"
    chmod 0600 "$output"
}

collect_state() {
    local prefix=$1
    dbus_json GetCurrentState >"$run_dir/$prefix-powerd.json"
    dbus_json GetHealthSettings >"$run_dir/$prefix-health.json"
    dbus_json GetSensorDiagnostics >"$run_dir/$prefix-sensors.json"
    dbus_json GetWorkoutState >"$run_dir/$prefix-workout.json"
    dbus_json GetProfile "string:week" >"$run_dir/$prefix-week-profile.json"
    dbus_text GetActiveProfile >"$run_dir/$prefix-active-profile.txt"
    read_runtime_state "$run_dir/$prefix-runtime.tsv"
    chmod 0600 "$run_dir/$prefix-"*
}

collect_touch_evidence() {
    local prefix=$1
    touch_discovery >"$run_dir/$prefix-touch-discovery.tsv"
    {
        printf 'service\t'
        adb_read \
            'systemctl is-active bolide-subsystem@touch.service 2>/dev/null || true'
        for name in touch hardware-touch; do
            for field in state reason; do
                printf '%s.%s\t' "$name" "$field"
                adb_read \
                    "cat /run/bolide/subsystems/$name.$field 2>/dev/null || true"
            done
        done
    } >"$run_dir/$prefix-touch-bundle.tsv"
    record_display_state "$prefix-touch"
    chmod 0600 "$run_dir/$prefix-touch-"*
}

latest_capture_dir() {
    local marker=$1
    find "$capture_parent" -mindepth 1 -maxdepth 1 -type d -newer "$marker" \
        -printf '%p\n' | LC_ALL=C sort | tail -n 1
}

capture_stage() {
    local label=$1 marker capture
    local -a capture_args=(
        --adb-serial "$serial"
        --output-dir "$capture_parent"
        --timeout "$node_timeout"
    )
    [[ -n "$rootfs" ]] && capture_args+=(--rootfs "$rootfs")
    [[ -n "$boot" ]] && capture_args+=(--boot "$boot")
    [[ -n "$image_manifest" ]] &&
        capture_args+=(--image-manifest "$image_manifest")
    [[ -n "$kernel_config" ]] &&
        capture_args+=(--kernel-config "$kernel_config")
    marker="$run_dir/.capture-$label"
    : >"$marker"
    record_action "CAPTURE" "$label"
    ADB_BIN="$adb_bin" "$capture_bin" "${capture_args[@]}" >/dev/null ||
        fatal "$label capture failed"
    capture="$(latest_capture_dir "$marker")"
    rm -f "$marker"
    [[ -n "$capture" && -d "$capture" ]] ||
        fatal "$label capture directory was not discoverable"
    printf '%s\t%s\n' "$label" "$capture" >>"$run_dir/11-captures.tsv"
}

counter_snapshot() {
    local output=$1 remote
    remote="$(cat <<'REMOTE'
printf "epoch_ms\t"
printf "%s\n" "$(( $(date +%s) * 1000 ))"
printf "uptime\t"
cut -d" " -f1 /proc/uptime
printf "boot_id\t"
cat /proc/sys/kernel/random/boot_id
for p in /sys/power/suspend_stats/success /sys/power/suspend_stats/fail \
    /sys/power/suspend_stats/failed_freeze \
    /sys/power/suspend_stats/failed_prepare \
    /sys/power/suspend_stats/failed_suspend \
    /sys/power/suspend_stats/failed_resume; do
    [ -r "$p" ] && printf "suspend:%s\t%s\n" "${p##*/}" "$(cat "$p")"
done
if [ -r /sys/kernel/debug/wakeup_sources ]; then
    awk 'NR > 1 && NF >= 4 { print "wake:" $1 "\t" $3 }' \
        /sys/kernel/debug/wakeup_sources
fi
if [ -r /sys/kernel/debug/rpm_master_stats ]; then
    cat /sys/kernel/debug/rpm_master_stats | while IFS= read -r line; do
        case "$line" in
            APSS|MPSS|PRONTO) master="$line" ;;
            *xo_accumulated_duration:*)
                value="${line##*:}"
                printf "rpm:%s\t%s\n" "$master" "$((value))"
                ;;
        esac
    done
fi
for d in /sys/devices/system/cpu/cpu*/cpuidle/state*; do
    [ -r "$d/time" ] || continue
    name=$(cat "$d/name" 2>/dev/null || true)
    cpu=${d#/sys/devices/system/cpu/}
    cpu=${cpu%%/*}
    printf "cpuidle:%s:%s:%s\t%s\n" "$cpu" "${d##*/}" "$name" \
        "$(cat "$d/time")"
done
for p in /sys/class/power_supply/battery/charge_counter \
    /sys/class/power_supply/bms/charge_counter \
    /sys/class/power_supply/bms/charge_counter_shadow; do
    [ -r "$p" ] && printf "charge:%s\t%s\n" "$p" "$(cat "$p")"
done
REMOTE
)"
    adb_read "$remote" >"$output"
    chmod 0600 "$output"
}

runtime_value() {
    local file=$1 key=$2
    awk -F '\t' -v key="$key" '$1 == key { print $2; exit }' "$file"
}

assert_week_profile() {
    local prefix=$1
    jq -e '
        .id == "week" and
        .radios.ble.state == "off" and
        .radios.wifi.state == "off" and
        .radios.lte.state == "off" and
        .radios.nfc.state == "off" and
        .system.always_on_display == false and
        .system.tilt_to_wake == false and
        .cpu.governor == "schedutil" and
        .cpu.max_cores == 1 and
        .cpu.screen_boost == true
    ' "$run_dir/$prefix-week-profile.json" >/dev/null ||
        fatal "Week profile is outside the qualification policy"
    [[ "$(cat "$run_dir/$prefix-active-profile.txt")" == "week" ]] ||
        fatal "active profile is not week"
    jq -e '.active_profile == "week"' \
        "$run_dir/$prefix-powerd.json" >/dev/null ||
        fatal "GetCurrentState active profile is not week"
}

assert_health_policy() {
    local prefix=$1 health
    health="$run_dir/$prefix-health.json"
    case "$scenario" in
        strict)
            jq -e '.enabled == false and .heart_rate.enabled == false and
                .steps.enabled == false and .hrv.enabled == false and
                .spo2.enabled == false and
                .heart_rate.sampling_mode == "profile" and
                .steps.sampling_mode == "profile"' "$health" >/dev/null ||
                fatal "strict health state is not all off"
            ;;
        steps)
            jq -e '.enabled == true and .steps.enabled == true and
                .heart_rate.enabled == false and
                .hrv.enabled == false and .spo2.enabled == false and
                .steps.minimum_mode == "low" and
                .steps.sampling_mode == "profile"' "$health" >/dev/null ||
                fatal "steps-only health state does not match"
            ;;
        daily|steps-10m-hr|final)
            jq -e '.enabled == true and .steps.enabled == true and
                .heart_rate.enabled == true and
                .heart_rate.sampling_mode == "ten_minute_burst" and
                .heart_rate.cadence_seconds == 600 and
                .heart_rate.minimum_mode == "low" and
                .steps.minimum_mode == "low" and
                .steps.sampling_mode == "profile" and
                .hrv.enabled == false and .spo2.enabled == false' \
                "$health" >/dev/null ||
                fatal "steps+10-minute-HR health state does not match"
            ;;
    esac
}

assert_optional_subsystems_inactive() {
    local prefix=$1
    jq -e '
        [.subsystems.states |
            to_entries[] |
            select(.key == "wifi" or .key == "bluetooth" or
                   .key == "audio" or .key == "gnss" or
                   .key == "sensors") |
            .value.state] |
        length == 5 and all(. == "inactive")
    ' "$run_dir/$prefix-powerd.json" >/dev/null ||
        fatal "strict optional subsystem state is not inactive"
}

assert_scenario_state() {
    local prefix=$1 runtime
    runtime="$run_dir/$prefix-runtime.tsv"
    case "$scenario" in
        strict)
            assert_week_profile "$prefix"
            assert_health_policy "$prefix"
            assert_optional_subsystems_inactive "$prefix"
            ;;
        daily|steps|steps-10m-hr|final)
            assert_week_profile "$prefix"
            assert_health_policy "$prefix"
            ;;
        hike)
            jq -e '
                .active_profile == "hike_balanced" and
                .workout.active == true and
                .workout.paused == false and
                .workout.workout_type == "hike" and
                .workout.profile_id == "hike_balanced" and
                (.workout.session_id | type == "string" and length > 0) and
                (.workout.lease_ids.step_count | length > 0) and
                (.workout.lease_ids.heart_rate | length > 0) and
                (.workout.lease_ids.gps | length > 0) and
                (.workout.lease_ids.barometer | length > 0)
            ' "$run_dir/$prefix-powerd.json" >/dev/null ||
                fatal "hike is not active and powerd-owned with all leases"
            ;;
        hike-integration)
            if [[ "$prefix" == "60-final" ]]; then
                jq -e --arg session "$hike_session_id" '
                    .workout.active == false and
                    .workout.status == "completed" and
                    .workout.session_id == $session and
                    .workout.recoverable == false and
                    .workout.persistence_authoritative == true and
                    ((.workout.lease_ids // {}) | length == 0)
                ' "$run_dir/$prefix-powerd.json" >/dev/null ||
                    fatal "completed hike is not persisted and lease-free"
                [[ "$(jq -r '.active_profile' \
                    "$run_dir/$prefix-powerd.json")" == \
                   "$original_profile" ]] ||
                    fatal "hike profile was not restored after stop"
            else
                jq -e '
                    .active_profile == "hike_balanced" and
                    .workout.active == true and
                    .workout.paused == false and
                    .workout.workout_type == "hike" and
                    .workout.profile_id == "hike_balanced" and
                    (.workout.session_id | type == "string" and length > 0) and
                    (.workout.lease_ids.step_count | length > 0) and
                    (.workout.lease_ids.heart_rate | length > 0) and
                    (.workout.lease_ids.gps | length > 0) and
                    (.workout.lease_ids.barometer | length > 0)
                ' "$run_dir/$prefix-powerd.json" >/dev/null ||
                    fatal "hike integration is not powerd-owned with all leases"
            fi
            ;;
        pil-offline)
            [[ "$(runtime_value "$runtime" wcnss_subsystem)" == "OFFLINE" &&
               "$(runtime_value "$runtime" modem_subsystem)" == "OFFLINE" ]] ||
                fatal "WCNSS/modem PIL states are not both OFFLINE"
            ;;
        touch-recovery)
            [[ "$(runtime_value "$runtime" touch_easy_wakeup)" == "0" ]] ||
                fatal "touch easy_wake is not disabled for the test window"
            ;;
        charger-restore)
            [[ "$(runtime_value "$runtime" input_suspend)" == "1" ]] ||
                fatal "charger input_suspend is not 1"
            ;;
        short-drain|lease-expiry|reboot|suspend-residency|usb-reconnect)
            ;;
    esac
}

health_json_for() {
    case "$1" in
        strict)
            printf '%s' '{"enabled":false,"heart_rate":{"enabled":false,"minimum_mode":"low","sampling_mode":"profile","cadence_seconds":0},"steps":{"enabled":false,"minimum_mode":"low","sampling_mode":"profile","cadence_seconds":0},"hrv":{"enabled":false,"minimum_mode":"medium","sampling_mode":"profile","cadence_seconds":0},"spo2":{"enabled":false,"minimum_mode":"low","sampling_mode":"profile","cadence_seconds":0}}'
            ;;
        steps)
            printf '%s' '{"enabled":true,"heart_rate":{"enabled":false,"minimum_mode":"low","sampling_mode":"profile","cadence_seconds":0},"steps":{"enabled":true,"minimum_mode":"low","sampling_mode":"profile","cadence_seconds":0},"hrv":{"enabled":false,"minimum_mode":"medium","sampling_mode":"profile","cadence_seconds":0},"spo2":{"enabled":false,"minimum_mode":"low","sampling_mode":"profile","cadence_seconds":0}}'
            ;;
        daily|steps-10m-hr|final)
            printf '%s' '{"enabled":true,"heart_rate":{"enabled":true,"minimum_mode":"low","sampling_mode":"ten_minute_burst","cadence_seconds":600},"steps":{"enabled":true,"minimum_mode":"low","sampling_mode":"profile","cadence_seconds":0},"hrv":{"enabled":false,"minimum_mode":"medium","sampling_mode":"profile","cadence_seconds":0},"spo2":{"enabled":false,"minimum_mode":"low","sampling_mode":"profile","cadence_seconds":0}}'
            ;;
        *) return 1 ;;
    esac
}

save_original_state() {
    original_profile="$(dbus_text GetActiveProfile)"
    original_health="$(dbus_json GetHealthSettings)"
    original_workout="$(dbus_json GetWorkoutState)"
    {
        printf 'profile=%s\n' "$original_profile"
        printf 'health=%s\n' "$original_health"
        printf 'workout=%s\n' "$original_workout"
    } >"$run_dir/20-original-policy-state.txt"
    chmod 0600 "$run_dir/20-original-policy-state.txt"
}

wait_for_subsystem_settle() {
    local deadline=$(( $(now_epoch) + transition_timeout ))
    while (( $(now_epoch) < deadline )); do
        if dbus_json GetCurrentState |
            jq -e '.subsystems.transitioning == false' >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    return 1
}

fitness_ui_pids() {
    adb_read 'for d in /proc/[0-9]*; do
        pid=${d##*/}
        [ "$pid" = "$$" ] && continue
        grep -aFq "/bolide-fitness.so" "$d/maps" 2>/dev/null ||
            continue
        printf "%s\n" "$pid"
    done' |
        awk '/^[0-9]+$/ { print }' |
        LC_ALL=C sort -n -u
}

close_fitness_ui() {
    local pid deadline observed
    hike_ui_pids="$(fitness_ui_pids)"
    [[ -n "$hike_ui_pids" ]] ||
        fatal "fitness UI is not running; launch it before the integration gate"
    printf '%s\n' "$hike_ui_pids" \
        >"$run_dir/31-hike-ui-pids.txt"
    chmod 0600 "$run_dir/31-hike-ui-pids.txt"
    while IFS= read -r pid; do
        [[ "$pid" =~ ^[0-9]+$ ]] ||
            fatal "fitness UI PID discovery returned an invalid value"
        adb_mutate "close fitness UI pid $pid" \
            "kill -TERM '$pid'"
    done <<<"$hike_ui_pids"

    deadline=$(( $(now_epoch) + transition_timeout ))
    while (( $(now_epoch) < deadline )); do
        observed="$(fitness_ui_pids)"
        [[ -z "$observed" ]] && {
            printf 'fitness_ui_closed=pass\n' \
                >"$run_dir/32-hike-ui-closed.txt"
            chmod 0600 "$run_dir/32-hike-ui-closed.txt"
            return 0
        }
        sleep 1
    done
    fatal "fitness UI did not close after exact PID termination"
}

assert_fitness_ui_closed() {
    [[ -z "$(fitness_ui_pids)" ]] ||
        fatal "fitness UI restarted during the powerd-owned hike window"
}

assert_hike_workout_state() {
    local state_file=$1 session_id=$2
    jq -e --arg session "$session_id" '
        .active == true and
        .paused == false and
        .workout_type == "hike" and
        .profile_id == "hike_balanced" and
        .session_id == $session and
        .recoverable == true and
        .persistence_authoritative == true and
        (.elapsed_seconds | type == "number") and
        (.last_heartbeat | type == "number") and
        ([.lease_ids.step_count,.lease_ids.heart_rate,
          .lease_ids.gps,.lease_ids.barometer] |
         all(type == "string" and length > 0))
    ' "$state_file" >/dev/null ||
        fatal "powerd hike state is not active, recoverable and fully leased"
}

assert_hike_sensor_leases() {
    local diagnostics_file=$1 session_id=$2
    jq -e --arg session "$session_id" '
        (.leases | type == "array") and
        ((["step_count","heart_rate","gps","barometer"] -
          ([.leases[]
            | select(
                .caller == "bolide-powerd-workout" and
                .purpose == ("workout:" + $session + ":" + .sensor) and
                (.lease_id | type == "string" and length > 0))
            | .sensor] | unique)) | length == 0)
    ' "$diagnostics_file" >/dev/null ||
        fatal "powerd lost a required hike sensor/GNSS lease"
}

touch_service_state() {
    adb_value \
        'systemctl is-active bolide-subsystem@touch.service 2>/dev/null || true'
}

wait_for_touch_service() {
    local expected=$1 deadline=$(( $(now_epoch) + transition_timeout )) state
    while (( $(now_epoch) < deadline )); do
        state="$(touch_service_state)"
        [[ "$state" == "$expected" ]] && return 0
        sleep 1
    done
    return 1
}

touch_verify_value() {
    local expected=$1 fields actual gesture sleep
    fields="$(touch_discovery)"
    IFS=$'\t' read -r _ _ _ _ actual gesture sleep <<<"$fields"
    [[ "$gesture" == "0x01" ]] ||
        fatal "touch gesture is not canonical 0x01"
    [[ "$sleep" == "on" ]] ||
        fatal "touch device is not awake while display is ON"
    [[ "$actual" == "$expected" ]] ||
        fatal "touch easy_wakeup_enable readback expected $expected, got $actual"
}

touch_bundle_transition() {
    local action=$1 expected_service expected_value
    display_verified_on ||
        fatal "touch mutation requires verified display ON"
    case "$action" in
        start)
            expected_service=active
            expected_value=1
            ;;
        stop)
            expected_service=inactive
            expected_value=0
            ;;
        *)
            fatal "unknown touch bundle transition: $action"
            ;;
    esac
    adb_mutate "systemctl $action bolide-subsystem@touch.service" \
        "systemctl $action bolide-subsystem@touch.service" ||
        fatal "touch bundle $action failed"
    wait_for_touch_service "$expected_service" ||
        fatal "touch service did not become $expected_service"
    display_verified_on ||
        fatal "display changed from ON during touch bundle $action"
    touch_verify_value "$expected_value"
}

test_integrated_display_lease() {
    local state
    powerd_display_contract ||
        fatal "integrated touch qualification requires the complete powerd display contract"
    state="$(display_state_json)" ||
        fatal "cannot read touch qualification baseline"
    original_touch_blank_policy="$(jq -er '
        select(.state_status == "applied" and .display_on == true and .leases == [])
        | .blank_policy | select(. == "profile" or . == "inhibit")
    ' <<<"$state")" ||
        fatal "display input lease requires idle, verified display ON"
    restore_needed_touch=1
    record_action "DISPLAY-LEASE" "acquire"
    acquire_display_input_lease ||
        fatal "powerd display input lease acquisition failed"
    wait_for_touch_service active ||
        fatal "display input lease did not activate touch bundle"
    display_verified_on ||
        fatal "display input lease lost display ON"
    touch_verify_value 1
    collect_touch_evidence 31-touch-input-lease-active
    jq -e --arg id "$display_lease_id" --arg purpose "$display_lease_purpose" '
        .leases | type == "array" and any(.[]; .lease_id == $id and .purpose == $purpose)
    ' "$run_dir/31-touch-input-lease-active-touch-display-state.json" >/dev/null ||
        fatal "active display input lease was not observed on the watch"
    record_action "DISPLAY-LEASE" "await-expiry"
    wait_for_display_input_lease_expiry ||
        fatal "powerd display input lease expiry failed"
    if [[ "$original_touch_service_state" == "inactive" ]]; then
        wait_for_touch_service inactive ||
            fatal "display input lease expiry did not stop touch demand"
        touch_verify_value 0
    fi
    collect_touch_evidence 32-touch-input-lease-expired
}

apply_touch_recovery() {
    local fields gesture sleep
    fields="$(touch_discovery)"
    IFS=$'\t' read -r _ _ _ _ original_easy_wakeup gesture sleep <<<"$fields"
    [[ "$gesture" == "0x01" && "$sleep" == "on" ]] ||
        fatal "touch device is not canonical and awake"
    original_touch_service_state="$(touch_service_state)"
    case "$original_touch_service_state:$original_easy_wakeup" in
        active:1|inactive:0) ;;
        *)
            fatal "touch service and easy_wakeup_enable state disagree"
            ;;
    esac
    record_restore_value touch_service "$original_touch_service_state"
    record_restore_value touch_easy_wakeup "$original_easy_wakeup"
    powerd_display_contract || true
    collect_touch_evidence 30-touch-original
    display_verified_on ||
        fatal "touch mutation requires display ON"
    test_integrated_display_lease
    if [[ "$original_touch_service_state" == "inactive" ]]; then
        touch_bundle_transition start
        collect_touch_evidence 33-touch-bundle-started
    else
        touch_verify_value 1
    fi
    touch_bundle_transition stop
    collect_touch_evidence 34-touch-bundle-stopped
}

suspend_charger_input() {
    original_input_suspend="$(adb_value \
        'cat /sys/class/power_supply/battery/input_suspend')"
    [[ "$original_input_suspend" =~ ^[01]$ ]] ||
        fatal "charger input_suspend is invalid"
    record_restore_value input_suspend "$original_input_suspend"
    restore_needed_input=1
    adb_mutate "set charger input_suspend=1" \
        "printf '1\\n' > /sys/class/power_supply/battery/input_suspend" ||
        fatal "charger input_suspend write failed"
    [[ "$(adb_value \
        'cat /sys/class/power_supply/battery/input_suspend')" == "1" ]] ||
        fatal "charger input_suspend did not reach 1"
}

apply_scenario() {
    local value retention_days applied_retention
    case "$scenario" in
        strict|daily|steps|steps-10m-hr|final)
            retention_days="$(jq -er '
                .retention_days | select(type == "number" and
                    . >= 1 and . <= 365 and . == floor)
            ' <<<"$original_health")" ||
                fatal "original health retention is not a valid number of days"
            value="$(health_json_for "$scenario" |
                jq -ce --argjson days "$retention_days" '.retention_days = $days')" ||
                fatal "cannot prepare a retention-preserving health policy"
            restore_needed_profile=1
            set_profile week ||
                fatal "SetActiveProfile failed"
            restore_needed_health=1
            set_health "$value" ||
                fatal "SetHealthSettings failed"
            applied_retention="$(dbus_json GetHealthSettings | jq -er '.retention_days')" ||
                fatal "cannot verify retained health retention policy"
            [[ "$applied_retention" == "$retention_days" ]] ||
                fatal "health retention changed during qualification"
            wait_for_subsystem_settle ||
                fatal "powerd subsystem transition did not settle"
            ;;
        hike)
            if jq -e '.active == true' <<<"$original_workout" >/dev/null; then
                jq -e '.workout_type == "hike" and .paused == false' \
                    <<<"$original_workout" >/dev/null ||
                    fatal "an unrelated active workout blocks hike qualification"
            else
                restore_needed_workout=1
                dbus_bool StartWorkout "string:hike" ||
                    fatal "StartWorkout(hike) failed"
            fi
            wait_for_subsystem_settle ||
                fatal "hike transition did not settle"
            ;;
        hike-integration)
            jq -e '.active == false' <<<"$original_workout" \
                >/dev/null ||
                fatal "hike integration requires an initially idle workout"
            restore_needed_workout=1
            dbus_bool StartWorkout "string:hike" ||
                fatal "StartWorkout(hike) failed"
            wait_for_subsystem_settle ||
                fatal "hike integration transition did not settle"
            ;;
        lease-expiry)
            restore_needed_lease=1
            active_lease_id="$(dbus_string AcquireSensorLease \
                "string:step_count" "int32:5000" \
                "string:$sensor_lease_purpose" "int32:5000")"
            [[ -n "$active_lease_id" ]] ||
                fatal "sensor lease was not acquired"
            record_restore_value temporary_lease_id "$active_lease_id"
            dbus_json GetSensorDiagnostics \
                >"$run_dir/31-active-lease-state.json"
            jq -e --arg id "$active_lease_id" '
                (.leases | type == "array") and
                any(.leases[]; .lease_id == $id and
                    .sensor == "step_count")
            ' "$run_dir/31-active-lease-state.json" >/dev/null ||
                fatal "returned lease was not registered as an active step lease"
            sleep 8
            dbus_json GetSensorDiagnostics \
                >"$run_dir/31-expired-lease-state.json"
            jq -e --arg id "$active_lease_id" '
                (.leases | type == "array") and
                (.pending_sensor_states | type == "array") and
                (.leases | all(.lease_id? | type == "string")) and
                (.pending_sensor_states | all(type == "string")) and
                all(.leases[]; .lease_id != $id) and
                all(.pending_sensor_states[]; . != "step_count")
            ' "$run_dir/31-expired-lease-state.json" >/dev/null ||
                fatal "sensor lease or pending state survived expiry"
            active_lease_id=""
            restore_needed_lease=0
            ;;
        pil-offline)
            original_wifi_state="$(adb_value \
                'systemctl is-active bolide-subsystem@wifi.service 2>/dev/null || true')"
            original_audio_state="$(adb_value \
                'systemctl is-active bolide-subsystem@audio.service 2>/dev/null || true')"
            record_restore_value wifi_service "$original_wifi_state"
            record_restore_value audio_service "$original_audio_state"
            restore_needed_pil=1
            adb_mutate "start Wi-Fi dependency bundle" \
                'systemctl start bolide-subsystem@wifi.service' ||
                fatal "Wi-Fi start failed"
            adb_mutate "start audio dependency bundle" \
                'systemctl start bolide-subsystem@audio.service' ||
                fatal "audio start failed"
            wait_for_subsystem_settle ||
                fatal "PIL start did not settle"
            sleep 2
            adb_mutate "stop Wi-Fi dependency bundle" \
                'systemctl stop bolide-subsystem@wifi.service' ||
                fatal "Wi-Fi stop failed"
            adb_mutate "stop audio dependency bundle" \
                'systemctl stop bolide-subsystem@audio.service' ||
                fatal "audio stop failed"
            ;;
        touch-recovery)
            apply_touch_recovery
            ;;
        charger-restore)
            suspend_charger_input
            ;;
        suspend-residency|usb-reconnect|reboot)
            ;;
    esac
}

restore_touch_bundle() {
    local rc=0 fields actual gesture sleep state display
    if ((display_contract_available)); then
        if ((display_lease_pending)); then
            wait_for_display_input_lease_expiry || return 1
        fi
        display="$(display_state_json)" &&
            jq -e '.leases == []' <<<"$display" >/dev/null || return 1
        state="$(touch_service_state 2>/dev/null || true)"
        if [[ "$original_touch_service_state" == "active" &&
              "$state" != "active" ]]; then
            if display_verified_on; then
                timeout "$transition_timeout" "$adb_bin" -s "$serial" shell \
                    systemctl start bolide-subsystem@touch.service \
                    >/dev/null || rc=1
                wait_for_touch_service active || rc=1
            else
                rc=1
            fi
        elif [[ "$original_touch_service_state" == "inactive" &&
                "$state" != "inactive" ]]; then
            if display_verified_on; then
                timeout "$transition_timeout" "$adb_bin" -s "$serial" shell \
                    systemctl stop bolide-subsystem@touch.service \
                    >/dev/null || rc=1
                wait_for_touch_service inactive || rc=1
            else
                rc=1
            fi
        fi
        fields="$(touch_discovery 2>/dev/null || true)"
        if [[ -n "$fields" ]]; then
            IFS=$'\t' read -r _ _ _ _ actual gesture sleep <<<"$fields"
        else
            actual=""
            gesture=""
            sleep=""
        fi
        [[ "$actual" == "$original_easy_wakeup" &&
           "$gesture" == "0x01" &&
           "$sleep" == "on" ]] || rc=1
        state="$(touch_service_state 2>/dev/null || true)"
        [[ "$state" == "$original_touch_service_state" ]] || rc=1
        record_action "RESTORE" \
            "touch-after-input-lease-expiry=$original_touch_service_state"
        return "$rc"
    fi
    record_action "RESTORE" "touch-contract-unavailable"
    return 1
}

wait_for_sensor_lease_expiry() {
    local deadline=$(( $(now_epoch) + transition_timeout )) diagnostics
    while (( $(now_epoch) <= deadline )); do
        if diagnostics="$(dbus_json GetSensorDiagnostics)" &&
           jq -e --arg id "$active_lease_id" --arg purpose "$sensor_lease_purpose" '
               (.leases | type == "array") and
               (.pending_sensor_states | type == "array") and
               all(.leases[]; .lease_id != $id and
                   (.sensor != "step_count" or .purpose != $purpose)) and
               all(.pending_sensor_states[]; . != "step_count")
           ' <<<"$diagnostics" >/dev/null; then
            return 0
        fi
        sleep 1
    done
    record_action "RESTORE" "sensor-lease-expiry-unverified"
    return 1
}

restore_mutations() {
    local rc=0
    ((restoration_done == 0)) || return 0
    ((execute)) || return 0
    record_action "RESTORE" "begin"
    if ((restore_needed_lease)); then
        wait_for_sensor_lease_expiry || rc=1
    fi
    if ((restore_needed_input)); then
        timeout "$transition_timeout" "$adb_bin" -s "$serial" shell sh -c \
            "printf '%s\\n' '$original_input_suspend' > /sys/class/power_supply/battery/input_suspend" \
            >/dev/null || rc=1
    fi
    if ((restore_needed_touch)); then
        restore_touch_bundle || rc=1
    fi
    if ((restore_needed_pil)); then
        if [[ "$original_wifi_state" == "active" ]]; then
            timeout "$transition_timeout" "$adb_bin" -s "$serial" shell \
                systemctl start bolide-subsystem@wifi.service >/dev/null ||
                rc=1
        else
            timeout "$transition_timeout" "$adb_bin" -s "$serial" shell \
                systemctl stop bolide-subsystem@wifi.service >/dev/null ||
                rc=1
        fi
        if [[ "$original_audio_state" == "active" ]]; then
            timeout "$transition_timeout" "$adb_bin" -s "$serial" shell \
                systemctl start bolide-subsystem@audio.service >/dev/null ||
                rc=1
        else
            timeout "$transition_timeout" "$adb_bin" -s "$serial" shell \
                systemctl stop bolide-subsystem@audio.service >/dev/null ||
                rc=1
        fi
    fi
    if ((restore_needed_workout)); then
        dbus_bool StopWorkout || rc=1
    fi
    if ((restore_needed_health)); then
        set_health "$original_health" || rc=1
    fi
    if ((restore_needed_profile)); then
        set_profile "$original_profile" || rc=1
    fi
    record_action "RESTORE" "$([[ $rc -eq 0 ]] &&
        printf complete || printf failed)"
    if ((rc == 0)); then
        restoration_done=1
    fi
    return "$rc"
}

on_exit() {
    local status=$?
    trap - EXIT INT TERM
    if ((execute)); then
        if ((restoration_done == 0)) && ! restore_mutations; then
            status=1
            printf 'Restoration did not complete; use independent recovery.\n' \
                >"$run_dir/RECOVERY_REQUIRED"
            chmod 0600 "$run_dir/RECOVERY_REQUIRED"
        elif ! (verify_restoration); then
            status=1
            printf 'Restoration readback failed; use independent recovery.\n' \
                >"$run_dir/RECOVERY_REQUIRED"
            chmod 0600 "$run_dir/RECOVERY_REQUIRED"
        fi
    fi
    exit "$status"
}
trap on_exit EXIT INT TERM

verify_restoration() {
    local restored_profile restored_health touch_fields actual gesture sleep
    ((execute)) || return 0
    if ((restore_needed_profile)); then
        restored_profile="$(dbus_text GetActiveProfile)"
        [[ "$restored_profile" == "$original_profile" ]] ||
            fatal "active profile was not restored"
    fi
    if ((restore_needed_health)); then
        restored_health="$(dbus_json GetHealthSettings)"
        [[ "$(jq -S . <<<"$restored_health")" == \
           "$(jq -S . <<<"$original_health")" ]] ||
            fatal "health policy was not restored"
    fi
    if ((restore_needed_input)); then
        [[ "$(adb_value \
            'cat /sys/class/power_supply/battery/input_suspend')" == \
           "$original_input_suspend" ]] ||
            fatal "input_suspend was not restored"
    fi
    if ((restore_needed_touch)); then
        touch_fields="$(touch_discovery)"
        IFS=$'\t' read -r _ _ _ _ actual gesture sleep <<<"$touch_fields"
        [[ "$actual" == "$original_easy_wakeup" &&
           "$gesture" == "0x01" && "$sleep" == "on" ]] ||
            fatal "easy_wakeup_enable was not restored"
        [[ "$(touch_service_state)" == "$original_touch_service_state" ]] ||
            fatal "touch service state was not restored"
    fi
    if ((restore_needed_pil)); then
        [[ "$(adb_value \
            'systemctl is-active bolide-subsystem@wifi.service 2>/dev/null || true')" == \
           "$original_wifi_state" ]] ||
            fatal "Wi-Fi bundle state was not restored"
        [[ "$(adb_value \
            'systemctl is-active bolide-subsystem@audio.service 2>/dev/null || true')" == \
           "$original_audio_state" ]] ||
            fatal "audio bundle state was not restored"
    fi
    if ((restore_needed_workout)); then
        dbus_json GetWorkoutState |
            jq -e '.active == false' >/dev/null ||
            fatal "temporary workout was not stopped"
    fi
}

wait_for_subsystem_offline() {
    local name=$1 expected=$2 deadline=$(( $(now_epoch) + transition_timeout ))
    while (( $(now_epoch) < deadline )); do
        [[ "$(subsystem_state "$name" 2>/dev/null || true)" == "$expected" ]] &&
            return 0
        sleep 1
    done
    return 1
}

run_pil_offline_cycle() {
    apply_scenario
    wait_for_subsystem_offline wcnss OFFLINE ||
        fatal "WCNSS did not reach OFFLINE"
    wait_for_subsystem_offline modem OFFLINE ||
        fatal "modem/ADSP did not reach OFFLINE"
}

observe_hike_integration() {
    local deadline now remaining interval start_elapsed last_elapsed \
        start_heartbeat final_elapsed final_heartbeat state_file \
        diagnostics_file state
    hike_session_id="$(jq -r '.session_id' \
        "$run_dir/30-applied-workout.json")"
    [[ -n "$hike_session_id" &&
       "$hike_session_id" != "null" ]] ||
        fatal "hike integration session ID is missing"
    assert_hike_workout_state \
        "$run_dir/30-applied-workout.json" "$hike_session_id"
    start_elapsed="$(jq -r '.elapsed_seconds' \
        "$run_dir/30-applied-workout.json")"
    start_heartbeat="$(jq -r '.last_heartbeat' \
        "$run_dir/30-applied-workout.json")"
    last_elapsed="$start_elapsed"
    state_file="$run_dir/33-hike-observed-workout.json"
    diagnostics_file="$run_dir/33-hike-observed-sensors.json"
    printf 'epoch_unix\telapsed_seconds\tlast_heartbeat\tsensor_leases\n' \
        >"$run_dir/33-hike-observation.tsv"
    deadline=$(( $(now_epoch) + duration_seconds ))
    while (( $(now_epoch) < deadline )); do
        now="$(now_epoch)"
        remaining=$((deadline - now))
        interval=15
        ((remaining < interval)) && interval=$remaining
        ((interval > 0)) || break
        sleep "$interval"
        dbus_json GetWorkoutState >"$state_file"
        dbus_json GetSensorDiagnostics >"$diagnostics_file"
        assert_fitness_ui_closed
        assert_hike_workout_state "$state_file" "$hike_session_id"
        assert_hike_sensor_leases \
            "$diagnostics_file" "$hike_session_id"
        final_elapsed="$(jq -r '.elapsed_seconds' "$state_file")"
        final_heartbeat="$(jq -r '.last_heartbeat' "$state_file")"
        awk -v prior="$last_elapsed" -v current="$final_elapsed" \
            'BEGIN { exit !(current >= prior) }' ||
            fatal "hike elapsed time regressed with the UI closed"
        last_elapsed="$final_elapsed"
        printf '%s\t%s\t%s\t%s\n' \
            "$(now_epoch)" "$final_elapsed" "$final_heartbeat" \
            "$(jq -c '.leases' "$diagnostics_file")" \
            >>"$run_dir/33-hike-observation.tsv"
    done
    [[ -s "$state_file" ]] ||
        fatal "hike integration observed no post-close state"
    awk -v start="$start_elapsed" -v end="$final_elapsed" \
        'BEGIN { exit !(end > start) }' ||
        fatal "hike elapsed time did not advance after UI close"
    awk -v start="$start_heartbeat" -v end="$final_heartbeat" \
        'BEGIN { exit !(end > start) }' ||
        fatal "powerd hike heartbeat did not advance after UI close"
    chmod 0600 "$run_dir/33-hike-"*
}

wait_for_hike_release() {
    local initial_state=$1 deadline diagnostics
    deadline=$(( $(now_epoch) + transition_timeout ))
    while (( $(now_epoch) < deadline )); do
        diagnostics="$run_dir/34-hike-released-sensors.json"
        dbus_json GetSensorDiagnostics >"$diagnostics"
        if jq -e --slurpfile initial "$initial_state" \
            --arg session "$hike_session_id" '
            ($initial[0].lease_ids | [to_entries[].value]) as $ids |
            ((.leases // []) | map(.lease_id)) as $lease_ids |
            ((.subsystems.intended // {} | keys) +
             (.subsystems.applied // {} | keys)) as $owners |
            (($ids - $lease_ids) | length == ($ids | length)) and
            (([$ids[] | "sensor-lease:" + .] - $owners) |
             length == ($ids | length)) and
            all((.leases // [])[];
                .caller != "bolide-powerd-workout" and
                ((.purpose // "") |
                 contains("workout:" + $session + ":") |
                 not)) and
            (.pending_sensor_states // [] | length == 0) and
            ((.subsystems.states.gnss.state // "inactive") != "active")
        ' "$diagnostics" >/dev/null; then
            chmod 0600 "$diagnostics"
            return 0
        fi
        sleep 1
    done
    fatal "hike sensor/GNSS leases did not release after stop"
}

stop_and_verify_hike_integration() {
    local deadline state readback recent status start_timestamp_ms
    state="$run_dir/35-hike-stopped-workout.json"
    readback="$run_dir/36-hike-readback.json"
    recent="$run_dir/36-hike-recent-workouts.json"
    if ! dbus_bool StopWorkout; then
        :
    fi
    deadline=$(( $(now_epoch) + transition_timeout ))
    while (( $(now_epoch) < deadline )); do
        dbus_json GetWorkoutState >"$state"
        if jq -e --arg session "$hike_session_id" '
            .active == false and
            .status == "completed" and
            .session_id == $session and
            .recoverable == false and
            .persistence_authoritative == true and
            ((.lease_ids // {}) | length == 0)
        ' "$state" >/dev/null; then
            restore_needed_workout=0
            break
        fi
        status="$(jq -r '.status // ""' "$state")"
        if [[ "$status" != "stopping" ]] && dbus_bool StopWorkout; then
            :
        fi
        sleep 1
    done
    jq -e --arg session "$hike_session_id" '
        .active == false and
        .status == "completed" and
        .session_id == $session and
        .recoverable == false and
        .persistence_authoritative == true and
        ((.lease_ids // {}) | length == 0)
    ' "$state" >/dev/null ||
        fatal "powerd hike did not persist a completed stop state"

    wait_for_hike_release \
        "$run_dir/30-applied-workout.json"
    dbus_json GetWorkout "string:$hike_session_id" >"$readback"
    dbus_json GetRecentWorkouts "int32:500" >"$recent"
    start_timestamp_ms="$(jq -r '.start_timestamp_ms' \
        "$run_dir/30-applied-workout.json")"
    [[ "$start_timestamp_ms" =~ ^[0-9]+$ ]] ||
        fatal "hike start timestamp is invalid"
    jq -e --arg session "$hike_session_id" '
        .found == true and
        .workout.session_id == $session and
        (.workout.session_id | startswith("workout-")) and
        .workout.source == "powerd" and
        .workout.status == "completed" and
        .workout.active == false and
        .workout.recoverable == false and
        .workout.persistence_authoritative == true and
        .workout.workout_type == "hike" and
        .workout.profile_id == "hike_balanced" and
        (.workout.sensor_backend | type == "string" and length > 0) and
        ((.workout.sensor_backend | ascii_downcase) |
         test("simulat|synthet|unknown|none") | not) and
        (.workout.start_timestamp_ms | type == "number") and
        (.workout.end_timestamp_ms | type == "number") and
        (.workout.elapsed_ms | type == "number") and
        (.workout.sampling_policy | type == "object") and
        (.workout.sampling_policy.step_interval_ms | type == "number") and
        .workout.sampling_policy.heart_rate_required == true and
        .workout.sampling_policy.gps_required == true and
        .workout.sampling_policy.barometer_required == true and
        (.workout.metrics | type == "object") and
        (.workout.faults | type == "object") and
        ((.workout.lease_ids // {}) | length == 0) and
        (.samples | type == "object") and
        (.samples.heart_rate | type == "array") and
        (.samples.steps | type == "array") and
        (.samples.raw | type == "array") and
        all(
          (.samples.heart_rate // [])[]?;
          (.ts | type == "number") and
          (.value | type == "number") and
          (.quality | type == "number") and
          (.source_ts | type == "number" and . > 0) and
          (.source | type == "string" and length > 0) and
          ((.source | ascii_downcase) | test("simulat|synthet") | not)
        ) and
        all(
          (.samples.steps // [])[]?;
          (.ts | type == "number") and
          (.value | type == "number") and
          (.quality | type == "number") and
          (.source_ts | type == "number" and . > 0) and
          (.source | type == "string" and length > 0) and
          ((.source | ascii_downcase) | test("simulat|synthet") | not)
        ) and
        all(
          (.samples.raw // [])[]?;
          (.ts | type == "number") and
          (.value | type == "number") and
          (.quality | type == "number") and
          (.source_ts | type == "number" and . > 0) and
          (.source | type == "string" and length > 0) and
          ((.source | ascii_downcase) | test("simulat|synthet") | not)
        ) and
        (([.samples.heart_rate[]?.source_ts] | length) ==
         ([.samples.heart_rate[]?.source_ts] | unique | length)) and
        (([.samples.steps[]?.source_ts] | length) ==
         ([.samples.steps[]?.source_ts] | unique | length)) and
        (([.samples.raw[]?.source_ts] | length) ==
         ([.samples.raw[]?.source_ts] | unique | length)) and
        (.truncated == false) and
        (.max_results | type == "number" and . > 0) and
        (((.samples.heart_rate // []) | length) +
         ((.samples.steps // []) | length) +
         ((.samples.raw // []) | length) > 0)
    ' "$readback" >/dev/null ||
        fatal "persisted hike schema/session/sample readback is invalid, duplicate or synthetic"
    jq -e --arg session "$hike_session_id" \
        --argjson start "$start_timestamp_ms" '
        type == "array" and
        ([.[] | select(.session_id == $session)] | length == 1) and
        ([.[] | select(.session_id == $session)] | .[0].source == "powerd") and
        ([.[] | select(.session_id == $session)] |
         .[0].start_timestamp_ms == $start)
    ' "$recent" >/dev/null ||
        fatal "persisted hike session is missing or duplicated in recent history"
    jq -e --argjson start "$start_timestamp_ms" '
        .workout.start_timestamp_ms == $start
    ' "$readback" >/dev/null ||
        fatal "persisted hike readback does not match the started session"
    assert_fitness_ui_closed
    printf 'hike_persisted_readback=pass\n' \
        >"$run_dir/37-hike-readback.txt"
    chmod 0600 "$state" "$readback" "$recent" \
        "$run_dir/37-hike-readback.txt"
}

run_hike_integration() {
    close_fitness_ui
    observe_hike_integration
    stop_and_verify_hike_integration
}

run_usb_reconnects() {
    local i cycle_start disconnected_at deadline state uptime prior_uptime \
        current_boot poll_output
    : >"$run_dir/41-usb-reconnects.tsv"
    printf 'cycle\tdisconnect_seconds\treconnect_seconds\tuptime_after\tboot_id\n' \
        >>"$run_dir/41-usb-reconnects.tsv"
    prior_uptime="$(adb_value 'cut -d" " -f1 /proc/uptime')"
    prior_uptime="${prior_uptime%.*}"
    current_boot="$(adb_value 'cat /proc/sys/kernel/random/boot_id')"
    for ((i=1; i<=usb_cycles; i++)); do
        printf 'Cycle %d/%d: physically disconnect, then reconnect the cable.\n' \
            "$i" "$usb_cycles"
        export BELUGA_RUNTIME_STAGE=usb-loop
        cycle_start="$(now_epoch)"
        deadline=$(( $(now_epoch) + disconnect_timeout ))
        state=device
        while (( $(now_epoch) < deadline )); do
            poll_output="$(timeout "$node_timeout" "$adb_bin" devices -l \
                2>/dev/null)" ||
                fatal "USB cycle $i ADB transport poll failed"
            state="$(awk -v serial="$serial" \
                'NR > 1 && $1 == serial { print $2; exit }' <<<"$poll_output")"
            if [[ -z "$state" ]]; then
                break
            fi
            [[ "$state" == "device" ]] ||
                fatal "USB cycle $i target entered unexpected state '$state'"
            sleep 1
        done
        [[ -z "$state" ]] ||
            fatal "USB cycle $i did not observe a disconnect"
        disconnected_at="$(now_epoch)"
        deadline=$(( $(now_epoch) + reconnect_timeout ))
        state=""
        while (( $(now_epoch) < deadline )); do
            poll_output="$(timeout "$node_timeout" "$adb_bin" devices -l \
                2>/dev/null)" ||
                fatal "USB cycle $i ADB reconnect poll failed"
            state="$(awk -v serial="$serial" \
                'NR > 1 && $1 == serial { print $2; exit }' <<<"$poll_output")"
            [[ -z "$state" || "$state" == "device" ]] ||
                fatal "USB cycle $i target entered unexpected state '$state'"
            [[ "$state" == "device" ]] && break
            sleep 1
        done
        [[ "$state" == "device" ]] ||
            fatal "USB cycle $i did not recover exact ADB serial within ${reconnect_timeout}s"
        preflight_target
        uptime="$(adb_value 'cut -d" " -f1 /proc/uptime')"
        uptime="${uptime%.*}"
        [[ "$(adb_value 'cat /proc/sys/kernel/random/boot_id')" == \
           "$current_boot" ]] ||
            fatal "USB cycle $i rebooted the watch"
        ((uptime >= prior_uptime)) ||
            fatal "USB cycle $i reduced uptime"
        prior_uptime=$uptime
        printf '%s\t%s\t%s\t%s\t%s\n' "$i" \
            "$((disconnected_at - cycle_start))" \
            "$(( $(now_epoch) - disconnected_at ))" \
            "$uptime" "$current_boot" \
            >>"$run_dir/41-usb-reconnects.tsv"
    done
    unset BELUGA_RUNTIME_STAGE
    chmod 0600 "$run_dir/41-usb-reconnects.tsv"
    if ((usb_cycles != required_usb_cycles)); then
        printf 'PARTIAL: completed %s cycles; qualification requires exactly %s.\n' \
            "$usb_cycles" "$required_usb_cycles" >"$run_dir/PARTIAL"
    fi
}

run_two_reboots() {
    local index pre_profile pre_health pre_steps pre_boot post_steps \
        post_boot deadline
    pre_profile="$(dbus_text GetActiveProfile)"
    pre_health="$(dbus_json GetHealthSettings)"
    pre_steps="$(jq -r '.health.last_step_counter // -1' \
        "$run_dir/30-applied-powerd.json")"
    ((pre_steps >= 0)) ||
        fatal "reboot test requires a valid hardware step baseline"
    : >"$run_dir/42-reboots.tsv"
    printf 'cycle\tboot_before\tboot_after\tsteps_before\tsteps_after\n' \
        >>"$run_dir/42-reboots.tsv"
    for index in 1 2; do
        pre_boot="$(adb_value \
            'cat /proc/sys/kernel/random/boot_id')"
        record_action "MUTATION" "systemctl reboot ($index/2)"
        timeout "$transition_timeout" "$adb_bin" -s "$serial" shell \
            sh -c 'systemctl reboot' >/dev/null ||
            fatal "reboot $index command failed"
        deadline=$(( $(now_epoch) + reconnect_timeout ))
        post_boot="$pre_boot"
        while (( $(now_epoch) < deadline )); do
            sleep 2
            post_boot="$(adb_value \
                'cat /proc/sys/kernel/random/boot_id' 2>/dev/null || true)"
            [[ -n "$post_boot" && "$post_boot" != "$pre_boot" ]] && break
        done
        [[ "$post_boot" != "$pre_boot" ]] ||
            fatal "reboot $index did not complete within ${reconnect_timeout}s"
        wait_for_exact_adb
        collect_state "40-reboot-$index"
        post_steps="$(jq -r '.health.last_step_counter // -1' \
            "$run_dir/40-reboot-$index-powerd.json")"
        ((post_steps >= pre_steps)) ||
            fatal "step counter regressed across reboot $index"
        [[ "$(cat "$run_dir/40-reboot-$index-active-profile.txt")" == \
           "$pre_profile" ]] ||
            fatal "profile changed across reboot $index"
        [[ "$(jq -S . "$run_dir/40-reboot-$index-health.json")" == \
           "$(jq -S . <<<"$pre_health")" ]] ||
            fatal "health policy changed across reboot $index"
        if jq -e '.active == true' <<<"$original_workout" >/dev/null; then
            [[ "$(jq -r '.session_id' \
                "$run_dir/40-reboot-$index-workout.json")" == \
               "$(jq -r '.session_id' <<<"$original_workout")" ]] ||
                fatal "active workout identity changed across reboot $index"
        fi
        printf '%s\t%s\t%s\t%s\t%s\n' "$index" "$pre_boot" "$post_boot" \
            "$pre_steps" "$post_steps" >>"$run_dir/42-reboots.tsv"
        pre_steps=$post_steps
    done
    chmod 0600 "$run_dir/42-reboots.tsv"
}

counter_deltas() {
    local start=$1 end=$2 output=$3
    awk -F '\t' '
        NR == FNR { start[$1]=$2; next }
        ($1 in start) &&
        $2 ~ /^-?[0-9]+([.][0-9]+)?$/ &&
        start[$1] ~ /^-?[0-9]+([.][0-9]+)?$/ {
            printf "%s\t%.9f\t%.9f\t%.9f\n",
                $1, start[$1], $2, $2-start[$1]
        }
    ' "$start" "$end" >"$output"
    chmod 0600 "$output"
}

collect_hr_samples() {
    local start=$1 end=$2 output=$3 from to chunk existing combined
    existing="$run_dir/.hr-existing.json"
    chunk="$run_dir/.hr-chunk.json"
    combined="$run_dir/.hr-combined.json"
    printf '[]\n' >"$existing"
    from=$start
    while ((from < end)); do
        to=$((from + 86400000))
        ((to < end)) || to=$end
        dbus_json GetHealthData "string:hr" \
            "int64:$from" "int64:$to" >"$chunk"
        jq -e 'type == "array"' "$chunk" >/dev/null ||
            fatal "HR sample chunk is not an array"
        jq -s 'add' "$existing" "$chunk" >"$combined"
        mv "$combined" "$existing"
        from=$((to + 1))
    done
    mv "$existing" "$output"
    rm -f "$chunk" 2>/dev/null || true
    chmod 0600 "$output"
}

collect_battery_history() {
    dbus_json GetBatteryHistory "int32:2" \
        >"$run_dir/60-battery-history.json"
    jq -e '
        type == "array" and
        all(.[]; (.timestamp | type == "number" and . > 0 and . == floor) and
                 (.level | type == "number" and . >= 0 and . <= 100 and . == floor) and
                 (.charging | type == "boolean") and
                 (.charger_connected | type == "boolean") and
                 ((.screen_on? // false) | type == "boolean") and
                 ((.workout_active? // false) | type == "boolean"))
    ' "$run_dir/60-battery-history.json" >/dev/null ||
        fatal "battery history response is malformed"
    chmod 0600 "$run_dir/60-battery-history.json"
}

validate_manual_result() {
    local key phase=${1:-complete}
    case "$scenario" in
        touch-recovery|hike|short-drain|final)
            [[ -n "$manual_result" && -f "$manual_result" ]] ||
                fatal "$scenario requires --manual-result"
            ;;
        strict|daily|steps|steps-10m-hr|suspend-residency)
            ((wake_review_required)) || return 0
            [[ -n "$manual_result" && -f "$manual_result" ]] ||
                fatal "$scenario has unclassified repeating wakes; --manual-result is required"
            ;;
        *)
            return 0
            ;;
    esac
    for key in candidate_id serial; do
        grep -Eq "^${key}=" "$manual_result" ||
            fatal "manual result is missing $key"
    done
    [[ "$(sed -n 's/^serial=//p' "$manual_result" | head -n1)" == \
       "$serial" ]] || fatal "manual result serial mismatch"
    [[ "$(sed -n 's/^candidate_id=//p' "$manual_result" | head -n1)" == \
       "$candidate_id" ]] || fatal "manual result candidate mismatch"
    case "$scenario" in
        touch-recovery)
            for key in button_wake alarm_wake touch_recovery; do
                [[ "$(sed -n "s/^${key}=//p" "$manual_result" |
                    head -n1)" == "pass" ]] ||
                    fatal "touch recovery result $key is not pass"
            done
            ;;
        hike)
            for key in fitness_ui_closed recording_continued; do
                [[ "$(sed -n "s/^${key}=//p" "$manual_result" |
                    head -n1)" == "pass" ]] ||
                    fatal "hike result $key is not pass"
            done
            ;;
        short-drain)
            local expected_interval_count
            for key in ui_visible shell_visible_accepted \
                fitness_visible_accepted charging_control \
                charger_disconnected connection_mode \
                wake_on_seconds interaction_seconds \
                interval_seconds workload_duration_seconds \
                adb_polling_status timer_behavior timer_notes; do
                grep -Eq "^${key}=" "$manual_result" ||
                    fatal "short-drain manual result is missing $key"
            done
            if ((start_detached)); then
                for key in start_battery_percent start_unix_ms; do
                    grep -Eq "^${key}=" "$manual_result" ||
                        fatal "already-detached short-drain is missing $key"
                done
                local manual_start_battery manual_start_ms now_ms
                manual_start_battery="$(
                    sed -n 's/^start_battery_percent=//p' "$manual_result" |
                        head -n1
                )"
                manual_start_ms="$(
                    sed -n 's/^start_unix_ms=//p' "$manual_result" |
                        head -n1
                )"
                now_ms=$(( $(date +%s) * 1000 ))
                [[ "$manual_start_battery" =~ ^[0-9]+$ &&
                   "$manual_start_battery" -ge 1 &&
                   "$manual_start_battery" -le 100 ]] ||
                    fatal "already-detached start battery percentage is invalid"
                [[ "$manual_start_ms" =~ ^[0-9]+$ &&
                   "$manual_start_ms" -le "$now_ms" &&
                   "$manual_start_ms" -ge $((now_ms - 900000)) ]] ||
                    fatal "already-detached start timestamp is not a current pre-unplug record"
            fi
            [[ "$(sed -n 's/^ui_visible=//p' "$manual_result" |
                head -n1)" == "pass" ]] ||
                fatal "short-drain requires verified visible UI"
            [[ "$(sed -n \
                's/^shell_visible_accepted=//p' "$manual_result" |
                head -n1)" == "pass" ]] ||
                fatal "short-drain requires accepted visible shell"
            [[ "$(sed -n \
                's/^fitness_visible_accepted=//p' "$manual_result" |
                head -n1)" == "pass" ]] ||
                fatal "short-drain requires accepted visible Fitness UI"
            [[ "$(sed -n 's/^wake_on_seconds=//p' "$manual_result" |
                head -n1)" == "60" ]] ||
                fatal "short-drain wake/display window is not 60 seconds"
            [[ "$(sed -n 's/^interaction_seconds=//p' "$manual_result" |
                head -n1)" == "60" ]] ||
                fatal "short-drain interaction window is not 60 seconds"
            [[ "$(sed -n 's/^interval_seconds=//p' "$manual_result" |
                head -n1)" == "900" ]] ||
                fatal "short-drain interval is not 15 minutes"
            [[ "$(sed -n \
                's/^workload_duration_seconds=//p' "$manual_result" |
                head -n1)" == "$duration_seconds" ]] ||
                fatal "short-drain workload duration does not match the run"
            expected_interval_count=$((duration_seconds / 900))
            if [[ "$phase" == "complete" ]]; then
                [[ -n "$(
                    sed -n \
                        's/^completed_interaction_windows=//p' \
                        "$manual_result" | head -n1
                )" ]] ||
                    fatal "short-drain manual result is missing completed_interaction_windows"
                [[ "$(sed -n \
                    's/^completed_interaction_windows=//p' \
                    "$manual_result" | head -n1)" == \
                   "$expected_interval_count" ]] ||
                    fatal "short-drain did not complete every interaction window"
            fi
            [[ "$(sed -n 's/^adb_polling_status=//p' "$manual_result" |
                head -n1)" == "none-during-run" ]] ||
                fatal "short-drain ADB polling was not explicitly absent"
            [[ "$(sed -n 's/^connection_mode=//p' "$manual_result" |
                head -n1)" == "$connection_mode" ]] ||
                fatal "short-drain connection mode mismatch"
            [[ "$(sed -n 's/^charging_control=//p' "$manual_result" |
                head -n1)" == "disconnected" &&
               "$(sed -n 's/^charger_disconnected=//p' "$manual_result" |
                head -n1)" == "true" ]] ||
                fatal "short-drain requires a physically disconnected charger"
            [[ "$(sed -n 's/^timer_behavior=//p' "$manual_result" |
                head -n1)" =~ ^(none|observed)$ ]] ||
                fatal "short-drain timer behavior is invalid"
            if [[ "$(sed -n 's/^timer_behavior=//p' "$manual_result" |
                head -n1)" == "observed" &&
                  "$(sed -n 's/^timer_notes=//p' "$manual_result" |
                    head -n1)" == "none" ]]; then
                fatal "observed timer behavior requires separate notes"
            fi
            ;;
        final)
            [[ "$(sed -n 's/^wake_review=//p' "$manual_result" |
                head -n1)" == "pass" ]] ||
                fatal "final wake-source review is not pass"
            ;;
        strict|daily|steps|steps-10m-hr|suspend-residency)
            if ((wake_review_required)); then
                [[ "$(sed -n 's/^wake_review=//p' "$manual_result" |
                    head -n1)" == "pass" ]] ||
                    fatal "unclassified wake-source review is not pass"
            fi
            ;;
    esac
}

validate_collector_result() {
    local average measured_duration
    [[ "$scenario" == "final" ]] || return 0
    [[ -n "$collector_result" ]] || return 0
    [[ -f "$collector_result" ]] ||
        fatal "optional collector result is missing: $collector_result"
    for key in version run_id serial candidate_id duration_seconds \
        started_unix_ms ended_unix_ms average_discharge_ma source; do
        grep -Eq "^${key}=" "$collector_result" ||
            fatal "collector result is missing $key"
    done
    [[ "$(sed -n 's/^serial=//p' "$collector_result" | head -n1)" == \
       "$serial" ]] || fatal "collector result serial mismatch"
    [[ "$(sed -n 's/^candidate_id=//p' "$collector_result" | head -n1)" == \
       "$candidate_id" ]] || fatal "collector result candidate mismatch"
    [[ "$(sed -n 's/^version=//p' "$collector_result" | head -n1)" == "1" ]] ||
        fatal "collector result version mismatch"
    [[ "$(sed -n 's/^run_id=//p' "$collector_result" | head -n1)" == \
       "$run_id" ]] || fatal "collector result run_id mismatch"
    [[ "$(sed -n 's/^source=//p' "$collector_result" | head -n1)" == \
       "external" ]] || fatal "collector result is not external"
    measured_duration="$(sed -n 's/^duration_seconds=//p' \
        "$collector_result" | head -n1)"
    [[ "$measured_duration" =~ ^[0-9]+$ &&
       "$measured_duration" -ge 604800 &&
       "$measured_duration" -ge "$duration_seconds" ]] ||
        fatal "external collector result is not a complete 168-hour run"
    local collector_start collector_end collector_start_delta \
        collector_end_delta collector_span
    collector_start="$(sed -n 's/^started_unix_ms=//p' \
        "$collector_result" | head -n1)"
    collector_end="$(sed -n 's/^ended_unix_ms=//p' \
        "$collector_result" | head -n1)"
    [[ "$collector_start" =~ ^[0-9]+$ &&
       "$collector_end" =~ ^[0-9]+$ &&
       "$collector_end" -ge "$collector_start" ]] ||
        fatal "collector boundary timestamps are invalid"
    collector_start_delta=$((collector_start - start_epoch_ms))
    collector_end_delta=$((collector_end - end_epoch_ms))
    ((collector_start_delta < 0)) &&
        collector_start_delta=$((-collector_start_delta))
    ((collector_end_delta < 0)) &&
        collector_end_delta=$((-collector_end_delta))
    ((collector_start_delta <= 300000 &&
       collector_end_delta <= 300000)) ||
        fatal "collector boundary timestamps do not match this run"
    collector_span=$(((collector_end - collector_start) / 1000))
    ((collector_span >= 604800 &&
       collector_span - 300 <= measured_duration &&
       collector_span + 300 >= measured_duration)) ||
        fatal "collector duration and timestamp span disagree"
    average="$(sed -n 's/^average_discharge_ma=//p' \
        "$collector_result" | head -n1)"
    [[ "$average" =~ ^[0-9]+([.][0-9]+)?$ ]] ||
        fatal "collector average discharge is invalid"
    awk -v average="$average" -v limit="$hwid10_current_limit_ma" \
        'BEGIN { exit !(average <= limit) }' ||
        fatal "average discharge ${average} mA exceeds ${hwid10_current_limit_ma} mA"
    printf 'average_discharge_ma\t%s\nseven_day_limit_ma\t%s\nreserve_ma\t%s\n' \
        "$average" "$hwid10_current_limit_ma" "$hwid10_reserve_ma" \
        >"$run_dir/54-current-acceptance.tsv"
    chmod 0600 "$run_dir/54-current-acceptance.tsv"
}

validate_observed_endurance() {
    local start_percent end_percent start_charging end_charging
    local observed_seconds drop_percent
    [[ "$scenario" == "final" ]] || return 0
    start_percent="$(jq -er '.battery.level' "$start_state")" ||
        fatal "final start audit is missing on-watch battery percentage"
    end_percent="$(jq -er '.battery.level' "$end_state")" ||
        fatal "final end audit is missing on-watch battery percentage"
    start_charging="$(jq -er '.battery.charging' "$start_state")"
    end_charging="$(jq -er '.battery.charging' "$end_state")"
    [[ "$start_percent" =~ ^[0-9]+$ && "$end_percent" =~ ^[0-9]+$ &&
       "$start_percent" -ge 1 && "$start_percent" -le 100 &&
       "$end_percent" -ge 1 && "$end_percent" -le "$start_percent" ]] ||
        fatal "on-watch battery percentage does not prove charge-free endurance"
    [[ "$start_charging" == "false" && "$end_charging" == "false" ]] ||
        fatal "final battery boundaries were captured while charging"
    observed_seconds=$(((end_epoch_ms - start_epoch_ms) / 1000))
    ((observed_seconds >= 604800)) ||
        fatal "observed endurance is shorter than 168 hours"
    drop_percent=$((start_percent - end_percent))
    {
        printf 'measurement_kind\tobserved-on-watch-endurance\n'
        printf 'calibrated_current_or_energy\tfalse\n'
        printf 'started_unix_ms\t%s\n' "$start_epoch_ms"
        printf 'ended_unix_ms\t%s\n' "$end_epoch_ms"
        printf 'observed_seconds\t%s\n' "$observed_seconds"
        printf 'start_battery_percent\t%s\n' "$start_percent"
        printf 'end_battery_percent\t%s\n' "$end_percent"
        printf 'battery_drop_percent\t%s\n' "$drop_percent"
    } >"$run_dir/54-observed-endurance.tsv"
    chmod 0600 "$run_dir/54-observed-endurance.tsv"
}

validate_short_drain_preflight() {
    [[ "$scenario" == "short-drain" ]] || return 0
    validate_manual_result preflight
    if ((start_detached)); then
        local state
        state="$(selected_adb_state 2>/dev/null || true)"
        [[ -z "$state" ]] ||
            fatal "already-detached short-drain still sees exact ADB serial"
        record_action "SHORT-DRAIN-DISCONNECT" \
            "already-disconnected-exact-serial-absent"
        return 0
    fi
    ((display_contract_available)) ||
        fatal "short-drain requires the complete powerd display contract"
    display_verified_on ||
        fatal "short-drain requires visible, applied UI before timing starts"
    record_display_state 10-short-drain-visible
}

validate_short_drain_observation() {
    local start_percent end_percent observed_seconds drop_percent history
    local drop_per_hour projected_drop projected_runtime sample_end reconnect
    [[ "$scenario" == "short-drain" ]] || return 0
    local start_seconds=$((start_epoch_ms / 1000))
    local end_seconds=$((end_epoch_ms / 1000))
    ((end_seconds - start_seconds >= duration_seconds)) ||
        fatal "short-drain timing is shorter than its configured workload"

    # Never use the battery level first read over ADB after charging resumes.
    history="$(jq -ce --argjson start "$start_seconds" \
        --argjson end "$end_seconds" '
        map(select(.timestamp >= $start and .timestamp <= $end + 300)) as $rows
        | first(range(0; $rows | length)
            | select($rows[.] | (.charger_connected or .charging) | not)) as $out
        | first(range($out + 1; $rows | length)
            | select($rows[.] | .charger_connected or .charging)) as $in
        | $rows[$out:$in] as $discharge
        | $rows[$in] as $reconnect
        | ($discharge | map(select(.screen_on == true)) | length) as $interactions
        | select($interactions > 0 and $reconnect.charger_connected and
                 $reconnect.timestamp >= $end - 300 and
                 $discharge[-1].timestamp > $discharge[0].timestamp and
                 $discharge[-1].timestamp <= $reconnect.timestamp)
        | {
            start: $discharge[0],
            end: $discharge[-1],
            reconnect: $reconnect.timestamp,
            disconnected: ($discharge | length),
            interactions: $interactions,
            profiles: ($discharge | map(.profile | strings) | unique)
        }
    ' "$run_dir/60-battery-history.json")" ||
        fatal "battery history lacks a continuous unplugged sample interval with interaction and reconnect"
    start_percent="$(jq -r '.start.level' <<<"$history")"
    end_percent="$(jq -r '.end.level' <<<"$history")"
    sample_end="$(jq -r '.end.timestamp' <<<"$history")"
    reconnect="$(jq -r '.reconnect' <<<"$history")"
    observed_seconds="$(jq -r '.end.timestamp - .start.timestamp' <<<"$history")"
    ((end_percent <= start_percent)) ||
        fatal "unplugged battery readings rebounded; drain is not estimable"
    drop_percent=$((start_percent - end_percent))
    if ((drop_percent > 0)); then
        drop_per_hour="$(
            awk -v drop="$drop_percent" -v seconds="$observed_seconds" \
                'BEGIN { printf "%.6f", drop / (seconds / 3600) }'
        )"
        projected_drop="$(
            awk -v rate="$drop_per_hour" \
                'BEGIN { printf "%.2f", rate * 168 }'
        )"
        projected_runtime="$(
            awk -v start="$start_percent" -v rate="$drop_per_hour" \
                'BEGIN { printf "%.2f", start / rate }'
        )"
    else
        drop_per_hour=0
        projected_drop=not-estimable-insufficient-gauge-change
        projected_runtime=not-estimable-insufficient-gauge-change
    fi
    {
        printf 'measurement_kind\tshort-on-watch-drain-observation\n'
        printf 'claim_type\testimate-non-proof\n'
        printf 'proof\tfalse\n'
        printf 'projection_uncertainty\thigh-short-sample-coarse-gauge-nonlinear\n'
        printf 'acceptance_scope\tnot-168h-acceptance\n'
        if ((start_detached)); then
            printf 'start_boundary_source\tmanual-pre-disconnect\n'
        else
            printf 'start_boundary_source\tadb-boundary-before-disconnect\n'
        fi
        printf 'start_battery_source\tpowerd-disconnected-history\n'
        printf 'end_battery_source\tpowerd-disconnected-history\n'
        printf 'connection_mode\t%s\n' "$connection_mode"
        printf 'duration_seconds\t%s\n' "$observed_seconds"
        printf 'start_sample_unix_seconds\t%s\n' \
            "$(jq -r '.start.timestamp' <<<"$history")"
        printf 'end_sample_unix_seconds\t%s\n' "$sample_end"
        printf 'reconnect_unix_seconds\t%s\n' "$reconnect"
        printf 'end_sample_before_reconnect_seconds\t%s\n' \
            "$((reconnect - sample_end))"
        printf 'observed_profiles\t%s\n' \
            "$(jq -r '.profiles | join(",")' <<<"$history")"
        printf 'start_battery_percent\t%s\n' "$start_percent"
        printf 'end_battery_percent\t%s\n' "$end_percent"
        printf 'battery_drop_percent\t%s\n' "$drop_percent"
        printf 'charger_disconnected\t%s\n' \
            "$(sed -n 's/^charger_disconnected=//p' "$manual_result" |
                head -n1)"
        printf 'charging_control\t%s\n' \
            "$(sed -n 's/^charging_control=//p' "$manual_result" |
                head -n1)"
        printf 'adb_polling_status\tnone-during-run\n'
        printf 'runner_adb_poll_attempts_during_window\t0\n'
        printf 'wake_on_seconds\t60\n'
        printf 'interaction_seconds\t60\n'
        printf 'interval_seconds\t900\n'
        printf 'completed_interaction_windows\t%s\n' \
            "$(sed -n \
                's/^completed_interaction_windows=//p' "$manual_result" |
                head -n1)"
        printf 'shell_visible_accepted\tpass\n'
        printf 'fitness_visible_accepted\tpass\n'
        printf 'observed_drop_per_hour_percent\t%s\n' "$drop_per_hour"
        printf 'estimated_168h_drop_percent_nonproof\t%s\n' "$projected_drop"
        printf 'estimated_runtime_hours_nonproof\t%s\n' "$projected_runtime"
    } >"$run_dir/54-short-drain-estimate.tsv"
    chmod 0600 "$run_dir/54-short-drain-estimate.tsv"

    {
        printf 'measurement_kind\tpersisted-battery-boundary-truth\n'
        printf 'disconnected_uncharged_entries\t%s\n' \
            "$(jq -r '.disconnected' <<<"$history")"
        printf 'screen_on_interaction_entries\t%s\n' \
            "$(jq -r '.interactions' <<<"$history")"
        printf 'first_reconnect_unix_seconds\t%s\n' "$reconnect"
        printf 'history_hours_queried\t2\n'
    } >"$run_dir/57-short-drain-history-summary.tsv"
    chmod 0600 "$run_dir/57-short-drain-history-summary.tsv"

    {
        printf 'measurement_kind\ttimer-behavior-observation-only\n'
        printf 'battery_claim\tseparate-from-drain-estimate\n'
        printf 'timer_behavior\t%s\n' \
            "$(sed -n 's/^timer_behavior=//p' "$manual_result" | head -n1)"
        printf 'timer_notes\t%s\n' \
            "$(sed -n 's/^timer_notes=//p' "$manual_result" | head -n1)"
    } >"$run_dir/55-short-drain-timers.tsv"
    chmod 0600 "$run_dir/55-short-drain-timers.tsv"
}

record_external_results() {
    if [[ -n "$manual_result" && -f "$manual_result" ]]; then
        cat "$manual_result" >"$run_dir/71-manual-result.txt"
        chmod 0600 "$run_dir/71-manual-result.txt"
    fi
    if [[ -n "$collector_result" && -f "$collector_result" ]]; then
        cat "$collector_result" >"$run_dir/72-collector-result.txt"
        chmod 0600 "$run_dir/72-collector-result.txt"
    fi
}

calculate_diagnostics() {
    local delta="$run_dir/50-counter-deltas.tsv"
    local elapsed wall apv start_hr end_hr start_steps end_steps
    counter_deltas "$start_counters" "$end_counters" "$delta"
    elapsed="$(awk -F '\t' '$1=="epoch_ms"{print $4/1000; exit}' "$delta")"
    wall="$(awk -F '\t' '$1=="uptime"{print $4; exit}' "$delta")"
    [[ -n "$elapsed" && -n "$wall" ]] ||
        fatal "elapsed-time counters are missing"
    awk -F '\t' -v elapsed="$wall" '
        BEGIN { OFS="\t" }
        $1 ~ /^rpm:/ {
            percent=(elapsed > 0) ? ($4/19200000)/elapsed*100 : 0
            printf "%s\t%.9f\t%.3f\n", substr($1,5), $4, percent
        }
    ' "$delta" >"$run_dir/51-rpm-residency.tsv"
    awk -F '\t' -v elapsed="$elapsed" -v cadence=600 '
        BEGIN { OFS="\t" }
        $1 ~ /^wake:/ {
            allowance=int(elapsed/cadence)+1
            printf "%s\t%.0f\t%d\n",
                substr($1,6), $4, allowance
        }
    ' "$delta" >"$run_dir/52-wake-deltas.tsv"
    chmod 0600 "$run_dir/51-rpm-residency.tsv" \
        "$run_dir/52-wake-deltas.tsv"
    if ((duration_seconds >= 600)); then
        [[ -s "$run_dir/52-wake-deltas.tsv" ]] ||
            fatal "wake-source counter evidence is missing"
        awk -F '\t' '
            BEGIN { OFS="\t" }
            $2 > $3 &&
            $1 !~ /(^|:)(alarm|alarmtimer|rtc|qpnp|pmic|charger|power|usb|78d9000|gpio-key)/
                { print }
        ' "$run_dir/52-wake-deltas.tsv" \
            >"$run_dir/52-unclassified-repeating-wakes.tsv"
        chmod 0600 "$run_dir/52-unclassified-repeating-wakes.tsv"
        if [[ -s "$run_dir/52-unclassified-repeating-wakes.tsv" ]]; then
            wake_review_required=1
        fi
    fi

    if ((duration_seconds >= 600)) &&
       [[ "$scenario" == "strict" || "$scenario" == "daily" ||
          "$scenario" == "steps" || "$scenario" == "steps-10m-hr" ||
          "$scenario" == "final" ||
          "$scenario" == "suspend-residency" ]]; then
        [[ -s "$run_dir/51-rpm-residency.tsv" ]] ||
            fatal "RPM residency evidence is missing"
        apv="$(awk -F '\t' '$1=="APSS"{print $3; found=1; exit}
            END {if (!found) exit 1}' "$run_dir/51-rpm-residency.tsv")" ||
            fatal "APSS residency is missing"
        awk -v value="$apv" -v min="$minimum_suspend_percent" \
            'BEGIN { exit !(value >= min) }' ||
            fatal "APSS suspend residency ${apv}% is below ${minimum_suspend_percent}%"
    fi

    jq -e '
        (.health.hr_misses | type == "number") and
        (.health.hr_duplicates_rejected | type == "number")
    ' "$start_state" >/dev/null ||
        fatal "start HR accounting counters are missing"
    jq -e '
        (.health.hr_misses | type == "number") and
        (.health.hr_duplicates_rejected | type == "number")
    ' "$end_state" >/dev/null ||
        fatal "end HR accounting counters are missing"
    start_hr="$(jq -r '.health.hr_misses' "$start_state")"
    end_hr="$(jq -r '.health.hr_misses' "$end_state")"
    if ((duration_seconds >= 600)) &&
       [[ "$scenario" == "daily" || "$scenario" == "steps-10m-hr" ||
          "$scenario" == "final" ]]; then
        collect_hr_samples "$start_epoch_ms" "$end_epoch_ms" \
            "$run_dir/53-hr-samples.json"
        jq -e '
            type == "array" and
            all(.[]; (.ts | type == "number") and
                     (.value | type == "number") and
                     (.quality | type == "number") and
                     (.source | type == "string" and length > 0) and
                     (.source_ts | type == "number"))
        ' "$run_dir/53-hr-samples.json" >/dev/null ||
            fatal "HR sample evidence is malformed"
        jq -e '
            ([.[].source_ts] | length) ==
            ([.[].source_ts] | unique | length)
        ' "$run_dir/53-hr-samples.json" >/dev/null ||
            fatal "HR source timestamps are repeated"
        local duplicate
        duplicate=$(( $(jq -r '.health.hr_duplicates_rejected // 0' \
            "$end_state") - $(jq -r '.health.hr_duplicates_rejected // 0' \
            "$start_state") ))
        local valid expected
        valid="$(
            jq -r --argjson start "$start_epoch_ms" \
                --argjson end "$end_epoch_ms" '
                    [ .[]
                      | select(.ts >= $start and .ts <= $end and
                               .value > 0 and .quality == 0 and
                               .source_ts > 0)
                      | ((.ts - $start) / 600000 | floor) ]
                    | unique
                    | length
                ' "$run_dir/53-hr-samples.json"
        )"
        local misses=$((end_hr-start_hr))
        expected=$((duration_seconds / 600))
        local attempts=$((valid+misses+duplicate))
        local percent=0
        ((expected > 0)) ||
            fatal "no complete ten-minute HR window was requested"
        ((attempts >= expected)) ||
            fatal "HR accounting observed $attempts of $expected expected windows"
        percent=$((valid*100/attempts))
        printf 'expected\t%s\nvalid\t%s\nmisses\t%s\nduplicates_rejected\t%s\nvalid_percent\t%s\n' \
            "$expected" "$valid" "$misses" "$duplicate" "$percent" \
            >"$run_dir/53-hr-window-quality.txt"
        ((percent >= minimum_hr_valid_percent)) ||
            fatal "HR valid percentage ${percent}% is below ${minimum_hr_valid_percent}%"
    fi

    start_steps="$(jq -r '.health.last_step_counter // -1' "$start_state")"
    end_steps="$(jq -r '.health.last_step_counter // -1' "$end_state")"
    ((start_steps >= 0 && end_steps >= 0)) ||
        fatal "hardware step counter evidence is missing"
    ((end_steps >= start_steps)) ||
        fatal "hardware step counter regressed"

    if [[ "$end_boot_id" != "$start_boot_id" &&
          "$scenario" != "reboot" ]]; then
        fatal "device boot ID changed during an uninterrupted scenario"
    fi
}

default_duration() {
    case "$scenario" in
        strict|daily|steps|steps-10m-hr) echo 86400 ;;
        hike) echo 7200 ;;
        hike-integration) echo 120 ;;
        short-drain) echo 3600 ;;
        suspend-residency) echo 86400 ;;
        final) echo 604800 ;;
        lease-expiry) echo 8 ;;
        *) echo 60 ;;
    esac
}

qualification_duration() {
    case "$scenario" in
        strict|daily|steps|steps-10m-hr|suspend-residency) echo 86400 ;;
        hike) echo 7200 ;;
        hike-integration) echo 120 ;;
        short-drain) echo 3600 ;;
        final) echo 604800 ;;
        *) echo 0 ;;
    esac
}

validate_recovery_token() {
    local required expires
    ((execute)) || return 0
    [[ -n "$recovery_file" && -f "$recovery_file" ]] ||
        fatal "--execute requires --recovery-file"
    for required in version product serial candidate_id candidate_deployed \
        collector watchdog no_adb_recovery expires_unix; do
        [[ "$(grep -c "^${required}=" "$recovery_file")" == "1" ]] ||
            fatal "recovery token must contain exactly one $required"
    done
    [[ "$(sed -n 's/^version=//p' "$recovery_file")" == "1" ]] ||
        fatal "recovery token version is invalid"
    [[ "$(sed -n 's/^product=//p' "$recovery_file")" == "beluga" ]] ||
        fatal "recovery token product is invalid"
    [[ "$(sed -n 's/^serial=//p' "$recovery_file")" == "$serial" ]] ||
        fatal "recovery token serial mismatch"
    [[ "$(sed -n 's/^candidate_id=//p' "$recovery_file")" == \
       "$candidate_id" ]] ||
        fatal "recovery token candidate mismatch"
    [[ "$(sed -n 's/^candidate_deployed=//p' "$recovery_file")" == "1" ]] ||
        fatal "coordinator-deployed candidate attestation is missing"
    [[ "$(sed -n 's/^watchdog=//p' "$recovery_file")" == "armed" ]] ||
        fatal "independent watchdog is not armed"
    [[ "$(sed -n 's/^no_adb_recovery=//p' "$recovery_file")" == "1" ]] ||
        fatal "token must forbid ADB as recovery"
    [[ -n "$(sed -n 's/^collector=//p' "$recovery_file")" ]] ||
        fatal "independent collector identity is missing"
    expires="$(sed -n 's/^expires_unix=//p' "$recovery_file")"
    [[ "$expires" =~ ^[0-9]+$ ]] || fatal "recovery token expiry is invalid"
    local expiry_window=$((duration_seconds +
        6 * transition_timeout + 2 * reconnect_timeout))
    if [[ "$scenario" == "usb-reconnect" ]]; then
        expiry_window=$((usb_cycles *
            (disconnect_timeout + reconnect_timeout + 2 * node_timeout) +
            4 * transition_timeout + reconnect_timeout))
    elif [[ "$scenario" == "reboot" ]]; then
        expiry_window=$((2 *
            (transition_timeout + reconnect_timeout + 2 * node_timeout)))
    fi
    ((expires > $(now_epoch) + expiry_window + 300)) ||
        fatal "recovery token expires before the bounded run"
}

validate_artifacts() {
    local path require_full=0 required_duration
    for path in "$rootfs" "$boot" "$image_manifest" "$kernel_config" \
        "$source_revisions"; do
        [[ -z "$path" || -f "$path" ]] ||
            fatal "artifact file is missing: $path"
    done
    required_duration="$(qualification_duration)"
    if [[ "$scenario" == "short-drain" ]] &&
       ((duration_seconds >= required_duration)); then
        [[ -n "$candidate_id" ]] ||
            fatal "--candidate-id is required for the estimate run"
        [[ "$candidate_id" =~ ^[A-Za-z0-9._:+/-]+$ ]] ||
            fatal "--candidate-id contains unsafe characters"
        return 0
    fi
    if ((execute)) ||
       ((required_duration > 0 &&
         duration_seconds >= required_duration)); then
        require_full=1
    fi
    if ((require_full)); then
        [[ -n "$candidate_id" ]] ||
            fatal "--candidate-id is required for an executable or qualifying run"
        [[ "$candidate_id" =~ ^[A-Za-z0-9._:+/-]+$ ]] ||
            fatal "--candidate-id contains unsafe characters"
        [[ -n "$rootfs" && -n "$boot" && -n "$image_manifest" &&
           -n "$kernel_config" && -n "$source_revisions" ]] ||
            fatal "executable and qualifying runs require all candidate artifact inputs"
    fi
}

write_host_artifacts() {
    local path label
    : >"$run_dir/10-host-artifacts.tsv"
    printf 'candidate_id\t%s\n' "$candidate_id" \
        >>"$run_dir/10-host-artifacts.tsv"
    for label in rootfs boot image-manifest kernel-config source-revisions; do
        case "$label" in
            rootfs) path=$rootfs ;;
            boot) path=$boot ;;
            image-manifest) path=$image_manifest ;;
            kernel-config) path=$kernel_config ;;
            source-revisions) path=$source_revisions ;;
        esac
        [[ -n "$path" ]] || continue
        printf '%s\t%s\t%s\t%s\n' "$label" \
            "$(sha256sum "$path" | awk '{print $1}')" \
            "$(stat -Lc '%s' "$path")" "$path" \
            >>"$run_dir/10-host-artifacts.tsv"
    done
    for label in manual-result collector-result recovery-file; do
        case "$label" in
            manual-result) path=$manual_result ;;
            collector-result) path=$collector_result ;;
            recovery-file) path=$recovery_file ;;
        esac
        [[ -n "$path" && -f "$path" ]] || continue
        printf '%s\t%s\t%s\t%s\n' "$label" \
            "$(sha256sum "$path" | awk '{print $1}')" \
            "$(stat -Lc '%s' "$path")" "$path" \
            >>"$run_dir/10-host-artifacts.tsv"
    done
    chmod 0600 "$run_dir/10-host-artifacts.tsv"
}

write_plan() {
    {
        printf 'utc=%s\n' "$(utc_now)"
        printf 'run_id=%s\n' "$run_id"
        if ((execute)); then
            printf 'mode=execute\n'
        else
            printf 'mode=read-only\n'
        fi
        printf 'serial=%s\n' "$serial"
        printf 'product=beluga\n'
        printf 'hw_id=%s\n' "$target_hw_id"
        printf 'scenario=%s\n' "$scenario"
        printf 'duration_seconds=%s\n' "$duration_seconds"
        printf 'connection_mode=%s\n' \
            "${connection_mode:-not-applicable}"
        printf 'already_detached=%s\n' "$start_detached"
        printf 'usb_cycles=%s\n' "$usb_cycles"
        if [[ "$scenario" == "short-drain" ]]; then
            printf 'primary_acceptance=staged-short-drain-estimate-non-proof\n'
            printf 'proof=false\n'
            printf 'wake_workload_windows=%s\n' "$((duration_seconds / 900))"
            printf 'wake_on_seconds_per_window=60\n'
            printf 'interaction_seconds_per_window=60\n'
            printf 'window_interval_seconds=900\n'
        else
            printf 'minimum_suspend_percent=%s\n' "$minimum_suspend_percent"
            printf 'preferred_suspend_percent=%s\n' "$preferred_suspend_percent"
            printf 'minimum_hr_valid_percent=%s\n' \
                "$minimum_hr_valid_percent"
            printf 'preferred_hr_valid_percent=%s\n' \
                "$preferred_hr_valid_percent"
            printf 'minimum_wake_cadence_seconds=%s\n' \
                "$minimum_wake_cadence_seconds"
            printf 'primary_acceptance=observed-168h-on-watch-endurance\n'
            printf 'optional_calibrated_current_limit_ma=%s\n' \
                "$hwid10_current_limit_ma"
            printf 'optional_calibrated_engineering_reserve_ma=%s\n' \
                "$hwid10_reserve_ma"
        fi
        printf 'candidate_id=%s\n' "${candidate_id:-read-only-unlabeled}"
        printf 'capture=%s\n' "$capture_bin"
        printf 'recovery_file=%s\n' "${recovery_file:-not-required}"
        printf '\nNo ADB stop, user-manager stop, PMIC wake removal,\n'
        printf 'regulator force-off, erase, format, flash, watchdog removal,\n'
        printf 'or bootloader/system/vendor action is permitted.\n'
    } >"$run_dir/00-plan.txt"
    chmod 0600 "$run_dir/00-plan.txt"
}

write_manual_checklist() {
    {
        if [[ "$scenario" == "short-drain" ]]; then
            if ((start_detached)); then
                cat <<'EOF'
1. Confirm shell and Fitness 895ms acceptance and exact watch serial 231aef53 / HW ID 10.
2. Before launch, display the UI, note start battery percentage and UTC epoch milliseconds, then physically unplug the USB cable and charging.
3. Start the prepared --already-detached command only after the coordinator confirms that unplugged state.
4. At exactly 0, 15, 30 and 45 minutes, wake/interact/scroll for exactly 60 seconds.
5. Perform no ADB or Wi-Fi polling during the 60-minute interval.
6. Before 60 minutes, set completed_interaction_windows=4 only if all four windows completed.
7. At 60 minutes, wake the watch while still unplugged to record the final sample, then reconnect USB/ADB once to read history.
8. Record timer behavior separately; it does not change the battery estimate.
9. Treat every linear 168-hour/runtime projection as estimate-only, high-uncertainty and not proof.
10. Keep the physical Fastboot recovery sequence documented but unused.
EOF
            else
                cat <<'EOF'
1. Confirm shell and Fitness 895ms acceptance and exact watch serial 231aef53 / HW ID 10 while USB remains connected.
2. Start the prepared command without --already-detached; it captures the exact start battery and UTC epoch time from the watch.
3. When the runner prompts, physically unplug USB/charging and leave the watch detached until the end boundary.
4. At exactly 0, 15, 30 and 45 minutes, wake/interact/scroll for exactly 60 seconds.
5. Perform no ADB or Wi-Fi polling during the 60-minute interval.
6. Before 60 minutes, set completed_interaction_windows=4 only if all four windows completed.
7. At 60 minutes, wake the watch while still unplugged to record the final sample, then reconnect USB/ADB once to read history.
8. Record timer behavior separately; it does not change the battery estimate.
9. Treat every linear 168-hour/runtime projection as estimate-only, high-uncertainty and not proof.
10. Keep the physical Fastboot recovery sequence documented but unused.
EOF
            fi
        else
            cat <<'EOF'
1. Confirm exact watch serial 231aef53 / HW ID 10. Ignore 3B and PMA110 fixtures.
2. Arm the independent external collector/watchdog with its own timebase and storage.
3. Keep android-tools-adbd active. Never stop/restart ADB as recovery.
4. Never erase, format, flash or touch bootloader/system/vendor/recovery/persist/cache.
EOF
        case "$scenario" in
            usb-reconnect)
                cat <<'EOF'
5. At each prompt, physically unplug and replug once; do not issue adbd commands.
6. Verify exact-serial root ADB and monotonic uptime after every return.
7. Complete exactly 100 cycles; use the independent recovery path on timeout.
EOF
                ;;
            touch-recovery)
                cat <<'EOF'
5. Press the physical power button with easy_wake disabled and verify wake.
6. Arm one existing bounded alarm and record its observed wake.
7. Verify normal touch/tap recovery after the script restores the original value.
8. Write button_wake/pass, alarm_wake/pass and touch_recovery/pass to --manual-result.
EOF
                ;;
            hike)
                cat <<'EOF'
5. Use a fixed 2-4 h route.
6. Close the fitness UI normally; do not kill powerd.
7. Record fitness_ui_closed=pass and recording_continued=pass in --manual-result.
EOF
                ;;
            hike-integration)
                cat <<'EOF'
5. Launch the fitness UI once, then leave it foregrounded.
6. The runner closes only its exact /proc/*/maps-discovered PID(s).
7. Keep the watch stationary or perform a short safe route while powerd records.
EOF
                ;;
            final)
                cat <<'EOF'
5. After the start audit, disconnect ADB, Wi-Fi and charging.
6. Observe the watch battery on its display or local persistent log only if periodic checkpoints are planned; do not reconnect for polling.
7. Reconnect only at the bounded end audit; keep start/end percentage, 168-hour survival and watchdog/recovery records.
8. An external calibrated --collector-result is optional laboratory evidence, not required for observed endurance.
EOF
                ;;
            *)
                cat <<'EOF'
5. Let the script read counters only at the boundaries. Do not poll ADB during the qualification window.
EOF
                ;;
            esac
        fi
    } >"$run_dir/70-manual-checklist.txt"
    chmod 0600 "$run_dir/70-manual-checklist.txt"
}

finalize_manifest() {
    local file
    : >"$run_dir/SHA256SUMS"
    while IFS= read -r file; do
        sha256sum "$file" |
            sed "s#  $run_dir/#  #" >>"$run_dir/SHA256SUMS"
    done < <(find "$run_dir" -type f \
        ! -name SHA256SUMS ! -name SHA256SUMS.sha256 \
        -print | LC_ALL=C sort)
    chmod 0600 "$run_dir/SHA256SUMS"
    (cd "$run_dir" && sha256sum SHA256SUMS >SHA256SUMS.sha256)
    chmod 0600 "$run_dir/SHA256SUMS.sha256"
}

parse_args() {
    while (($#)); do
        case "$1" in
            --adb-serial|--scenario|--output-dir|--candidate-id|\
            --duration-seconds|--cycles|--rootfs|--boot|--image-manifest|\
            --kernel-config|--source-revisions|--recovery-file|\
            --manual-result|--collector-result|--connection-mode|--timeout|\
            --transition-timeout|--disconnect-timeout|--reconnect-timeout)
                (($# >= 2)) || fatal "$1 requires a value"
                case "$1" in
                    --adb-serial) serial=$2 ;;
                    --scenario) scenario=$2 ;;
                    --output-dir) output_base=$2 ;;
                    --candidate-id) candidate_id=$2 ;;
                    --duration-seconds) duration_seconds=$2 ;;
                    --cycles) usb_cycles=$2 ;;
                    --rootfs) rootfs=$2 ;;
                    --boot) boot=$2 ;;
                    --image-manifest) image_manifest=$2 ;;
                    --kernel-config) kernel_config=$2 ;;
                    --source-revisions) source_revisions=$2 ;;
                    --recovery-file) recovery_file=$2 ;;
                    --manual-result) manual_result=$2 ;;
                    --collector-result) collector_result=$2 ;;
                    --connection-mode) connection_mode=$2 ;;
                    --timeout) node_timeout=$2 ;;
                    --transition-timeout) transition_timeout=$2 ;;
                    --disconnect-timeout) disconnect_timeout=$2 ;;
                    --reconnect-timeout) reconnect_timeout=$2 ;;
                esac
                shift 2
                ;;
            --execute) execute=1; shift ;;
            --already-detached) start_detached=1; shift ;;
            --dry-run) dry_run=1; shift ;;
            -h|--help) usage; exit 0 ;;
            *) fatal "unknown argument: $1" ;;
        esac
    done
}

parse_args "$@"

for command_name in awk cat chmod date find grep head jq mkdir mv rm sed \
    sha256sum sleep sort stat tail timeout tr; do
    need_command "$command_name"
done
need_command "$adb_bin"
need_command "$capture_bin"

[[ "$serial" == "$target_serial" ]] ||
    fatal "qualification is exact-serial locked to $target_serial"
[[ "$serial" != "3B" && "$serial" != "PMA110" ]] ||
    fatal "forbidden fixture"
[[ -n "$scenario" ]] || fatal "--scenario is required"
[[ "$scenario" != "steps+10m-hr" ]] ||
    scenario=steps-10m-hr
case "$scenario" in
    strict|daily|steps|steps-10m-hr|hike|hike-integration|reboot|\
    lease-expiry|pil-offline|touch-recovery|charger-restore|\
    suspend-residency|usb-reconnect|short-drain|final) ;;
    *) fatal "unsupported scenario: $scenario" ;;
esac
[[ -d "$output_base" ]] ||
    fatal "--output-dir parent does not exist: $output_base"
for numeric in "$node_timeout" "$transition_timeout" "$disconnect_timeout" \
    "$reconnect_timeout" "$usb_cycles"; do
    [[ "$numeric" =~ ^[0-9]+$ ]] && ((numeric > 0)) ||
        fatal "timeouts and cycles must be positive integers"
done
((node_timeout <= 60)) ||
    fatal "--timeout must be at most 60 seconds"
((transition_timeout <= 600)) ||
    fatal "--transition-timeout must be at most 600 seconds"
((disconnect_timeout <= 300)) ||
    fatal "--disconnect-timeout must be at most 300 seconds"
((reconnect_timeout <= 900)) ||
    fatal "--reconnect-timeout must be at most 900 seconds"
((usb_cycles <= required_usb_cycles)) ||
    fatal "--cycles cannot exceed the 100-cycle qualification matrix"
if [[ -n "$duration_seconds" ]]; then
    [[ "$duration_seconds" =~ ^[0-9]+$ ]] ||
        fatal "--duration-seconds must be an integer"
else
    duration_seconds="$(default_duration)"
fi
if [[ "$scenario" == "hike" ]] &&
   ((duration_seconds > 14400)); then
    fatal "hike duration exceeds the four-hour qualification maximum"
fi
if [[ "$scenario" == "hike-integration" ]] &&
   ((duration_seconds < 1 || duration_seconds > 600)); then
    fatal "hike integration duration must be between 1 and 600 seconds"
fi
if [[ "$scenario" == "short-drain" ]]; then
    [[ "$connection_mode" == "detached" ]] ||
        fatal "short-drain requires --connection-mode detached"
    ((duration_seconds >= 3600 && duration_seconds <= 14400 &&
      duration_seconds % 900 == 0)) ||
        fatal "short-drain duration must be 1-4 hours in 15-minute increments"
    if ((start_detached && execute)); then
        fatal "--already-detached short-drain must not request --execute"
    fi
elif [[ -n "$connection_mode" ]]; then
    fatal "--connection-mode is valid only for short-drain"
fi
if ((start_detached)) && [[ "$scenario" != "short-drain" ]]; then
    fatal "--already-detached is valid only for short-drain"
fi

validate_artifacts
validate_recovery_token

stamp="$(date -u +%Y%m%dT%H%M%SZ)"
run_id="beluga-$scenario-$stamp-$$"
run_dir="$output_base/beluga-runtime-$scenario-$stamp"
[[ ! -e "$run_dir" ]] ||
    run_dir="$output_base/beluga-runtime-$scenario-$stamp-$$"
capture_parent="$run_dir/captures"
actions_file="$run_dir/30-actions.tsv"
start_counters="$run_dir/40-start-counters.tsv"
end_counters="$run_dir/60-end-counters.tsv"

mkdir -m 700 "$run_dir" "$capture_parent"
: >"$actions_file"
: >"$run_dir/11-captures.tsv"
chmod 0600 "$actions_file" "$run_dir/11-captures.tsv"
write_plan
write_host_artifacts
write_manual_checklist

if ((dry_run)); then
    {
        printf 'DRY RUN: no ADB command will be issued.\n'
        printf 'scenario=%s duration=%ss exact_serial=%s\n' \
            "$scenario" "$duration_seconds" "$serial"
        case "$scenario" in
            strict|daily|steps|steps-10m-hr|final)
                printf 'allowed execute writes: profile + health only\n'
                ;;
            hike) printf 'allowed execute write: Start/StopWorkout(hike)\n' ;;
            hike-integration)
                cat <<'EOF'
allowed execute actions:
  StartWorkout(hike) through production system D-Bus
  terminate only fitness UI PIDs discovered by /proc/*/maps
  observe recoverable state, heartbeat and four workout leases
  StopWorkout(hike), persisted GetWorkout readback, lease-release checks
EOF
                ;;
            reboot) printf 'allowed execute write: two bounded system reboots\n' ;;
            lease-expiry) printf 'allowed execute write: one 5 s sensor lease\n' ;;
            pil-offline)
                printf 'allowed execute writes: complete Wi-Fi/audio bundle start/stop\n'
                ;;
            touch-recovery)
                printf 'allowed execute action: start/stop bolide-subsystem@touch.service with display ON\n'
                ;;
            charger-restore)
                printf 'allowed execute write: input_suspend 1 then exact restore\n'
                ;;
            usb-reconnect)
                printf 'observe exactly %s physical disconnect/reconnect cycles\n' \
                    "$usb_cycles"
                ;;
            suspend-residency)
                printf 'boundary-only suspend/RPM/wake capture\n'
                ;;
            short-drain)
                printf 'UI-visible timed drain: 60s wake/interact every 900s; mode=%s\n' \
                    "$connection_mode"
                ;;
        esac
    } >"$run_dir/01-dry-run.txt"
    chmod 0600 "$run_dir/01-dry-run.txt"
    finalize_manifest
    exit 0
fi

if ((start_detached)); then
    printf 'manual-pre-disconnect\t%s\n' "$manual_result" \
        >"$run_dir/12-powerd-display-contract.tsv"
    chmod 0600 "$run_dir/12-powerd-display-contract.tsv"
    validate_short_drain_preflight
    manual_start_battery="$(
        sed -n 's/^start_battery_percent=//p' "$manual_result" | head -n1
    )"
    manual_start_ms="$(
        sed -n 's/^start_unix_ms=//p' "$manual_result" | head -n1
    )"
    jq -n \
        --argjson level "$manual_start_battery" \
        --argjson started "$manual_start_ms" '{
            active_profile:"manual-pre-disconnect",
            battery:{level:$level,charging:false,charger_connected:false},
            display:{state_status:"manual-accepted",display_on:false},
            evidence_source:"manual-pre-disconnect-ui",
            started_unix_ms:$started
        }' >"$run_dir/20-original-powerd.json"
    chmod 0600 "$run_dir/20-original-powerd.json"
    start_state="$run_dir/20-original-powerd.json"
    start_epoch_ms="$manual_start_ms"
else
    preflight_target
    if powerd_display_contract; then
        printf 'available\t%s\n' "$display_interface" \
            >"$run_dir/12-powerd-display-contract.tsv"
    else
        printf 'unavailable\t-\n' >"$run_dir/12-powerd-display-contract.tsv"
        if [[ "$scenario" == "touch-recovery" || "$scenario" == "final" ||
              "$scenario" == "short-drain" ]]; then
            fatal "$scenario requires the complete powerd display/lease contract"
        fi
    fi
    chmod 0600 "$run_dir/12-powerd-display-contract.tsv"
    if [[ "$scenario" == "final" ]]; then
        powerd_display_state_verified ||
            fatal "final requires an applied powerd display state"
        record_display_state 10-final-start
    fi
    validate_short_drain_preflight
    capture_stage 10-start
    collect_state 20-original
    save_original_state
    start_state="$run_dir/20-original-powerd.json"

    case "$scenario" in
        strict|daily|steps|steps-10m-hr|final|hike)
            if ! assert_scenario_state 20-original && ((execute == 0)); then
                fatal "read-only scenario state assertion failed"
            fi
            ;;
        pil-offline)
            if ! assert_scenario_state 20-original && ((execute == 0)); then
                fatal "PILs are not offline in read-only mode"
            fi
            ;;
        touch-recovery|charger-restore)
            ((execute)) ||
                fatal "$scenario requires --execute to exercise and restore the leaf"
            ;;
        short-drain)
            :
            ;;
        hike-integration|lease-expiry|reboot|usb-reconnect)
            ((execute)) ||
                fatal "$scenario requires --execute"
            ;;
    esac

    if ((execute)); then
        if [[ "$scenario" == "pil-offline" ]]; then
            run_pil_offline_cycle
        elif [[ "$scenario" == "reboot" ]]; then
            :
        elif [[ "$scenario" == "usb-reconnect" ]]; then
            :
        else
            apply_scenario
        fi
        collect_state 30-applied
        if [[ "$scenario" != "reboot" && "$scenario" != "usb-reconnect" &&
              "$scenario" != "lease-expiry" ]]; then
            assert_scenario_state 30-applied
        fi
        if [[ "$scenario" == "touch-recovery" ]]; then
            collect_touch_evidence 30-applied
        fi
        start_state="$run_dir/30-applied-powerd.json"
    else
        collect_state 30-read-only
        start_state="$run_dir/30-read-only-powerd.json"
    fi

    counter_snapshot "$start_counters"
    start_epoch_ms="$(runtime_value "$start_counters" epoch_ms)"
    start_boot_id="$(runtime_value "$start_counters" boot_id)"
    [[ "$start_epoch_ms" =~ ^[0-9]+$ && -n "$start_boot_id" ]] ||
        fatal "start counter identity is incomplete"
    if [[ "$scenario" == "short-drain" ]]; then
        wait_for_exact_adb_disconnect
        record_action "SHORT-DRAIN-DISCONNECT" "exact-serial-absent"
    fi
fi

case "$scenario" in
    reboot) run_two_reboots ;;
    usb-reconnect) run_usb_reconnects ;;
    hike-integration) run_hike_integration ;;
    *)
        sleep "$duration_seconds"
        ;;
esac

wait_for_exact_adb
counter_snapshot "$end_counters"
end_epoch_ms="$(runtime_value "$end_counters" epoch_ms)"
end_boot_id="$(runtime_value "$end_counters" boot_id)"
[[ "$end_epoch_ms" =~ ^[0-9]+$ && -n "$end_boot_id" ]] ||
    fatal "end counter identity is incomplete"
capture_stage 60-end
collect_state 60-final
if [[ "$scenario" == "final" ]]; then
    powerd_display_state_verified ||
        fatal "final end display state is not applied"
    record_display_state 60-final-end
fi
if [[ "$scenario" == "touch-recovery" ]]; then
    collect_touch_evidence 60-final
fi
if [[ "$scenario" == "short-drain" ]]; then
    collect_battery_history
fi
end_state="$run_dir/60-final-powerd.json"
if [[ "$scenario" != "reboot" && "$scenario" != "usb-reconnect" &&
      "$scenario" != "lease-expiry" ]]; then
    assert_scenario_state 60-final
fi

if ((start_detached == 0)); then
    calculate_diagnostics
fi
if ((duration_seconds < $(qualification_duration))) &&
   (( $(qualification_duration) > 0 )); then
    printf 'PARTIAL: %ss observed; qualification requires %ss.\n' \
        "$duration_seconds" "$(qualification_duration)" \
        >"$run_dir/PARTIAL"
fi

qualifying_duration="$(qualification_duration)"
if ((execute)) ||
   ((qualifying_duration > 0 && duration_seconds >= qualifying_duration)); then
    validate_manual_result
    validate_short_drain_observation
    validate_observed_endurance
    validate_collector_result
    record_external_results
fi

restore_mutations ||
    fatal "one or more qualification mutations failed to restore"
wait_for_exact_adb
capture_stage 80-restored
collect_state 80-restored
if [[ "$scenario" == "touch-recovery" ]]; then
    collect_touch_evidence 80-restored
fi
verify_restoration
finalize_manifest

printf 'Beluga runtime qualification evidence written to %s\n' "$run_dir"
