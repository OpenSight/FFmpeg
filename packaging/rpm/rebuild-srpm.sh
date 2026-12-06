#!/usr/bin/env bash
# Rebuild an opensight-ffmpeg source RPM inside the pinned build container.
set -euo pipefail

srpm=${1:?usage: rebuild-srpm.sh SRPM}
: "${MIRROR:=}"
: "${VAULT_MIRROR:=}"
: "${NO_VAULT:=0}"
: "${JOBS:=$(nproc)}"
: "${PACKAGING_DIR:=/packaging}"
: "${OUTPUT_DIR:=/out}"
: "${REPO_SCRIPT:=$PACKAGING_DIR/configure-repos.py}"
: "${REPO_CONFIG_FILE:=$PACKAGING_DIR/repos.lock.json}"

export LC_ALL=C
mkdir -p "$OUTPUT_DIR/rpmbuild"/{BUILD,BUILDROOT,RPMS,SOURCES,SPECS,SRPMS} "$OUTPUT_DIR/rebuilt"

repo_args=(--config "$REPO_CONFIG_FILE" --record "$OUTPUT_DIR/repository-source.json")
[[ -n $MIRROR ]] && repo_args+=(--mirror "$MIRROR")
[[ -n $VAULT_MIRROR ]] && repo_args+=(--vault-mirror "$VAULT_MIRROR")
[[ $NO_VAULT == 1 ]] && repo_args+=(--no-vault)
python3 "$REPO_SCRIPT" "${repo_args[@]}"
dnf -y --setopt=install_weak_deps=False install dnf-plugins-core rpm-build \
    2>&1 | tee "$OUTPUT_DIR/dnf-tools.log"
dnf -y --enablerepo=crb --setopt=install_weak_deps=False builddep "$srpm" \
    2>&1 | tee "$OUTPUT_DIR/dnf-builddep.log"
bash "$PACKAGING_DIR/verify-build-environment.sh" rebuild \
    | tee "$OUTPUT_DIR/build-environment.txt"

rpmbuild --rebuild --target x86_64_v2-linux \
    --define "_topdir $OUTPUT_DIR/rpmbuild" \
    --define "_smp_mflags -j$JOBS" \
    --define "_smp_build_ncpus $JOBS" \
    "$srpm" 2>&1 | tee "$OUTPUT_DIR/rpmbuild.log"

while IFS= read -r -d '' rebuilt; do
    cp -a "$rebuilt" "$OUTPUT_DIR/rebuilt/"
done < <(find "$OUTPUT_DIR/rpmbuild/RPMS" -type f -name '*.rpm' -print0)

find "$OUTPUT_DIR/rebuilt" -type f -name '*.rpm' -printf '%s %p\n'
