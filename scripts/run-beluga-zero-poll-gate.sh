#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
capture_bin="${BELUGA_CAPTURE_BIN:-$script_dir/capture-beluga-power-state.sh}"
compare_bin="${BELUGA_COMPARE_BIN:-$script_dir/compare-beluga-power-state.py}"
detached_compare_bin="${BELUGA_DETACHED_COMPARE_BIN:-$script_dir/compare-beluga-detached-start.py}"
serial=231aef53
output_dir=""
start_capture=""
start_manifest=""
engineering_4h=false
mode="${1:-}"
(( $# > 0 )) && shift

usage() {
    cat <<'EOF'
Usage:
  run-beluga-zero-poll-gate.sh start --output-dir DIR
  run-beluga-zero-poll-gate.sh end --start START_CAPTURE --output-dir DIR
  run-beluga-zero-poll-gate.sh end --start-manifest START_FILE --output-dir DIR

The host exits after each boundary capture. No ADB, Wi-Fi or screen polling is
performed inside the physical detached window. A start must pass the
steps+ten-minute-HR preflight before USB is removed. Run end only after one
physical button wake while detached and one exact-serial reconnect.
Use --start-manifest for a retained host-verified disconnect that could not
issue a new watch-side start read without violating the zero-poll window.
EOF
}

while (( $# )); do
    case "$1" in
        --adb-serial) serial="${2:-}"; shift 2 ;;
        --output-dir) output_dir="${2:-}"; shift 2 ;;
        --start) start_capture="${2:-}"; shift 2 ;;
        --start-manifest) start_manifest="${2:-}"; shift 2 ;;
        --engineering-4h) engineering_4h=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) printf 'Unknown argument: %s\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
done

[[ "$mode" == "start" || "$mode" == "end" ]] || {
    usage >&2
    exit 2
}
[[ "$serial" == "231aef53" ]] || {
    printf 'Only exact Beluga serial 231aef53 is accepted.\n' >&2
    exit 2
}
[[ -d "$output_dir" ]] || {
    printf 'Output directory does not exist: %s\n' "$output_dir" >&2
    exit 2
}

capture_boundary() {
    local output
    output="$("$capture_bin" \
        --adb-serial "$serial" \
        --attribution \
        --battery-history-hours 72 \
        --output-dir "$output_dir")"
    printf '%s\n' "$output"
    sed -n 's/^Read-only Beluga capture written to //p' <<<"$output" |
        tail -n 1
}

if [[ "$mode" == "start" ]]; then
    capture_dir="$(capture_boundary | tail -n 1)"
    [[ -d "$capture_dir" && ! -L "$capture_dir" ]] || {
        printf 'Start capture path was not returned.\n' >&2
        exit 1
    }
    python3 "$compare_bin" \
        --steps-ten-minute-hr-preflight "$capture_dir" > \
        "$output_dir/zero-poll-start-preflight.json"
    printf 'START_READY=%s\n' "$capture_dir"
    printf '%s\n' \
        'Zero-poll window starts only after one physical USB removal.' \
        'Do not run ADB, Wi-Fi, BLE, app, or screen polling inside the window.' \
        'At the end, press the physical button once while still unplugged,' \
        'then reconnect USB exactly once and run the end subcommand.'
    exit 0
fi

if [[ -n "$start_manifest" ]]; then
    [[ -f "$start_manifest" && ! -L "$start_manifest" ]] || {
        printf 'A valid --start-manifest file is required.\n' >&2
        exit 2
    }
elif [[ ! -d "$start_capture" || -L "$start_capture" ]]; then
    printf 'A valid --start capture directory is required.\n' >&2
    exit 2
fi
end_capture="$(capture_boundary | tail -n 1)"
[[ -d "$end_capture" && ! -L "$end_capture" ]] || {
    printf 'End capture path was not returned.\n' >&2
    exit 1
}
compare_args=(--steps-ten-minute-hr)
if $engineering_4h; then
    compare_args+=(--engineering-4h)
fi
if [[ -n "$start_manifest" ]]; then
    python3 "$detached_compare_bin" \
        "$start_manifest" "$end_capture" | \
        tee "$output_dir/zero-poll-end-comparison.json"
else
    python3 "$compare_bin" \
        "${compare_args[@]}" "$start_capture" "$end_capture" | \
        tee "$output_dir/zero-poll-end-comparison.json"
fi
