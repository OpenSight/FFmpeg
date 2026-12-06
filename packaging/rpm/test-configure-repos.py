"""Offline checks for the FFmpeg RPM repository policy helpers.

The rewriter only speaks HTTPS, so these tests run a loopback TLS stub with a
throwaway self-signed certificate and point ``SSL_CERT_FILE`` at it.  They
assert externally visible behaviour: exit status, the rewritten ``.repo``
files, stderr warnings and the deterministic ``--record`` JSON.
"""

import configparser
import http.server
import json
import os
from pathlib import Path
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import unittest

PACKAGING = Path(__file__).resolve().parent
SCRIPT = PACKAGING / "configure-repos.py"
CONFIG = PACKAGING / "repos.lock.json"

BASEOS_REPO = """\
[baseos]
name=AlmaLinux $releasever - BaseOS
mirrorlist=https://mirrors.almalinux.org/mirrorlist/$releasever/baseos?arch=x86_64_v2
enabled=1
gpgcheck=1

[baseos-debuginfo]
name=BaseOS Debug
mirrorlist=https://mirrors.almalinux.org/mirrorlist/$releasever/baseos-debug
enabled=1
gpgcheck=1
"""

APPSTREAM_REPO = """\
[appstream]
name=AlmaLinux $releasever - AppStream
mirrorlist=https://mirrors.almalinux.org/mirrorlist/$releasever/appstream
enabled=1
"""

CRB_REPO = """\
[crb]
name=AlmaLinux $releasever - CRB
mirrorlist=https://mirrors.almalinux.org/mirrorlist/$releasever/crb
enabled=0
"""

EXTRAS_REPO = """\
[extras]
name=AlmaLinux $releasever - extras
mirrorlist=https://mirrors.almalinux.org/mirrorlist/$releasever/extras
enabled=1
"""

HIGH_AVAILABILITY_REPO = """\
[highavailability]
name=AlmaLinux $releasever - HighAvailability
mirrorlist=https://mirrors.almalinux.org/mirrorlist/$releasever/highavailability
enabled=1
"""

EPEL_REPO = """\
[epel]
name=EPEL
baseurl=https://epel.repo.almalinux.org/10.2/x86_64_v2/
enabled=1
gpgcheck=1
"""

REPO_FILES = {
    "almalinux-baseos.repo": BASEOS_REPO,
    "almalinux-appstream.repo": APPSTREAM_REPO,
    "almalinux-crb.repo": CRB_REPO,
    "almalinux-extras.repo": EXTRAS_REPO,
    "almalinux-highavailability.repo": HIGH_AVAILABILITY_REPO,
    "epel.repo": EPEL_REPO,
}


def make_root(directory, version="10.2", distro="almalinux"):
    root = Path(directory)
    (root / "etc/yum.repos.d").mkdir(parents=True)
    (root / "etc/os-release").write_text(
        f'ID="{distro}"\nVERSION_ID="{version}"\n'
    )
    for name, text in REPO_FILES.items():
        (root / "etc/yum.repos.d" / name).write_text(text)
    return root


def repo_file(root, name):
    config = configparser.ConfigParser(interpolation=None, strict=False)
    config.read(Path(root) / "etc/yum.repos.d" / name)
    return config


_TLS = {}


def tls_certificate():
    """Generate one throwaway certificate trusted by the child processes."""
    if "cert" not in _TLS:
        directory = tempfile.TemporaryDirectory()
        _TLS["directory"] = directory
        _TLS["cert"] = Path(directory.name) / "cert.pem"
        key = Path(directory.name) / "key.pem"
        subprocess.run(
            [
                "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                "-keyout", str(key), "-out", str(_TLS["cert"]), "-days", "1",
                "-subj", "/CN=127.0.0.1",
                "-addext", "subjectAltName=IP:127.0.0.1",
            ],
            check=True,
            capture_output=True,
        )
        _TLS["key"] = key
    return _TLS


class TLSStub:
    """Serve a fixed status per request path prefix over loopback TLS."""

    def __init__(self, statuses=None, head_status=None, default=404):
        self.statuses = statuses or {}
        self.head_status = head_status or {}
        self.default = default
        self.requests = []
        self._lock = threading.Lock()
        material = tls_certificate()
        stub = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def _status(self, method):
                with stub._lock:
                    stub.requests.append((method, self.path))
                    table = stub.head_status if method == "HEAD" else stub.statuses
                for prefix, status in table.items():
                    if prefix in self.path:
                        return status
                for prefix, status in stub.statuses.items():
                    if prefix in self.path:
                        return status
                return stub.default

            def do_HEAD(self):
                self.send_response(self._status("HEAD"))
                self.end_headers()

            def do_GET(self):
                code = self._status("GET")
                self.send_response(code)
                self.end_headers()
                if code in (200, 206):
                    self.wfile.write(b"x")

            def log_message(self, *args):
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(str(material["cert"]), str(material["key"]))
        server.socket = context.wrap_socket(server.socket, server_side=True)
        self.server = server
        self.port = server.server_address[1]
        self.thread = threading.Thread(target=server.serve_forever, daemon=True)
        self.thread.start()

    def url(self, tag):
        return f"https://127.0.0.1:{self.port}/{tag}"

    def paths(self):
        return [path for _, path in self.requests]

    def close(self):
        self.server.shutdown()
        self.server.server_close()


def run_script(
    root, primary, vault, *args, env_extra=None, record=None,
    cli_mirrors=True, trust_cert=True, config=True,
):
    environment = os.environ.copy()
    for name in (
        "MIRROR", "VAULT_MIRROR", "NO_VAULT", "REPO_CONFIG",
        "REPO_RECORD_OUT", "LVR_IMAGE_BUILD",
    ):
        environment.pop(name, None)
    environment.pop("SSL_CERT_FILE", None)
    if trust_cert:
        environment["SSL_CERT_FILE"] = str(tls_certificate()["cert"])
    if env_extra:
        environment.update(env_extra)
    command = [sys.executable, str(SCRIPT)]
    if config:
        command += ["--config", str(CONFIG)]
    command += ["--root", str(root)]
    if cli_mirrors:
        command += ["--mirror", primary, "--vault-mirror", vault]
    if record is not None:
        command += ["--record", str(record)]
    command += list(args)
    return subprocess.run(command, capture_output=True, text=True, env=environment)


def free_port():
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


@unittest.skipIf(shutil.which("openssl") is None, "openssl is required for the TLS stub")
class ConfigureReposBehaviourTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.tmp = Path(temporary.name)
        self.root = make_root(self.tmp / "root")
        self.record = self.tmp / "record.json"

    def read_record(self):
        return json.loads(self.record.read_text())

    def assert_managed(self, mirror, version="10.2"):
        baseos = repo_file(self.root, "almalinux-baseos.repo")
        self.assertEqual(
            baseos["baseos"]["baseurl"],
            f"{mirror}/{version}/BaseOS/x86_64_v2/os/",
        )
        self.assertFalse(baseos.has_option("baseos", "mirrorlist"))
        self.assertFalse(baseos.has_option("baseos", "metalink"))
        self.assertEqual(baseos["baseos"]["gpgcheck"], "1")
        self.assertEqual(baseos["baseos"]["sslverify"], "1")
        self.assertEqual(baseos["baseos"]["countme"], "0")
        self.assertEqual(baseos["baseos"]["enabled"], "1")
        self.assertEqual(baseos["baseos-debuginfo"]["enabled"], "0")
        self.assertEqual(
            repo_file(self.root, "almalinux-appstream.repo")["appstream"]["baseurl"],
            f"{mirror}/{version}/AppStream/x86_64_v2/os/",
        )
        self.assertEqual(
            repo_file(self.root, "almalinux-extras.repo")["extras"]["baseurl"],
            f"{mirror}/{version}/extras/x86_64_v2/os/",
        )
        self.assertEqual(
            repo_file(self.root, "almalinux-crb.repo")["crb"]["baseurl"],
            f"{mirror}/{version}/CRB/x86_64_v2/os/",
        )
        self.assertEqual(
            repo_file(self.root, "almalinux-highavailability.repo")[
                "highavailability"
            ]["enabled"],
            "0",
        )
        self.assertEqual(repo_file(self.root, "epel.repo")["epel"]["enabled"], "0")

    def test_active_primary_rewrites_and_records(self):
        stub = TLSStub({"almalinux-vault": 404}, default=200)
        self.addCleanup(stub.close)
        result = run_script(
            self.root, stub.url("almalinux"), stub.url("almalinux-vault"),
            record=self.record,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_managed(stub.url("almalinux"))
        self.assertEqual(
            repo_file(self.root, "almalinux-crb.repo")["crb"]["enabled"], "0"
        )
        self.assertNotIn("WARNING", result.stderr)
        record = self.read_record()
        self.assertEqual(record["version_id"], "10.2")
        self.assertEqual(record["arch"], "x86_64_v2")
        self.assertEqual(record["source"], "active")
        self.assertEqual(record["mirror"], stub.url("almalinux"))
        self.assertTrue(record["vault_fallback_allowed"])

    def test_enable_crb_is_explicit(self):
        stub = TLSStub(default=200)
        self.addCleanup(stub.close)
        result = run_script(
            self.root, stub.url("almalinux"), stub.url("almalinux-vault"),
            "--enable-crb",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            repo_file(self.root, "almalinux-crb.repo")["crb"]["enabled"], "1"
        )

    def test_primary_404_falls_back_to_vault_with_warning(self):
        stub = TLSStub({
            "/almalinux/10.2/BaseOS": 404,
            "/almalinux-vault/": 200,
        })
        self.addCleanup(stub.close)
        result = run_script(
            self.root, stub.url("almalinux"), stub.url("almalinux-vault"),
            record=self.record,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_managed(stub.url("almalinux-vault"))
        self.assertIn("WARNING", result.stderr)
        self.assertIn("archived", result.stderr)
        self.assertIn(stub.url("almalinux-vault"), result.stderr)
        record = self.read_record()
        self.assertEqual(record["source"], "vault")
        self.assertEqual(record["mirror"], stub.url("almalinux-vault"))

    def test_no_vault_blocks_fallback_and_leaves_repo_untouched(self):
        stub = TLSStub({
            "/almalinux/10.2/BaseOS": 404,
            "/almalinux-vault/": 200,
        })
        self.addCleanup(stub.close)
        before = (self.root / "etc/yum.repos.d/almalinux-baseos.repo").read_bytes()
        result = run_script(
            self.root, stub.url("almalinux"), stub.url("almalinux-vault"),
            "--no-vault",
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("--no-vault", result.stderr)
        self.assertEqual(
            (self.root / "etc/yum.repos.d/almalinux-baseos.repo").read_bytes(),
            before,
        )
        self.assertFalse(
            any("/almalinux-vault/" in path for path in stub.paths())
        )

    def test_no_vault_environment_is_honoured(self):
        stub = TLSStub({
            "/almalinux/10.2/BaseOS": 404,
            "/almalinux-vault/": 200,
        })
        self.addCleanup(stub.close)
        result = run_script(
            self.root, stub.url("almalinux"), stub.url("almalinux-vault"),
            env_extra={"NO_VAULT": "1"},
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("--no-vault", result.stderr)

    def test_server_error_fails_without_touching_vault(self):
        for status in (500, 503):
            with self.subTest(status=status):
                root = make_root(self.tmp / f"root-{status}")
                stub = TLSStub({"/almalinux/": status})
                self.addCleanup(stub.close)
                before = (
                    root / "etc/yum.repos.d/almalinux-baseos.repo"
                ).read_bytes()
                result = run_script(
                    root, stub.url("almalinux"), stub.url("almalinux-vault")
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(str(status), result.stderr)
                self.assertFalse(
                    any("/almalinux-vault/" in path for path in stub.paths())
                )
                self.assertEqual(
                    (root / "etc/yum.repos.d/almalinux-baseos.repo").read_bytes(),
                    before,
                )

    def test_connection_failure_fails_without_vault(self):
        port = free_port()
        result = run_script(
            self.root,
            f"https://127.0.0.1:{port}/almalinux",
            f"https://127.0.0.1:{port}/almalinux-vault",
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("probe failed", result.stderr)

    def test_untrusted_tls_fails_without_vault(self):
        stub = TLSStub(default=200)
        self.addCleanup(stub.close)
        result = run_script(
            self.root, stub.url("almalinux"), stub.url("almalinux-vault"),
            trust_cert=False,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("probe failed", result.stderr)
        self.assertFalse(
            any("/almalinux-vault/" in path for path in stub.paths())
        )

    def test_both_mirrors_404_fails(self):
        stub = TLSStub(default=404)
        self.addCleanup(stub.close)
        result = run_script(
            self.root, stub.url("almalinux"), stub.url("almalinux-vault")
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unavailable from both", result.stderr)

    def test_head_405_get_200_is_reachable(self):
        stub = TLSStub(
            head_status={"/almalinux/10.2/BaseOS": 405}, default=200
        )
        self.addCleanup(stub.close)
        result = run_script(
            self.root, stub.url("almalinux"), stub.url("almalinux-vault"),
            record=self.record,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.read_record()["source"], "active")
        self.assertTrue(any(
            method == "GET" and "repomd.xml" in path
            for method, path in stub.requests
        ))

    def test_head_405_get_206_is_reachable(self):
        stub = TLSStub(
            statuses={"/almalinux/10.2/BaseOS": 206},
            head_status={"/almalinux/10.2/BaseOS": 405},
            default=200,
        )
        self.addCleanup(stub.close)
        result = run_script(
            self.root, stub.url("almalinux"), stub.url("almalinux-vault"),
            record=self.record,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.read_record()["source"], "active")

    def test_invalid_mirrors_are_rejected(self):
        for primary in (
            "http://127.0.0.1/almalinux",
            "https://user:secret@127.0.0.1/almalinux",
            "https://127.0.0.1/almalinux?token=1",
            "https://127.0.0.1/almalinux#fragment",
            "file:///srv/almalinux",
        ):
            with self.subTest(primary=primary):
                result = run_script(
                    self.root, primary, "https://127.0.0.1/almalinux-vault"
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("HTTPS", result.stderr)

    def test_no_verify_skips_network(self):
        result = run_script(
            self.root, "https://127.0.0.1:1/almalinux",
            "https://127.0.0.1:1/almalinux-vault", "--no-verify",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_managed("https://127.0.0.1:1/almalinux")

    def test_environment_mirrors_are_used(self):
        stub = TLSStub(default=200)
        self.addCleanup(stub.close)
        result = run_script(
            self.root, None, None,
            env_extra={
                "MIRROR": stub.url("almalinux"),
                "VAULT_MIRROR": stub.url("almalinux-vault"),
            },
            cli_mirrors=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_managed(stub.url("almalinux"))

    def test_empty_repo_config_environment_uses_default(self):
        mirror = "https://mirrors.example.invalid/almalinux"
        result = run_script(
            self.root, mirror, mirror,
            "--no-verify",
            env_extra={"REPO_CONFIG": ""},
            config=False,
            trust_cert=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            repo_file(self.root, "almalinux-baseos.repo")["baseos"]["baseurl"],
            f"{mirror}/10.2/BaseOS/x86_64_v2/os/",
        )

    def test_record_and_repo_files_are_byte_deterministic(self):
        stub = TLSStub({"almalinux-vault": 404}, default=200)
        self.addCleanup(stub.close)
        first = run_script(
            self.root, stub.url("almalinux"), stub.url("almalinux-vault"),
            record=self.tmp / "record-a.json",
        )
        self.assertEqual(first.returncode, 0, first.stderr)
        snapshot = {
            path.name: path.read_bytes()
            for path in (self.root / "etc/yum.repos.d").glob("*.repo")
        }
        second = run_script(
            self.root, stub.url("almalinux"), stub.url("almalinux-vault"),
            record=self.tmp / "record-b.json",
        )
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertEqual(
            snapshot,
            {
                path.name: path.read_bytes()
                for path in (self.root / "etc/yum.repos.d").glob("*.repo")
            },
        )
        self.assertEqual(
            (self.tmp / "record-a.json").read_bytes(),
            (self.tmp / "record-b.json").read_bytes(),
        )

    def test_non_almalinux_root_is_rejected(self):
        root = make_root(self.tmp / "other-root", distro="fedora")
        result = run_script(
            root, "https://127.0.0.1:1/almalinux",
            "https://127.0.0.1:1/almalinux-vault", "--no-verify",
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("AlmaLinux", result.stderr)

    def test_major_only_release_is_rejected(self):
        root = make_root(self.tmp / "major-only", version="10")
        result = run_script(
            root, "https://127.0.0.1:1/almalinux",
            "https://127.0.0.1:1/almalinux-vault", "--no-verify",
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("10.<minor>", result.stderr)

    @unittest.skipIf(
        any(Path(marker).exists() for marker in (
            "/run/.containerenv", "/.dockerenv", "/.containerenv",
        )),
        "the host-root guard is bypassed inside a container",
    )
    def test_host_root_guard(self):
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "--config", str(CONFIG),
             "--root", "/", "--no-verify"],
            capture_output=True, text=True,
            env={k: v for k, v in os.environ.items() if k != "LVR_IMAGE_BUILD"},
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("refusing to rewrite the host root", result.stderr)


class RepositoryPolicyFileTests(unittest.TestCase):
    def test_policy_is_frozen_schema_without_versions_or_digests(self):
        text = CONFIG.read_text(encoding="utf-8")
        data = json.loads(text)
        self.assertEqual(data["schema_version"], 1)
        self.assertEqual(data["arch"], "x86_64_v2")
        self.assertEqual(set(data), {"schema_version", "arch", "almalinux"})
        self.assertEqual(
            set(data["almalinux"]),
            {"primary_mirror", "vault_mirror", "repositories"},
        )
        self.assertNotRegex(text, r"\b10\.\d+\b")
        self.assertNotIn("epel", text)


if __name__ == "__main__":
    unittest.main()
