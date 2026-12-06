#!/usr/bin/env bash
# Run inside the pinned AlmaLinux 10.2 x86_64_v2 build container.
set -euo pipefail

: "${MIRROR:=}"
: "${VAULT_MIRROR:=}"
: "${NO_VAULT:=0}"
: "${JOBS:=$(nproc)}"
: "${RPMBUILD_TOPDIR:=/work/rpmbuild}"
: "${PACKAGING_DIR:=/packaging}"
: "${SOURCES_DIR:=/sources}"
: "${LOGS_DIR:=/logs}"
: "${REPO_SCRIPT:=$PACKAGING_DIR/configure-repos.py}"
: "${REPO_CONFIG_FILE:=$PACKAGING_DIR/repos.lock.json}"

export LC_ALL=C
mkdir -p "$LOGS_DIR" "$RPMBUILD_TOPDIR"/{BUILD,BUILDROOT,RPMS,SOURCES,SPECS,SRPMS}

printf 'build container: mirror=%s vault_mirror=%s no_vault=%s jobs=%s\n' \
    "${MIRROR:-<repos.lock.json>}" "${VAULT_MIRROR:-<repos.lock.json>}" \
    "$NO_VAULT" "$JOBS"
bash "$PACKAGING_DIR/verify-build-environment.sh" pre \
    | tee "$LOGS_DIR/build-environment-pre.txt"

repo_args=(--config "$REPO_CONFIG_FILE" --record "$LOGS_DIR/repository-source.json")
[[ -n $MIRROR ]] && repo_args+=(--mirror "$MIRROR")
[[ -n $VAULT_MIRROR ]] && repo_args+=(--vault-mirror "$VAULT_MIRROR")
[[ $NO_VAULT == 1 ]] && repo_args+=(--no-vault)
python3 "$REPO_SCRIPT" "${repo_args[@]}" \
    | tee "$LOGS_DIR/repositories.txt"

dnf -y --setopt=install_weak_deps=False install dnf-plugins-core rpm-build \
    2>&1 | tee "$LOGS_DIR/dnf-tools.log"
dnf -y --enablerepo=crb --setopt=install_weak_deps=False \
    builddep "$PACKAGING_DIR/opensight-ffmpeg.spec" \
    2>&1 | tee "$LOGS_DIR/dnf-builddep.log"

bash "$PACKAGING_DIR/verify-build-environment.sh" post \
    | tee "$LOGS_DIR/build-environment-post.txt"

cp -a "$SOURCES_DIR"/. "$RPMBUILD_TOPDIR/SOURCES/"
cp "$PACKAGING_DIR/sources.lock.json" "$PACKAGING_DIR/verify-sources.py" \
    "$RPMBUILD_TOPDIR/SOURCES/"
cp "$PACKAGING_DIR/opensight-ffmpeg.spec" "$RPMBUILD_TOPDIR/SPECS/"

python3 "$RPMBUILD_TOPDIR/SOURCES/verify-sources.py" \
    --lock "$RPMBUILD_TOPDIR/SOURCES/sources.lock.json" \
    --source-dir "$RPMBUILD_TOPDIR/SOURCES" \
    | tee "$LOGS_DIR/source-verification.txt"

rpmbuild -ba --target x86_64_v2-linux \
    --define "_topdir $RPMBUILD_TOPDIR" \
    --define "_smp_mflags -j$JOBS" \
    --define "_smp_build_ncpus $JOBS" \
    "$RPMBUILD_TOPDIR/SPECS/opensight-ffmpeg.spec" \
    2>&1 | tee "$LOGS_DIR/rpmbuild.log"

find "$RPMBUILD_TOPDIR/RPMS" "$RPMBUILD_TOPDIR/SRPMS" -type f -name '*.rpm' \
    -printf '%s %p\n'
