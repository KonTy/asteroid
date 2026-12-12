#!/bin/sh
set -eu

script=$(cd "$(dirname "$0")/.." && pwd)/run-beluga-zero-poll-gate.sh
tmp=$(mktemp -d "${TMPDIR:-/tmp}/beluga-zero-poll-gate.XXXXXX")
trap 'find "$tmp" -depth -delete' EXIT
mkdir "$tmp/output"

cat >"$tmp/capture" <<'EOF'
#!/bin/sh
set -eu
count=0
[ -r "$FAKE_CAPTURE_COUNT" ] && count=$(cat "$FAKE_CAPTURE_COUNT")
count=$((count + 1))
printf '%s\n' "$count" > "$FAKE_CAPTURE_COUNT"
path="$FAKE_ROOT/capture-$count"
mkdir -p "$path"
printf 'capture\n' >> "$FAKE_CALLS"
printf 'Read-only Beluga capture written to %s\n' "$path"
EOF
chmod +x "$tmp/capture"

cat >"$tmp/compare" <<'EOF'
#!/usr/bin/env python3
import json
import os
import sys
with open(os.environ["FAKE_CALLS"], "a") as calls:
    calls.write("compare\t" + " ".join(sys.argv[1:]) + "\n")
if "--steps-ten-minute-hr-preflight" in sys.argv:
    result = {"status": "ready_at_capture", "issues": []}
else:
    result = {
        "steps_ten_minute_hr_candidate": {
            "status": "incomplete_evidence",
        },
    }
print(json.dumps(result))
EOF
chmod +x "$tmp/compare"

export BELUGA_CAPTURE_BIN="$tmp/capture"
export BELUGA_COMPARE_BIN="$tmp/compare"
export FAKE_ROOT="$tmp"
export FAKE_CAPTURE_COUNT="$tmp/capture-count"
export FAKE_CALLS="$tmp/calls"

start_output=$("$script" start --output-dir "$tmp/output")
start_path=$(printf '%s\n' "$start_output" |
    sed -n 's/^START_READY=//p')
test -d "$start_path"
grep -Fq 'Do not run ADB, Wi-Fi, BLE, app, or screen polling' "$script"

"$script" end --engineering-4h --start "$start_path" --output-dir "$tmp/output" \
    >"$tmp/end-output"
test "$(grep -c '^capture$' "$tmp/calls")" -eq 2
test "$(grep -c '^compare' "$tmp/calls")" -eq 2
grep -Fq 'steps_ten_minute_hr_candidate' "$tmp/output/zero-poll-end-comparison.json"
grep -Fq ' --engineering-4h ' "$tmp/calls"
printf '%s\n' 'zero-poll gate tests: ok'
