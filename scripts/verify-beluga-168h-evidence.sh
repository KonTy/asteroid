#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
archive_verifier="$script_dir/verify-beluga-data-archive.sh"

start_final=""
end_final=""
meter_json=""
meter_calibration=""
battery_checkpoints_json=""
watchdog_json=""
hr_json=""
step_reboot_json=""
manual_evidence=""
source_identity=""
start_data_archive=""
end_data_archive=""
rootfs=""
boot=""
image_manifest=""
kernel_config=""
source_revisions=""
source_fence=""
serial=""
candidate_id=""
run_id=""
expected_boot_id=""
dry_run=0

identity_start_ms=0
identity_end_ms=0
duration_seconds=0
start_capture_ms=0
end_capture_ms=0
start_hr_misses=0
end_hr_misses=0
start_hr_duplicates=0
end_hr_duplicates=0
start_steps=0
end_steps=0
start_boot_id=""
end_boot_id=""
meter_average_ma=""
start_battery_percent=""
end_battery_percent=""
battery_drop_percent=""
battery_checkpoint_count=0
apss_residency_percent=""
watchdog_residency_percent=""
hr_valid_percent=""
hr_valid_count=0
hr_preferred=0
work_dir=""

usage() {
    cat <<'EOF'
Usage:
  verify-beluga-168h-evidence.sh \
    --serial 231aef53 --candidate-id ID --run-id ID \
    --expected-boot-id UUID \
    --start-final DIR --end-final DIR \
    [--battery-checkpoints-json FILE] \
    [--meter-json FILE --meter-calibration FILE] \
    --watchdog-json FILE --hr-json FILE \
    --step-reboot-json FILE \
    --manual-evidence FILE \
    --start-data-archive FILE --end-data-archive FILE \
    --rootfs FILE --boot FILE --image-manifest FILE \
    --kernel-config FILE --source-revisions FILE --source-fence FILE \
    --source-identity FILE [--dry-run]

Host-only, read-only proof verifier. It never has an ADB option and never
executes adb, fastboot, a watch command, a meter, a writer, or a recovery
action. --dry-run prints this complete plan without reading any evidence.

Start/end DIR arguments are directories produced by
assert-beluga-final-services.sh with the same --candidate-id and --run-id plus
the announced boot UUID. The directory must contain exactly:

  00-read-plan.txt  10-runtime.tsv  11-powerd-state.json
  12-mce-display.txt  assertions.txt  SHA256SUMS

Every JSON file uses unique object keys; the source identity, source fence and
data archive each require an adjacent FILE.sha256. Version 1 schemas:

source-identity JSON:
{
  "schema_version": 1, "product": "beluga", "hw_id": 10,
  "serial": "231aef53", "candidate_id": "...", "run_id": "...",
  "boot_id": "uuid",
  "started_unix_ms": 1760000000000,
  "ended_unix_ms": 1760604800000, "duration_seconds": 604800,
  "artifacts": {
    "rootfs":{"sha256":"64-hex","size_bytes":N},
    "boot":{"sha256":"64-hex","size_bytes":N},
    "image_manifest":{"sha256":"64-hex","size_bytes":N},
    "kernel_config":{"sha256":"64-hex","size_bytes":N},
    "source_revisions":{"sha256":"64-hex","size_bytes":N},
    "source_fence":{"sha256":"64-hex","size_bytes":N}
  },
  "evidence": {
    "start_final_sha256sum_manifest":"64-hex",
    "end_final_sha256sum_manifest":"64-hex",
    "watchdog_json":"64-hex",
    "battery_checkpoints_json":"64-hex (when supplied)",
    "meter_json":"64-hex (optional laboratory evidence)",
    "meter_calibration":"64-hex (optional laboratory evidence)",
    "hr_json":"64-hex", "step_reboot_json":"64-hex",
    "manual_evidence":"64-hex",
    "start_data_archive":"64-hex",
    "start_data_archive_sidecar":"64-hex",
    "end_data_archive":"64-hex",
    "end_data_archive_sidecar":"64-hex"
  }
}

The required start/end audits provide on-watch battery percentage from powerd.
Every checkpoints/watchdog/HR JSON object repeats schema_version, serial,
candidate_id, run_id, boot_id, product, hw_id, started_unix_ms,
ended_unix_ms and duration_seconds.

Optional battery-checkpoints JSON records physical/on-watch percentage
observations during the disconnected run:
{
  "source":"on-watch-battery-checkpoints",
  "unit":"percent",
  "measurement_kind":"observed-endurance",
  "checkpoints":[{
    "sequence":1, "unix_ms":N, "battery_percent":N,
    "capture_method":"manual-watch-display"
  }]
}

Start/end percentage and an operational end audit establish observed
endurance only; they are not a calibrated current or energy measurement.

step-reboot JSON:
{
  "schema_version":1, "product":"beluga", "hw_id":10,
  "serial":"231aef53", "candidate_id":"...",
  "qualification_id":"...", "source":"powerd-boundary",
  "events":[
    {"sequence":1,"before_boot_id":"uuid","after_boot_id":"uuid",
     "before_step_count":N,"after_step_count":N,
     "before_unix_ms":N,"after_unix_ms":N,
     "before_service_sha256":"64-hex",
     "after_service_sha256":"64-hex",
     "service_truth":"pass","display_off":true}
  ]
}

Optional calibrated laboratory meter JSON requires:
{
  "source":"external-meter", "unit":"mA",
  "meter":{
    "asset_id":"...", "manufacturer":"...", "model":"...",
    "serial_number":"...", "firmware":"...",
    "calibration_certificate_id":"...",
    "calibration_certificate_sha256":"64-hex",
    "calibration_valid_from_unix_ms":N,
    "calibration_valid_until_unix_ms":N
  },
  "sampling":{"max_gap_seconds":300},
  "average_discharge_ma":1.50,
  "samples":[{"sequence":1,"unix_ms":N,"current_ma":1.50}]
}

watchdog JSON additionally requires no ADB/wireless polling and:
{
  "source":"external-independent-watchdog",
  "watchdog_id":"...",
  "attestation":{
    "independent_from_adb":true, "adb_disconnected":true,
    "charger_disconnected":true, "charging_event_count":0,
    "adb_poll_attempts":0, "network_poll_attempts":0
  },
  "recovery":{
    "independent_from_adb":true, "ready":true,
    "path_id":"...", "events":[], "event_count":0
  },
  "residency":{"resident_seconds":N,"expected_seconds":N},
  "heartbeats":[{"sequence":1,"unix_ms":N}]
}

HR JSON additionally requires:
{
  "source":"sensorfw", "cadence_seconds":600,
  "samples":[{
    "sample_id":"...", "window_index":N, "unix_ms":N,
    "source_ts_ms":N, "value_bpm":N, "quality":0
  }],
  "misses":[{"window_index":N,"unix_ms":N,"reason":"..."}],
  "duplicates_rejected":[{
    "event_id":"...", "window_index":N, "source_ts_ms":N
  }],
  "summary":{
    "expected_windows":N, "valid_count":N, "miss_count":N,
    "duplicates_rejected_count":N, "attempt_count":N
  }
}

The manual-evidence file is either strict flat JSON (the same common fields)
or flat key=value INI. It additionally contains:

  schema_version=1, source=powerd
  hike_ui_closed=pass, recording_continued=pass, hike_persisted=pass
  hike_session_id=TOKEN, hike_ui_closed_unix_ms=N
  hike_first_heartbeat_unix_ms=N, hike_last_heartbeat_unix_ms=N
  hike_first_sample_sequence=N, hike_last_sample_sequence=N
  hike_persisted_sha256=64-hex canonical powerd workout/sample payload hash
  button_wake=pass, charger_restore=pass, alarm_wake=pass, mce_recovery=pass

The verifier recomputes observed battery depletion, optional calibrated-meter
discharge, suspend residency, HR outcome accounting and input hashes rather
than trusting declared summaries. A single required missing, duplicate,
mismatched, unbound, expired or out-of-window fact fails.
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

require_arg() {
    local option=$1 value=$2
    [[ -n "$value" ]] || fatal "$option requires a value"
}

safe_identity() {
    [[ "$1" =~ ^[A-Za-z0-9._:+/-]+$ && "$1" != /* ]]
}

safe_boot_id() {
    [[ "$1" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]]
}

require_regular_file() {
    local path=$1 description=$2
    [[ -f "$path" && ! -L "$path" && -r "$path" && -s "$path" ]] ||
        fatal "$description is missing, empty, unsafe or unreadable: $path"
}

cleanup() {
    local rc=$?
    trap - EXIT
    if [[ -n "$work_dir" && -d "$work_dir" ]]; then
        rm -rf -- "$work_dir"
    fi
    exit "$rc"
}
trap cleanup EXIT

strict_json() {
    local file=$1
    python3 - "$file" <<'PY' || fatal "JSON has duplicate keys or invalid syntax: $file"
import json
import sys

class DuplicateKey(ValueError):
    pass

def no_duplicates(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise DuplicateKey(key)
        result[key] = value
    return result

def no_constants(value):
    raise ValueError(value)

with open(sys.argv[1], "r", encoding="utf-8") as stream:
    json.load(stream, object_pairs_hook=no_duplicates, parse_constant=no_constants)
PY
}

sha256_file() {
    sha256sum "$1" | awk '{print $1}'
}

verify_sha256_sidecar() {
    local file=$1 sidecar="$1.sha256" description=$2
    local expected listed actual
    local -a lines=()
    require_regular_file "$sidecar" "$description checksum sidecar"
    mapfile -t lines <"$sidecar"
    ((${#lines[@]} == 1)) ||
        fatal "$description checksum sidecar must contain exactly one line"
    [[ "${lines[0]}" =~ ^([[:xdigit:]]{64})[[:space:]]+(\*?)([^[:space:]]+)$ ]] ||
        fatal "$description checksum sidecar has invalid sha256sum syntax"
    expected="${BASH_REMATCH[1],,}"
    listed="${BASH_REMATCH[3]}"
    listed="${listed#./}"
    [[ "$listed" == "${file##*/}" ]] ||
        fatal "$description checksum sidecar names '$listed'"
    actual="$(sha256_file "$file")"
    [[ "$actual" == "$expected" ]] ||
        fatal "$description checksum mismatch"
}

plan_value() {
    local file=$1 key=$2
    awk -v key="$key" '
        {
            line=$0
            sub(/^[[:space:]]+/, "", line)
            split_at=index(line, "=")
            if (split_at > 0 && substr(line, 1, split_at-1) == key) {
                if (++count > 1) exit 2
                value=substr(line, split_at+1)
            }
        }
        END { if (count != 1) exit 1; print value }
    ' "$file"
}

runtime_metric() {
    local file=$1 key=$2
    awk -F '\t' -v key="$key" '
        $1 == "metric" && $2 == key {
            if (++count > 1) exit 2
            value=$3
        }
        END { if (count != 1) exit 1; print value }
    ' "$file"
}

runtime_field() {
    local file=$1 category=$2 name=$3 field=$4
    awk -F '\t' -v category="$category" -v name="$name" -v field="$field" '
        $1 == category && $2 == name && $3 == field {
            if (++count > 1) exit 2
            value=$4
        }
        END { if (count != 1) exit 1; print value }
    ' "$file"
}

require_runtime_metric() {
    local file=$1 key=$2 expected=$3 actual
    actual="$(runtime_metric "$file" "$key")" ||
        fatal "$file metric '$key' is missing or ambiguous"
    [[ "$actual" == "$expected" ]] ||
        fatal "$file metric '$key' is '$actual', expected '$expected'"
}

require_runtime_field() {
    local file=$1 category=$2 name=$3 field=$4 expected=$5 actual
    actual="$(runtime_field "$file" "$category" "$name" "$field")" ||
        fatal "$file $category '$name' $field is missing or ambiguous"
    [[ "$actual" == "$expected" ]] ||
        fatal "$file $category '$name' $field is '$actual', expected '$expected'"
}

require_post_offline_pair() {
    local runtime=$1 subsystem=$2
    local state hw_state reason hw_reason expected_verified
    state="$(runtime_field "$runtime" state "$subsystem" state)" ||
        fatal "$subsystem terminal state is missing"
    reason="$(runtime_field "$runtime" state "$subsystem" reason)" ||
        fatal "$subsystem terminal reason is missing"
    hw_state="$(runtime_field "$runtime" state "hardware-$subsystem" state)" ||
        fatal "hardware-$subsystem terminal state is missing"
    hw_reason="$(runtime_field "$runtime" state "hardware-$subsystem" reason)" ||
        fatal "hardware-$subsystem terminal reason is missing"
    case "$subsystem" in
        wifi) expected_verified=wcnss-pil-offline-collapse-verified ;;
        audio) expected_verified=adsp-pil-offline-collapse-verified ;;
        modem) expected_verified=modem-pil-offline-collapse-verified ;;
        *) fatal "unsupported post-OFFLINE subsystem: $subsystem" ;;
    esac
    if [[ "$state" == "inactive" && "$hw_state" == "inactive" &&
          "$reason" == "consumers-stopped-hardware-stopped" &&
          "$hw_reason" == "$expected_verified" ]]; then
        return 0
    fi
    if [[ "$state" == "degraded" && "$hw_state" == "degraded" &&
          "$hw_reason" == "$subsystem-collapse-"* &&
          "$reason" == "consumers-stopped;hardware-degraded:$hw_reason" ]]; then
        return 0
    fi
    fatal "$subsystem terminal pair is not post-OFFLINE: state=$state reason=$reason hardware=$hw_state/$hw_reason"
}

print_plan() {
    cat <<EOF
HOST-ONLY 168-HOUR EVIDENCE PLAN
  serial=$serial candidate=$candidate_id run=$run_id
  expected_boot_id=$expected_boot_id
  start-final=$start_final
  end-final=$end_final
  battery-checkpoints=${battery_checkpoints_json:-not-supplied}
  meter=${meter_json:-not-supplied}
  watchdog=$watchdog_json hr=$hr_json
  step-reboots=$step_reboot_json
  hike/manual=$manual_evidence
  start-archive=$start_data_archive
  end-archive=$end_data_archive
  source-identity=$source_identity
  candidate inputs:
    rootfs=$rootfs boot=$boot manifest=$image_manifest
    kernel=$kernel_config revisions=$source_revisions fence=$source_fence
Checks:
  1. exact internal/external SHA-256 manifests and no symlinks/ambiguity
  2. exact serial/candidate/run/boot and 604800+ second boundary identity
  3. start/end final-service Week/off/terminal state and no retries/transitions
  4. observed on-watch battery start/end percentage; end > 0 and non-increasing
  5. optional periodic percentage checkpoints, if retained
  6. optional calibrated meter samples, <=300 s gaps, recomputed <=1.79 mA
  7. independent watchdog: no ADB/network/charger polling or recovery event
  8. independent physical recovery readiness and 97% watchdog residency
  9. APSS suspend residency >=97%
 10. no active runtime/HR lease, SensorFW HR >=90%, counters consistent
 11. two chained reboot step proofs plus the 168-hour monotonic step delta
 12. real archived powerd hike rows persisted while the UI was closed
 13. manual button/charger/alarm/MCE equivalence all pass
No ADB, fastboot, device, flash, reboot, meter or user-data command is issued.
EOF
}

validate_artifact_record() {
    local label=$1 path=$2 expected_hash expected_size actual_hash actual_size
    require_regular_file "$path" "$label artifact"
    expected_hash="$(jq -er --arg label "$label" \
        '.artifacts[$label].sha256' "$source_identity")" ||
        fatal "source identity lacks $label hash"
    expected_size="$(jq -er --arg label "$label" \
        '.artifacts[$label].size_bytes' "$source_identity")" ||
        fatal "source identity lacks $label size"
    [[ "$expected_hash" =~ ^[0-9a-f]{64}$ &&
       "$expected_size" =~ ^[0-9]+$ ]] ||
        fatal "source identity has invalid $label metadata"
    actual_hash="$(sha256_file "$path")"
    actual_size="$(stat -Lc '%s' "$path")"
    [[ "$actual_hash" == "$expected_hash" &&
       "$actual_size" == "$expected_size" ]] ||
        fatal "$label artifact does not match the source identity"
}

validate_source_identity() {
    require_regular_file "$source_identity" "source identity"
    strict_json "$source_identity"
    verify_sha256_sidecar "$source_identity" "source identity"
    jq -e --arg serial "$serial" --arg candidate "$candidate_id" \
        --arg run "$run_id" --arg boot "$expected_boot_id" '
        .schema_version == 1 and
        .product == "beluga" and .hw_id == 10 and
        .serial == $serial and .candidate_id == $candidate and
        .run_id == $run and .boot_id == $boot and
        (.started_unix_ms | type == "number" and . == floor and . > 0) and
        (.ended_unix_ms | type == "number" and . == floor and . > 0) and
        ((.ended_unix_ms - .started_unix_ms) > 0) and
        (((.ended_unix_ms - .started_unix_ms) % 1000) == 0) and
        (.duration_seconds | type == "number" and . == floor and . >= 604800) and
        .duration_seconds ==
            ((.ended_unix_ms - .started_unix_ms) / 1000) and
        (.artifacts | type == "object") and
        (.evidence | type == "object")
    ' "$source_identity" >/dev/null ||
        fatal "source identity header or 168-hour boundaries are invalid"
    identity_start_ms="$(jq -er '.started_unix_ms' "$source_identity")"
    identity_end_ms="$(jq -er '.ended_unix_ms' "$source_identity")"
    duration_seconds="$(jq -er '.duration_seconds' "$source_identity")"
    for field in \
        start_final_sha256sum_manifest end_final_sha256sum_manifest \
        watchdog_json hr_json \
        step_reboot_json manual_evidence \
        start_data_archive start_data_archive_sidecar \
        end_data_archive end_data_archive_sidecar; do
        jq -er --arg field "$field" \
            '.evidence[$field] | strings | select(test("^[0-9a-f]{64}$"))' \
            "$source_identity" >/dev/null ||
            fatal "source identity evidence hash is missing: $field"
    done
    if [[ -n "$battery_checkpoints_json" ]]; then
        jq -er '
            .evidence.battery_checkpoints_json | strings |
            select(test("^[0-9a-f]{64}$"))
        ' "$source_identity" >/dev/null ||
            fatal "source identity evidence hash is missing: battery_checkpoints_json"
    fi
    if [[ -n "$meter_json" ]]; then
        for field in meter_json meter_calibration; do
            jq -er --arg field "$field" '
                .evidence[$field] | strings |
                select(test("^[0-9a-f]{64}$"))
            ' "$source_identity" >/dev/null ||
                fatal "source identity evidence hash is missing: $field"
        done
    fi
    validate_artifact_record rootfs "$rootfs"
    validate_artifact_record boot "$boot"
    validate_artifact_record image_manifest "$image_manifest"
    validate_artifact_record kernel_config "$kernel_config"
    validate_artifact_record source_revisions "$source_revisions"
    validate_artifact_record source_fence "$source_fence"
}

validate_source_fence() {
    local line scope path type mode hash target extra count=0 revisions=0
    local required
    declare -A seen=()
    verify_sha256_sidecar "$source_fence" "source fence"
    while IFS=$'\t' read -r scope path type mode hash target extra; do
        [[ -n "$scope" ]] || continue
        [[ -z "$extra" ]] ||
            fatal "source fence contains too many fields at line $scope"
        [[ "$scope" == "source" || "$scope" == "metadata" ]] ||
            fatal "source fence has invalid scope: $scope"
        [[ -n "$path" && "$path" != /* && "$path" != *"/../"* &&
           "$path" != *"/./"* && "$path" != *$'\n'* ]] ||
            fatal "source fence contains an unsafe path"
        [[ -z "${seen[$path]:-}" ]] ||
            fatal "source fence repeats path: $path"
        seen["$path"]=1
        count=$((count + 1))
        [[ "$mode" =~ ^[0-7]{3,4}$ ]] ||
            fatal "source fence has invalid mode for $path"
        case "$type" in
            file)
                [[ "$hash" =~ ^[0-9a-f]{64}$ && "$target" == "-" ]] ||
                    fatal "source fence file record is invalid: $path"
                ;;
            directory|symlink)
                [[ "$hash" == "-" && -n "$target" ]] ||
                    fatal "source fence $type record is invalid: $path"
                ;;
            *) fatal "source fence has unsupported type: $type" ;;
        esac
        seen["$scope:$path"]=1
        if [[ "$scope" == "metadata" && "$path" == "source-revisions.tsv" ]]; then
            [[ "$hash" == "$(sha256_file "$source_revisions")" ]] ||
                fatal "source fence does not bind the source revisions"
            revisions=$((revisions + 1))
        fi
    done <"$source_fence"
    ((count > 0 && revisions == 1)) ||
        fatal "source fence lacks one unique source-revisions identity record"
    for required in \
        "metadata:BATTERY_PLAN.md" \
        "metadata:asteroid/build/conf/bblayers.conf" \
        "metadata:asteroid/build/conf/local.conf" \
        "metadata:source-revisions.tsv" \
        "source:bolide-powerd/src/subsystemcontroller.cpp" \
        "source:bolide-powerd/src/sensorfwbackend.cpp" \
        "source:bolide-powerd/src/workoutcontroller.cpp" \
        "source:meta-bolide/recipes-core/image/asteroid-image.bbappend" \
        "source:asteroid/scripts/assert-beluga-final-services.sh" \
        "source:asteroid/scripts/verify-beluga-168h-evidence.sh"; do
        [[ -n "${seen[$required]:-}" ]] ||
            fatal "source fence omits required battery surface: $required"
    done
}

validate_source_revisions() {
    local path commit remote extra line=0
    declare -A seen=()
    while IFS=$'\t' read -r path commit remote extra; do
        line=$((line + 1))
        if ((line == 1)); then
            [[ "$path" == "path" && "$commit" == "commit" &&
               "$remote" == "remote" && -z "$extra" ]] ||
                fatal "source revisions header is invalid"
            continue
        fi
        [[ -n "$path" ]] || fatal "source revisions contains an empty path"
        [[ -z "$extra" && "$path" != /* && "$path" != *"/../"* &&
           "$path" != *"/./"* ]] ||
            fatal "source revisions row is unsafe or ambiguous"
        [[ -z "${seen[$path]:-}" ]] ||
            fatal "source revisions repeats path: $path"
        seen["$path"]=1
        [[ "$commit" =~ ^[0-9a-f]{40}$ ]] ||
            fatal "source revisions commit is invalid for $path"
        [[ "$remote" =~ ^https://[^[:space:]]+$ ]] ||
            fatal "source revisions remote is invalid for $path"
    done <"$source_revisions"
    ((line > 1)) || fatal "source revisions has no component identities"
    [[ -n "${seen[asteroid]:-}" ]] ||
        fatal "source revisions does not identify the asteroid component"
}

validate_hash_bound() {
    local label=$1 path=$2 field=$3 expected actual
    require_regular_file "$path" "$label"
    expected="$(jq -er --arg field "$field" '.evidence[$field]' \
        "$source_identity")" || fatal "source identity lacks $label hash"
    actual="$(sha256_file "$path")"
    [[ "$actual" == "$expected" ]] ||
        fatal "$label is not bound by the source identity"
}

validate_final_manifest() {
    local directory=$1 label=$2 expected_hash artifact
    [[ -d "$directory" && ! -L "$directory" ]] ||
        fatal "$label final-service evidence is not a safe directory"
    [[ "$(stat -c '%a' "$directory")" == "700" ]] ||
        fatal "$label final-service evidence directory is not mode 0700"
    local -a expected=(
        00-read-plan.txt
        10-runtime.tsv
        11-powerd-state.json
        12-mce-display.txt
        SHA256SUMS
        assertions.txt
    )
    local -a actual=()
    local -a checksum_lines=()
    mapfile -t actual < <(
        find "$directory" -mindepth 1 -maxdepth 1 -printf '%f\n' |
            LC_ALL=C sort
    )
    ((${#actual[@]} == ${#expected[@]})) ||
        fatal "$label final-service evidence has missing or extra entries"
    mapfile -t expected < <(printf '%s\n' "${expected[@]}" | LC_ALL=C sort)
    for index in "${!expected[@]}"; do
        [[ "${actual[$index]}" == "${expected[$index]}" ]] ||
            fatal "$label final-service evidence has an unexpected entry: ${actual[$index]}"
    done
    for artifact in "${expected[@]}"; do
        [[ -f "$directory/$artifact" && ! -L "$directory/$artifact" &&
           -r "$directory/$artifact" ]] ||
            fatal "$label final-service artifact is unsafe: $artifact"
        [[ "$(stat -c '%a' "$directory/$artifact")" == "600" ]] ||
            fatal "$label final-service artifact is not mode 0600: $artifact"
    done
    mapfile -t checksum_lines <"$directory/SHA256SUMS"
    ((${#checksum_lines[@]} == 5)) ||
        fatal "$label SHA256SUMS must cover exactly five evidence files"
    declare -A seen=()
    local line hash name
    for line in "${checksum_lines[@]}"; do
        [[ "$line" =~ ^([0-9a-f]{64})[[:space:]]+(\*?)([^[:space:]]+)$ ]] ||
            fatal "$label SHA256SUMS has invalid syntax"
        hash="${BASH_REMATCH[1]}"
        name="${BASH_REMATCH[3]}"
        [[ "$name" != */* && "$name" != "$directory/SHA256SUMS" &&
           -n "$name" ]] ||
            fatal "$label SHA256SUMS has an unsafe filename"
        [[ -z "${seen[$name]:-}" ]] ||
            fatal "$label SHA256SUMS repeats $name"
        seen["$name"]=1
    done
    for artifact in 00-read-plan.txt 10-runtime.tsv 11-powerd-state.json \
        12-mce-display.txt assertions.txt; do
        [[ -n "${seen[$artifact]:-}" ]] ||
            fatal "$label SHA256SUMS omits $artifact"
    done
    (cd "$directory" && sha256sum --quiet --strict -c SHA256SUMS) \
        >/dev/null 2>&1 ||
        fatal "$label final-service evidence checksum verification failed"
    expected_hash="$(jq -er \
        --arg field "${label}_final_sha256sum_manifest" \
        '.evidence[$field]' "$source_identity")"
    [[ "$expected_hash" == "$(sha256_file "$directory/SHA256SUMS")" ]] ||
        fatal "$label SHA256SUMS is not bound by the source identity"
}

validate_assertions() {
    local file=$1 label=$2 assertion
    local -a required=(
        "PASS boot_id exact"
        "PASS required units loaded/active and optional units not active"
        "PASS WCNSS/audio/modem terminal truth matches raw PIL state"
        "PASS touch inactive with exact cyttsp driver/gesture"
        "PASS suspend active and autosleep mem"
        "PASS MCE unit is masked while the compatibility name is powerd-owned and off"
        "PASS on-watch battery percentage is available and charging is false"
        "PASS lifecycle Week display/input off with warm user residency and path ordering"
        "PASS audio modules=0, wlan modules=0, loader=0-or-missing"
        "PASS one online CPU0 using schedutil"
        "PASS powerd subsystem reconciliation settled without retries"
    )
    [[ "$(wc -l <"$file")" -eq "${#required[@]}" ]] ||
        fatal "$label assertions.txt has missing or extra outcomes"
    for assertion in "${required[@]}"; do
        [[ "$(grep -Fxc "$assertion" "$file")" -eq 1 ]] ||
            fatal "$label assertion is missing or ambiguous: $assertion"
    done
}

validate_final_state() {
    local directory=$1 label=$2 capture_ms boot runtime powerd mce actual
    local plan="$directory/00-read-plan.txt"
    runtime="$directory/10-runtime.tsv"
    powerd="$directory/11-powerd-state.json"
    mce="$directory/12-mce-display.txt"

    validate_assertions "$directory/assertions.txt" "$label"
    [[ "$(plan_value "$plan" plan_format 2>/dev/null || true)" == \
       "beluga-final-services-v1" ]] ||
        fatal "$label final-service plan format is missing"
    for pair in \
        "serial:$serial" \
        "candidate_id:$candidate_id" \
        "run_id:$run_id" \
        "expected_boot_id:$expected_boot_id"; do
        key="${pair%%:*}"
        expected="${pair#*:}"
        actual="$(plan_value "$plan" "$key")" ||
            fatal "$label final-service plan key '$key' is missing or ambiguous"
        [[ "$actual" == "$expected" ]] ||
            fatal "$label final-service plan $key mismatches '$expected'"
    done

    strict_json "$powerd"
    require_runtime_metric "$runtime" product beluga
    require_runtime_metric "$runtime" serial "$serial"
    require_runtime_metric "$runtime" hw_id 10
    require_runtime_metric "$runtime" boot_id "$expected_boot_id"
    require_runtime_metric "$runtime" autosleep mem
    require_runtime_metric "$runtime" wake_lock_count 0
    require_runtime_metric "$runtime" mce_mux_present 0
    require_runtime_metric "$runtime" cpu_online 0
    require_runtime_metric "$runtime" online_cpu_count 1
    require_runtime_metric "$runtime" cpu0_governor schedutil
    require_runtime_metric "$runtime" wlan_module_count 0
    require_runtime_metric "$runtime" audio_module_count 0
    require_runtime_metric "$runtime" audio_loader_count 0
    actual="$(runtime_metric "$runtime" adsp_loader_control)" ||
        fatal "$label ADSP loader control is missing"
    [[ "$actual" == "0" || "$actual" == "missing" ]] ||
        fatal "$label ADSP loader control is nonterminal: $actual"
    require_runtime_metric "$runtime" wcnss_state OFFLINE
    require_runtime_metric "$runtime" modem_state OFFLINE
    require_runtime_metric "$runtime" rmt_storage stopped
    require_runtime_metric "$runtime" touch_driver cyttsp5_i2c_adapter
    require_runtime_metric "$runtime" touch_easy 0
    require_runtime_metric "$runtime" touch_gesture 0x01
    actual="$(runtime_metric "$runtime" touch_sleep)" ||
        fatal "$label touch sleep state is missing"
    [[ "$actual" == "on" || "$actual" == "off" ]] ||
        fatal "$label touch sleep state is invalid"
    require_runtime_metric "$runtime" path_after_count 0
    require_runtime_metric "$runtime" lifecycle_desired off
    require_runtime_metric "$runtime" lifecycle_applied off
    require_runtime_metric "$runtime" lifecycle_mode week
    require_runtime_metric "$runtime" user_linger yes
    require_runtime_metric "$runtime" user_unit_state active
    require_runtime_metric "$runtime" user_shell_state 's "active"'
    require_runtime_metric "$runtime" compositor_owner true
    require_runtime_metric "$runtime" compositor_interface true

    capture_ms="$(runtime_metric "$runtime" captured_epoch_ms)" ||
        fatal "$label captured boundary timestamp is missing"
    [[ "$capture_ms" =~ ^[0-9]+$ && "$capture_ms" -gt 0 ]] ||
        fatal "$label captured boundary timestamp is invalid"
    if [[ "$label" == "start" ]]; then
        start_capture_ms="$capture_ms"
        start_boot_id="$(runtime_metric "$runtime" boot_id)"
    else
        end_capture_ms="$capture_ms"
        end_boot_id="$(runtime_metric "$runtime" boot_id)"
    fi

    local metric
    for metric in uptime_seconds suspend_success suspend_fail \
        suspend_failed_freeze suspend_failed_prepare suspend_failed_suspend \
        suspend_failed_resume rpm_apss_xo_ticks; do
        actual="$(runtime_metric "$runtime" "$metric")" ||
            fatal "$label metric '$metric' is missing"
        if [[ "$metric" == "uptime_seconds" ]]; then
            [[ "$actual" =~ ^[0-9]+([.][0-9]+)?$ ]] ||
                fatal "$label uptime_seconds is invalid"
        else
            [[ "$actual" =~ ^[0-9]+$ ]] ||
                fatal "$label $metric is not a nonnegative integer"
        fi
    done

    for unit in \
        dsme.service android-init.service usb-moded.service \
        android-tools-adbd.service bolide-powerd.service \
        suspend-helper.service bolide-user-lifecycle-init.service \
        bolide-user-warm.service; do
        require_runtime_field "$runtime" unit "$unit" LoadState loaded
        require_runtime_field "$runtime" unit "$unit" UnitFileState enabled
        require_runtime_field "$runtime" unit "$unit" ActiveState active
    done
    require_runtime_field "$runtime" unit mce.service LoadState masked
    require_runtime_field "$runtime" unit mce.service UnitFileState masked
    require_runtime_field "$runtime" unit mce.service ActiveState inactive
    require_runtime_field "$runtime" unit bolide-user-policy.path LoadState loaded
    require_runtime_field "$runtime" unit bolide-user-policy.path UnitFileState enabled
    require_runtime_field "$runtime" unit bolide-user-policy.path ActiveState active
    require_runtime_field "$runtime" unit bolide-user-policy.path SubState waiting
    require_runtime_field "$runtime" unit user@1000.service ActiveState active
    require_runtime_metric "$runtime" user_linger yes
    require_runtime_metric "$runtime" user_unit_state active
    for unit in bolide-user-policy.service \
        bolide-user-restore.service; do
        require_runtime_field "$runtime" unit "$unit" ActiveState inactive
    done
    for unit in \
        bolide-subsystem@wifi.service bolide-hardware@wifi.service \
        bolide-subsystem@audio.service bolide-hardware@audio.service \
        bolide-subsystem@modem.service bolide-hardware@modem.service \
        bolide-subsystem@touch.service bolide-hardware@touch.service; do
        require_runtime_field "$runtime" unit "$unit" LoadState loaded
        actual="$(runtime_field "$runtime" unit "$unit" ActiveState)" ||
            fatal "$label $unit ActiveState is missing"
        [[ "$actual" == "inactive" || "$actual" == "failed" ]] ||
            fatal "$label $unit is not terminally inactive/failed"
    done
    require_post_offline_pair "$runtime" wifi
    require_post_offline_pair "$runtime" audio
    require_post_offline_pair "$runtime" modem
    require_runtime_field "$runtime" state touch state inactive
    require_runtime_field "$runtime" state touch reason \
        consumers-stopped-hardware-stopped
    require_runtime_field "$runtime" state hardware-touch state inactive
    require_runtime_field "$runtime" state hardware-touch reason stopped
    require_runtime_field "$runtime" state suspend state active
    require_runtime_field "$runtime" state suspend reason \
        autosleep-native-powerd-compositor-ready

    jq -e --argjson boundary "$capture_ms" '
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
        .subsystems.sensor_startup_reset_complete == true and
        .subsystems.transitioning == false and
        .subsystems.retry_pending == false and
        .subsystems.async_retry_pending == false and
        .subsystems.async_attempts == 0 and
        .subsystems.last_error == "" and
        ((.subsystems.states.wifi.state == "inactive" and
          .subsystems.states.wifi.hardware_state == "inactive") or
         (.subsystems.states.wifi.state == "degraded" and
          .subsystems.states.wifi.hardware_state == "degraded" and
          (.subsystems.states.wifi.hardware_reason |
              startswith("wifi-collapse-")) and
          .subsystems.states.wifi.reason ==
            ("consumers-stopped;hardware-degraded:" +
             .subsystems.states.wifi.hardware_reason))) and
        ((.subsystems.states.audio.state == "inactive" and
          .subsystems.states.audio.hardware_state == "inactive") or
         (.subsystems.states.audio.state == "degraded" and
          .subsystems.states.audio.hardware_state == "degraded" and
          (.subsystems.states.audio.hardware_reason |
              startswith("audio-collapse-")) and
          .subsystems.states.audio.reason ==
            ("consumers-stopped;hardware-degraded:" +
             .subsystems.states.audio.hardware_reason))) and
        ((.subsystems.states.modem.state == "inactive" and
          .subsystems.states.modem.hardware_state == "inactive") or
         (.subsystems.states.modem.state == "degraded" and
          .subsystems.states.modem.hardware_state == "degraded" and
          (.subsystems.states.modem.hardware_reason |
              startswith("modem-collapse-")) and
          .subsystems.states.modem.reason ==
            ("consumers-stopped;hardware-degraded:" +
             .subsystems.states.modem.hardware_reason))) and
        .subsystems.states.touch.state == "inactive" and
        .subsystems.states.touch.hardware_state == "inactive" and
        .subsystems.states.sensors.state == "active" and
        .subsystems.states.sensors.hardware_state == "active" and
        .user_lifecycle.started == true and
        .user_lifecycle.startup_reconstruction_pending == false and
        .user_lifecycle.system_wake_pending == false and
        .user_lifecycle.warmup_pending == false and
        .user_lifecycle.mce_retry_scheduled == false and
        .user_lifecycle.mode == "week" and
        .user_lifecycle.desired == "off" and
        .user_lifecycle.applied == "off" and
        .user_lifecycle.stop_lock_present == false and
        .workout.active == false and
        .workout.paused == false and
        .health.running == true and
        .health.workout_active == false and
        .health.hr_sampling_mode == "ten_minute_burst" and
        .health.hr_burst_active == false and
        .health.hr_cadence_seconds == 600 and
        .health.hr_wake_alarm_armed == true and
        .health.hr_wake_alarm_fault == "" and
        .health.step_recovery_cadence_seconds == 600 and
        .health.step_recovery_coalesced == true and
        (.health.hr_misses | type == "number" and . == floor and . >= 0) and
        (.health.hr_duplicates_rejected |
            type == "number" and . == floor and . >= 0) and
        (.health.last_step_counter |
            type == "number" and . == floor and . >= 0) and
        (.health.step_source == "stepcountersensor" or
         .health.step_source == "sensorfw") and
        .sensors.backend == "sensorfw" and
        .sensors.backend_ready == true and
        (.sensors.pending_sensor_states |
            type == "array" and length == 0) and
        (.sensors.leases | type == "array") and
        ([.sensors.leases[] |
          select(.sensor == "step_count" and
                 .caller == "bolide-powerd-health" and
                 .purpose == "daily-hardware-step-counter")]
         | length == 1) and
        ([.sensors.leases[] |
          select(.sensor != "step_count" or
                 .caller != "bolide-powerd-health" or
                 .purpose != "daily-hardware-step-counter")]
         | all(.[];
               (.lease_id | type == "string" and length > 0) and
               (.expires_at_ms | type == "number" and . <= $boundary)))
    ' "$powerd" >/dev/null ||
        fatal "$label powerd final state is not unambiguous Week/off terminal truth"

    local mce_owner powerd_owner
    mce_owner="$(
        awk '/^owner$/{wanted=1; next}
             wanted && /string/{print; exit}' "$mce"
    )"
    powerd_owner="$(
        awk '/^powerd-owner$/{wanted=1; next}
             wanted && /string/{print; exit}' "$mce"
    )"
    [[ "$(grep -Fxc 'owner' "$mce")" -eq 1 &&
       "$(grep -Fxc 'powerd-owner' "$mce")" -eq 1 &&
       "$(grep -Fxc 'display' "$mce")" -eq 1 &&
       "$mce_owner" == "$powerd_owner" &&
       -n "$(grep -E '^[[:space:]]*string ":1\.[0-9]+"$' \
           <<<"$mce_owner")" &&
       "$(grep -Fc 'string "off"' "$mce")" -eq 1 ]] ||
        fatal "$label powerd-owned MCE compatibility evidence is missing or ambiguous"

    if [[ "$label" == "start" ]]; then
        start_battery_percent="$(jq -er '.battery.level' "$powerd")"
        start_hr_misses="$(jq -er '.health.hr_misses' "$powerd")"
        start_hr_duplicates="$(jq -er '.health.hr_duplicates_rejected' \
            "$powerd")"
        start_steps="$(jq -er '.health.last_step_counter' "$powerd")"
    else
        end_battery_percent="$(jq -er '.battery.level' "$powerd")"
        end_hr_misses="$(jq -er '.health.hr_misses' "$powerd")"
        end_hr_duplicates="$(jq -er '.health.hr_duplicates_rejected' \
            "$powerd")"
        end_steps="$(jq -er '.health.last_step_counter' "$powerd")"
    fi
}

validate_final_boundaries() {
    local start_before end_after audit_delta
    [[ "$start_boot_id" == "$expected_boot_id" &&
       "$end_boot_id" == "$expected_boot_id" ]] ||
        fatal "final-service boot identity did not remain continuous"
    start_before=$((identity_start_ms - start_capture_ms))
    end_after=$((end_capture_ms - identity_end_ms))
    ((start_before >= 0 && start_before <= 300000)) ||
        fatal "start final-service capture is outside the 300-second boundary"
    ((end_after >= 0 && end_after <= 300000)) ||
        fatal "end final-service capture is outside the 300-second boundary"
    audit_delta=$(((end_capture_ms - start_capture_ms) / 1000))
    ((audit_delta >= duration_seconds)) ||
        fatal "start/end final-service capture span is shorter than 168 hours"
    ((end_steps >= start_steps)) ||
        fatal "hardware step counter regressed"
    [[ "$start_battery_percent" =~ ^[0-9]+$ &&
       "$end_battery_percent" =~ ^[0-9]+$ ]] ||
        fatal "start/end on-watch battery percentage is invalid"
    ((start_battery_percent > 0 &&
       end_battery_percent > 0 &&
       end_battery_percent <= start_battery_percent)) ||
        fatal "battery percentage does not prove charge-free 168-hour endurance"
    battery_drop_percent=$((start_battery_percent - end_battery_percent))
}

validate_common_json() {
    local file=$1 description=$2
    strict_json "$file"
    jq -e --arg serial "$serial" --arg candidate "$candidate_id" \
        --arg run "$run_id" --arg boot "$expected_boot_id" \
        --argjson start "$identity_start_ms" --argjson end "$identity_end_ms" \
        --argjson duration "$duration_seconds" '
        .schema_version == 1 and
        .product == "beluga" and .hw_id == 10 and
        .serial == $serial and .candidate_id == $candidate and
        .run_id == $run and .boot_id == $boot and
        .started_unix_ms == $start and .ended_unix_ms == $end and
        .duration_seconds == $duration
    ' "$file" >/dev/null ||
        fatal "$description identity/boundary fields mismatch"
}

validate_battery_checkpoints() {
    if [[ -z "$battery_checkpoints_json" ]]; then
        battery_checkpoint_count=0
        return 0
    fi
    validate_common_json \
        "$battery_checkpoints_json" "battery checkpoints JSON"
    jq -e \
        --argjson start_level "$start_battery_percent" \
        --argjson end_level "$end_battery_percent" '
        . as $root |
        .source == "on-watch-battery-checkpoints" and
        .unit == "percent" and
        .measurement_kind == "observed-endurance" and
        .calibrated_current_or_energy == false and
        (.checkpoints | type == "array" and length > 0) and
        (all(range(0; $root.checkpoints | length);
            ($root.checkpoints[.].sequence == (. + 1)) and
            ($root.checkpoints[.].unix_ms |
                type == "number" and . == floor and
                . > $root.started_unix_ms and
                . < $root.ended_unix_ms) and
            ($root.checkpoints[.].battery_percent |
                type == "number" and . == floor and
                . <= $start_level and . >= $end_level) and
            ($root.checkpoints[.].capture_method |
                IN("manual-watch-display", "on-watch-persistent-log")))) and
        (all(range(1; $root.checkpoints | length);
            ($root.checkpoints[.].unix_ms >
                $root.checkpoints[.-1].unix_ms) and
            ($root.checkpoints[.].battery_percent <=
                $root.checkpoints[.-1].battery_percent)))
    ' "$battery_checkpoints_json" >/dev/null ||
        fatal "battery checkpoints are not monotonic observed percentage evidence"
    battery_checkpoint_count="$(
        jq -er '.checkpoints | length' "$battery_checkpoints_json"
    )"
}

validate_meter() {
    local integral calibration_hash
    validate_common_json "$meter_json" "meter JSON"
    jq -e '
        . as $root |
        .source == "external-meter" and
        .unit == "mA" and
        (.meter.asset_id | type == "string" and length > 0) and
        (.meter.manufacturer | type == "string" and length > 0) and
        (.meter.model | type == "string" and length > 0) and
        (.meter.serial_number | type == "string" and length > 0) and
        (.meter.firmware | type == "string" and length > 0) and
        (.meter.calibration_certificate_id |
            type == "string" and length > 0) and
        (.meter.calibration_certificate_sha256 |
            test("^[0-9a-f]{64}$")) and
        (.meter.calibration_valid_from_unix_ms |
            type == "number" and . == floor) and
        (.meter.calibration_valid_until_unix_ms |
            type == "number" and . == floor) and
        .meter.calibration_valid_from_unix_ms <= .started_unix_ms and
        .meter.calibration_valid_until_unix_ms >= .ended_unix_ms and
        .sampling.max_gap_seconds == 300 and
        (.average_discharge_ma |
            type == "number" and . >= 0) and
        (.samples | type == "array" and length > 1) and
        (.samples[0].unix_ms == .started_unix_ms) and
        (.samples[-1].unix_ms == .ended_unix_ms) and
        (all(range(0; $root.samples | length);
            ($root.samples[.].sequence == (. + 1)) and
            ($root.samples[.].unix_ms |
                type == "number" and . == floor) and
            ($root.samples[.].current_ma |
                type == "number" and . >= 0))) and
        (all(range(1; $root.samples | length);
            $root.samples[.].unix_ms > $root.samples[.-1].unix_ms and
            ($root.samples[.].unix_ms - $root.samples[.-1].unix_ms) <=
                300000))
    ' "$meter_json" >/dev/null ||
        fatal "meter identity, calibration or sample continuity is invalid"
    require_regular_file "$meter_calibration" "meter calibration certificate"
    strict_json "$meter_calibration"
    verify_sha256_sidecar "$meter_calibration" \
        "meter calibration certificate"
    calibration_hash="$(sha256_file "$meter_calibration")"
    [[ "$calibration_hash" == "$(jq -er '.meter.calibration_certificate_sha256' "$meter_json")" ]] ||
        fatal "meter calibration certificate hash does not match the meter JSON"
    jq -e --slurpfile meter "$meter_json" '
        .schema_version == 1 and
        .product == "beluga" and
        .serial == $meter[0].serial and
        .candidate_id == $meter[0].candidate_id and
        .run_id == $meter[0].run_id and
        .asset_id == $meter[0].meter.asset_id and
        .manufacturer == $meter[0].meter.manufacturer and
        .model == $meter[0].meter.model and
        .meter_serial_number == $meter[0].meter.serial_number and
        .certificate_id == $meter[0].meter.calibration_certificate_id and
        .valid_from_unix_ms ==
            $meter[0].meter.calibration_valid_from_unix_ms and
        .valid_until_unix_ms ==
            $meter[0].meter.calibration_valid_until_unix_ms and
        (.laboratory | type == "string" and length > 0)
    ' "$meter_calibration" >/dev/null ||
        fatal "meter calibration certificate identity or dates mismatch"

    integral="$(
        jq -er '
            .samples as $samples |
            (reduce range(0; ($samples | length) - 1) as $i
                (0;
                 . + ((($samples[$i].current_ma +
                        $samples[$i+1].current_ma) / 2) *
                      (($samples[$i+1].unix_ms -
                        $samples[$i].unix_ms) / 3600000))))
        ' "$meter_json"
    )"
    meter_average_ma="$(
        awk -v energy="$integral" -v seconds="$duration_seconds" \
            'BEGIN { printf "%.9f", energy / (seconds / 3600) }'
    )"
    awk -v declared="$(jq -r '.average_discharge_ma' "$meter_json")" \
        -v computed="$meter_average_ma" \
        'BEGIN { d=declared-computed; if (d<0) d=-d; exit !(d <= 0.01) }' ||
        fatal "declared meter average differs from recomputed discharge average"
    awk -v value="$meter_average_ma" \
        'BEGIN { exit !(value <= 1.79) }' ||
        fatal "computed average discharge $meter_average_ma mA exceeds 1.79 mA"
}

validate_watchdog() {
    local resident expected
    validate_common_json "$watchdog_json" "watchdog JSON"
    jq -e '
        . as $root |
        .source == "external-independent-watchdog" and
        (.watchdog_id | type == "string" and length > 0) and
        .attestation.independent_from_adb == true and
        .attestation.adb_disconnected == true and
        .attestation.charger_disconnected == true and
        .attestation.charging_event_count == 0 and
        .attestation.adb_poll_attempts == 0 and
        .attestation.network_poll_attempts == 0 and
        .recovery.independent_from_adb == true and
        .recovery.ready == true and
        (.recovery.path_id | type == "string" and length > 0) and
        .recovery.event_count == 0 and
        (.recovery.events | type == "array" and length == 0) and
        (.residency.resident_seconds |
            type == "number" and . == floor and . >= 0) and
        (.residency.expected_seconds |
            type == "number" and . == floor and
            . == $root.duration_seconds) and
        .residency.resident_seconds <= .residency.expected_seconds and
        (.heartbeats | type == "array" and length > 1) and
        .heartbeats[0].unix_ms == .started_unix_ms and
        .heartbeats[-1].unix_ms == .ended_unix_ms and
        (all(range(0; $root.heartbeats | length);
             $root.heartbeats[.].sequence == . + 1)) and
        (all(range(1; $root.heartbeats | length);
             $root.heartbeats[.].unix_ms >
                $root.heartbeats[.-1].unix_ms and
             ($root.heartbeats[.].unix_ms -
              $root.heartbeats[.-1].unix_ms) <=
                300000))
    ' "$watchdog_json" >/dev/null ||
        fatal "watchdog attestation, recovery or heartbeat continuity is invalid"
    resident="$(jq -er '.residency.resident_seconds' "$watchdog_json")"
    expected="$(jq -er '.residency.expected_seconds' "$watchdog_json")"
    watchdog_residency_percent="$(
        awk -v resident="$resident" -v expected="$expected" \
            'BEGIN { printf "%.6f", resident * 100 / expected }'
    )"
    awk -v value="$watchdog_residency_percent" \
        'BEGIN { exit !(value >= 97) }' ||
        fatal "watchdog residency $watchdog_residency_percent% is below 97%"
}

validate_suspend_residency() {
    local start_uptime end_uptime start_ticks end_ticks uptime_delta ticks_delta
    local start_runtime="$start_final/10-runtime.tsv"
    local end_runtime="$end_final/10-runtime.tsv"
    local counter start_value end_value
    start_uptime="$(runtime_metric "$start_runtime" uptime_seconds)"
    end_uptime="$(runtime_metric "$end_runtime" uptime_seconds)"
    uptime_delta="$(awk -v start="$start_uptime" -v end="$end_uptime" \
        'BEGIN { printf "%.6f", end-start }')"
    awk -v delta="$uptime_delta" -v expected="$duration_seconds" '
        BEGIN { exit !(delta >= expected && delta <= expected + 600) }
    ' || fatal "uptime delta does not bracket the complete run"
    start_ticks="$(runtime_metric "$start_runtime" rpm_apss_xo_ticks)"
    end_ticks="$(runtime_metric "$end_runtime" rpm_apss_xo_ticks)"
    ticks_delta=$((end_ticks - start_ticks))
    ((ticks_delta >= 0)) ||
        fatal "APSS suspend counter regressed"
    apss_residency_percent="$(
        awk -v ticks="$ticks_delta" -v seconds="$uptime_delta" '
            BEGIN { printf "%.6f", (ticks / 19200000) * 100 / seconds }
        '
    )"
    awk -v value="$apss_residency_percent" \
        'BEGIN { exit !(value >= 97) }' ||
        fatal "APSS suspend residency $apss_residency_percent% is below 97%"
    for counter in success fail failed_freeze failed_prepare failed_suspend \
        failed_resume; do
        start_value="$(runtime_metric "$start_runtime" "suspend_$counter")"
        end_value="$(runtime_metric "$end_runtime" "suspend_$counter")"
        ((end_value >= start_value)) ||
            fatal "suspend counter $counter regressed"
    done
    start_value="$(runtime_metric "$start_runtime" suspend_success)"
    end_value="$(runtime_metric "$end_runtime" suspend_success)"
    ((end_value > start_value)) ||
        fatal "suspend success counter shows no suspend activity"
}

validate_hr() {
    local expected_windows miss_delta duplicate_delta attempts
    validate_common_json "$hr_json" "HR JSON"
    expected_windows=$((duration_seconds / 600))
    jq -e --argjson expected "$expected_windows" '
        . as $root |
        .source == "sensorfw" and
        .cadence_seconds == 600 and
        .summary.expected_windows == $expected and
        (.samples | type == "array") and
        (.misses | type == "array") and
        (.duplicates_rejected | type == "array") and
        (.samples | length) == .summary.valid_count and
        (.misses | length) == .summary.miss_count and
        (.duplicates_rejected | length) ==
            .summary.duplicates_rejected_count and
        .summary.expected_windows ==
            (.summary.valid_count + .summary.miss_count) and
        .summary.attempt_count ==
            (.summary.valid_count + .summary.miss_count +
             .summary.duplicates_rejected_count) and
        ([.samples[].sample_id] | length) ==
            ([.samples[].sample_id] | unique | length) and
        ([.samples[].source_ts_ms] | length) ==
            ([.samples[].source_ts_ms] | unique | length) and
        ([.misses[].window_index] | length) ==
            ([.misses[].window_index] | unique | length) and
        ([.duplicates_rejected[].event_id] | length) ==
            ([.duplicates_rejected[].event_id] | unique | length) and
        (.summary.valid_count |
            type == "number" and . == floor and . >= 0) and
        (.summary.miss_count |
            type == "number" and . == floor and . >= 0) and
        (.summary.duplicates_rejected_count |
            type == "number" and . == floor and . >= 0) and
        (.summary.attempt_count |
            type == "number" and . == floor and . > 0) and
        all(.samples[];
            . as $sample |
            ($sample.sample_id | type == "string" and length > 0) and
            ($sample.window_index | type == "number" and . == floor and
                . >= 0 and . < $expected) and
            ($sample.unix_ms | type == "number" and . == floor and
                . >= $root.started_unix_ms and
                . <= $root.ended_unix_ms) and
            $sample.unix_ms >=
                ($root.started_unix_ms +
                 ($sample.window_index * 600000)) and
            $sample.unix_ms <
                ($root.started_unix_ms +
                (($sample.window_index + 1) * 600000)) and
            ($sample.source_ts_ms | type == "number" and . == floor and
                . >= $root.started_unix_ms and
                . <= $root.ended_unix_ms) and
            ($sample.value_bpm |
                type == "number" and . > 0 and . <= 300) and
            $sample.quality == 0) and
        all(.misses[];
            . as $miss |
            ($miss.window_index | type == "number" and . == floor and
                . >= 0 and . < $expected) and
            ($miss.unix_ms | type == "number" and . == floor and
                . >=
                    ($root.started_unix_ms +
                     ($miss.window_index * 600000)) and
                . < ($root.started_unix_ms +
                    (($miss.window_index + 1) * 600000))) and
            ($miss.reason | type == "string" and length > 0)) and
        (([.samples[].window_index] + [.misses[].window_index] |
            sort) == [range(0; $expected)]) and
        all(.duplicates_rejected[];
            . as $duplicate |
            ($duplicate.event_id | type == "string" and length > 0) and
            ($duplicate.window_index | type == "number" and . == floor and
                . >= 0 and . < $expected) and
            ($duplicate.source_ts_ms | type == "number" and . == floor and
                . >= $root.started_unix_ms and
                . <= $root.ended_unix_ms) and
            ([ $root.samples[].source_ts_ms ] |
                index($duplicate.source_ts_ms) != null))
    ' "$hr_json" >/dev/null ||
        fatal "HR samples, windows, misses or duplicate attestations are invalid"
    miss_delta=$((end_hr_misses - start_hr_misses))
    duplicate_delta=$((end_hr_duplicates - start_hr_duplicates))
    ((miss_delta >= 0 && duplicate_delta >= 0)) ||
        fatal "HR accounting counters regressed"
    [[ "$miss_delta" == "$(jq -er '.summary.miss_count' "$hr_json")" &&
       "$duplicate_delta" == \
       "$(jq -er '.summary.duplicates_rejected_count' "$hr_json")" ]] ||
        fatal "HR sample summary disagrees with final-service accounting counters"
    hr_valid_count="$(jq -er '.summary.valid_count' "$hr_json")"
    attempts="$(jq -er '.summary.attempt_count' "$hr_json")"
    ((attempts > 0)) || fatal "HR evidence contains no attempts"
    hr_valid_percent="$(
        awk -v valid="$hr_valid_count" -v attempts="$attempts" \
            'BEGIN { printf "%.6f", valid * 100 / attempts }'
    )"
    awk -v value="$hr_valid_percent" \
        'BEGIN { exit !(value >= 90) }' ||
        fatal "unique SensorFW HR valid rate $hr_valid_percent% is below 90%"
    awk -v value="$hr_valid_percent" \
        'BEGIN { exit !(value >= 95) }' &&
        hr_preferred=1
}

declare -A manual_ini=()
manual_format=""

manual_value() {
    local key=$1
    if [[ "$manual_format" == "json" ]]; then
        jq -er --arg key "$key" '.[$key]' "$manual_evidence"
    else
        [[ -n "${manual_ini[$key]:-}" ]] || return 1
        printf '%s\n' "${manual_ini[$key]}"
    fi
}

validate_manual_ini() {
    local line key value
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" != *$'\r'* ]] ||
            fatal "manual INI contains carriage returns"
        [[ -z "$line" || "$line" == \#* ]] && continue
        [[ "$line" =~ ^([a-z][a-z0-9_]*)=(.*)$ ]] ||
            fatal "manual INI contains an invalid line"
        key="${BASH_REMATCH[1]}"
        value="${BASH_REMATCH[2]}"
        case "$key" in
            schema_version|product|hw_id|serial|candidate_id|run_id|boot_id|\
            started_unix_ms|ended_unix_ms|duration_seconds|source|\
            hike_ui_closed|recording_continued|hike_persisted|\
            hike_session_id|hike_ui_closed_unix_ms|\
            hike_first_heartbeat_unix_ms|hike_last_heartbeat_unix_ms|\
            hike_first_sample_sequence|hike_last_sample_sequence|\
            hike_persisted_sha256|button_wake|charger_restore|alarm_wake|\
            mce_recovery) ;;
            *) fatal "manual INI contains an unknown key: $key" ;;
        esac
        [[ ! -v "manual_ini[$key]" ]] ||
            fatal "manual INI repeats key: $key"
        manual_ini["$key"]="$value"
    done <"$manual_evidence"
}

validate_manual_evidence() {
    local key expected actual first_sequence last_sequence
    if grep -Eq '^[[:space:]]*\{' "$manual_evidence"; then
        manual_format=json
        strict_json "$manual_evidence"
        validate_common_json "$manual_evidence" "manual JSON"
    else
        manual_format=ini
        validate_manual_ini
        for pair in \
            "schema_version:1" \
            "product:beluga" \
            "hw_id:10" \
            "serial:$serial" \
            "candidate_id:$candidate_id" \
            "run_id:$run_id" \
            "boot_id:$expected_boot_id" \
            "started_unix_ms:$identity_start_ms" \
            "ended_unix_ms:$identity_end_ms" \
            "duration_seconds:$duration_seconds"; do
            key="${pair%%:*}"
            expected="${pair#*:}"
            actual="$(manual_value "$key")" ||
                fatal "manual INI is missing $key"
            [[ "$actual" == "$expected" ]] ||
                fatal "manual INI $key mismatches '$expected'"
        done
    fi
    for pair in \
        "source:powerd" \
        "hike_ui_closed:pass" \
        "recording_continued:pass" \
        "hike_persisted:pass" \
        "button_wake:pass" \
        "charger_restore:pass" \
        "alarm_wake:pass" \
        "mce_recovery:pass"; do
        key="${pair%%:*}"
        expected="${pair#*:}"
        actual="$(manual_value "$key")" ||
            fatal "manual evidence is missing $key"
        [[ "$actual" == "$expected" ]] ||
            fatal "manual outcome $key is not pass"
    done
    [[ "$(manual_value hike_session_id)" =~ ^[A-Za-z0-9._:@-]+$ ]] ||
        fatal "manual hike session identity is invalid"
    [[ "$(manual_value hike_persisted_sha256)" =~ ^[0-9a-f]{64}$ ]] ||
        fatal "manual hike persistence hash is invalid"
    local closed first last
    closed="$(manual_value hike_ui_closed_unix_ms)"
    first="$(manual_value hike_first_heartbeat_unix_ms)"
    last="$(manual_value hike_last_heartbeat_unix_ms)"
    first_sequence="$(manual_value hike_first_sample_sequence)"
    last_sequence="$(manual_value hike_last_sample_sequence)"
    for value in "$closed" "$first" "$last" "$first_sequence" "$last_sequence"; do
        [[ "$value" =~ ^[0-9]+$ ]] ||
            fatal "manual hike numeric evidence is invalid"
    done
    ((closed >= identity_start_ms && closed < identity_end_ms)) ||
        fatal "hike UI-close time is outside the run"
    ((first >= closed && last > first && last <= identity_end_ms)) ||
        fatal "hike heartbeats do not advance after UI close"
    ((last_sequence > first_sequence)) ||
        fatal "hike sample sequence did not advance while the UI was closed"
}

validate_step_reboot_evidence() {
    local events expected_start_hash
    require_regular_file "$step_reboot_json" "step reboot JSON"
    strict_json "$step_reboot_json"
    verify_sha256_sidecar "$step_reboot_json" "step reboot JSON"
    jq -e --arg serial "$serial" --arg candidate "$candidate_id" '
        .schema_version == 1 and
        .product == "beluga" and .hw_id == 10 and
        .serial == $serial and .candidate_id == $candidate and
        .source == "powerd-boundary" and
        (.qualification_id | type == "string" and length > 0) and
        (.events | type == "array" and length == 2)
    ' "$step_reboot_json" >/dev/null ||
        fatal "step reboot header or event count is invalid"
    events="$(
        jq -cer '
            all(.events[];
                . as $event |
                ($event.sequence | type == "number" and . == floor) and
                ($event.before_boot_id |
                    test("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")) and
                ($event.after_boot_id |
                    test("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")) and
                $event.before_boot_id != $event.after_boot_id and
                ($event.before_step_count |
                    type == "number" and . == floor and . >= 0) and
                ($event.after_step_count |
                    type == "number" and . == floor and
                    . >= $event.before_step_count) and
                ($event.before_unix_ms |
                    type == "number" and . == floor and . > 0) and
                ($event.after_unix_ms |
                    type == "number" and . == floor and
                    . > $event.before_unix_ms and . < '"$identity_start_ms"') and
                ($event.before_service_sha256 |
                    test("^[0-9a-f]{64}$")) and
                ($event.after_service_sha256 |
                    test("^[0-9a-f]{64}$")) and
                $event.service_truth == "pass" and
                $event.display_off == true and
                ($event.step_source == "stepcountersensor" or
                 $event.step_source == "sensorfw")) and
            .events[0].sequence == 1 and
            .events[1].sequence == 2 and
            .events[0].after_boot_id == .events[1].before_boot_id and
            .events[0].after_service_sha256 ==
                .events[1].before_service_sha256 and
            .events[0].after_unix_ms < .events[1].before_unix_ms and
            .events[1].after_boot_id == "'"$expected_boot_id"'"
        ' "$step_reboot_json"
    )" || fatal "step reboot evidence is invalid or discontinuous"
    [[ "$events" == "true" ]] ||
        fatal "step reboot evidence is not accepted"
    expected_start_hash="$(jq -er \
        '.evidence.start_final_sha256sum_manifest' "$source_identity")"
    [[ "$(jq -er '.events[1].after_service_sha256' "$step_reboot_json")" == "$expected_start_hash" ]] ||
        fatal "final reboot after-service hash is not the 168-hour start audit"
}

validate_data_archives() {
    local expected sidecar_actual health_db_start health_db_end
    local session expected_hash
    local archive label
    require_regular_file "$start_data_archive" "start data archive"
    require_regular_file "$start_data_archive.sha256" \
        "start data archive sidecar"
    verify_sha256_sidecar "$start_data_archive" "start data archive"
    require_regular_file "$end_data_archive" "end data archive"
    require_regular_file "$end_data_archive.sha256" \
        "end data archive sidecar"
    verify_sha256_sidecar "$end_data_archive" "end data archive"
    expected="$(jq -er '.evidence.start_data_archive' "$source_identity")"
    [[ "$expected" == "$(sha256_file "$start_data_archive")" ]] ||
        fatal "start data archive is not bound by the source identity"
    sidecar_actual="$(sha256_file "$start_data_archive.sha256")"
    expected="$(jq -er \
        '.evidence.start_data_archive_sidecar' "$source_identity")"
    [[ "$expected" == "$sidecar_actual" ]] ||
        fatal "start data archive sidecar is not bound by source identity"
    expected="$(jq -er '.evidence.end_data_archive' "$source_identity")"
    [[ "$expected" == "$(sha256_file "$end_data_archive")" ]] ||
        fatal "end data archive is not bound by the source identity"
    sidecar_actual="$(sha256_file "$end_data_archive.sha256")"
    expected="$(jq -er \
        '.evidence.end_data_archive_sidecar' "$source_identity")"
    [[ "$expected" == "$sidecar_actual" ]] ||
        fatal "end data archive sidecar is not bound by source identity"
    work_dir="$PWD/.beluga-168h-evidence-work.$$"
    [[ ! -e "$work_dir" ]] ||
        fatal "ephemeral verification directory already exists: $work_dir"
    mkdir -m 700 "$work_dir"
    for archive in "$start_data_archive" "$end_data_archive"; do
        TMPDIR="$work_dir" "$archive_verifier" \
            --archive "$archive" --serial "$serial" --quiet ||
            fatal "serial-bound data archive verification failed: $archive"
    done
    health_db_start="$work_dir/start-health.db"
    health_db_end="$work_dir/end-health.db"
    for label_archive in \
        "start:$start_data_archive:$health_db_start" \
        "end:$end_data_archive:$health_db_end"; do
        label=${label_archive%%:*}
        archive=${label_archive#*:}
        archive=${archive%%:*}
        health_db=${label_archive##*:}
        tar -xOf "$archive" \
            home/ceres/.config/bolide-powerd/health.db >"$health_db" ||
            fatal "$label data archive lacks the powerd health database"
        require_regular_file "$health_db" "$label powerd health database"
    done
    session="$(manual_value hike_session_id)" ||
        fatal "manual hike session identity is missing"
    expected_hash="$(manual_value hike_persisted_sha256)" ||
        fatal "manual hike persistence hash is missing"
    if ! python3 - "$health_db_start" "$health_db_end" \
        "$session" "$expected_hash" \
        "$(manual_value hike_ui_closed_unix_ms)" \
        "$(manual_value hike_first_heartbeat_unix_ms)" \
        "$(manual_value hike_last_heartbeat_unix_ms)" \
        "$(manual_value hike_first_sample_sequence)" \
        "$(manual_value hike_last_sample_sequence)" <<'PY'
import hashlib
import json
import sqlite3
import sys

start_path, end_path, session, expected_hash = sys.argv[1:5]
closed_ms, first_heartbeat, last_heartbeat, first_sequence, last_sequence = \
    map(int, sys.argv[5:10])

start_connection = sqlite3.connect(
    f"file:{start_path}?mode=ro&immutable=1", uri=True)
end_connection = sqlite3.connect(
    f"file:{end_path}?mode=ro&immutable=1", uri=True)
try:
    start_completed = start_connection.execute(
        "SELECT session_id, state_json FROM workout_state "
        "WHERE active=0 AND status IN "
        "('completed','completed_after_restart','stale_finalized')").fetchall()
    end_completed = dict(end_connection.execute(
        "SELECT session_id, state_json FROM workout_state "
        "WHERE active=0 AND status IN "
        "('completed','completed_after_restart','stale_finalized')").fetchall())
    if any(end_completed.get(session_id) != state_json
           for session_id, state_json in start_completed):
        raise SystemExit("post-run archive lost or changed a completed workout")
    start_samples = start_connection.execute(
        "SELECT ts, metric, value, quality, source, source_ts, metadata, "
        "workout_session_id FROM health_samples").fetchall()
    end_samples = set(end_connection.execute(
        "SELECT ts, metric, value, quality, source, source_ts, metadata, "
        "workout_session_id FROM health_samples").fetchall())
    if any(sample not in end_samples for sample in start_samples):
        raise SystemExit("post-run archive lost pre-run health samples")

    row = end_connection.execute(
        "SELECT active, status, workout_type, state_json "
        "FROM workout_state WHERE session_id = ?", (session,)).fetchone()
    if row is None:
        raise SystemExit("missing workout state")
    active, status, workout_type, state_text = row
    state = json.loads(state_text)
    if active != 0 or workout_type != "hike":
        raise SystemExit("workout is not a completed hike")
    if status not in ("completed", "completed_after_restart"):
        raise SystemExit("workout is not terminally completed")
    if state.get("session_id") != session or \
       state.get("workout_type") != "hike" or \
       state.get("source") != "powerd" or \
       state.get("persistence_authoritative") is not True:
        raise SystemExit("workout state lacks authoritative powerd identity")
    if state.get("active") is not False or state.get("paused") is not False:
        raise SystemExit("completed workout remains active/paused")
    state_heartbeat = int(state.get("last_heartbeat", 0))
    state_started = int(state.get("start_timestamp_ms", 0))
    if state_started <= 0 or state_started > closed_ms or \
       state_heartbeat != last_heartbeat:
        raise SystemExit("workout state boundary mismatch")

    rows = end_connection.execute(
        "SELECT ts, metric, value, quality, source, source_ts, metadata "
        "FROM health_samples WHERE workout_session_id = ? "
        "AND metric IN ('hr','workout_steps','gps','barometer') "
        "ORDER BY ts, rowid", (session,)).fetchall()
    if not rows:
        raise SystemExit("workout has no persisted samples")
    samples = []
    metrics = {}
    sequences = []
    for ts, metric, value, quality, source, source_ts, metadata_text in rows:
        metadata = json.loads(metadata_text or "{}")
        sample = {
            "metric": metric,
            "metadata": metadata,
            "quality": quality,
            "source": source,
            "source_ts": source_ts,
            "ts": ts,
            "value": value,
        }
        samples.append(sample)
        metrics.setdefault(metric, 0)
        metrics[metric] += 1
        if int(metadata.get("sequence", 0)) > 0:
            sequences.append(int(metadata["sequence"]))
    for metric in ("hr", "workout_steps", "gps", "barometer"):
        if metrics.get(metric, 0) <= 0:
            raise SystemExit(f"workout lacks {metric} samples")
    if not any(ts >= closed_ms for ts, *_ in rows) or \
       not any(ts >= first_heartbeat and ts <= last_heartbeat for ts, *_ in rows):
        raise SystemExit("workout has no sample in the UI-closed heartbeat window")
    for sample in samples:
        source_ts = sample["source_ts"]
        origin = sample["metadata"].get("timestamp_origin")
        if sample["metric"] == "barometer":
            if origin != "sensorfw_monotonic" or source_ts <= 0:
                raise SystemExit(
                    "barometer source timestamp is not SensorFW monotonic")
        elif not (source_ts >= first_heartbeat and
                  source_ts <= last_heartbeat):
            raise SystemExit(
                "epoch workout source timestamp is outside its heartbeat window")
    if first_sequence not in sequences or last_sequence not in sequences:
        raise SystemExit("manual hike sequence boundaries are not persisted")

    gps_samples = [sample for sample in samples
                   if sample["metric"] == "gps"]
    barometer_samples = [sample for sample in samples
                         if sample["metric"] == "barometer"]
    if not all(sample["source"] == "geoclue2" and
               sample["quality"] == 0 and
               sample["metadata"].get("latitude") is not None and
               sample["metadata"].get("longitude") is not None
               for sample in gps_samples):
        raise SystemExit("persisted GPS sample lacks truthful readback")
    if not all(sample["source"] == "sensorfw" and
               sample["quality"] == 0 and
               sample["metadata"].get("pressure_pa") is not None
               for sample in barometer_samples):
        raise SystemExit("persisted barometer sample lacks truthful readback")

    payload = {
        "samples": samples,
        "session_id": session,
        "workout": state,
    }
    actual = hashlib.sha256(json.dumps(
        payload, sort_keys=True, separators=(",", ":"),
        ensure_ascii=True).encode("utf-8")).hexdigest()
    if actual != expected_hash:
        raise SystemExit("manual hike persistence hash mismatch")
finally:
    start_connection.close()
    end_connection.close()
PY
    then
        fatal "archived powerd database does not prove hike persistence"
    fi
    find "$work_dir" -depth -delete
    work_dir=""
}

validate_all_bound_evidence() {
    if [[ -n "$battery_checkpoints_json" ]]; then
        validate_hash_bound "battery checkpoints JSON" \
            "$battery_checkpoints_json" battery_checkpoints_json
    fi
    if [[ -n "$meter_json" ]]; then
        validate_hash_bound "meter JSON" "$meter_json" meter_json
        validate_hash_bound "meter calibration certificate" \
            "$meter_calibration" meter_calibration
    fi
    validate_hash_bound "watchdog JSON" "$watchdog_json" watchdog_json
    validate_hash_bound "HR JSON" "$hr_json" hr_json
    validate_hash_bound "step reboot JSON" \
        "$step_reboot_json" step_reboot_json
    validate_hash_bound "manual evidence" "$manual_evidence" manual_evidence
    validate_final_manifest "$start_final" start
    validate_final_manifest "$end_final" end
}

parse_args() {
    while (($#)); do
        case "$1" in
            --start-final|--end-final|--battery-checkpoints-json|\
            --meter-json|--meter-calibration|\
            --watchdog-json|--hr-json|\
            --step-reboot-json|\
            --manual-evidence|--source-identity|--start-data-archive|\
            --end-data-archive|--rootfs|\
            --boot|--image-manifest|--kernel-config|--source-revisions|\
            --source-fence|--serial|--candidate-id|--run-id|\
            --expected-boot-id)
                (($# >= 2)) || fatal "$1 requires a value"
                case "$1" in
                    --start-final) start_final=$2 ;;
                    --end-final) end_final=$2 ;;
                    --battery-checkpoints-json) battery_checkpoints_json=$2 ;;
                    --meter-json) meter_json=$2 ;;
                    --meter-calibration) meter_calibration=$2 ;;
                    --watchdog-json) watchdog_json=$2 ;;
                    --hr-json) hr_json=$2 ;;
                    --step-reboot-json) step_reboot_json=$2 ;;
                    --manual-evidence) manual_evidence=$2 ;;
                    --source-identity) source_identity=$2 ;;
                    --start-data-archive) start_data_archive=$2 ;;
                    --end-data-archive) end_data_archive=$2 ;;
                    --rootfs) rootfs=$2 ;;
                    --boot) boot=$2 ;;
                    --image-manifest) image_manifest=$2 ;;
                    --kernel-config) kernel_config=$2 ;;
                    --source-revisions) source_revisions=$2 ;;
                    --source-fence) source_fence=$2 ;;
                    --serial) serial=$2 ;;
                    --candidate-id) candidate_id=$2 ;;
                    --run-id) run_id=$2 ;;
                    --expected-boot-id) expected_boot_id=$2 ;;
                esac
                shift 2
                ;;
            --dry-run) dry_run=1; shift ;;
            -h|--help) usage; exit 0 ;;
            *) fatal "unknown argument: $1 (ADB options are forbidden)" ;;
        esac
    done
}

parse_args "$@"

require_arg --serial "$serial"
require_arg --candidate-id "$candidate_id"
require_arg --run-id "$run_id"
require_arg --expected-boot-id "$expected_boot_id"
require_arg --start-final "$start_final"
require_arg --end-final "$end_final"
require_arg --watchdog-json "$watchdog_json"
require_arg --hr-json "$hr_json"
require_arg --step-reboot-json "$step_reboot_json"
require_arg --manual-evidence "$manual_evidence"
require_arg --source-identity "$source_identity"
require_arg --start-data-archive "$start_data_archive"
require_arg --end-data-archive "$end_data_archive"
require_arg --rootfs "$rootfs"
require_arg --boot "$boot"
require_arg --image-manifest "$image_manifest"
require_arg --kernel-config "$kernel_config"
require_arg --source-revisions "$source_revisions"
require_arg --source-fence "$source_fence"
[[ "$serial" == "231aef53" ]] ||
    fatal "--serial must select the exact HWID-10 Beluga 231aef53"
safe_identity "$candidate_id" ||
    fatal "--candidate-id contains unsafe characters"
safe_identity "$run_id" ||
    fatal "--run-id contains unsafe characters"
safe_boot_id "$expected_boot_id" ||
    fatal "--expected-boot-id must be a canonical UUID"
if [[ -n "$meter_json" || -n "$meter_calibration" ]]; then
    [[ -n "$meter_json" && -n "$meter_calibration" ]] ||
        fatal "--meter-json and --meter-calibration must be supplied together"
fi

if ((dry_run)); then
    print_plan
    exit 0
fi

for command_name in awk basename cat find grep jq mkdir python3 realpath tar \
    rmdir sha256sum sort stat wc; do
    need_command "$command_name"
done
[[ -x "$archive_verifier" ]] ||
    fatal "data archive verifier is not executable: $archive_verifier"

validate_source_identity
validate_source_revisions
validate_source_fence
validate_all_bound_evidence
validate_final_state "$start_final" start
validate_final_state "$end_final" end
validate_final_boundaries
validate_battery_checkpoints
if [[ -n "$meter_json" ]]; then
    validate_meter
else
    meter_average_ma=not-provided
fi
validate_watchdog
validate_suspend_residency
validate_hr
validate_step_reboot_evidence
validate_manual_evidence
validate_data_archives

if ((hr_preferred)); then
    hr_preferred_text=yes
else
    hr_preferred_text=no
fi
cat <<EOF
PASS 168-hour Beluga evidence:
  serial=$serial candidate_id=$candidate_id run_id=$run_id
  boot_id=$expected_boot_id duration_seconds=$duration_seconds
  evidence_kind=observed-on-watch-endurance-not-calibrated-current
  observed_battery_percent=$start_battery_percent..$end_battery_percent drop=$battery_drop_percent
  battery_checkpoint_count=$battery_checkpoint_count
  optional_computed_discharge_ma=$meter_average_ma (laboratory limit=1.79 when supplied)
  APSS_suspend_percent=$apss_residency_percent
  watchdog_residency_percent=$watchdog_residency_percent
  SensorFW_HR_valid=$hr_valid_count valid_percent=$hr_valid_percent preferred_95=$hr_preferred_text
  steps=$start_steps..$end_steps
EOF
