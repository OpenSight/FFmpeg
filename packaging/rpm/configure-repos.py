#!/usr/bin/env python3
"""Point an AlmaLinux 10 build root at exact x86_64_v2 repositories.

The primary Aliyun mirror is always probed first.  An HTTP 404 means the
selected AlmaLinux minor release has moved to the Vault; unless ``--no-vault``
is given the rewrite falls back to the Aliyun Vault and prints a prominent
warning.  Any other probe failure (network, TLS, timeout, 403/5xx) aborts the
build instead of silently switching origins.
"""

from __future__ import annotations

import argparse
import configparser
import json
import os
from pathlib import Path
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

DEFAULT_CONFIG_NAME = "repos.lock.json"
PROBE_TIMEOUT = 15
CONTAINER_MARKERS = ("/run/.containerenv", "/.dockerenv", "/.containerenv")
SAFE_SEGMENT = re.compile(r"[A-Za-z0-9._-]+")
RELEASE_PATTERN = re.compile(r"10\.\d+")


class RepositoryError(ValueError):
    """A repository policy or probe failure that must stop the build."""


def validate_mirror(url: object, label: str) -> str:
    """Require a plain HTTPS root without credentials, query or fragment."""
    if not isinstance(url, str) or not url:
        raise RepositoryError(f"{label} mirror must be an absolute HTTPS URL")
    endpoint = urllib.parse.urlsplit(url)
    if (
        endpoint.scheme != "https"
        or not endpoint.netloc
        or endpoint.username
        or endpoint.password
        or endpoint.query
        or endpoint.fragment
    ):
        raise RepositoryError(
            f"{label} mirror must use HTTPS without credentials, query or fragment"
        )
    return url.rstrip("/")


def load_config(path: Path) -> dict:
    """Read and validate the shared repository policy file."""
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise RepositoryError(f"cannot read repository config {path}: {exc}") from exc
    if not isinstance(data, dict) or data.get("schema_version") != 1:
        raise RepositoryError("repository config must be a version 1 object")
    arch = data.get("arch")
    if not isinstance(arch, str) or not SAFE_SEGMENT.fullmatch(arch):
        raise RepositoryError("repository config arch must be a simple path segment")
    almalinux = data.get("almalinux")
    if not isinstance(almalinux, dict):
        raise RepositoryError("repository config must declare an almalinux section")
    repositories = almalinux.get("repositories")
    if not isinstance(repositories, dict) or not repositories:
        raise RepositoryError("repository config must declare managed repositories")
    for key, directory in repositories.items():
        if not isinstance(key, str) or not re.fullmatch(r"[a-z0-9_-]+", key):
            raise RepositoryError("invalid managed repository key")
        if not isinstance(directory, str) or not SAFE_SEGMENT.fullmatch(directory):
            raise RepositoryError(f"invalid repository directory for {key}")
    if "baseos" not in repositories:
        raise RepositoryError("repository config must manage baseos for probing")
    data["almalinux"]["primary_mirror"] = validate_mirror(
        almalinux.get("primary_mirror"), "primary"
    )
    data["almalinux"]["vault_mirror"] = validate_mirror(
        almalinux.get("vault_mirror"), "vault"
    )
    epel = data.get("epel")
    if epel is not None:
        if not isinstance(epel, dict):
            raise RepositoryError("repository config epel must be an object")
        epel["mirror"] = validate_mirror(epel.get("mirror"), "EPEL")
        epel_arch = epel.get("arch")
        if not isinstance(epel_arch, str) or not SAFE_SEGMENT.fullmatch(epel_arch):
            raise RepositoryError("invalid EPEL arch")
    return data


def read_release(root: Path) -> str:
    """Return the exact AlmaLinux 10 version from the build root."""
    try:
        text = (root / "etc/os-release").read_text(encoding="utf-8")
    except OSError as exc:
        raise RepositoryError(f"cannot read {root / 'etc/os-release'}: {exc}") from exc
    release = {}
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        release[key.strip()] = value.strip().strip('"').strip("'")
    if release.get("ID") != "almalinux":
        raise RepositoryError("repository setup requires an AlmaLinux build root")
    version = release.get("VERSION_ID", "")
    if not RELEASE_PATTERN.fullmatch(version):
        raise RepositoryError("repository setup requires AlmaLinux 10.<minor>")
    return version


def repository_baseurl(mirror: str, version: str, directory: str, arch: str) -> str:
    return f"{mirror}/{version}/{directory}/{arch}/os/"


def metadata_url(baseurl: str) -> str:
    return baseurl + "repodata/repomd.xml"


def probe(url: str, timeout: int = PROBE_TIMEOUT) -> int:
    """Return the HTTP status for one metadata index, or raise on transport failure."""
    try:
        with urllib.request.urlopen(
            urllib.request.Request(url, method="HEAD"), timeout=timeout
        ) as response:
            return int(response.status)
    except urllib.error.HTTPError as error:
        if error.code != 405:
            return int(error.code)
    except (urllib.error.URLError, OSError) as error:
        raise RepositoryError(f"repository probe failed: {url}: {error}") from error
    # Some mirrors reject HEAD; read one byte with GET.  A mirror that honours
    # the Range request answers 206, which proves the index is readable just as
    # 200 does, so both normalize to the single "reachable" status.
    try:
        request = urllib.request.Request(
            url, method="GET", headers={"Range": "bytes=0-0"}
        )
        with urllib.request.urlopen(request, timeout=timeout) as response:
            response.read(1)
            status = int(response.status)
            return 200 if status in (200, 206) else status
    except urllib.error.HTTPError as error:
        return int(error.code)
    except (urllib.error.URLError, OSError) as error:
        raise RepositoryError(f"repository probe failed: {url}: {error}") from error


def check_metadata(mirror: str, version: str, repositories: dict, arch: str) -> None:
    """Prove every managed repository index is reachable before rewriting."""
    for key, directory in repositories.items():
        url = metadata_url(repository_baseurl(mirror, version, directory, arch))
        status = probe(url)
        if status != 200:
            raise RepositoryError(
                f"repository {key} metadata returned HTTP {status}: {url}"
            )


def resolve_source(
    config: dict,
    version: str,
    primary: str,
    vault: str,
    no_vault: bool,
    verify: bool,
) -> tuple[str, str]:
    """Select active or vault, enforcing the frozen probe and fallback policy."""
    repositories = config["almalinux"]["repositories"]
    arch = config["arch"]
    if not verify:
        return "active", primary
    primary_url = metadata_url(
        repository_baseurl(primary, version, repositories["baseos"], arch)
    )
    status = probe(primary_url)
    if status == 200:
        check_metadata(primary, version, repositories, arch)
        return "active", primary
    if status != 404:
        raise RepositoryError(
            f"primary mirror returned HTTP {status} for AlmaLinux {version}; "
            "refusing to fall back to the Vault"
        )
    if no_vault:
        raise RepositoryError(
            f"AlmaLinux {version} is archived: the primary mirror returned HTTP 404 "
            "and --no-vault forbids the Vault fallback"
        )
    vault_url = metadata_url(
        repository_baseurl(vault, version, repositories["baseos"], arch)
    )
    vault_status = probe(vault_url)
    if vault_status != 200:
        raise RepositoryError(
            f"AlmaLinux {version} is unavailable from both the primary mirror "
            f"(HTTP 404) and the Vault (HTTP {vault_status})"
        )
    check_metadata(vault, version, repositories, arch)
    print(
        f"WARNING: AlmaLinux {version} has been archived and no longer receives "
        f"security updates; the primary mirror returned HTTP 404, so the build "
        f"falls back to the Aliyun Vault at {vault}.",
        file=sys.stderr,
        flush=True,
    )
    return "vault", vault


def online_epel(section: configparser.SectionProxy) -> bool:
    values = " ".join(
        section.get(key, "") for key in ("baseurl", "mirrorlist", "metalink")
    )
    return "epel" in values.lower()


def disable_section(section: configparser.SectionProxy) -> bool:
    if section.get("enabled") == "0":
        return False
    section["enabled"] = "0"
    return True


def rewrite_repositories(
    root: Path,
    version: str,
    arch: str,
    repositories: dict,
    mirror: str,
    enable_crb: bool,
) -> None:
    """Rewrite the managed repositories and disable unrelated online sources."""
    directory = root / "etc/yum.repos.d"
    if not directory.is_dir():
        raise RepositoryError(f"repository directory not found: {directory}")
    baseurls = {
        key: repository_baseurl(mirror, version, entry, arch)
        for key, entry in repositories.items()
    }
    for path in sorted(directory.glob("*.repo")):
        config = configparser.ConfigParser(interpolation=None, strict=False)
        try:
            config.read(path, encoding="utf-8")
        except configparser.Error as exc:
            raise RepositoryError(f"cannot parse {path}: {exc}") from exc
        changed = False
        for section in config.sections():
            if section in baseurls:
                config[section]["name"] = (
                    f"AlmaLinux {version} {repositories[section]} ({arch})"
                )
                config[section]["baseurl"] = baseurls[section]
                config.remove_option(section, "mirrorlist")
                config.remove_option(section, "metalink")
                enabled = "0" if section == "crb" and not enable_crb else "1"
                config[section]["enabled"] = enabled
                config[section]["countme"] = "0"
                config[section]["gpgcheck"] = "1"
                config[section]["sslverify"] = "1"
                changed = True
            elif path.name.startswith("almalinux-") or section.endswith("-debuginfo"):
                changed = disable_section(config[section]) or changed
            elif online_epel(config[section]):
                changed = disable_section(config[section]) or changed
        if changed:
            with path.open("w", encoding="utf-8") as target:
                config.write(target)


def ensure_host_root_allowed(root: Path, allow_host_root: bool) -> None:
    """Never rewrite a developer host unless it is a controlled build root."""
    try:
        resolved = Path(root).resolve()
    except OSError as exc:
        raise RepositoryError(f"cannot resolve target root {root}: {exc}") from exc
    if resolved != Path("/") or allow_host_root:
        return
    if os.environ.get("LVR_IMAGE_BUILD") == "1":
        return
    if any(Path(marker).exists() for marker in CONTAINER_MARKERS):
        return
    raise RepositoryError(
        "refusing to rewrite the host root; run inside the image build or pass "
        "--allow-host-root"
    )


def write_record(path: Path, record: dict) -> None:
    """Write the deterministic repository provenance record."""
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")


def configure(
    root: Path,
    config: dict,
    *,
    mirror: str | None = None,
    vault_mirror: str | None = None,
    no_vault: bool = False,
    verify: bool = True,
    enable_crb: bool = False,
    record: Path | None = None,
    allow_host_root: bool = False,
) -> dict:
    """Apply the repository policy to one build root and return its record."""
    root = Path(root)
    ensure_host_root_allowed(root, allow_host_root)
    almalinux = config["almalinux"]
    primary = validate_mirror(mirror or almalinux["primary_mirror"], "primary")
    vault = validate_mirror(vault_mirror or almalinux["vault_mirror"], "vault")
    version = read_release(root)
    source, selected = resolve_source(
        config, version, primary, vault, no_vault, verify
    )
    rewrite_repositories(
        root,
        version,
        config["arch"],
        almalinux["repositories"],
        selected,
        enable_crb,
    )
    result = {
        "schema_version": 1,
        "distro": "almalinux",
        "version_id": version,
        "arch": config["arch"],
        "source": source,
        "mirror": selected,
        "vault_fallback_allowed": not no_vault,
    }
    if record is not None:
        write_record(record, result)
    print(f"configured AlmaLinux {version} {config['arch']} repositories from {selected}")
    return result


def path_option(value: str) -> Path:
    return Path(value).expanduser()


def default_config_path() -> Path:
    """Find repos.lock.json beside the script or in its parent checkout."""
    script_dir = Path(__file__).resolve().parent
    for directory in (script_dir, script_dir.parent):
        candidate = directory / DEFAULT_CONFIG_NAME
        if candidate.is_file():
            return candidate
    return script_dir / DEFAULT_CONFIG_NAME


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--config",
        type=path_option,
        default=path_option(
            os.environ.get("REPO_CONFIG") or str(default_config_path())
        ),
        help=(
            "repository policy file "
            "(default: repos.lock.json beside this script or its parent)"
        ),
    )
    parser.add_argument("--root", type=path_option, default=Path("/"))
    parser.add_argument(
        "--mirror",
        default=os.environ.get("MIRROR") or None,
        help="override the primary mirror",
    )
    parser.add_argument(
        "--vault-mirror",
        default=os.environ.get("VAULT_MIRROR") or None,
        help="override the Vault mirror",
    )
    parser.add_argument(
        "--no-vault",
        action="store_true",
        default=os.environ.get("NO_VAULT") == "1",
        help="fail instead of falling back to the Vault when the primary is archived",
    )
    parser.add_argument(
        "--no-verify",
        action="store_true",
        help="skip network probes and configure the primary mirror (offline tests only)",
    )
    parser.add_argument(
        "--enable-crb",
        action="store_true",
        help="enable the CRB repository (it stays disabled by default)",
    )
    parser.add_argument(
        "--record",
        type=path_option,
        default=(
            path_option(os.environ["REPO_RECORD_OUT"])
            if os.environ.get("REPO_RECORD_OUT")
            else None
        ),
        help="write the deterministic repository provenance JSON here",
    )
    parser.add_argument(
        "--allow-host-root",
        action="store_true",
        help="allow rewriting the real host root outside a container build",
    )
    args = parser.parse_args(argv)
    try:
        config = load_config(args.config)
        configure(
            args.root,
            config,
            mirror=args.mirror,
            vault_mirror=args.vault_mirror,
            no_vault=args.no_vault,
            verify=not args.no_verify,
            enable_crb=args.enable_crb,
            record=args.record,
            allow_host_root=args.allow_host_root,
        )
    except (RepositoryError, OSError) as exc:
        print(f"repository setup failed: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
