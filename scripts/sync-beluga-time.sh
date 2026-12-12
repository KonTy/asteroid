#!/usr/bin/env bash
set -Eeuo pipefail

serial="${BELUGA_SERIAL:-231aef53}"
threshold=3
mode=once
dry_run=0
poll=15
zone=${BELUGA_ZONE:-}
set_zone=1
adb_bin="${ADB_BIN:-adb}"
pause_file="${XDG_STATE_HOME:-$HOME/.local/state}/bolide/time-sync.pause"

usage() {
    cat <<'EOF'
Usage: sync-beluga-time.sh [--once | --watch] [options]

Set the Beluga watch clock and time zone from this host over USB ADB. The
clock is set in UTC. The watch RTC is read-only and nothing on the watch saves
the time, so after a reboot it is synced again the next time it is connected.
The time zone is set through timed, the same service the Settings app uses. Only the
selected serial is touched; other ADB devices are ignored.

  --once            Sync once, waiting for the watch to appear (default)
  --watch           Sync every time the watch (re)connects, forever
  --serial SERIAL   ADB serial (default 231aef53, or $BELUGA_SERIAL)
  --threshold SEC   Leave the clock alone if it is already within SEC (3)
  --poll SEC        Connection poll interval in --watch mode (15)
  --zone ZONE       Time zone to set, e.g. America/Los_Angeles (default: this
                    host's zone, or $BELUGA_ZONE)
  --no-zone         Do not touch the watch time zone
  --dry-run         Report the drift and the changes; change nothing
  --install         Install the script and a user service that runs --watch,
                    so the watch is synced every time it is connected
  --uninstall       Stop and remove that service
  -h, --help        Show this help

Pause syncing, for example during a battery measurement window, with:
  mkdir -p ~/.local/state/bolide && touch ~/.local/state/bolide/time-sync.pause
and resume by deleting that file.
EOF
}

die() {
    printf 'sync-beluga-time: %s\n' "$*" >&2
    exit 1
}

log() {
    printf 'sync-beluga-time: %s\n' "$*"
}

while (($#)); do
    case "$1" in
        --once) mode=once ;;
        --watch) mode=watch ;;
        --serial) serial=${2:?--serial needs a value}; shift ;;
        --threshold) threshold=${2:?--threshold needs a value}; shift ;;
        --poll) poll=${2:?--poll needs a value}; shift ;;
        --zone) zone=${2:?--zone needs a value}; shift ;;
        --no-zone) set_zone=0 ;;
        --dry-run) dry_run=1 ;;
        --install) mode=install ;;
        --uninstall) mode=uninstall ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; die "unknown argument: $1" ;;
    esac
    shift
done

[[ "$serial" =~ ^[A-Za-z0-9]+$ ]] || die "invalid serial: $serial"
[[ "$threshold" =~ ^[0-9]+$ ]] || die "invalid threshold: $threshold"
[[ "$poll" =~ ^[0-9]+$ && "$poll" -ge 1 ]] || die "invalid poll: $poll"
adb_path=$(command -v "$adb_bin") || die "adb not found; set ADB_BIN to its full path"
if [[ -z "$zone" && "$set_zone" == 1 ]]; then
    zone=$(timedatectl show -p Timezone --value 2>/dev/null || true)
fi
# The zone is placed in a remote shell command, so accept only zoneinfo names.
[[ -z "$zone" || "$zone" =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$ ]] || die "invalid time zone: $zone"

abs() {
    echo $(($1 < 0 ? -$1 : $1))
}

adb() {
    timeout 20 "$adb_bin" -s "$serial" "$@"
}

state() {
    adb get-state 2>/dev/null || true
}

read_epoch() {
    adb shell "$1" | tr -d '\r'
}

sync_clock() {
    local before watch after drift target
    before=$(date -u +%s)
    watch=$(read_epoch 'date -u +%s') || watch=
    after=$(date -u +%s)
    [[ "$watch" =~ ^[0-9]+$ ]] || { log "unreadable watch clock: ${watch:-no answer}"; return 1; }

    # Compare against the host time at the midpoint of the round trip.
    drift=$((watch - (before + after) / 2))
    if (( $(abs "$drift") <= threshold )); then
        log "clock already within ${threshold}s (drift ${drift}s)"
        return 0
    fi

    target=$(date -u +%s)
    if ((dry_run)); then
        log "dry run: watch is ${drift}s off; would set @${target}"
        return 0
    fi
    # BusyBox date takes "YYYY-MM-DD HH:MM:SS"; the epoch form is not portable.
    adb shell "date -u -s '$(date -u -d "@$target" '+%Y-%m-%d %H:%M:%S')' >/dev/null" ||
        { log "setting the clock failed"; return 1; }

    watch=$(read_epoch 'date -u +%s') || watch=
    [[ "$watch" =~ ^[0-9]+$ ]] || { log "could not verify the clock after setting it"; return 1; }
    drift=$((watch - $(date -u +%s)))
    log "set; watch is now ${drift}s from the host clock"
    (( $(abs "$drift") <= threshold + 2 )) || return 1
}

sync_zone() {
    local current
    current=$(read_epoch 'readlink -f /etc/localtime') || current=
    current=${current#/usr/share/zoneinfo/}
    if [[ "$current" == "$zone" ]]; then
        log "time zone already $zone"
        return 0
    fi
    if ((dry_run)); then
        log "dry run: time zone is ${current:-unknown}; would set $zone"
        return 0
    fi
    adb shell "[ -e '/usr/share/zoneinfo/$zone' ]" ||
        { log "the watch has no zoneinfo for $zone"; return 1; }
    # wall_clock_settings(opcodes, time_at_zero, offset, zone): opcode 256 is
    # Op_Set_Timezone_Manual; the invalid time pair is ignored for it. The "--"
    # keeps busctl from reading the -1 as an option.
    adb shell "busctl --system -- call com.nokia.time /com/nokia/time com.nokia.time wall_clock_settings '(u(iu)is)' 256 -1 4294967295 0 '$zone' >/dev/null" ||
        { log "setting the time zone failed"; return 1; }
    local try
    for try in 1 2 3 4 5; do
        current=$(read_epoch 'readlink -f /etc/localtime') || current=
        if [[ "${current#/usr/share/zoneinfo/}" == "$zone" ]]; then
            log "time zone set to $zone"
            return 0
        fi
        sleep 1
    done
    log "time zone is still ${current#/usr/share/zoneinfo/}, not $zone"
    return 1
}

# Returns 0 when the watch is correct, 1 on failure and 2 when syncing is paused.
sync_once() {
    if [[ -e "$pause_file" ]]; then
        log "paused by $pause_file; not touching the watch"
        return 2
    fi
    local id
    id=$(read_epoch 'id -u' 2>/dev/null) || id=
    [[ "$id" == 0 ]] || { log "watch is not reachable as root; skipping"; return 1; }

    sync_clock || return 1
    if [[ "$set_zone" == 1 && -n "$zone" ]]; then
        sync_zone || return 1
    fi
    return 0
}

install_service() {
    local bin="$HOME/.local/bin" unit="$HOME/.config/systemd/user"
    local src
    src=$(readlink -f "${BASH_SOURCE[0]}")
    install -Dm755 "$src" "$bin/sync-beluga-time.sh"
    # A user service has a minimal PATH, so it gets the adb found now.
    mkdir -p "$unit"
    sed "s|@ADB@|$adb_path|" "$(dirname "$src")/bolide-beluga-time-sync.service" >"$unit/bolide-beluga-time-sync.service"
    systemctl --user daemon-reload
    systemctl --user enable bolide-beluga-time-sync.service
    systemctl --user restart bolide-beluga-time-sync.service
    log "installed; the watch is synced every time it is connected"
}

uninstall_service() {
    systemctl --user disable --now bolide-beluga-time-sync.service 2>/dev/null || true
    rm -f "$HOME/.config/systemd/user/bolide-beluga-time-sync.service" \
        "$HOME/.local/bin/sync-beluga-time.sh"
    systemctl --user daemon-reload
    log "removed"
}

case "$mode" in
    install) install_service; exit 0 ;;
    uninstall) uninstall_service; exit 0 ;;
esac

if [[ "$mode" == once ]]; then
    "$adb_bin" -s "$serial" wait-for-device
    rc=0
    sync_once || rc=$?
    ((rc == 2)) && rc=0
    exit "$rc"
fi

# A failed or paused sync leaves synced at 0, so the next poll retries.
synced=0
while true; do
    if [[ "$(state)" == device ]]; then
        if ((!synced)); then
            rc=0
            sync_once || rc=$?
            ((rc == 0)) && synced=1
        fi
    else
        synced=0
    fi
    sleep "$poll"
done
