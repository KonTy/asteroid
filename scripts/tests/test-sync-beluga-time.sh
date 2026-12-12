#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
runner="$(cd -- "$script_dir/.." && pwd)/sync-beluga-time.sh"
tmpdir="$(mktemp -d)"
trap 'rm -rf -- "$tmpdir"' EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

bash -n "$runner"
[[ -x "$runner" ]] || fail "sync script is not executable"

# Fake adb: the watch clock is the host clock plus the offset in $tmpdir/offset.
cat >"$tmpdir/adb" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
d=$(dirname "$0")
[[ "$1" == -s && "$2" == 231aef53 ]] || { echo "wrong device: $*" >>"$d/violations"; exit 9; }
shift 2
echo "$*" >>"$d/calls"
case "$1" in
    get-state|wait-for-device) echo device ;;
    shell)
        case "$2" in
            "id -u") cat "$d/uid" ;;
            "date -u +%s")
                [[ ! -e "$d/failread" ]] || exit 1
                [[ ! -e "$d/failafter" || ! -e "$d/sets" ]] || exit 1
                echo $(( $(date -u +%s) + $(cat "$d/offset") )) ;;
            "date -u -s '"*)
                want=${2#*-s \'}; want=${want%%\'*}
                echo $(( $(date -u -d "$want" +%s) - $(date -u +%s) )) >"$d/offset"
                echo "$2" >>"$d/sets" ;;
            "readlink -f /etc/localtime") echo "/usr/share/zoneinfo/$(cat "$d/zone")" ;;
            "[ -e '/usr/share/zoneinfo/"*Nowhere*) exit 1 ;;
            "[ -e '/usr/share/zoneinfo/"*) ;;
            "busctl --system -- call com.nokia.time"*)
                [[ ! -e "$d/zonestuck" ]] || exit 0
                want=${2##* \'}; want=${want%\'*}
                echo "$want" >"$d/zone"
                echo "$2" >>"$d/zonecalls" ;;
        esac ;;
esac
EOF
chmod +x "$tmpdir/adb"

reset() {
    echo "$1" >"$tmpdir/offset"
    echo "${2:-0}" >"$tmpdir/uid"
    echo "${3:-Europe/Helsinki}" >"$tmpdir/zone"
    rm -f "$tmpdir"/{calls,sets,violations,zonecalls,failread,failafter,zonestuck}
}

run() {
    ADB_BIN="$tmpdir/adb" XDG_STATE_HOME="$tmpdir/state" BELUGA_ZONE= "$runner" --zone America/Los_Angeles "$@" >"$tmpdir/out" 2>&1
}

# A clock 18 months in the past is set.
reset -47000000
run --once || fail "sync of a stale clock failed: $(cat "$tmpdir/out")"
[[ -s "$tmpdir/sets" ]] || fail "stale clock was not set"
off=$(cat "$tmpdir/offset")
((off >= -3 && off <= 3)) || fail "clock still ${off}s off after sync"
[[ "$(cat "$tmpdir/zone")" == America/Los_Angeles ]] || fail "time zone was not set"
grep -q "com.nokia.time /com/nokia/time com.nokia.time wall_clock_settings '(u(iu)is)' 256 -1 4294967295 0 'America/Los_Angeles'" "$tmpdir/zonecalls" ||
    fail "timed was not asked for the zone: $(cat "$tmpdir/zonecalls")"

# A clock inside the threshold is left alone.
reset 2
run --once || fail "in-threshold run failed"
[[ ! -e "$tmpdir/sets" ]] || fail "in-threshold clock was set"

# A correct clock and zone are left completely alone.
reset 0 0 America/Los_Angeles
run --once || fail "settled run failed"
[[ ! -e "$tmpdir/sets" && ! -e "$tmpdir/zonecalls" ]] || fail "a correct watch was changed"

# Only the zone is wrong: the clock is not touched.
reset 0
run --once || fail "zone-only run failed"
[[ ! -e "$tmpdir/sets" ]] || fail "zone-only run set the clock"
[[ "$(cat "$tmpdir/zone")" == America/Los_Angeles ]] || fail "zone-only run did not set the zone"

# --no-zone leaves the zone alone; a bad or missing zone is refused.
reset 0
run --once --no-zone || fail "--no-zone run failed"
[[ "$(cat "$tmpdir/zone")" == Europe/Helsinki ]] || fail "--no-zone changed the zone"
reset 0
run --once --zone '../x;reboot' && fail "unsafe zone accepted"
[[ ! -s "$tmpdir/calls" ]] || fail "unsafe zone reached the watch"
reset 0
run --once --zone Nowhere/Land && fail "unknown zone reported success"
[[ "$(cat "$tmpdir/zone")" == Europe/Helsinki ]] || fail "unknown zone was applied"
reset 0
touch "$tmpdir/zonestuck"
run --once && fail "an unverified zone change reported success"
grep -q 'still Europe/Helsinki' "$tmpdir/out" || fail "stuck zone not reported"

# A dry run changes nothing.
reset -9000
run --once --dry-run || fail "dry run failed"
[[ ! -e "$tmpdir/sets" && ! -e "$tmpdir/zonecalls" ]] || fail "dry run changed the watch"
grep -q 'dry run' "$tmpdir/out" || fail "dry run did not report"

# A failing clock read is reported, not a silent exit.
reset -9000
touch "$tmpdir/failread"
run --once && fail "unreadable clock reported success"
grep -q 'unreadable watch clock' "$tmpdir/out" || fail "unreadable clock not reported: $(cat "$tmpdir/out")"
reset -9000
touch "$tmpdir/failafter"
run --once && fail "unverifiable set reported success"
grep -q 'could not verify' "$tmpdir/out" || fail "unverifiable set not reported: $(cat "$tmpdir/out")"

# The pause file keeps the watch untouched.
reset -9000
mkdir -p "$tmpdir/state/bolide"
touch "$tmpdir/state/bolide/time-sync.pause"
run --once || fail "paused run failed"
[[ ! -e "$tmpdir/sets" ]] || fail "paused run set the clock"
grep -q 'shell' "$tmpdir/calls" 2>/dev/null && fail "paused run still talked to the watch"
rm -f "$tmpdir/state/bolide/time-sync.pause"

# --watch: a sync paused while the watch stays connected resumes when unpaused.
reset -9000
mkdir -p "$tmpdir/state/bolide"
touch "$tmpdir/state/bolide/time-sync.pause"
ADB_BIN="$tmpdir/adb" XDG_STATE_HOME="$tmpdir/state" "$runner" --watch --poll 1 --zone America/Los_Angeles \
    >"$tmpdir/watch.out" 2>&1 &
watcher=$!
sleep 2.5
[[ ! -e "$tmpdir/sets" ]] || { kill "$watcher"; fail "the watcher synced while paused"; }
rm -f "$tmpdir/state/bolide/time-sync.pause"
for _ in 1 2 3 4 5 6; do [[ -s "$tmpdir/sets" ]] && break; sleep 1; done
kill "$watcher"; wait "$watcher" 2>/dev/null || true
[[ -s "$tmpdir/sets" ]] || fail "the watcher did not resume after the pause was removed"

# A non-root shell is skipped rather than half-applied.
reset -9000 2000
run --once && fail "non-root run reported success"
[[ ! -e "$tmpdir/sets" ]] || fail "non-root run set the clock"

[[ ! -e "$tmpdir/violations" ]] || fail "touched another device: $(cat "$tmpdir/violations")"
echo "sync-beluga-time: all checks passed"
