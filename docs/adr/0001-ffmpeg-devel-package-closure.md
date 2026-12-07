# Bundle x264 and x265 Development Files into opensight-ffmpeg-devel

Downstream `opensight-gstreamer` builds on AlmaLinux 10 (`x86_64_v2`) must compile and link `gst-libav`, `x264`, and `x265` against the exact same locked `opensight-ffmpeg` 8.0 stack used in LVR bootc images. We bundle the development closure into a single `opensight-ffmpeg-devel` subpackage pinned with `Requires: opensight-ffmpeg = %{version}-%{release}` rather than splitting separate `x264-devel` and `x265-devel` packages. The closure is complete and exact:

- the 8 unversioned `.so` symlinks moved cleanly out of the runtime `opensight-ffmpeg` package, which retains only versioned `*.so.*` SONAMEs: `libav{codec,format,filter,util}.so`, `libsw{resample,scale}.so`, `libx264.so` and `libx265.so`;
- public headers for the 6 FFmpeg libraries `libav{codec,format,filter,util}` and `libsw{resample,scale}`, plus `x264.h`, `x264_config.h`, `x265.h` and `x265_config.h`;
- all 8 `.pc` files (`libavcodec`, `libavformat`, `libavfilter`, `libavutil`, `libswresample`, `libswscale`, `x264`, `x265`).

The `libavdevice` development closure (headers, `.pc` and unversioned symlink) is intentionally omitted: it is an executable-internal dependency, no downstream consumer in the closure links it, and shipping it would exceed the eight-module contract.

## Considered Options

- **Split `opensight-x264-devel` and `opensight-x265-devel` subpackages**: increases granularity, but adds maintenance overhead for internal-only codec development files that already share the exact same build lifecycle and private prefix as `opensight-ffmpeg`.
- **Keep unversioned `.so` symlinks in the runtime `opensight-ffmpeg` package**: violates RPM packaging separation and causes file conflicts if `-devel` also claims them.

## Consequences

- Clean-environment builds of `gst-libav`, `x264`, and `x265` plugins only need to install `opensight-ffmpeg` and `opensight-ffmpeg-devel` with isolated `PKG_CONFIG_LIBDIR`.
- Upgrading from an older `opensight-ffmpeg` runtime RPM that previously owned `*.so*` and co-installing `opensight-ffmpeg-devel` must be tested to verify zero file conflicts.
