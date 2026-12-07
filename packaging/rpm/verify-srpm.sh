#!/usr/bin/env bash
# Rebuild the supplied SRPM in a fresh container, compare both rebuilt binary
# RPMs with the candidates, then install and exercise the rebuilt pair.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
BASE_IMAGE=${BASE_IMAGE:-quay.io/almalinuxorg/almalinux@sha256:607a7368ceaff7b76991a9d33ca489dcd6f2b699deaa65ef712d7b8d661ddcc3}
PODMAN_ROOT=${PODMAN_ROOT:-$HOME/.local/share/containers/storage}
PODMAN_RUNROOT=${PODMAN_RUNROOT:-${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/containers}

srpm_path=
rpm_path=
devel_rpm_path=
work_dir=
log_file=
mirror=${MIRROR:-}
vault_mirror=${VAULT_MIRROR:-}
no_vault=${NO_VAULT:-0}
jobs=$(nproc)
while (( $# )); do
    case "$1" in
        --srpm) srpm_path=$2; shift 2 ;;
        --rpm) rpm_path=$2; shift 2 ;;
        --devel-rpm) devel_rpm_path=$2; shift 2 ;;
        --work-dir) work_dir=$2; shift 2 ;;
        --mirror) mirror=$2; shift 2 ;;
        --vault-mirror) vault_mirror=$2; shift 2 ;;
        --no-vault) no_vault=1; shift ;;
        --log) log_file=$2; shift 2 ;;
        --jobs) jobs=$2; shift 2 ;;
        -h|--help)
            echo "usage: $0 --srpm FILE --rpm FILE --devel-rpm FILE --work-dir DIR [--mirror URL] [--vault-mirror URL] [--no-vault] [--log FILE] [--jobs N]"
            exit 0
            ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done
[[ -n $srpm_path && -n $rpm_path && -n $devel_rpm_path && -n $work_dir ]] \
    || { echo "--srpm, --rpm, --devel-rpm and --work-dir are required" >&2; exit 2; }
[[ -f $srpm_path && -f $rpm_path && -f $devel_rpm_path ]] \
    || { echo "RPM, devel RPM or SRPM not found" >&2; exit 2; }
[[ -n $log_file ]] && exec > >(tee -a "$log_file") 2>&1

fail() {
    printf 'SRPM rebuild verification failed: %s\n' "$*" >&2
    exit 1
}

podman_cmd=(podman --root "$PODMAN_ROOT" --runroot "$PODMAN_RUNROOT")
mkdir -p "$work_dir"

echo "== rebuild =="
"${podman_cmd[@]}" run --rm --platform linux/amd64/v2 --network=host \
    --security-opt label=disable \
    -v "$(cd -- "$(dirname -- "$srpm_path")" && pwd):/src:ro" \
    -v "$(cd -- "$work_dir" && pwd):/out" \
    -v "$SCRIPT_DIR:/packaging:ro" \
    -e "JOBS=$jobs" -e "MIRROR=$mirror" -e "VAULT_MIRROR=$vault_mirror" \
    -e "NO_VAULT=$no_vault" \
    "$BASE_IMAGE" /bin/bash /packaging/rebuild-srpm.sh "/src/$(basename "$srpm_path")"

mapfile -t rebuilt_rpms < <(find "$work_dir/rebuilt" -maxdepth 1 -type f -name 'opensight-ffmpeg-*.rpm')
[[ ${#rebuilt_rpms[@]} -eq 2 ]] \
    || fail "expected the runtime and devel binary RPMs, found ${#rebuilt_rpms[@]}"
rebuilt_rpm=
rebuilt_devel_rpm=
for rebuilt in "${rebuilt_rpms[@]}"; do
    case $(rpm -qp --qf '%{NAME}' "$rebuilt") in
        opensight-ffmpeg) rebuilt_rpm=$rebuilt ;;
        opensight-ffmpeg-devel) rebuilt_devel_rpm=$rebuilt ;;
        *) fail "unexpected rebuilt package: $rebuilt" ;;
    esac
done
[[ -n $rebuilt_rpm && -n $rebuilt_devel_rpm ]] \
    || fail "the rebuilt RPM set is incomplete"

compare_rpm() {
    local candidate=$1
    local rebuilt=$2
    local label=$3
    local candidate_nevra rebuilt_nevra
    candidate_nevra=$(rpm -qp --qf '%{NEVRA}' "$candidate")
    rebuilt_nevra=$(rpm -qp --qf '%{NEVRA}' "$rebuilt")
    [[ $candidate_nevra == "$rebuilt_nevra" ]] \
        || fail "$label rebuilt NEVRA $rebuilt_nevra differs from $candidate_nevra"
    local candidate_files rebuilt_files
    candidate_files=$(rpm -qpl "$candidate" | sort)
    rebuilt_files=$(rpm -qpl "$rebuilt" | sort)
    [[ $candidate_files == "$rebuilt_files" ]] || {
        diff <(printf '%s\n' "$candidate_files") <(printf '%s\n' "$rebuilt_files") >&2 || true
        fail "$label rebuilt payload file list differs"
    }
    local candidate_requires rebuilt_requires
    candidate_requires=$(rpm -qp --requires "$candidate" | sort)
    rebuilt_requires=$(rpm -qp --requires "$rebuilt" | sort)
    [[ $candidate_requires == "$rebuilt_requires" ]] \
        || fail "$label rebuilt generated Requires differ"
    local candidate_provides rebuilt_provides
    candidate_provides=$(rpm -qp --provides "$candidate" | sort)
    rebuilt_provides=$(rpm -qp --provides "$rebuilt" | sort)
    [[ $candidate_provides == "$rebuilt_provides" ]] \
        || fail "$label rebuilt generated Provides differ"

    local candidate_sha rebuilt_sha
    candidate_sha=$(sha256sum "$candidate" | awk '{print $1}')
    rebuilt_sha=$(sha256sum "$rebuilt" | awk '{print $1}')
    printf '%s candidate sha256: %s\n%s rebuilt sha256:   %s\n' \
        "$label" "$candidate_sha" "$label" "$rebuilt_sha"
    if [[ $candidate_sha == "$rebuilt_sha" ]]; then
        echo "$label rebuilt RPM is byte-identical to the candidate"
    else
        echo "$label rebuilt RPM is not byte-identical; payload and metadata match"
    fi
}

echo "== comparison =="
compare_rpm "$rpm_path" "$rebuilt_rpm" "runtime"
compare_rpm "$devel_rpm_path" "$rebuilt_devel_rpm" "devel"

echo "== rebuilt package checks and isolated install =="
verify_args=(--rpm "$rebuilt_rpm" --devel-rpm "$rebuilt_devel_rpm" --srpm "$srpm_path")
if [[ -n $mirror ]]; then
    verify_args+=(--mirror "$mirror")
fi
if [[ -n $vault_mirror ]]; then
    verify_args+=(--vault-mirror "$vault_mirror")
fi
if [[ $no_vault == 1 ]]; then
    verify_args+=(--no-vault)
fi
bash "$SCRIPT_DIR/verify-package.sh" "${verify_args[@]}"

rebuilt_nevra=$(rpm -qp --qf '%{NEVRA}' "$rebuilt_rpm")
echo "SRPM rebuild verification passed for $rebuilt_nevra and $(rpm -qp --qf '%{NEVRA}' "$rebuilt_devel_rpm")"
