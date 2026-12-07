#!/usr/bin/env bash
# Verify the installed opensight-ffmpeg runtime plus opensight-ffmpeg-devel
# pair inside a clean target container.
set -euo pipefail

rpm_path=${1:?usage: verify-installed.sh RUNTIME_RPM DEVEL_RPM}
devel_rpm_path=${2:?usage: verify-installed.sh RUNTIME_RPM DEVEL_RPM}
: "${MIRROR:=}"
: "${VAULT_MIRROR:=}"
: "${NO_VAULT:=0}"
: "${REPO_CONFIG:=/packaging/repos.lock.json}"

fail() {
    printf 'installed package verification failed: %s\n' "$*" >&2
    exit 1
}

(( EUID == 0 )) || fail "must run as root inside the target container"
[[ -f $rpm_path ]] || fail "runtime RPM not found: $rpm_path"
[[ -f $devel_rpm_path ]] || fail "devel RPM not found: $devel_rpm_path"

private_prefix=/usr/lib/opensight/ffmpeg
private_lib=$private_prefix/lib
private_include=$private_prefix/include
private_pc=$private_lib/pkgconfig
devel_modules=(libavcodec libavformat libavfilter libavutil libswresample libswscale x264 x265)
devel_lib_symlinks=(libavcodec.so libavformat.so libavfilter.so libavutil.so \
    libswresample.so libswscale.so libx264.so libx265.so)
devel_header_dirs=(libavcodec libavfilter libavformat libavutil libswresample libswscale)
devel_codec_headers=(x264.h x264_config.h x265.h x265_config.h)
runtime_libraries=(libavcodec libavdevice libavfilter libavformat libavutil \
    libswresample libswscale libx264 libx265)

runtime_owned() {
    [[ $(rpm -q --qf '%{NAME}' -f "$1" 2>/dev/null) == opensight-ffmpeg ]]
}

devel_owned() {
    [[ $(rpm -q --qf '%{NAME}' -f "$1" 2>/dev/null) == opensight-ffmpeg-devel ]]
}

repo_args=(--config "$REPO_CONFIG" --record /tmp/repository-source.json)
[[ -n $MIRROR ]] && repo_args+=(--mirror "$MIRROR")
[[ -n $VAULT_MIRROR ]] && repo_args+=(--vault-mirror "$VAULT_MIRROR")
[[ $NO_VAULT == 1 ]] && repo_args+=(--no-vault)
python3 /packaging/configure-repos.py "${repo_args[@]}"

# One transaction installs the pinned runtime and the devel subpackage.
dnf -y --setopt=install_weak_deps=False install "$rpm_path" "$devel_rpm_path"
rpm -q opensight-ffmpeg opensight-ffmpeg-devel

# ---------------------------------------------------------------------------
# Ownership split: runtime owns only versioned SONAMEs and executables, the
# devel subpackage owns unversioned linker symlinks, headers and metadata.
# ---------------------------------------------------------------------------
for path in \
    /usr/bin/ffmpeg /usr/bin/ffprobe \
    "$private_prefix/bin/ffmpeg" "$private_prefix/bin/ffprobe"; do
    runtime_owned "$path" || fail "$path is not owned by opensight-ffmpeg"
done
for library in "${runtime_libraries[@]}"; do
    match=
    for candidate in "$private_lib/$library".so.[0-9]*; do
        [[ -f $candidate ]] && { match=$candidate; break; }
    done
    [[ -n $match ]] || fail "runtime is missing a versioned $library.so.* file"
    runtime_owned "$match" || fail "$match is not owned by opensight-ffmpeg"
done
[[ ! -e "$private_lib/libavdevice.so" ]] \
    || fail "unversioned libavdevice.so should not be installed"
for symlink in "${devel_lib_symlinks[@]}"; do
    devel_owned "$private_lib/$symlink" \
        || fail "$private_lib/$symlink is not owned by opensight-ffmpeg-devel"
done
for module in "${devel_modules[@]}"; do
    devel_owned "$private_pc/$module.pc" \
        || fail "$private_pc/$module.pc is not owned by opensight-ffmpeg-devel"
done
for header_dir in "${devel_header_dirs[@]}"; do
    devel_owned "$private_include/$header_dir" \
        || fail "$private_include/$header_dir is not owned by opensight-ffmpeg-devel"
done
for header in "${devel_codec_headers[@]}"; do
    devel_owned "$private_include/$header" \
        || fail "$private_include/$header is not owned by opensight-ffmpeg-devel"
done
for symlink in "${devel_lib_symlinks[@]}"; do
    [[ $(readlink "$private_lib/$symlink") =~ ^${symlink//./\\.}\.[0-9] ]] \
        || fail "$symlink does not link to a versioned runtime SONAME"
done

rpm -V opensight-ffmpeg || fail "rpm -V reported runtime package modifications"
rpm -V opensight-ffmpeg-devel || fail "rpm -V reported devel package modifications"
[[ $(command -v ffmpeg) == /usr/bin/ffmpeg ]] || fail "ffmpeg is not on PATH at /usr/bin/ffmpeg"
[[ $(command -v ffprobe) == /usr/bin/ffprobe ]] || fail "ffprobe is not on PATH at /usr/bin/ffprobe"
[[ $(readlink -f /usr/bin/ffmpeg) == /usr/lib/opensight/ffmpeg/bin/ffmpeg ]] \
    || fail "/usr/bin/ffmpeg does not resolve to the private binary"
[[ $(readlink -f /usr/bin/ffprobe) == /usr/lib/opensight/ffmpeg/bin/ffprobe ]] \
    || fail "/usr/bin/ffprobe does not resolve to the private binary"

# ---------------------------------------------------------------------------
# Private libraries must stay invisible to the system loader and to RPM's
# dependency solver, so they cannot satisfy unrelated package dependencies.
# Capture command output instead of piping into "grep -q": under pipefail a
# matching grep closes the pipe and the producer's SIGPIPE fails the pipeline.
# ---------------------------------------------------------------------------
ldconfig_output=$(ldconfig -p)
if grep -Eq 'libav(codec|device|filter|format|util)\.so|libsw(scale|resample)\.so|libx26[45]\.so' \
    <<<"$ldconfig_output"; then
    grep -E 'libav|libsw|libx26' <<<"$ldconfig_output" >&2
    fail "private libraries were registered with ldconfig"
fi
if rpm -q --whatprovides 'libavcodec.so.62()(64bit)' >/dev/null 2>&1; then
    fail "opensight-ffmpeg provides its private libavcodec soname"
fi
private_soname=$(objdump -p "$private_lib/libavcodec.so" \
    | awk '/SONAME/ { print $2; exit }')
[[ $private_soname == libavcodec.so.* ]] || fail "cannot determine libavcodec SONAME"
if rpm -q --whatprovides "$private_soname()(64bit)" >/dev/null 2>&1; then
    fail "opensight-ffmpeg provides $private_soname"
fi
system_libs=$(find /usr/lib64 /usr/lib /lib64 -maxdepth 1 \
    \( -name 'libav*.so*' -o -name 'libsw*.so*' -o -name 'libx26[45].so*' \))
if [[ -n $system_libs ]]; then
    printf '%s\n' "$system_libs" >&2
    fail "private libraries were installed in the system library directory"
fi

# The devel package must not leak private pkgconfig modules or sonames into
# the host RPM dependency graph.
devel_provides=$(rpm -q --provides opensight-ffmpeg-devel)
devel_requires=$(rpm -q --requires opensight-ffmpeg-devel)
if grep -q '^pkgconfig(' <<<"$devel_provides"; then
    grep '^pkgconfig(' <<<"$devel_provides" >&2
    fail "devel package provides private pkgconfig modules"
fi
if grep -q '^pkgconfig(' <<<"$devel_requires"; then
    grep '^pkgconfig(' <<<"$devel_requires" >&2
    fail "devel package requires private pkgconfig modules"
fi
private_soname_re='^(libav(codec|device|filter|format|util)|libsw(scale|resample)|libx26[45])\.so'
if grep -Eq "$private_soname_re" <<<"$devel_provides"; then
    grep -E "$private_soname_re" <<<"$devel_provides" >&2
    fail "devel package provides a private soname"
fi
if grep -Eq "$private_soname_re" <<<"$devel_requires"; then
    grep -E "$private_soname_re" <<<"$devel_requires" >&2
    fail "devel package requires a private soname"
fi
runtime_release=$(rpm -q --qf '%{VERSION}-%{RELEASE}' opensight-ffmpeg)
grep -qx "opensight-ffmpeg = $runtime_release" <<<"$devel_requires" \
    || fail "devel package does not pin the exact runtime release"

# ---------------------------------------------------------------------------
# Isolated pkg-config closure and a real compile/link/run test.  The target
# container contains no distribution FFmpeg development packages; the probe
# uses only the installed OpenSight RPMs through PKG_CONFIG_LIBDIR.
# ---------------------------------------------------------------------------
dnf -y --setopt=install_weak_deps=False install gcc pkgconf-pkg-config
export PKG_CONFIG_LIBDIR=$private_pc
unset PKG_CONFIG_PATH
unset LD_LIBRARY_PATH

echo "== pkg-config gate =="
pkg-config --modversion --cflags --libs "${devel_modules[@]}" \
    > /tmp/pkgconfig-gate.txt
cat /tmp/pkgconfig-gate.txt
if grep -Eq '/work/|/build/|/tmp/|/stage/|%\{_builddir\}' /tmp/pkgconfig-gate.txt; then
    fail "the combined pkg-config output leaks a build-time path"
fi
for module in "${devel_modules[@]}"; do
    version=$(pkg-config --modversion "$module") \
        || fail "pkg-config could not resolve $module"
    [[ -n $version ]] || fail "pkg-config returned an empty version for $module"
    prefix=$(pkg-config --variable=prefix "$module") \
        || fail "pkg-config could not read the $module prefix"
    [[ $prefix == "$private_prefix" ]] \
        || fail "$module.pc prefix is $prefix, expected $private_prefix"
    printf 'pkg-config %-14s %s\n' "$module" "$version"
done
cflags_output=$(pkg-config --cflags "${devel_modules[@]}")
libs_output=$(pkg-config --libs "${devel_modules[@]}")
if grep -Eq '/work/|/build/|/tmp/|/stage/|%\{_builddir\}' <<<"$cflags_output $libs_output"; then
    printf '%s\n%s\n' "$cflags_output" "$libs_output" >&2
    fail "pkg-config output leaks a build-time path"
fi
grep -q -- "-I$private_include" <<<"$cflags_output" \
    || fail "pkg-config cflags do not include the private header directory"
grep -q -- "-L$private_lib" <<<"$libs_output" \
    || fail "pkg-config libs do not include the private library directory"

cat > /tmp/opensight-devel-probe.c <<'EOF'
#include <stdio.h>

#include <libavcodec/avcodec.h>
#include <libavfilter/avfilter.h>
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>
#include <x264.h>
#include <x265.h>

int main(void)
{
    const AVCodec *codec = avcodec_find_encoder(AV_CODEC_ID_H264);
    const char *media = av_get_media_type_string(AVMEDIA_TYPE_VIDEO);
    AVFilterGraph *graph = avfilter_graph_alloc();
    struct SwsContext *sws;
    struct SwrContext *swr = swr_alloc();
    x264_param_t x264_params;
    x265_param *x265_params;
    int ret;

    if (!media || !graph || !swr) {
        return 1;
    }
    avfilter_graph_free(&graph);
    sws = sws_getContext(16, 16, AV_PIX_FMT_YUV420P, 16, 16,
                         AV_PIX_FMT_RGB24, SWS_BILINEAR, NULL, NULL, NULL);
    if (!sws) {
        return 1;
    }
    sws_freeContext(sws);
    swr_free(&swr);

    ret = avformat_network_init();
    if (ret < 0) {
        return 1;
    }
    avformat_network_deinit();

    x264_param_default(&x264_params);
    x264_params.i_threads = 1;

    x265_params = x265_param_alloc();
    if (!x265_params) {
        return 1;
    }
    x265_param_default(x265_params);
    x265_param_free(x265_params);

    printf("devel probe: media=%s codec=%s avcodec=%u x264_build=%d x265=%s\n",
           media,
           codec ? codec->name : "(none)",
           avcodec_version(),
           X264_BUILD,
           x265_version_str);
    return 0;
}
EOF
# pkg-config prints the whole flag list on one line, so split on whitespace
# instead of reading lines (mapfile would pass the line as a single argument
# and the -I flag would swallow the following options).
read -r -a probe_cflags <<<"$(pkg-config --cflags "${devel_modules[@]}")"
read -r -a probe_libs <<<"$(pkg-config --libs "${devel_modules[@]}")"
gcc "${probe_cflags[@]}" /tmp/opensight-devel-probe.c "${probe_libs[@]}" \
    -Wl,-rpath,"$private_lib" -o /tmp/opensight-devel-probe
probe_closure=$(ldd /tmp/opensight-devel-probe)
if [[ $probe_closure == *'not found'* ]]; then
    printf '%s\n' "$probe_closure" >&2
    fail "the devel probe has an unresolved shared-library dependency"
fi
env -u LD_LIBRARY_PATH /tmp/opensight-devel-probe

# ---------------------------------------------------------------------------
# Encoders, muxers and devices preserved from the appliance build.
# ---------------------------------------------------------------------------
version_output=$(ffmpeg -hide_banner -version)
[[ $(head -n 1 <<<"$version_output") == 'ffmpeg version 8.0'* ]] \
    || fail "unexpected ffmpeg version banner"
for flag in --enable-ffmpeg-ivr --enable-libcurl --enable-openssl \
    --enable-libx264 --enable-libx265 --enable-vaapi; do
    grep -q -- "$flag" <<<"$version_output" \
        || fail "ffmpeg build is missing $flag"
done
encoders=$(ffmpeg -hide_banner -encoders 2>/dev/null)
for encoder in libx264 libx265 h264_vaapi mjpeg aac pcm_s16le wrapped_avframe; do
    grep -Eq " $encoder " <<<"$encoders" || fail "$encoder encoder missing"
done
muxers=$(ffmpeg -hide_banner -muxers 2>/dev/null)
grep -Eq ' cseg ' <<<"$muxers" || fail "cseg muxer missing"
devices=$(ffmpeg -hide_banner -devices 2>/dev/null)
grep -Eq ' alsa ' <<<"$devices" || fail "ALSA device missing"
help_output=$(ffmpeg -hide_banner -h full 2>&1)
grep -q -- force_decodable_start <<<"$help_output" \
    || fail "force_decodable_start option missing"
cseg_help=$(ffmpeg -hide_banner -h muxer=cseg 2>&1)
grep -q 'Muxer cseg' <<<"$cseg_help" || fail "cseg muxer help missing"
x265_help=$(ffmpeg -hide_banner -h encoder=libx265 2>&1)
grep -q 'yuv420p10le' <<<"$x265_help" || fail "libx265 10-bit input missing"
grep -q 'yuv420p12le' <<<"$x265_help" || fail "libx265 12-bit input missing"
ffprobe_version=$(ffprobe -hide_banner -version)
[[ $(head -n 1 <<<"$ffprobe_version") == 'ffprobe version 8.0'* ]] \
    || fail "unexpected ffprobe version banner"

# Runtime closure: every packaged object must resolve against the image.
while IFS= read -r -d '' object; do
    closure=$(ldd "$object" 2>&1)
    if [[ $closure == *'not found'* ]]; then
        printf '%s\n%s\n' "$object" "$closure" >&2
        fail "unresolved shared-library dependency"
    fi
done < <(find /usr/lib/opensight/ffmpeg/bin /usr/lib/opensight/ffmpeg/lib \
    \( -type f -name '*.so*' -o -type f -name 'ffmpeg' -o -type f -name 'ffprobe' \) \
    -print0)

# Functional codec checks used by the bootc image verifier.
ffmpeg -hide_banner -loglevel error -f lavfi -i testsrc2=size=64x64:rate=1 \
    -frames:v 1 -c:v libx264 -threads 1 -f null -
for depth in 8 10 12; do
    pixel=yuv420p
    [[ $depth == 8 ]] || pixel="yuv420p${depth}le"
    ffmpeg -hide_banner -loglevel error -f lavfi -i testsrc2=size=64x64:rate=1 \
        -frames:v 1 -pix_fmt "$pixel" -c:v libx265 -threads 1 \
        -x265-params 'pools=1:frame-threads=1:log-level=error' -f null -
done

# Symlink layout: private binaries, public command names.
[[ $(readlink /usr/bin/ffmpeg) == /usr/lib/opensight/ffmpeg/bin/ffmpeg ]] \
    || fail "/usr/bin/ffmpeg symlink target changed"
[[ $(readlink /usr/bin/ffprobe) == /usr/lib/opensight/ffmpeg/bin/ffprobe ]] \
    || fail "/usr/bin/ffprobe symlink target changed"

echo "installed-package verification passed for $(rpm -q opensight-ffmpeg) and $(rpm -q opensight-ffmpeg-devel)"
