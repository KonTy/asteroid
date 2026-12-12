#!/usr/bin/env bash
set -Eeuo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
asteroid_dir="$(cd -- "$script_dir/.." && pwd)"
source_dir="$(cd -- "$asteroid_dir/.." && pwd)"
container_image="localhost/bolideos-build:walnascar"
log_file="$asteroid_dir/build/final-gate.log"
serial=""
archive=""
archive_max_age_minutes=60
intermediate=0
print_plan=0
source_frozen_token=""
gate_tmp=""
fence_before=""
fence_after=""
source_evidence=""
evidence_dir=""
fastboot_recovery_needed=0

usage() {
    cat <<'EOF'
Usage:
  beluga-final-gate.sh --print-plan
  beluga-final-gate.sh SOURCE_FROZEN --serial SERIAL --archive FILE [options]

The exact SOURCE_FROZEN token is mandatory before any test or build runs.
The final deployment step is always a flash dry-run; this script never passes
--execute.

Options:
  --serial SERIAL                Fastboot/archive serial
  --archive FILE                 Fresh verified data archive plus FILE.sha256
  --archive-max-age-minutes N    Maximum archive age at deployment dry-run (60)
  --intermediate                 Run intermediate artifact/flash verification
  --print-plan                   Print the ordered plan without execution
  -h, --help                     Show this help
EOF
}

fatal() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

cleanup() {
    local rc=$?
    trap - EXIT
    if ((fastboot_recovery_needed)); then
        if ! run_logged "$script_dir/transition-beluga-transport.sh" \
            --serial "$serial" --to-android --execute; then
            printf 'WARNING: automatic Fastboot-to-ADB recovery failed.\n' \
                | tee -a "$log_file" >&2
            if ((rc == 0)); then
                rc=1
            fi
        else
            fastboot_recovery_needed=0
        fi
    fi
    if [[ -n "$gate_tmp" && -d "$gate_tmp" ]]; then
        rm -rf -- "$gate_tmp"
    fi
    exit "$rc"
}
trap cleanup EXIT

print_gate_plan() {
    local plan_serial="${serial:-SERIAL}"
    local plan_archive="${archive:-/path/to/fresh-beluga-data.tar}"
    cat <<'EOF'
1. ./scripts/verify-beluga-build-entrypoints.sh --source-frozen
2. manifest-beluga-source-fence.sh --output BEFORE
3. ./scripts/tests/test-beluga-tools.sh
4. cmake/test bolide-powerd with BUILD_TESTS=ON
5. cmake/build bolide-shell with BUILD_TESTS=ON
6. cmake/build/ctest bolide-shell/tests/tst_powerddisplayadapter
7. cmake/build/ctest real powerd XML -> shell display parser
8. QT_QPA_PLATFORM=offscreen qmltestrunner -input bolide-shell/tests/tst_battery_ui.qml
9. python3 -m unittest discover -s bolide-shell/tests -p 'test_*.py'
10. cmake/test bolide-fitness with BUILD_TESTS=ON
11. bash bolide-user-lifecycle/tests/test-user-lifecycle.sh
12. bash bolide-power-config/tests/test-subsystemctl.sh
13. bash bolide-power-config/tests/test-suspend-helper.sh
14. bash bolide-power-config/tests/test-systemd-policy.sh
15. bash bolide-power-config/tests/test-kernel-power-candidates.sh
16. bash scripts/tests/test-qualify-beluga-runtime.sh (fake/local only)
17. podman build the declared build container (reusing its image cache)
18. bitbake bolide-powerd bolide-shell bolide-fitness bolide-power-config bolide-user-lifecycle -c compile -f
19. bitbake bolide-powerd bolide-shell bolide-fitness bolide-power-config bolide-user-lifecycle
20. ./scripts/verify-beluga-ipk-maintainerscripts.sh
21. bitbake linux-beluga -c patch -f
22. bitbake linux-beluga -c configure -f
23. bitbake linux-beluga -c validate_beluga_power_config -f
24. bitbake linux-beluga -c compile -f
25. bitbake asteroid-image -c clean
26. bitbake asteroid-image
27. ./scripts/publish-beluga-current-artifacts.sh
28. ./scripts/verify-beluga-artifacts.sh [--qualification] with the source fence
29. ./scripts/export-beluga-data-adb.sh --adb-serial 231aef53 --archive NEW_FILE --execute
30. verify-beluga-data-archive.sh on NEW_FILE
31. enforce NEW_FILE age, then transition 231aef53 from verified ADB to Fastboot
32. ./scripts/flash-beluga-data-safe.sh --serial 231aef53 --archive NEW_FILE \
    --source-fence FENCE [--intermediate]
33. transition 231aef53 from verified Fastboot back to ADB
34. manifest-beluga-source-fence.sh --output AFTER
35. cmp BEFORE AFTER and persist build/final-gate-evidence/
EOF
    printf '\nTrigger command:\n  ./scripts/beluga-final-gate.sh SOURCE_FROZEN \\\n'
    printf '    --serial %q --archive %q\n' "$plan_serial" "$plan_archive"
    cat <<'EOF'

Use --intermediate only for an explicitly intermediate delivery. Omit it for
qualification. Add --print-plan to inspect this sequence without execution.
EOF
}

run_logged() {
    printf '+'
    printf ' %q' "$@"
    printf '\n'
    "$@" 2>&1 | tee -a "$log_file"
}

run_bitbake() {
    podman run --rm --name bolideos-beluga-build \
        --userns=keep-id --user "$(id -u):$(id -g)" \
        --cpus=4 --memory=10g --pids-limit=2048 \
        --security-opt label=disable \
        -v "$source_dir:$source_dir" -w "$asteroid_dir" "$container_image" \
        bash -c 'source src/oe-core/oe-init-build-env build >/dev/null &&
                 exec bitbake "$@"' -- "$@"
}

check_fresh_archive() {
    local now mtime age
    [[ -f "$archive" && ! -L "$archive" ]] ||
        fatal "fresh archive is missing or not a regular file: $archive"
    [[ -f "$archive.sha256" && ! -L "$archive.sha256" ]] ||
        fatal "fresh archive checksum sidecar is missing: $archive.sha256"
    now="$(date +%s)"
    mtime="$(stat -Lc '%Y' "$archive")"
    age=$((now - mtime))
    ((age >= -300)) ||
        fatal "archive mtime is more than five minutes in the future"
    ((age <= archive_max_age_minutes * 60)) ||
        fatal "archive is older than $archive_max_age_minutes minutes"
    "$script_dir/verify-beluga-data-archive.sh" \
        --archive "$archive" --serial "$serial"
}

if (($# > 0)) && [[ "$1" == "SOURCE_FROZEN" ]]; then
    source_frozen_token=$1
    shift
fi

while (($#)); do
    case "$1" in
        --serial|--archive|--archive-max-age-minutes)
            (($# >= 2)) || fatal "$1 requires a value"
            case "$1" in
                --serial) serial=$2 ;;
                --archive) archive=$2 ;;
                --archive-max-age-minutes) archive_max_age_minutes=$2 ;;
            esac
            shift 2
            ;;
        --intermediate)
            intermediate=1
            shift
            ;;
        --print-plan)
            print_plan=1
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

if ((print_plan)); then
    print_gate_plan
    exit 0
fi

[[ "$source_frozen_token" == "SOURCE_FROZEN" ]] || {
    print_gate_plan
    fatal "builds are disabled until the exact SOURCE_FROZEN token is supplied"
}
[[ -n "$serial" && "$serial" =~ ^[A-Za-z0-9._-]+$ ]] ||
    fatal "--serial is required and must be safe"
[[ "$serial" == "231aef53" ]] ||
    fatal "--serial must select the authorized Beluga 231aef53"
[[ -n "$archive" ]] || fatal "--archive is required"
[[ ! -e "$archive" && ! -e "$archive.sha256" ]] ||
    fatal "--archive and its sidecar must be new/nonexistent before the gate"
[[ "$archive_max_age_minutes" =~ ^[0-9]+$ ]] &&
    ((archive_max_age_minutes > 0)) ||
    fatal "--archive-max-age-minutes must be positive"

mkdir -p "$asteroid_dir/build"
: >"$log_file"
gate_tmp="$(mktemp -d)"
fence_before="$gate_tmp/source-fence-before.tsv"
fence_after="$gate_tmp/source-fence-after.tsv"
source_evidence="$gate_tmp/source-provenance.tsv"

run_logged "$script_dir/verify-beluga-build-entrypoints.sh" \
    --source-frozen --evidence-file "$source_evidence"
run_logged "$script_dir/manifest-beluga-source-fence.sh" \
    --output "$fence_before"
run_logged "$script_dir/tests/test-beluga-tools.sh"

run_logged cmake -S "$source_dir/bolide-powerd" \
    -B "$gate_tmp/bolide-powerd" -DBUILD_TESTS=ON
run_logged cmake --build "$gate_tmp/bolide-powerd" --parallel 2
run_logged ctest --test-dir "$gate_tmp/bolide-powerd" --output-on-failure

run_logged cmake -S "$source_dir/bolide-shell" \
    -B "$gate_tmp/bolide-shell" -DBUILD_TESTS=ON
run_logged cmake --build "$gate_tmp/bolide-shell" --parallel 2
run_logged cmake -S "$source_dir/bolide-shell/tests" \
    -B "$gate_tmp/bolide-shell-tests"
run_logged cmake --build "$gate_tmp/bolide-shell-tests" --parallel 2
run_logged ctest --test-dir "$gate_tmp/bolide-shell-tests" --output-on-failure
run_logged cmake \
    -S "$script_dir/tests/powerd-display-contract" \
    -B "$gate_tmp/powerd-display-contract" \
    -DBOLIDE_SHELL_SOURCE="$source_dir/bolide-shell/src" \
    -DBOLIDE_POWERD_XML="$source_dir/bolide-powerd/src/org.bolideos.powerd.xml"
run_logged cmake --build "$gate_tmp/powerd-display-contract" --parallel 2
run_logged ctest --test-dir "$gate_tmp/powerd-display-contract" \
    --output-on-failure
run_logged env QT_QPA_PLATFORM=offscreen qmltestrunner \
    -input "$source_dir/bolide-shell/tests/tst_battery_ui.qml"
run_logged env PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover \
    -s "$source_dir/bolide-shell/tests" -p 'test_*.py'

run_logged cmake -S "$source_dir/bolide-fitness" \
    -B "$gate_tmp/bolide-fitness" -DBUILD_TESTS=ON
run_logged cmake --build "$gate_tmp/bolide-fitness" --parallel 2
run_logged ctest --test-dir "$gate_tmp/bolide-fitness" --output-on-failure

run_logged bash \
    "$source_dir/meta-bolide/recipes-bolide/bolide-user-lifecycle/tests/test-user-lifecycle.sh"
run_logged bash \
    "$source_dir/meta-bolide/recipes-bolide/bolide-power-config/tests/test-subsystemctl.sh"
run_logged bash \
    "$source_dir/meta-bolide/recipes-bolide/bolide-power-config/tests/test-suspend-helper.sh"
run_logged bash \
    "$source_dir/meta-bolide/recipes-bolide/bolide-power-config/tests/test-systemd-policy.sh"
run_logged bash \
    "$source_dir/meta-bolide/recipes-bolide/bolide-power-config/tests/test-kernel-power-candidates.sh"
runtime_qual_test="$script_dir/tests/test-qualify-beluga-runtime.sh"
[[ -f "$runtime_qual_test" ]] ||
    fatal "runtime qualification fake/local test is missing: $runtime_qual_test"
run_logged bash "$runtime_qual_test"

container_context="$gate_tmp/container-context"
mkdir -m 700 "$container_context"
run_logged podman build --jobs 2 -t "$container_image" \
    -f "$asteroid_dir/Dockerfile" "$container_context"

run_logged run_bitbake \
    bolide-powerd bolide-shell bolide-fitness bolide-power-config \
    bolide-user-lifecycle \
    -c compile -f
run_logged run_bitbake \
    bolide-powerd bolide-shell bolide-fitness bolide-power-config \
    bolide-user-lifecycle
run_logged "$script_dir/verify-beluga-ipk-maintainerscripts.sh"

run_logged run_bitbake linux-beluga -c patch -f
run_logged run_bitbake linux-beluga -c configure -f
run_logged run_bitbake linux-beluga \
    -c validate_beluga_power_config -f
run_logged run_bitbake linux-beluga -c compile -f

run_logged run_bitbake asteroid-image -c clean
run_logged run_bitbake asteroid-image
run_logged "$script_dir/publish-beluga-current-artifacts.sh"

if ((intermediate)); then
    run_logged "$script_dir/verify-beluga-artifacts.sh" \
        --source-fence "$fence_before"
else
    run_logged "$script_dir/verify-beluga-artifacts.sh" --qualification \
        --source-fence "$fence_before"
fi

evidence_dir="$asteroid_dir/build/final-gate-evidence/$(date -u '+%Y%m%dT%H%M%SZ')"
mkdir -m 700 -p "$evidence_dir"
cp "$fence_before" "$evidence_dir/source-fence.tsv"
(cd "$evidence_dir" &&
    sha256sum source-fence.tsv >source-fence.tsv.sha256)
cp "$source_evidence" "$evidence_dir/source-provenance.tsv"
cp "$log_file" "$evidence_dir/final-gate.log"
chmod 600 "$evidence_dir/"*

[[ ! -e "$archive" && ! -e "$archive.sha256" ]] ||
    fatal "archive path became occupied before fresh export"
run_logged "$script_dir/export-beluga-data-adb.sh" \
    --adb-serial "$serial" --archive "$archive" --execute
run_logged "$script_dir/verify-beluga-data-archive.sh" \
    --archive "$archive" --serial "$serial"
check_fresh_archive
flash_args=(
    --serial "$serial"
    --archive "$archive"
    --source-fence "$fence_before"
)
if ((intermediate)); then
    flash_args+=(--intermediate)
fi
fastboot_recovery_needed=1
run_logged "$script_dir/transition-beluga-transport.sh" \
    --serial "$serial" --to-fastboot --execute
run_logged "$script_dir/flash-beluga-data-safe.sh" "${flash_args[@]}"
run_logged "$script_dir/transition-beluga-transport.sh" \
    --serial "$serial" --to-android --execute
fastboot_recovery_needed=0

run_logged "$script_dir/manifest-beluga-source-fence.sh" \
    --output "$fence_after"
run_logged cmp "$fence_before" "$fence_after"
run_logged "$script_dir/manifest-beluga-source-fence.sh" \
    --verify "$fence_before"

cp "$fence_after" "$evidence_dir/source-fence.tsv"
(cd "$evidence_dir" &&
    sha256sum source-fence.tsv >source-fence.tsv.sha256)
cp "$source_evidence" "$evidence_dir/source-provenance.tsv"
cp "$log_file" "$evidence_dir/final-gate.log"
chmod 600 "$evidence_dir/"*

printf 'SOURCE_FROZEN gate completed through deployment dry-run.\n'
