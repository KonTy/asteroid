# This file is sourced by the Beluga export and restore helpers. The caller
# must provide writer_remote(), which executes one command on the watch.

declare -a writer_units=(
    "timed-qt5.service"
    "user@1000.service"
    "bolide-powerd.service"
    "systemd-journald-dev-log.socket"
    "systemd-journald.socket"
    "systemd-journald-audit.socket"
    "systemd-journald.service"
)
declare -a writer_stop_order=(
    "timed-qt5.service"
    "user@1000.service"
    "bolide-powerd.service"
    "systemd-journald-dev-log.socket"
    "systemd-journald.socket"
    "systemd-journald-audit.socket"
    "systemd-journald.service"
)
declare -a writer_restart_order=(
    "systemd-journald.service"
    "systemd-journald-audit.socket"
    "systemd-journald.socket"
    "systemd-journald-dev-log.socket"
    "bolide-powerd.service"
    "user@1000.service"
    "timed-qt5.service"
)
declare -A unit_was_active=()
declare -A unit_initial_state=()
declare -A unit_stopped=()

writer_wait_timeout_seconds=${WRITER_TRANSITION_TIMEOUT_SECONDS:-30}
writer_active_count=0
timed_user_bus_address="unix:path=/run/user/1000/bus"
timed_user_unit="timed-qt5.service"
timed_user_unit_path="/org/freedesktop/systemd1/unit/timed_2dqt5_2eservice"

writer_systemctl_state()
{
    local unit=$1
    writer_remote \
        "systemctl show $unit --property=ActiveState --value 2>/dev/null" |
        tr -d '\r\n'
}

writer_timed_state()
{
    local allow_user_bus_down=${1:-0}
    local output state user_manager_state
    if output="$(
        writer_remote \
            "busctl --address=$timed_user_bus_address --user get-property org.freedesktop.systemd1 $timed_user_unit_path org.freedesktop.systemd1.Unit ActiveState" \
            2>/dev/null
    )"; then
        state="$(
            printf '%s\n' "$output" |
                sed -n 's/^[[:space:]]*s "\([^"]*\)"[[:space:]]*$/\1/p'
        )"
        if [[ -n "$state" ]]; then
            printf '%s\n' "$state"
            return 0
        fi
    fi
    if ((allow_user_bus_down)); then
        user_manager_state="$(
            writer_systemctl_state "user@1000.service" || true
        )"
        if [[ -z "$user_manager_state" ]]; then
            user_manager_state="$(
                writer_remote \
                    "systemctl is-active user@1000.service 2>/dev/null || true" |
                    tr -d '\r\n'
            )" || return 1
        fi
        if [[ "$user_manager_state" == "inactive" ||
              "$user_manager_state" == "failed" ]]; then
            printf 'inactive\n'
            return 0
        fi
    fi
    return 1
}

writer_state()
{
    local unit=$1
    local allow_user_bus_down=${2:-0}
    if [[ "$unit" == "$timed_user_unit" ]]; then
        writer_timed_state "$allow_user_bus_down"
    else
        writer_systemctl_state "$unit"
    fi
}

writer_validate_state()
{
    local unit=$1
    local state=$2
    case "$state" in
        active|inactive|failed)
            ;;
        *)
            fatal "writer $unit has unstable ActiveState '$state'"
            ;;
    esac
}

detect_writer_states()
{
    local unit state
    writer_active_count=0
    for unit in "${writer_units[@]}"; do
        state="$(writer_state "$unit" 1)" ||
            fatal "could not determine ActiveState for $unit"
        writer_validate_state "$unit" "$state"
        unit_initial_state["$unit"]="$state"
        if [[ "$state" == "active" ]]; then
            unit_was_active["$unit"]=1
            writer_active_count=$((writer_active_count + 1))
        else
            unit_was_active["$unit"]=0
        fi
        unit_stopped["$unit"]=0
    done
}

print_writer_states()
{
    local unit
    for unit in "${writer_units[@]}"; do
        printf '  %-28s %s\n' "$unit" \
            "${unit_initial_state[$unit]}"
    done
}

writer_stop_unit()
{
    local unit=$1
    if [[ "$unit" == "$timed_user_unit" ]]; then
        writer_remote \
            "busctl --address=$timed_user_bus_address --user call org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager StopUnit ss $timed_user_unit replace"
    else
        writer_remote "systemctl stop $unit"
    fi
}

writer_start_unit()
{
    local unit=$1
    if [[ "$unit" == "$timed_user_unit" ]]; then
        writer_remote \
            "busctl --address=$timed_user_bus_address --user call org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager StartUnit ss $timed_user_unit replace"
    else
        writer_remote "systemctl start $unit"
    fi
}

writer_wait_for_state()
{
    local unit=$1
    local expected=$2
    local allow_user_bus_down=${3:-0}
    local deadline state
    deadline=$((SECONDS + writer_wait_timeout_seconds))
    while ((SECONDS <= deadline)); do
        if state="$(writer_state "$unit" "$allow_user_bus_down")"; then
            if [[ "$state" == "$expected" ]]; then
                return 0
            fi
        fi
        sleep 1
    done
    printf 'timed out waiting for %s to reach %s (last state: %s)\n' \
        "$unit" "$expected" "${state:-unknown}" >&2
    return 1
}

writer_wait_for_query()
{
    local unit=$1
    local deadline
    deadline=$((SECONDS + writer_wait_timeout_seconds))
    while ((SECONDS <= deadline)); do
        writer_state "$unit" 0 >/dev/null 2>&1 && return 0
        sleep 1
    done
    printf 'timed out waiting for %s state query\n' "$unit" >&2
    return 1
}

assert_writers_quiesced()
{
    local unit state
    for unit in "${writer_units[@]}"; do
        state="$(writer_state "$unit" 1)" ||
            fatal "could not verify writer quiescence for $unit"
        if [[ "$state" == "inactive" ||
              ( "$state" == "failed" &&
                "${unit_initial_state[$unit]}" == "failed" ) ]]; then
            continue
        fi
        fatal "writer reactivated or failed to stop: $unit ($state)"
    done
}

stop_writer_services()
{
    local unit
    for unit in "${writer_stop_order[@]}"; do
        [[ "${unit_was_active[$unit]}" == "1" ]] || continue
        unit_stopped["$unit"]=1
        writer_stop_unit "$unit" ||
            fatal "failed to request stop for $unit"
        if ! writer_wait_for_state "$unit" inactive 1; then
            fatal "failed to quiesce $unit"
        fi
    done
    assert_writers_quiesced
}

restart_writer_services()
{
    local rc=0
    local unit state
    for unit in "${writer_restart_order[@]}"; do
        [[ "${unit_stopped[$unit]:-0}" == "1" &&
           "${unit_was_active[$unit]:-0}" == "1" ]] || continue
        if [[ "$unit" == "$timed_user_unit" ]] &&
           ! writer_wait_for_query "$unit"; then
            printf 'ERROR: user bus is unavailable for %s\n' "$unit" >&2
            rc=1
            continue
        fi
        if state="$(writer_state "$unit" 0)" &&
           [[ "$state" == "active" ]]; then
            unit_stopped["$unit"]=0
            continue
        fi
        if writer_start_unit "$unit" &&
           writer_wait_for_state "$unit" active 0; then
            unit_stopped["$unit"]=0
        else
            printf 'ERROR: failed to restart %s\n' "$unit" >&2
            rc=1
        fi
    done
    return "$rc"
}

