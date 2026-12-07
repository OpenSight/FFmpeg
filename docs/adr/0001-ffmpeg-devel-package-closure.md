# Bundle x264 and x265 Development Files into opensight-ffmpeg-devel

Downstream `opensight-gstreamer` builds on AlmaLinux 10 (`x86_64_v2`) must compile and link `gst-libav`, `x264`, and `x265` against the exact same locked `opensight-ffmpeg` 8.0 stack used in LVR bootc images. We bundle the public headers, unversioned `.so` symlinks, and all 8 `.pc` files (`libavcodec`, `libavformat`, `libavfilter`, `libavutil`, `x264`, `x265`, plus `libswresample` and `libswscale` for `Requires.private` resolution) into a single `opensight-ffmpeg-devel` subpackage rather than splitting separate `x264-devel` and `x265-devel` packages.

## Considered Options

- **Split `opensight-x264-devel` and `opensight-x265-devel` subpackages**: increases granularity, but adds maintenance overhead for internal-only codec development files that already share the exact same build lifecycle and private prefix as `opensight-ffmpeg`.

## Consequences

- Clean-environment builds of `gst-libav`, `x264`, and `x265` plugins only need to install `opensight-ffmpeg` and `opensight-ffmpeg-devel` with isolated `PKG_CONFIG_LIBDIR`.
