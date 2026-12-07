#!/usr/bin/env bash
# Verify that a host running a released opensight-ffmpeg runtime (which owned
# unversioned .so symlinks) upgrades to the split runtime and co-installs the
# devel subpackage in one DNF transaction without file conflicts.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
BASE_IMAGE=${BASE_IMAGE:-quay.io/almalinuxorg/almalinux@sha256:607a7368ceaff7b76991a9d33ca489dcd6f2b699deaa65ef712d7b8d661ddcc3}
PODMAN_ROOT=${PODMAN_ROOT:-$HOME/.local/share/containers/storage}
PODMAN_RUNROOT=${PODMAN_RUNROOT:-${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/containers}

old_rpm=
rpm_path=
devel_rpm_path=
log_file=
mirror=${MIRROR:-}
vault_mirror=${VAULT_MIRROR:-}
no_vault=${NO_VAULT:-0}
while (( $# )); do
    case "$1" in
        --old-rpm) old_rpm=$2; shift 2 ;;
        --rpm) rpm_path=$2; shift 2 ;;
        --devel-rpm) devel_rpm_path=$2; shift 2 ;;
        --mirror) mirror=$2; shift 2 ;;
        --vault-mirror) vault_mirror=$2; shift 2 ;;
        --no-vault) no_vault=1; shift ;;
        --log) log_file=$2; shift 2 ;;
        -h|--help)
            echo "usage: $0 --old-rpm FILE_OR_URL --rpm FILE --devel-rpm FILE [--mirror URL] [--vault-mirror URL] [--no-vault] [--log FILE]"
            exit 0
            ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done
[[ -n $old_rpm && -n $rpm_path && -n $devel_rpm_path ]] \
    || { echo "--old-rpm, --rpm and --devel-rpm are required" >&2; exit 2; }
[[ -f $rpm_path && -f $devel_rpm_path ]] || { echo "RPM or devel RPM not found" >&2; exit 2; }
[[ -n $log_file ]] && exec > >(tee -a "$log_file") 2>&1

fail() {
    printf 'upgrade verification failed: %s\n' "$*" >&2
    exit 1
}

podman_cmd=(podman --root "$PODMAN_ROOT" --runroot "$PODMAN_RUNROOT")

download_dir=
cleanup() {
    [[ -n $download_dir ]] && rm -rf "$download_dir"
}
trap cleanup EXIT

if [[ $old_rpm == http://* || $old_rpm == https://* ]]; then
    download_dir=$(mktemp -d)
    echo "downloading $old_rpm"
    curl -fL --retry 3 --connect-timeout 30 \
        -o "$download_dir/$(basename "${old_rpm%%\?*}")" "$old_rpm"
    old_rpm="$download_dir/$(basename "${old_rpm%%\?*}")"
fi
[[ -f $old_rpm ]] || fail "old runtime RPM not found: $old_rpm"

old_dir=$(cd -- "$(dirname -- "$old_rpm")" && pwd)
new_dir=$(cd -- "$(dirname -- "$rpm_path")" && pwd)
devel_dir=$(cd -- "$(dirname -- "$devel_rpm_path")" && pwd)

mount_args=(-v "$old_dir:/old-rpms:ro" -v "$new_dir:/new-rpms:ro")
container_devel="/new-rpms/$(basename "$devel_rpm_path")"
if [[ $devel_dir != "$new_dir" ]]; then
    mount_args+=(-v "$devel_dir:/devel-rpms:ro")
    container_devel="/devel-rpms/$(basename "$devel_rpm_path")"
fi

"${podman_cmd[@]}" run --rm --platform linux/amd64/v2 --network=host \
    --security-opt label=disable \
    -e "MIRROR=$mirror" -e "VAULT_MIRROR=$vault_mirror" -e "NO_VAULT=$no_vault" \
    "${mount_args[@]}" \
    -v "$SCRIPT_DIR:/packaging:ro" \
    "$BASE_IMAGE" /bin/bash /packaging/verify-upgrade-installed.sh \
    "/old-rpms/$(basename "$old_rpm")" \
    "/new-rpms/$(basename "$rpm_path")" \
    "$container_devel"

echo "upgrade verification passed"
