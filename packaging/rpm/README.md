# opensight-ffmpeg RPM pilot

This directory builds the LVR runtime and development packages for the
AlmaLinux 10.2 `x86_64_v2` bootc appliance.  It owns the spec, the Podman
build entry point, source locking and package verification.  The built
packages keep the FFmpeg payload that the appliance already qualified, but
make it an owned RPM set.

Tracking issue: [OpenSight/home-repo#59](https://github.com/OpenSight/home-repo/issues/59).

## Contract

The build produces exactly three artifacts:

| Artifact | Name |
| --- | --- |
| Runtime RPM | `opensight-ffmpeg-8.0-1.2.20261207.el10.x86_64_v2.rpm` |
| Devel RPM | `opensight-ffmpeg-devel-8.0-1.2.20261207.el10.x86_64_v2.rpm` |
| Source RPM | `opensight-ffmpeg-8.0-1.2.20261207.el10.src.rpm` |

The runtime RPM installs:

| Path | Purpose |
| --- | --- |
| `/usr/bin/ffmpeg`, `/usr/bin/ffprobe` | absolute symlinks to the private binaries |
| `/usr/lib/opensight/ffmpeg/bin/{ffmpeg,ffprobe}` | executables |
| `/usr/lib/opensight/ffmpeg/lib/lib{avcodec,avdevice,avfilter,avformat,avutil,swresample,swscale,x264,x265}.so.*` | private shared library SONAMEs and their major links |
| `/usr/share/licenses/opensight-ffmpeg/` | FFmpeg, x264 and x265 license notices |

The runtime owns no unversioned `lib*.so` symlinks.

The devel RPM installs, all under `/usr/lib/opensight/ffmpeg`:

| Path | Purpose |
| --- | --- |
| `include/libav{codec,filter,format,util}/`, `include/libsw{resample,scale}/` | public FFmpeg headers |
| `include/{x264,x264_config,x265,x265_config}.h` | bundled codec headers |
| `lib/libav{codec,format,filter,util}.so`, `lib/libsw{resample,scale}.so`, `lib/libx{264,265}.so` | unversioned linker symlinks |
| `lib/pkgconfig/{libavcodec,libavformat,libavfilter,libavutil,libswresample,libswscale,x264,x265}.pc` | isolated pkg-config modules |

`opensight-ffmpeg-devel` declares
`Requires: opensight-ffmpeg = %{version}-%{release}`, so the unversioned
symlinks can only resolve against the exact runtime build.  `libavdevice`
stays runtime-only: the downstream closure (`gst-libav`, `x264`, `x265`)
consumes exactly the eight modules above.

The paths, configure flags and codec depths match
`lvr/deploy/bootc/scripts/build-ffmpeg.sh`:

- `--enable-ffmpeg-ivr` IVR extensions (`force_decodable_start`, rotating
  log, H.264 Annex-B handling), `--enable-libcurl`, `--enable-openssl`,
  `--enable-vaapi`, `--enable-gpl --enable-version3`
- libx264 with all bit depths, libx265 linked with 8/10/12-bit support,
  H.264 VAAPI encoding, ALSA input/output devices and the `cseg` muxer
- the same restricted encoder set as the appliance build

Private library behaviour:

- The libraries live outside the system loader paths and the package has no
  `%post ldconfig` action, so they cannot satisfy unrelated package
  dependencies.
- `__provides_exclude_from` removes their soname `Provides` and
  `__requires_exclude` removes their soname `Requires`, including the
  self-references from the packaged executables.
- The FFmpeg executables and libraries carry an absolute `DT_RPATH`/`DT_RUNPATH`
  of `/usr/lib/opensight/ffmpeg/lib` and no build-time path.
- `Conflicts: ffmpeg` and `Conflicts: ffmpeg-free` prevent a distribution
  package from claiming the same command names.
- The devel `.pc` files live outside `%{_libdir}/pkgconfig` and
  `%{_datadir}/pkgconfig`, so RPM's pkgconfig dependency generator neither
  provides nor requires `pkgconfig(libav*)`/`pkgconfig(x26*)`.  The private
  sonames of the devel symlinks are likewise excluded from the header.
- Consumers select the closure explicitly with
  `PKG_CONFIG_LIBDIR=/usr/lib/opensight/ffmpeg/lib/pkgconfig`.
- x265 derives its `.pc` `Version` from git metadata; the release tarball is
  built without git, so `%install` records the locked source version
  (`%{x265_version}`) instead of leaving the field empty.

## Release and OSS key

Releases follow the shared
[OpenSight RPM publishing convention](https://github.com/OpenSight/lvr/blob/master/deploy/bootc/README.md#opensight-rpm-publishing-convention):
Release is `<source revision>.<packaging revision>.<UTC date YYYYMMDD>.<dist>`.
The three inputs live at the top of `opensight-ffmpeg.spec`:

```spec
%global opensight_source_revision    1
%global opensight_packaging_revision 2
%global opensight_release_date       20261207
```

Edit them per release and rebuild. An SRPM rebuild reuses the archived values,
so it reproduces the same Release. This release is `1.2.20261207.el10`.

The binary RPMs publish at flat keys, with no hash directory:

```
software/ffmpeg-rpm/opensight-ffmpeg-8.0-1.2.20261207.el10.x86_64_v2.rpm
software/ffmpeg-rpm/opensight-ffmpeg-devel-8.0-1.2.20261207.el10.x86_64_v2.rpm
```

The build, manifest and both verification scripts derive each name from its
RPM header, so the file name, header NEVRA and manifest key cannot drift. The
source RPM and recipe are retained locally for rebuild and handoff; the source
RPM is not published.

## Build decisions

- The spec uses the appliance's `-O2 -march=x86-64-v2 -mtune=generic` baseline
  rather than the distribution hardening flags.  `rpmbuild` exports hardened
  `LDFLAGS`; those are cleared in `%build` because the `redhat-hardened-ld`
  spec adds `-pie` to every executable link while these CFLAGS do not add
  `-fPIE`.  Without clearing them CMake's compiler ABI probe fails to link and
  x265 silently configures 32-bit assembly (`elf32`), which then fails in
  `ssd-a.asm`.  The spec asserts `-DARCH_X86_64=1` and `-f elf64` for all three
  x265 builds so that regression cannot pass silently.
- x264 and x265 are installed into a staging prefix during `%build`.  Their
  runtime SONAMEs and unversioned symlinks, headers and pkg-config files are
  copied into the buildroot; the runtime and devel `%files` lists then split
  them.  Static archives remain unpackaged and are deleted.
- The eight pkg-config modules and the eight unversioned linker symlinks are
  asserted during `%install`, so a partial development closure fails the build
  instead of shipping silently.
- `_build_id_links none` keeps the payload closed.  Without it AlmaLinux 10.2
  adds `/usr/lib/.build-id/*` links to the main package even with
  `debug_package %{nil}`, exposing loader-visible aliases to the private
  libraries that the appliance does not have.

## Build

Host prerequisites:

- Linux with a working rootless Podman (the pilot was validated with Podman
  6.1.3) and `flock` from util-linux.
- Network access to the selected AlmaLinux mirror for build dependencies,
  unless the build image and DNF metadata are already cached.
- Roughly 10 GB of free space for the container, build tree and artifacts.
- The three locked source archives, either in `packaging/rpm/sources/`, in a
  directory passed with `--sources`, or fetched with `--download`.

Choose a **new or empty** output directory for each build.  The entry point
takes an advisory lock and refuses a non-empty path, so it cannot delete or
overwrite another build's evidence; a failed run must be retried with a new
`--output`.

```sh
packaging/rpm/build-rpm.sh \
  --output "$PWD/artifacts/ffmpeg-$(date -u +%Y%m%dT%H%M%SZ)" \
  --sources /path/to/locked-sources \
  --jobs "$(nproc)"
```

Use `--download` instead of `--sources` to fetch the locked archives from
their recorded URLs.  The mirror roots come from `packaging/rpm/repos.lock.json`;
if AlmaLinux 10.2 is archived, the primary mirror's HTTP 404 automatically
falls back to the Aliyun Vault with a warning.  `--mirror` and
`--vault-mirror` override either root, and `--no-vault` fails instead of
falling back.  The overrides are propagated to the build container and to both
verification containers (target install and SRPM rebuild).  The deterministic
repository source is recorded in `PACKAGE-MANIFEST.json` and the raw
`logs/repository-source.json`.

The entry point:

1. verifies every source against `sources.lock.json`;
2. starts the digest-pinned `quay.io/almalinuxorg/almalinux` 10.2 `amd64/v2`
   image (`sha256:607a7368…`), one of the `almalinux:10.2` index manifests;
3. points BaseOS, AppStream, CRB and extras at the matching
   `x86_64_v2` repository tree on the selected mirror;
4. installs the spec's `BuildRequires`, runs `rpmbuild -ba --target
   x86_64_v2-linux`, and records the build environment;
5. installs the runtime and devel RPMs together with DNF in a clean copy of
   the same image and runs the ownership split, dependency, isolated
   pkg-config, compile/link probe, and codec checks;
6. rebuilds the SRPM in a fresh container, compares both rebuilt binary RPMs
   with the candidates, and installs that rebuilt pair in another clean
   container.

Use `--skip-target-verify` or `--skip-srpm-rebuild` only when iterating; a
delivered candidate must have both enabled.

Host note: if `/etc/containers/storage.conf` points at the rootful storage
path, a non-root user cannot use it.  The scripts therefore default to
explicit rootless `--root`/`--runroot` values
(`$HOME/.local/share/containers/storage` and
`$XDG_RUNTIME_DIR/containers`).  Override them with `PODMAN_ROOT`,
`PODMAN_RUNROOT`, or `BASE_IMAGE` if the host layout differs.  No host
configuration is changed.

## Outputs

`PACKAGE-MANIFEST.json` and `PACKAGE-MANIFEST.md` record the NEVRA, SHA-256,
size, payload, generated dependencies, source baseline and URLs, release
inputs, build image, verification status, both binary OSS keys and the local
source RPM.  `SHA256SUMS` covers the runtime RPM, the devel RPM and the source
RPM.  `logs/` contains the host and container environment records, repository
setup, DNF and `rpmbuild` output, source verification, and both verification
runs.

Hangzhou OSS keys (the upload is deferred to the delivery phase):

```
software/ffmpeg-rpm/opensight-ffmpeg-8.0-1.2.20261207.el10.x86_64_v2.rpm
software/ffmpeg-rpm/opensight-ffmpeg-devel-8.0-1.2.20261207.el10.x86_64_v2.rpm
```

The keys add no hash directory; each RPM basename is its key. A same-key
republish must serve identical bytes. Consumers pin the RPM header NEVRA plus
size and SHA-256, which the manifest records. The source RPM stays local and
is not part of the published key set.

## Source lock

`sources.lock.json` pins the inputs used by both this entry point and the
spec's `%prep`:

- FFmpeg `ffmpeg_ivr_8.0` snapshot `e21d6902a5c4c4e4206b38fb61dd98a0294f7b5e`
  (the LVR-locked deployed baseline)
- x264 `b35605ace3ddf7c1a5d67a2eb553f034aef41d55`
- x265 `4.1`

`verify-sources.py` is itself in the SRPM; `rpmbuild` re-verifies the sources
before compiling.  The spec also asserts AlmaLinux 10.2, a
`x86_64_v2` glibc, matching repositories and a compiler that accepts
`-march=x86-64-v2`.

The FFmpeg source archive is already published at its locked `software/` OSS
URL, and this release does not change it, so no new source publication is
required. The lock, the spec, `verify-sources.py` and all three archives are
archived in the source RPM, which is retained locally for rebuild and handoff
together with the published source archive.

## Manual SRPM rebuild

```sh
podman run --rm --platform linux/amd64/v2 --network=host \
  --security-opt label=disable \
  -v "$PWD":/src:ro -v /tmp/rebuild:/out \
  quay.io/almalinuxorg/almalinux@sha256:607a7368ceaff7b76991a9d33ca489dcd6f2b699deaa65ef712d7b8d661ddcc3 \
  /bin/bash -c '
    python3 /src/packaging/rpm/configure-repos.py \
      --config /src/packaging/rpm/repos.lock.json &&
    dnf -y install dnf-plugins-core rpm-build &&
    dnf -y --enablerepo=crb builddep /src/opensight-ffmpeg-8.0-1.2.20261207.el10.src.rpm &&
    rpmbuild --rebuild --target x86_64_v2-linux \
      --define "_topdir /out/rpmbuild" /src/opensight-ffmpeg-8.0-1.2.20261207.el10.src.rpm'
```

Use `verify-srpm.sh` to run the full comparison and install check.

## Self-test

`selftest.sh` exercises the source-lock verifier (success, checksum mismatch,
size mismatch, missing file, unsafe name), the repository rewriter on a fake
root, the output-directory reservation (new, empty, non-empty, file and
locked paths), the private-soname pattern, the runtime/devel spec split, and
script syntax.  It needs no network and no source archives.

## Upgrade and isolated consumer checks

`verify-package.sh` installs the runtime and devel RPMs together in a clean
container and asserts the ownership split, the absence of private pkgconfig
and soname entries in the RPM dependency graph, the eight isolated
`pkg-config` modules, and a real C compile/link/run probe against all of them.

`verify-upgrade.sh` takes a released runtime RPM (also accepts the OSS URL)
and the new pair, then checks that the devel package alone is rejected by the
strict version pin, and that upgrading the runtime while co-installing the
devel package succeeds in one DNF transaction with no file conflicts:

```sh
packaging/rpm/verify-upgrade.sh \
  --old-rpm https://opensight-public.oss-cn-hangzhou.aliyuncs.com/software/ffmpeg-rpm/opensight-ffmpeg-8.0-1.1.20261125.el10.x86_64_v2.rpm \
  --rpm <build>/opensight-ffmpeg-8.0-1.2.20261207.el10.x86_64_v2.rpm \
  --devel-rpm <build>/opensight-ffmpeg-devel-8.0-1.2.20261207.el10.x86_64_v2.rpm
```

## Limitations

- This directory does not compose the LVR bootc image, boot a disposable
  appliance, or qualify VAAPI on Intel hardware; those remain the consumer and
  release-verification steps from the downstream GStreamer and appliance work.
- The packages are not GPG-signed.
- The pilot uses the public Aliyun mirror (or its Vault for an archived minor
  release) for build dependencies.  A fully offline rebuild needs a mirrored
  DNF cache.
