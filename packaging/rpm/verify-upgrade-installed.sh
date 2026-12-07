#!/usr/bin/env bash
# Verify the upgrade path from a released runtime RPM that owned unversioned
# .so symlinks to the split runtime + devel pair.  Runs inside a clean target
# container.
set -euo pipefail

old_rpm=${1:?usage: verify-upgrade-installed.sh OLD_RUNTIME NEW_RUNTIME NEW_DEVEL}
new_rpm=${2:?usage: verify-upgrade-installed.sh OLD_RUNTIME NEW_RUNTIME NEW_DEVEL}
devel_rpm=${3:?usage: verify-upgrade-installed.sh OLD_RUNTIME NEW_RUNTIME NEW_DEVEL}
: "${MIRROR:=}"
: "${VAULT_MIRROR:=}"
: "${NO_VAULT:=0}"
: "${REPO_CONFIG:=/packaging/repos.lock.json}"

fail() {
    printf 'upgrade verification failed: %s\n' "$*" >&2
    exit 1
}

(( EUID == 0 )) || fail "must run as root inside the target container"
for rpm in "$old_rpm" "$new_rpm" "$devel_rpm"; do
    [[ -f $rpm ]] || fail "RPM not found: $rpm"
done

private_lib=/usr/lib/opensight/ffmpeg/lib
devel_lib_symlinks=(libavcodec.so libavformat.so libavfilter.so libavutil.so \
    libswresample.so libswscale.so libx264.so libx265.so)

# Derive the expected releases from the package headers under test instead of
# hardcoding a released build.
old_vr=$(rpm -qp --qf '%{VERSION}-%{RELEASE}' "$old_rpm")
new_vr=$(rpm -qp --qf '%{VERSION}-%{RELEASE}' "$new_rpm")
devel_vr=$(rpm -qp --qf '%{VERSION}-%{RELEASE}' "$devel_rpm")
[[ $old_vr != "$new_vr" ]] \
    || fail "the candidate runtime ($new_vr) does not upgrade the released one"
[[ $devel_vr == "$new_vr" ]] \
    || fail "devel candidate $devel_vr does not match runtime candidate $new_vr"

repo_args=(--config "$REPO_CONFIG" --record /tmp/repository-source.json)
[[ -n $MIRROR ]] && repo_args+=(--mirror "$MIRROR")
[[ -n $VAULT_MIRROR ]] && repo_args+=(--vault-mirror "$VAULT_MIRROR")
[[ $NO_VAULT == 1 ]] && repo_args+=(--no-vault)
python3 /packaging/configure-repos.py "${repo_args[@]}"

echo "== install the released runtime =="
dnf -y --setopt=install_weak_deps=False install "$old_rpm"
installed_old_vr=$(rpm -q --qf '%{VERSION}-%{RELEASE}' opensight-ffmpeg)
[[ $installed_old_vr == "$old_vr" ]] \
    || fail "unexpected old runtime release: $installed_old_vr (expected $old_vr)"
# The released runtime owned the unversioned linker symlinks.
old_owner=$(rpm -q --qf '%{NAME}' -f "$private_lib/libavcodec.so")
[[ $old_owner == opensight-ffmpeg ]] \
    || fail "old runtime does not own libavcodec.so (owner: $old_owner)"

echo "== devel alone must not install against the old runtime =="
if dnf -y --setopt=install_weak_deps=False install "$devel_rpm" \
    >/tmp/devel-alone.log 2>&1; then
    fail "opensight-ffmpeg-devel installed against the old runtime"
fi
pin_failure="nothing provides opensight-ffmpeg = $new_vr"
grep -Fq "$pin_failure" /tmp/devel-alone.log \
    || { cat /tmp/devel-alone.log >&2; fail "devel-alone failure is not the strict version pin"; }
echo "devel-alone failure matched the strict runtime pin:"
grep -F "$pin_failure" /tmp/devel-alone.log | head -n 5 || true
[[ $(rpm -q --qf '%{VERSION}-%{RELEASE}' opensight-ffmpeg) == "$old_vr" ]] \
    || fail "the failed devel install changed the runtime"
if rpm -q opensight-ffmpeg-devel >/dev/null 2>&1; then
    fail "opensight-ffmpeg-devel was partially installed"
fi

echo "== upgrade runtime and co-install devel in one transaction =="
dnf -y --setopt=install_weak_deps=False install "$new_rpm" "$devel_rpm"
new_release=$(rpm -q --qf '%{VERSION}-%{RELEASE}' opensight-ffmpeg)
devel_release=$(rpm -q --qf '%{VERSION}-%{RELEASE}' opensight-ffmpeg-devel)
[[ $new_release == "$new_vr" ]] \
    || fail "installed runtime $new_release differs from candidate $new_vr"
[[ $new_release == "$devel_release" ]] \
    || fail "runtime and devel releases differ: $new_release / $devel_release"
[[ $new_release != "$old_vr" ]] || fail "runtime was not upgraded"
grep -qx "opensight-ffmpeg = $new_release" \
    <<<"$(rpm -q --requires opensight-ffmpeg-devel)" \
    || fail "devel does not pin the upgraded runtime"

echo "== ownership after the transaction =="
[[ $(rpm -q --qf '%{NAME}' -f "$private_lib/libavcodec.so") == opensight-ffmpeg-devel ]] \
    || fail "unversioned libavcodec.so is not owned by the devel package"
for symlink in "${devel_lib_symlinks[@]}"; do
    [[ $(rpm -q --qf '%{NAME}' -f "$private_lib/$symlink") == opensight-ffmpeg-devel ]] \
        || fail "$symlink is not owned by the devel package"
done
# The old runtime shipped an unversioned libavdevice.so; the split removes it
# and the devel package intentionally does not claim it.
[[ ! -e "$private_lib/libavdevice.so" ]] \
    || fail "the removed unversioned libavdevice.so is still installed"
for library in libavcodec libavdevice libavfilter libavformat libavutil \
    libswresample libswscale libx264 libx265; do
    match=
    for candidate in "$private_lib/$library".so.[0-9]*; do
        [[ -f $candidate ]] && { match=$candidate; break; }
    done
    [[ -n $match ]] || fail "missing versioned $library.so.*"
    [[ $(rpm -q --qf '%{NAME}' -f "$match") == opensight-ffmpeg ]] \
        || fail "$match is not owned by the runtime package"
done
[[ $(rpm -q --qf '%{NAME}' -f /usr/bin/ffmpeg) == opensight-ffmpeg ]] \
    || fail "/usr/bin/ffmpeg is not owned by the runtime package"
[[ $(rpm -q --qf '%{NAME}' -f /usr/lib/opensight/ffmpeg/include/libavcodec/avcodec.h) \
    == opensight-ffmpeg-devel ]] || fail "headers are not owned by the devel package"
[[ $(rpm -q --qf '%{NAME}' -f /usr/lib/opensight/ffmpeg/lib/pkgconfig/libavcodec.pc) \
    == opensight-ffmpeg-devel ]] || fail "pkg-config files are not owned by the devel package"

rpm -V opensight-ffmpeg || fail "rpm -V reported runtime modifications"
rpm -V opensight-ffmpeg-devel || fail "rpm -V reported devel modifications"

echo "upgrade verification passed: $old_vr -> $new_vr with opensight-ffmpeg-devel"
