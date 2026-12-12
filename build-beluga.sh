#!/usr/bin/env bash
set -euo pipefail

asteroid_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source_dir="$(dirname -- "$asteroid_dir")"
image="localhost/bolideos-build:walnascar"

for config in local.conf bblayers.conf; do
    if [[ ! -f "$asteroid_dir/build/conf/$config" ]]; then
        printf 'Missing build configuration: %s\n' "$asteroid_dir/build/conf/$config" >&2
        exit 1
    fi
done

if ! podman image exists "$image"; then
    podman build --jobs 2 -t "$image" -f "$asteroid_dir/Dockerfile" "$asteroid_dir"
fi

podman run --rm --name bolideos-beluga-build \
    --userns=keep-id --user "$(id -u):$(id -g)" \
    --cpus=4 --memory=10g --pids-limit=2048 --security-opt label=disable \
    -v "$source_dir:$source_dir" -w "$asteroid_dir" "$image" \
    bash -c 'source src/oe-core/oe-init-build-env build >/dev/null && bitbake asteroid-image' \
    2>&1 | tee "$asteroid_dir/build/build-beluga.log"

"$asteroid_dir/scripts/publish-beluga-current-artifacts.sh"
