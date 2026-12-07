#!/usr/bin/env bash
# Check an opensight-ffmpeg runtime/devel RPM pair and its SRPM on the build
# host, then install both binary RPMs with DNF in a clean, pinned AlmaLinux
# 10.2 x86_64_v2 container.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
BASE_IMAGE=${BASE_IMAGE:-quay.io/almalinuxorg/almalinux@sha256:607a7368ceaff7b76991a9d33ca489dcd6f2b699deaa65ef712d7b8d661ddcc3}
PODMAN_ROOT=${PODMAN_ROOT:-$HOME/.local/share/containers/storage}
PODMAN_RUNROOT=${PODMAN_RUNROOT:-${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/containers}

rpm_path=
devel_rpm_path=
srpm_path=
log_file=
mirror=${MIRROR:-}
vault_mirror=${VAULT_MIRROR:-}
no_vault=${NO_VAULT:-0}
while (( $# )); do
    case "$1" in
        --rpm) rpm_path=$2; shift 2 ;;
        --devel-rpm) devel_rpm_path=$2; shift 2 ;;
        --srpm) srpm_path=$2; shift 2 ;;
        --mirror) mirror=$2; shift 2 ;;
        --vault-mirror) vault_mirror=$2; shift 2 ;;
        --no-vault) no_vault=1; shift ;;
        --log) log_file=$2; shift 2 ;;
        -h|--help)
            echo "usage: $0 --rpm FILE --devel-rpm FILE --srpm FILE [--mirror URL] [--vault-mirror URL] [--no-vault] [--log FILE]"
            exit 0
            ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done
[[ -n $rpm_path && -n $devel_rpm_path && -n $srpm_path ]] \
    || { echo "--rpm, --devel-rpm and --srpm are required" >&2; exit 2; }
[[ -f $rpm_path && -f $devel_rpm_path && -f $srpm_path ]] \
    || { echo "RPM, devel RPM or SRPM not found" >&2; exit 2; }
[[ -n $log_file ]] && exec > >(tee -a "$log_file") 2>&1

fail() {
    printf 'package verification failed: %s\n' "$*" >&2
    exit 1
}

podman_cmd=(podman --root "$PODMAN_ROOT" --runroot "$PODMAN_RUNROOT")

# The private-soname pattern is extracted by selftest.sh; keep it on a line of
# its own in this exact form.
private_soname_re='^(libav(codec|device|filter|format|util)|libsw(scale|resample)|libx26[45])\.so'

devel_modules=(libavcodec libavformat libavfilter libavutil libswresample libswscale x264 x265)
devel_lib_symlinks=(libavcodec.so libavformat.so libavfilter.so libavutil.so \
    libswresample.so libswscale.so libx264.so libx265.so)
devel_header_dirs=(libavcodec libavfilter libavformat libavutil libswresample libswscale)
devel_codec_headers=(x264.h x264_config.h x265.h x265_config.h)
runtime_libraries=(libavcodec libavdevice libavfilter libavformat libavutil \
    libswresample libswscale libx264 libx265)

echo "== metadata =="
rpm -qp --qf 'NEVRA: %{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}\nARCH: %{ARCH}\nLICENSE: %{LICENSE}\nSOURCERPM: %{SOURCERPM}\n' "$rpm_path"
rpm -qpi "$rpm_path"
rpm -qpi "$devel_rpm_path"

pkg_name=$(rpm -qp --qf '%{NAME}' "$rpm_path")
devel_pkg_name=$(rpm -qp --qf '%{NAME}' "$devel_rpm_path")
pkg_version=$(rpm -qp --qf '%{VERSION}' "$rpm_path")
pkg_release=$(rpm -qp --qf '%{RELEASE}' "$rpm_path")
pkg_arch=$(rpm -qp --qf '%{ARCH}' "$rpm_path")
nevra="$pkg_name-$pkg_version-$pkg_release.$pkg_arch"
[[ $pkg_name == opensight-ffmpeg ]] || fail "unexpected package name: $pkg_name"
[[ $devel_pkg_name == opensight-ffmpeg-devel ]] \
    || fail "unexpected devel package name: $devel_pkg_name"
[[ $pkg_version == 8.0 ]] || fail "unexpected version: $pkg_version"
[[ $pkg_arch == x86_64_v2 ]] || fail "unexpected architecture: $pkg_arch"
# Release carries <source revision>.<packaging revision>.<UTC date>.<dist>.
[[ $pkg_release =~ ^[1-9][0-9]*\.[1-9][0-9]*\.[0-9]{8}\.el10$ ]] \
    || fail "release does not follow the OpenSight convention: $pkg_release"
# The published flat key is the actual basename, so the file name and the RPM
# header must agree; the manifest derives both from this header.
[[ $(basename "$rpm_path") == "$nevra.rpm" ]] \
    || fail "artifact file name does not match its header NEVRA: $nevra"
[[ $(rpm -qp --qf '%{LICENSE}' "$rpm_path") == GPL-3.0-or-later ]] \
    || fail "unexpected license"
srpm_name=$(basename "$srpm_path")
[[ $srpm_name == "$pkg_name-$pkg_version-$pkg_release.src.rpm" ]] \
    || fail "source RPM file name does not match the binary Release"
[[ $(rpm -qp --qf '%{SOURCERPM}' "$rpm_path") == "$srpm_name" ]] \
    || fail "binary RPM does not reference the supplied SRPM"

# The devel subpackage must be the same build of the same source.
devel_version=$(rpm -qp --qf '%{VERSION}' "$devel_rpm_path")
devel_release=$(rpm -qp --qf '%{RELEASE}' "$devel_rpm_path")
devel_arch=$(rpm -qp --qf '%{ARCH}' "$devel_rpm_path")
[[ $devel_version == "$pkg_version" && $devel_release == "$pkg_release" ]] \
    || fail "devel RPM release does not match the runtime RPM"
[[ $devel_arch == "$pkg_arch" ]] || fail "devel RPM architecture does not match"
devel_nevra="$devel_pkg_name-$devel_version-$devel_release.$devel_arch"
[[ $(basename "$devel_rpm_path") == "$devel_nevra.rpm" ]] \
    || fail "devel artifact file name does not match its header NEVRA: $devel_nevra"
[[ $(rpm -qp --qf '%{LICENSE}' "$devel_rpm_path") == GPL-3.0-or-later ]] \
    || fail "unexpected devel license"
[[ $(rpm -qp --qf '%{SOURCERPM}' "$devel_rpm_path") == "$srpm_name" ]] \
    || fail "devel RPM does not reference the supplied SRPM"

echo "== runtime payload =="
mapfile -t runtime_payload < <(rpm -qpl "$rpm_path")
for path in "${runtime_payload[@]}"; do
    case "$path" in
        /usr/bin/ffmpeg|/usr/bin/ffprobe) ;;
        /usr/lib/opensight/ffmpeg|/usr/lib/opensight/ffmpeg/bin|/usr/lib/opensight/ffmpeg/lib) ;;
        /usr/lib/opensight/ffmpeg/bin/ffmpeg|/usr/lib/opensight/ffmpeg/bin/ffprobe) ;;
        /usr/lib/opensight/ffmpeg/lib/libavcodec.so.*|\
        /usr/lib/opensight/ffmpeg/lib/libavdevice.so.*|\
        /usr/lib/opensight/ffmpeg/lib/libavfilter.so.*|\
        /usr/lib/opensight/ffmpeg/lib/libavformat.so.*|\
        /usr/lib/opensight/ffmpeg/lib/libavutil.so.*|\
        /usr/lib/opensight/ffmpeg/lib/libswresample.so.*|\
        /usr/lib/opensight/ffmpeg/lib/libswscale.so.*|\
        /usr/lib/opensight/ffmpeg/lib/libx264.so.*|\
        /usr/lib/opensight/ffmpeg/lib/libx265.so.*) ;;
        /usr/share/licenses/opensight-ffmpeg) ;;
        /usr/share/licenses/opensight-ffmpeg/*.md|\
        /usr/share/licenses/opensight-ffmpeg/COPYING.*) ;;
        *) fail "unexpected runtime payload path: $path" ;;
    esac
    # The runtime must not own any unversioned linker symlink.
    if [[ $path =~ ^/usr/lib/opensight/ffmpeg/lib/.*\.so$ ]]; then
        fail "unversioned library symlink in the runtime package: $path"
    fi
done
for expected in \
    /usr/bin/ffmpeg /usr/bin/ffprobe \
    /usr/lib/opensight/ffmpeg/bin/ffmpeg /usr/lib/opensight/ffmpeg/bin/ffprobe; do
    found=0
    for path in "${runtime_payload[@]}"; do
        [[ $path == "$expected" ]] && { found=1; break; }
    done
    (( found )) || fail "runtime payload is missing $expected"
done
for library in "${runtime_libraries[@]}"; do
    found=0
    for path in "${runtime_payload[@]}"; do
        if [[ $path =~ ^/usr/lib/opensight/ffmpeg/lib/${library}\.so\.[0-9] ]]; then
            found=1
            break
        fi
    done
    (( found )) || fail "runtime payload is missing the versioned ${library}.so.*"
done
for path in "${runtime_payload[@]}"; do
    case "$path" in
        */include/*|*/pkgconfig/*|*.a|*/share/doc/*|/usr/lib64/*)
            fail "development or system-path artifact in the runtime payload: $path" ;;
    esac
done
license_count=$(printf '%s\n' "${runtime_payload[@]}" | grep -c '^/usr/share/licenses/opensight-ffmpeg/')
(( license_count == 7 )) || fail "expected 7 license files, found $license_count"

echo "== devel payload =="
mapfile -t devel_payload < <(rpm -qpl "$devel_rpm_path")
for path in "${devel_payload[@]}"; do
    case "$path" in
        /usr/lib/opensight/ffmpeg/include|/usr/lib/opensight/ffmpeg/lib/pkgconfig) ;;
        /usr/lib/opensight/ffmpeg/include/libavcodec|\
        /usr/lib/opensight/ffmpeg/include/libavfilter|\
        /usr/lib/opensight/ffmpeg/include/libavformat|\
        /usr/lib/opensight/ffmpeg/include/libavutil|\
        /usr/lib/opensight/ffmpeg/include/libswresample|\
        /usr/lib/opensight/ffmpeg/include/libswscale) ;;
        /usr/lib/opensight/ffmpeg/include/libavcodec/*|\
        /usr/lib/opensight/ffmpeg/include/libavfilter/*|\
        /usr/lib/opensight/ffmpeg/include/libavformat/*|\
        /usr/lib/opensight/ffmpeg/include/libavutil/*|\
        /usr/lib/opensight/ffmpeg/include/libswresample/*|\
        /usr/lib/opensight/ffmpeg/include/libswscale/*) ;;
        /usr/lib/opensight/ffmpeg/include/x264.h|\
        /usr/lib/opensight/ffmpeg/include/x264_config.h|\
        /usr/lib/opensight/ffmpeg/include/x265.h|\
        /usr/lib/opensight/ffmpeg/include/x265_config.h) ;;
        /usr/lib/opensight/ffmpeg/lib/pkgconfig/libavcodec.pc|\
        /usr/lib/opensight/ffmpeg/lib/pkgconfig/libavformat.pc|\
        /usr/lib/opensight/ffmpeg/lib/pkgconfig/libavfilter.pc|\
        /usr/lib/opensight/ffmpeg/lib/pkgconfig/libavutil.pc|\
        /usr/lib/opensight/ffmpeg/lib/pkgconfig/libswresample.pc|\
        /usr/lib/opensight/ffmpeg/lib/pkgconfig/libswscale.pc|\
        /usr/lib/opensight/ffmpeg/lib/pkgconfig/x264.pc|\
        /usr/lib/opensight/ffmpeg/lib/pkgconfig/x265.pc) ;;
        /usr/lib/opensight/ffmpeg/lib/libavcodec.so|\
        /usr/lib/opensight/ffmpeg/lib/libavformat.so|\
        /usr/lib/opensight/ffmpeg/lib/libavfilter.so|\
        /usr/lib/opensight/ffmpeg/lib/libavutil.so|\
        /usr/lib/opensight/ffmpeg/lib/libswresample.so|\
        /usr/lib/opensight/ffmpeg/lib/libswscale.so|\
        /usr/lib/opensight/ffmpeg/lib/libx264.so|\
        /usr/lib/opensight/ffmpeg/lib/libx265.so) ;;
        *) fail "unexpected devel payload path: $path" ;;
    esac
done
for module in "${devel_modules[@]}"; do
    expected="/usr/lib/opensight/ffmpeg/lib/pkgconfig/$module.pc"
    found=0
    for path in "${devel_payload[@]}"; do
        [[ $path == "$expected" ]] && { found=1; break; }
    done
    (( found )) || fail "devel payload is missing $expected"
done
for symlink in "${devel_lib_symlinks[@]}"; do
    expected="/usr/lib/opensight/ffmpeg/lib/$symlink"
    found=0
    for path in "${devel_payload[@]}"; do
        [[ $path == "$expected" ]] && { found=1; break; }
    done
    (( found )) || fail "devel payload is missing $expected"
done
for header_dir in "${devel_header_dirs[@]}"; do
    found=0
    for path in "${devel_payload[@]}"; do
        if [[ $path == "/usr/lib/opensight/ffmpeg/include/$header_dir/"* ]]; then
            found=1
            break
        fi
    done
    (( found )) || fail "devel payload is missing include/$header_dir headers"
done
for header in "${devel_codec_headers[@]}"; do
    found=0
    for path in "${devel_payload[@]}"; do
        [[ $path == "/usr/lib/opensight/ffmpeg/include/$header" ]] && { found=1; break; }
    done
    (( found )) || fail "devel payload is missing include/$header"
done
pc_count=$(printf '%s\n' "${devel_payload[@]}" | grep -c '^/usr/lib/opensight/ffmpeg/lib/pkgconfig/.*\.pc$')
(( pc_count == 8 )) || fail "expected 8 pkg-config files, found $pc_count"
so_count=$(printf '%s\n' "${devel_payload[@]}" | grep -Ec '^/usr/lib/opensight/ffmpeg/lib/.*\.so$')
(( so_count == 8 )) || fail "expected 8 unversioned library symlinks, found $so_count"
for path in "${devel_payload[@]}"; do
    case "$path" in
        *.so.*|*.a|*/bin/*|/usr/lib64/*|*/share/*)
            fail "runtime or static artifact in the devel payload: $path" ;;
    esac
done
echo "== ownership split =="
overlap=$(comm -12 <(printf '%s\n' "${runtime_payload[@]}" | sort) \
    <(printf '%s\n' "${devel_payload[@]}" | sort))
[[ -z $overlap ]] || {
    printf '%s\n' "$overlap" >&2
    fail "runtime and devel payloads overlap"
}
unversioned_in_runtime=$(printf '%s\n' "${runtime_payload[@]}" | grep -E '\.so$' || true)
[[ -z $unversioned_in_runtime ]] || fail "runtime payload owns unversioned .so symlinks"

echo "== ownership and modes =="
while IFS='|' read -r perms user group name; do
    [[ $user == root && $group == root ]] || fail "$name is not root:root"
    case "$name" in
        /usr/bin/ffmpeg|/usr/bin/ffprobe)
            [[ $perms == lrwxrwxrwx ]] || fail "$name is not a symlink" ;;
        */bin/ffmpeg|*/bin/ffprobe)
            [[ $perms == -rwxr-xr-x ]] || fail "$name is not executable" ;;
    esac
done < <(rpm -qp --qf '[%{FILEMODES:perms}|%{FILEUSERNAME}|%{FILEGROUPNAME}|%{FILENAMES}\n]' "$rpm_path")
while IFS='|' read -r perms user group name; do
    [[ $user == root && $group == root ]] || fail "$name is not root:root"
    if [[ $perms == d* ]]; then
        continue
    fi
    case "$name" in
        *.so)
            [[ $perms == lrwxrwxrwx ]] || fail "$name is not a symlink" ;;
        *.pc|*/include/*)
            [[ $perms == -rw-r--r-- ]] || fail "$name is not a regular 0644 file" ;;
    esac
done < <(rpm -qp --qf '[%{FILEMODES:perms}|%{FILEUSERNAME}|%{FILEGROUPNAME}|%{FILENAMES}\n]' "$devel_rpm_path")

echo "== dependencies =="
requires=$(rpm -qp --requires "$rpm_path")
provides=$(rpm -qp --provides "$rpm_path")
conflicts=$(rpm -qp --conflicts "$rpm_path")
if grep -Eq "$private_soname_re" <<<"$requires"; then
    grep -E "$private_soname_re" <<<"$requires" >&2
    fail "private soname appears in runtime Requires"
fi
if grep -Eq "$private_soname_re" <<<"$provides"; then
    grep -E "$private_soname_re" <<<"$provides" >&2
    fail "private soname appears in runtime Provides"
fi
for soname in libcurl.so.4 libva.so.2 libasound.so.2 libssl.so.3 libcrypto.so.3 libstdc++.so.6; do
    grep -q "^$soname" <<<"$requires" \
        || fail "generated Requires is missing $soname"
done
grep -qx "opensight-ffmpeg = $pkg_version-$pkg_release" <<<"$provides" \
    || fail "package name/version Provides is missing"
grep -q '^bundled(x264) = b35605ac' <<<"$provides" \
    || fail "bundled x264 declaration is missing"
grep -q '^bundled(x265) = 4.1' <<<"$provides" \
    || fail "bundled x265 declaration is missing"
grep -qx 'ffmpeg' <<<"$conflicts" || fail "missing Conflicts: ffmpeg"
grep -qx 'ffmpeg-free' <<<"$conflicts" || fail "missing Conflicts: ffmpeg-free"

devel_requires=$(rpm -qp --requires "$devel_rpm_path")
devel_provides=$(rpm -qp --provides "$devel_rpm_path")
grep -qx "opensight-ffmpeg = $pkg_version-$pkg_release" <<<"$devel_requires" \
    || fail "devel package does not pin the exact runtime release"
if grep -Eq "$private_soname_re" <<<"$devel_requires"; then
    grep -E "$private_soname_re" <<<"$devel_requires" >&2
    fail "private soname appears in devel Requires"
fi
if grep -Eq "$private_soname_re" <<<"$devel_provides"; then
    grep -E "$private_soname_re" <<<"$devel_provides" >&2
    fail "private soname appears in devel Provides"
fi
if grep -q '^pkgconfig(' <<<"$devel_requires"; then
    grep '^pkgconfig(' <<<"$devel_requires" >&2
    fail "private pkgconfig module leaked into devel Requires"
fi
if grep -q '^pkgconfig(' <<<"$devel_provides"; then
    grep '^pkgconfig(' <<<"$devel_provides" >&2
    fail "private pkgconfig module leaked into devel Provides"
fi
grep -qx "opensight-ffmpeg-devel = $devel_version-$devel_release" <<<"$devel_provides" \
    || fail "devel name/version Provides is missing"

echo "== source RPM =="
srpm_payload=$(rpm -qpl "$srpm_path")
for expected in opensight-ffmpeg.spec sources.lock.json verify-sources.py \
    ffmpeg-ffmpeg_ivr_8.0-20261116-e21d6902a5.zip \
    x264-b35605ace3ddf7c1a5d67a2eb553f034aef41d55.tar.bz2 \
    x265_4.1.tar.gz; do
    grep -qx "$expected" <<<"$srpm_payload" \
        || fail "SRPM is missing $expected"
done
# An SRPM header carries the build arch (x86_64_v2), not the ".src" file
# suffix, so compare the name-version-release portion.
[[ $(rpm -qp --qf '%{NAME}-%{VERSION}-%{RELEASE}' "$srpm_path") \
    == "$pkg_name-$pkg_version-$pkg_release" ]] \
    || fail "SRPM does not match the binary package Release"
[[ $(rpm -qp --qf '%{ARCH}' "$srpm_path") == x86_64_v2 ]] \
    || fail "unexpected SRPM build architecture"

echo "== ELF contract =="
runtime_extract=$(mktemp -d)
devel_extract=$(mktemp -d)
trap 'rm -rf "$runtime_extract" "$devel_extract"' EXIT
(cd "$runtime_extract" && rpm2cpio "$rpm_path" | cpio -idm --quiet)
(cd "$devel_extract" && rpm2cpio "$devel_rpm_path" | cpio -idm --quiet)
while IFS= read -r -d '' object; do
    runpath=$(readelf -d "$object" 2>/dev/null | sed -n 's/.*(\(RUNPATH\|RPATH\)).*\[\(.*\)\]/\2/p')
    # No packaged object may carry a build-time path, including x264/x265.
    case "$runpath" in
        *'/work/'*|*'/build/'*|*'/tmp/'*) fail "$object leaks a build-time RPATH/RUNPATH: $runpath" ;;
    esac
    # Only objects that load private sibling libraries need the private
    # RPATH: the executables and the FFmpeg libraries.  x264 and x265 depend
    # solely on system libraries, so they legitimately have no RPATH.
    case $(basename "$object") in
        ffmpeg|ffprobe|libav*.so.*|libsw*.so.*)
            [[ $runpath == *'/usr/lib/opensight/ffmpeg/lib'* ]] \
                || fail "$object does not use the private RPATH/RUNPATH" ;;
    esac
done < <(find "$runtime_extract/usr/lib/opensight/ffmpeg/bin" \
    "$runtime_extract/usr/lib/opensight/ffmpeg/lib" \
    \( -type f -name 'ffmpeg' -o -type f -name 'ffprobe' -o -type f -name 'libav*.so.*' -o -type f -name 'libsw*.so.*' -o -type f -name 'libx264.so.*' -o -type f -name 'libx265.so.*' \) \
    -print0)
ffmpeg_dynamic=$(readelf -d "$runtime_extract/usr/lib/opensight/ffmpeg/bin/ffmpeg")
grep -q 'libavcodec\.so\.[0-9]*' <<<"$ffmpeg_dynamic" \
    || fail "ffmpeg does not link libavcodec"
[[ $(readlink "$runtime_extract/usr/bin/ffmpeg") == /usr/lib/opensight/ffmpeg/bin/ffmpeg ]] \
    || fail "unexpected /usr/bin/ffmpeg symlink target"
[[ $(readlink "$runtime_extract/usr/bin/ffprobe") == /usr/lib/opensight/ffmpeg/bin/ffprobe ]] \
    || fail "unexpected /usr/bin/ffprobe symlink target"

# The devel payload is metadata and symlinks only: no regular file may live
# under lib/, and every pkg-config file must carry clean installed paths.
while IFS= read -r -d '' entry; do
    fail "regular file in the devel library directory: $entry"
done < <(find "$devel_extract/usr/lib/opensight/ffmpeg/lib" -maxdepth 1 -type f -print0)
for symlink in "${devel_lib_symlinks[@]}"; do
    target=$(readlink "$devel_extract/usr/lib/opensight/ffmpeg/lib/$symlink")
    [[ $target =~ ^${symlink//./\\.}\.[0-9] ]] \
        || fail "$symlink does not link to a versioned runtime SONAME: $target"
done
for module in "${devel_modules[@]}"; do
    pc="$devel_extract/usr/lib/opensight/ffmpeg/lib/pkgconfig/$module.pc"
    [[ -f $pc ]] || fail "missing $module.pc in the devel payload"
    if grep -Eq '/work/|/build/|/tmp/|/stage/|%\{_builddir\}' "$pc"; then
        grep -En '/work/|/build/|/tmp/|/stage/|%\{_builddir\}' "$pc" >&2
        fail "$module.pc leaks a build-time path"
    fi
    grep -q '^prefix=/usr/lib/opensight/ffmpeg$' "$pc" \
        || fail "$module.pc does not use the private install prefix"
    grep -Eq '^Version:[[:space:]]*[^[:space:]]' "$pc" \
        || fail "$module.pc has an empty Version field"
done

echo "== isolated install =="
rpm_dir=$(cd -- "$(dirname -- "$rpm_path")" && pwd)
devel_dir=$(cd -- "$(dirname -- "$devel_rpm_path")" && pwd)
container_args=()
container_runtime="/rpms/$(basename "$rpm_path")"
if [[ $devel_dir == "$rpm_dir" ]]; then
    container_devel="/rpms/$(basename "$devel_rpm_path")"
else
    container_args+=(-v "$devel_dir:/devel-rpms:ro")
    container_devel="/devel-rpms/$(basename "$devel_rpm_path")"
fi
"${podman_cmd[@]}" run --rm --platform linux/amd64/v2 --network=host \
    --security-opt label=disable \
    -e "MIRROR=$mirror" -e "VAULT_MIRROR=$vault_mirror" -e "NO_VAULT=$no_vault" \
    -v "$rpm_dir:/rpms:ro" \
    "${container_args[@]}" \
    -v "$SCRIPT_DIR:/packaging:ro" \
    "$BASE_IMAGE" /bin/bash /packaging/verify-installed.sh \
    "$container_runtime" "$container_devel"

echo "package verification passed: $nevra and $devel_nevra"
