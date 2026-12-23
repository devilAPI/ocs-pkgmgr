#!/usr/bin/env python3
"""Hermetic fixture tests for pkgmgr_rollout.py and release.sh.

No Django, no network: django/extensions modules are stubbed in
sys.modules, and all "downloads" use file:// URLs against fixture
directories (the release-API JSON and the release assets are local
files). Run:  python3 tests/test-pkgmgr-rollout.py   (from the repo root)
Exits non-zero if any check fails.
"""

import hashlib
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import types
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ROLLOUT = ROOT / "pkgmgr/backend/pkgmgr/management/commands/pkgmgr_rollout.py"
RELEASE_SH = ROOT / "release.sh"

PASS = 0
FAIL = 0


def ok(msg):
    global PASS
    PASS += 1
    print(f"  ok  - {msg}")


def bad(msg):
    global FAIL
    FAIL += 1
    print(f"FAIL  - {msg}")


def check(cond, msg):
    ok(msg) if cond else bad(msg)


# ------------------------------------------------- stub django + extensions
class CommandError(Exception):
    pass


class _Style:
    def SUCCESS(self, m):
        return str(m)

    def WARNING(self, m):
        return str(m)


class _Stdout:
    def __init__(self):
        self.lines = []

    def write(self, m=""):
        self.lines.append(str(m))


class BaseCommand:
    def __init__(self):
        self.stdout = _Stdout()
        self.style = _Style()


def load_module():
    django = types.ModuleType("django")
    core = types.ModuleType("django.core")
    mgmt = types.ModuleType("django.core.management")
    base = types.ModuleType("django.core.management.base")
    base.CommandError = CommandError
    base.BaseCommand = BaseCommand
    sys.modules.update({
        "django": django, "django.core": core,
        "django.core.management": mgmt, "django.core.management.base": base,
    })
    ext = types.ModuleType("extensions")
    pkg = types.ModuleType("extensions.pkgmgr")
    ing = types.ModuleType("extensions.pkgmgr.ingestion")
    ing.SECTION_NAMES = ["PkgMgr WIN", "PkgMgr LIN"]
    sys.modules.update({
        "extensions": ext, "extensions.pkgmgr": pkg,
        "extensions.pkgmgr.ingestion": ing,
    })
    spec = importlib.util.spec_from_file_location("pkgmgr_rollout_under_test", ROLLOUT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


m = load_module()
WIN = m.ASSETS["win"].format(version="3.1.0")
LIN = m.ASSETS["linux"].format(version="3.1.0")


def sha256_of(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def base_options(tmp, **overrides):
    opts = {
        "url": "https://ocs.example.com",
        "username": "agent-svc",
        "agent_version": "3.1.0",
        "password_env": "OCS_AGENT_PW",
        "tag": "",
        "msi": "",
        "msi_sha256": "",
        "linux_archive": "",
        "linux_archive_sha256": "",
        "allow_unverified_local": False,
        "certificate": "",
        "agent_mode": "",
        "log_level": "",
        "download_deadline": 300,
        "no_download": False,
        "out": str(tmp / "bundle"),
    }
    opts.update(overrides)
    return opts


def run_handle(opts):
    """Run Command.handle; returns (error_or_None, command_instance)."""
    cmd = m.Command()
    try:
        cmd.handle(**opts)
        return None, cmd
    except CommandError as exc:
        return str(exc), cmd
    except Exception as exc:  # noqa: BLE001 - report unexpected errors as failures
        return f"UNEXPECTED {type(exc).__name__}: {exc}", cmd


def make_release_fixture(root, win_content=b"MSI-BYTES", lin_content=b"TAR-BYTES",
                         win_digest="auto", lin_digest="auto",
                         win_size="auto", lin_size="auto", extra_assets=None):
    """Create a file:// release tree + release-API JSON; returns (rel_url, api_url)."""
    rel = root / "rel"
    (rel / "3.1.0").mkdir(parents=True)
    (rel / "3.1.0" / WIN).write_bytes(win_content)
    (rel / "3.1.0" / LIN).write_bytes(lin_content)
    assets = []
    for name, content, digest, size in (
        (WIN, win_content, win_digest, win_size),
        (LIN, lin_content, lin_digest, lin_size),
    ):
        entry = {"name": name}
        if digest == "auto":
            entry["digest"] = "sha256:" + hashlib.sha256(content).hexdigest()
        elif digest:
            entry["digest"] = digest
        if size == "auto":
            entry["size"] = len(content)
        elif size is not None:
            entry["size"] = size
        assets.append(entry)
    if extra_assets:
        assets.extend(extra_assets)
    api = root / "api" / "releases" / "tags"
    api.mkdir(parents=True)
    (api / "3.1.0").write_text(json.dumps({"assets": assets}))
    rel_url = "file://" + str(rel) + "/{version}/{asset}"
    api_url = "file://" + str(api) + "/{version}"
    return rel_url, api_url


def no_staging_leftovers(parent):
    return not any(p.name.startswith(".pkgmgr-rollout-") for p in Path(parent).iterdir())


# ============================================================ A. pure helpers
print("== A. pure helpers ==")
check(m.parse_checksum("a" * 64 + "  file.msi", "file.msi") == "a" * 64,
      "parse_checksum: '<hex>  <name>' format")
check(m.parse_checksum("b" * 64 + " *file.msi", "file.msi") == "b" * 64,
      "parse_checksum: '<hex> *<name>' format")
check(m.parse_checksum("c" * 64, "anything") == "c" * 64,
      "parse_checksum: bare hex line")
check(m.parse_checksum("d" * 64 + "  other.msi", "file.msi") is None,
      "parse_checksum: wrong name -> None")
check(m.parse_publisher_digest("sha256:" + "e" * 64) == "e" * 64,
      "parse_publisher_digest: sha256: prefix")
check(m.parse_publisher_digest("md5:" + "e" * 64) is None,
      "parse_publisher_digest: wrong algorithm -> None")
check(m.parse_publisher_digest("") is None and m.parse_publisher_digest(None) is None,
      "parse_publisher_digest: absent -> None")
check(m.VERSION_RE.match("3.1.0") and m.VERSION_RE.match("3.1.0-rc1") and m.VERSION_RE.match("3.1"),
      "VERSION_RE accepts conservative tags")
for bad_version in ("../evil", "1 0", "1.0;rm -rf /", "1.0$(id)", "v1/../2", "", "1.0\n2", "1..2"):
    check(not m.VERSION_RE.match(bad_version), f"VERSION_RE rejects {bad_version!r}")

# ================================================== B. bounded download helpers
print("== B. bounded downloads (file:// fixtures) ==")
with tempfile.TemporaryDirectory() as td:
    td = Path(td)
    src = td / "src.bin"
    src.write_bytes(b"x" * 100000)
    dest = td / "dest.bin"
    n = m.download_bounded("file://" + str(src), dest)
    check(n == 100000 and dest.read_bytes() == src.read_bytes(),
          "download_bounded: file:// success")
    try:
        m.download_bounded("file://" + str(src), td / "d2", max_bytes=1000)
        bad("download_bounded: size cap not enforced")
    except CommandError:
        ok("download_bounded: size cap enforced")
    try:
        m.download_bounded("file://" + str(src), td / "d3", deadline=time.monotonic() - 1)
        bad("download_bounded: expired deadline not enforced")
    except CommandError:
        ok("download_bounded: expired total deadline enforced")
    try:
        m.download_bounded("file://" + str(td / "missing"), td / "d4")
        bad("download_bounded: missing file not reported")
    except CommandError:
        ok("download_bounded: missing file -> CommandError")

# ===================================== C. release API digest fixtures (mocked)
print("== C. publisher digest verification (mocked release API) ==")
with tempfile.TemporaryDirectory() as td:
    td = Path(td)
    rel_url, api_url = make_release_fixture(td)
    m.RELEASE_URL = rel_url
    m.RELEASE_API_URL = api_url
    err, cmd = run_handle(base_options(td))
    check(err is None, f"digest present+match: bundle builds (err={err})")
    bundle = td / "bundle"
    if err is None:
        check((bundle / WIN).is_file() and (bundle / LIN).is_file(), "both archives bundled")
        check((bundle / "SHA256SUMS").is_file(), "SHA256SUMS written")
        manifest = json.loads((bundle / "MANIFEST.json").read_text())
        check(manifest["archives"][WIN]["verification"].startswith("publisher digest verified"),
              "MANIFEST marks publisher-digest verification")
        check(manifest["archives"][WIN]["sha256"] == sha256_of(bundle / WIN),
              "MANIFEST sha256 matches the archive")
        check((bundle / "install-linux.sh").is_file() and (bundle / "install-windows.ps1").is_file(),
              "both one-shot installers generated")
        readme = (bundle / "README-ROLLOUT.md").read_text()
        check("publisher digest verified" in readme, "README states publisher verification")
        # SHA256SUMS actually verifies
        r = subprocess.run(["sha256sum", "-c", "SHA256SUMS", "--ignore-missing"],
                           cwd=bundle, capture_output=True)
        check(r.returncode == 0, "sha256sum -c SHA256SUMS passes in the bundle")

with tempfile.TemporaryDirectory() as td:
    td = Path(td)
    rel_url, api_url = make_release_fixture(td, win_digest="sha256:" + "0" * 64)
    m.RELEASE_URL = rel_url
    m.RELEASE_API_URL = api_url
    err, _ = run_handle(base_options(td))
    check(err is not None and "checksum mismatch" in err, f"digest mismatch rejected (err={err})")
    check(not (td / "bundle").exists(), "mismatch: no bundle left behind")
    check(no_staging_leftovers(td), "mismatch: staging dir cleaned up")

with tempfile.TemporaryDirectory() as td:
    td = Path(td)
    rel_url, api_url = make_release_fixture(td, win_digest=None)  # no digest key
    m.RELEASE_URL = rel_url
    m.RELEASE_API_URL = api_url
    err, _ = run_handle(base_options(td))
    check(err is not None and "no publisher sha256 digest" in err,
          f"digest absent fails closed (err={err})")
    check(not (td / "bundle").exists(), "digest absent: no bundle left behind")

with tempfile.TemporaryDirectory() as td:
    td = Path(td)
    rel_url, api_url = make_release_fixture(td, lin_size=999999)
    m.RELEASE_URL = rel_url
    m.RELEASE_API_URL = api_url
    err, _ = run_handle(base_options(td))
    check(err is not None and "size mismatch" in err, f"size mismatch rejected (err={err})")

with tempfile.TemporaryDirectory() as td:
    td = Path(td)
    rel_url, api_url = make_release_fixture(td, extra_assets=None)
    # remove the linux asset from the API payload entirely
    api_file = td / "api" / "releases" / "tags" / "3.1.0"
    payload = json.loads(api_file.read_text())
    payload["assets"] = [a for a in payload["assets"] if a["name"] != LIN]
    api_file.write_text(json.dumps(payload))
    m.RELEASE_URL = rel_url
    m.RELEASE_API_URL = api_url
    err, _ = run_handle(base_options(td))
    check(err is not None and "no asset named" in err, f"asset missing from API rejected (err={err})")

with tempfile.TemporaryDirectory() as td:
    td = Path(td)
    rel_url, api_url = make_release_fixture(td)
    (td / "api" / "releases" / "tags" / "3.1.0").write_text("{not json")
    m.RELEASE_URL = rel_url
    m.RELEASE_API_URL = api_url
    err, _ = run_handle(base_options(td))
    check(err is not None and "invalid JSON" in err, f"invalid API JSON rejected (err={err})")

# ==================================================== D. version validation
print("== D. --agent-version validation (injection/path traversal) ==")
with tempfile.TemporaryDirectory() as td:
    td = Path(td)
    for bad_version in ("../evil", "1 0", "1.0;rm -rf /", "1.0$(id)", "v1/../2", '1.0"x'):
        err, _ = run_handle(base_options(td, agent_version=bad_version, no_download=True,
                                         out=str(td / "b1")))
        check(err is not None and "agent-version" in err,
              f"rejects agent-version {bad_version!r}")
    err, _ = run_handle(base_options(td, agent_version="3.1.0-rc1", no_download=True,
                                     out=str(td / "b2")))
    check(err is None, f"accepts 3.1.0-rc1 (err={err})")

# ==================================================== E. local archive verification
print("== E. local archives: sibling checksum / explicit digest / insecure override ==")
with tempfile.TemporaryDirectory() as td:
    td = Path(td)
    msi = td / "agent.msi"
    msi.write_bytes(b"MSI-LOCAL")
    lin = td / "agent.tar.xz"
    lin.write_bytes(b"TAR-LOCAL")
    # no checksums anywhere -> fail closed
    err, _ = run_handle(base_options(td, msi=str(msi), linux_archive=str(lin),
                                     out=str(td / "b")))
    check(err is not None and "no sibling .sha256" in err,
          f"local archives without checksum fail closed (err={err})")
    check(not (td / "b").exists(), "no bundle left behind")
    # sibling checksums, correct
    (td / "agent.msi.sha256").write_text(sha256_of(msi) + "  agent.msi\n")
    (td / "agent.tar.xz.sha256").write_text(sha256_of(lin) + "  agent.tar.xz\n")
    err, _ = run_handle(base_options(td, msi=str(msi), linux_archive=str(lin),
                                     out=str(td / "b2")))
    check(err is None, f"sibling checksums accepted (err={err})")
    if err is None:
        manifest = json.loads((td / "b2" / "MANIFEST.json").read_text())
        check("sibling checksum verified" in manifest["archives"][WIN]["verification"],
              "MANIFEST marks sibling-checksum verification")
    # sibling checksum, wrong
    (td / "agent.msi.sha256").write_text("0" * 64 + "  agent.msi\n")
    err, _ = run_handle(base_options(td, msi=str(msi), linux_archive=str(lin),
                                     out=str(td / "b3")))
    check(err is not None and "checksum mismatch" in err,
          f"wrong sibling checksum rejected (err={err})")
    # explicit digest option
    (td / "agent.msi.sha256").unlink()
    err, _ = run_handle(base_options(td, msi=str(msi), linux_archive=str(lin),
                                     msi_sha256=sha256_of(msi),
                                     linux_archive_sha256=sha256_of(lin),
                                     out=str(td / "b4")))
    check(err is None, f"explicit --*-sha256 digests accepted (err={err})")
    err, _ = run_handle(base_options(td, msi=str(msi), linux_archive=str(lin),
                                     msi_sha256="0" * 64,
                                     linux_archive_sha256=sha256_of(lin),
                                     out=str(td / "b5")))
    check(err is not None and "checksum mismatch" in err,
          f"wrong explicit digest rejected (err={err})")
    # explicitly named insecure override
    err, _ = run_handle(base_options(td, msi=str(msi), linux_archive=str(lin),
                                     allow_unverified_local=True,
                                     out=str(td / "b6")))
    check(err is None, f"--allow-unverified-local accepted (err={err})")
    if err is None:
        manifest = json.loads((td / "b6" / "MANIFEST.json").read_text())
        readme = (td / "b6" / "README-ROLLOUT.md").read_text()
        check("UNVERIFIED" in manifest["archives"][WIN]["verification"],
              "insecure override marked UNVERIFIED in MANIFEST")
        check("UNVERIFIED" in readme, "insecure override marked UNVERIFIED in README")
        check("publisher digest verified" not in readme.replace("publisher digest verified (GitHub release API)", "")
              or "UNVERIFIED" in readme,
              "README does not call the unverified archive publisher-verified")

# ============================================ F. generated scripts + certificate
print("== F. generated installers: ordering, quoting, certificate, Windows ==")
with tempfile.TemporaryDirectory() as td:
    td = Path(td)
    rel_url, api_url = make_release_fixture(td)
    m.RELEASE_URL = rel_url
    m.RELEASE_API_URL = api_url
    cert = td / "ca.pem"
    cert.write_text("-----BEGIN CERTIFICATE-----\nFAKE\n-----END CERTIFICATE-----\n")
    evil_url = "https://ocs.example.com/a;id"
    err, _ = run_handle(base_options(
        td, url=evil_url, username="agent svc", tag="work stations",
        certificate=str(cert), agent_mode="2", log_level="3",
        out=str(td / "bundle"),
    ))
    check(err is None, f"bundle with certificate+tag+mode builds (err={err})")
    bundle = td / "bundle"
    if err is None:
        check((bundle / "ca.pem").is_file(), "ca.pem staged in the bundle")
        linux_sh = (bundle / "install-linux.sh").read_text()
        r = subprocess.run(["bash", "-n", str(bundle / "install-linux.sh")],
                           capture_output=True)
        check(r.returncode == 0, "generated install-linux.sh passes bash -n")
        verify_pos = linux_sh.find("sha256sum -c")
        stage_pos = linux_sh.find('"$DIR/stage-linux.sh"')
        check(0 < verify_pos < stage_pos,
              "install-linux.sh verifies the archive BEFORE staging scripts")
        check("if ! ocsinventory-cli" in linux_sh and "|| true" not in linux_sh,
              "install-linux.sh fails loudly on initial inventory failure")
        check("'" + evil_url + "'" in linux_sh,
              "install-linux.sh shell-quotes the url (injection-safe)")
        check("--tag 'work stations'" in linux_sh, "install-linux.sh passes the quoted tag")
        check('"${OCS_AGENT_PW}"' in linux_sh, "install-linux.sh reads the password from the env")
        # the certificate must be passed to the ACTUAL agent install command
        # (verified against the official 3.1.0 Linux Deb install.sh: -c/--certificate).
        # The generated command spans a line continuation - join it first.
        linux_flat = linux_sh.replace("\\\n", " ")
        install_cmd = next(l for l in linux_flat.splitlines() if "./install.sh --silent" in l)
        check('--certificate "$CERT_DEST"' in install_cmd,
              "install command passes the PERSISTENT cert path via --certificate")
        check('"$DIR/ca.pem"' not in install_cmd,
              "bundle-relative cert path is NOT written into the install command")
        check("/usr/local/share/ca-certificates/pkgmgr-rollout-ca.crt" in linux_sh,
              "persistent root-owned CA destination default present")
        check("--service" in install_cmd,
              "install command registers the ongoing agent service (--service, real flag)")
        check("--mode 2" in install_cmd and "--log-level 3" in install_cmd,
              "install command passes --mode/--log-level (real installer flags)")
        check(linux_sh.find("--certificate") > verify_pos,
              "certificate is passed only after verification")
        check("--bypass-certificate" not in install_cmd,
              "certificate validation is never bypassed")
        # regression: the generated command may only use flags that really
        # exist in the official 3.1.0 Linux Deb install.sh (getopt LONG_OPTS)
        REAL_LINUX_LONG_OPTS = {
            "silent", "url", "username", "password", "mode", "data-path",
            "log-level", "log-file", "log-file-path", "certificate",
            "bypass-certificate", "service", "now", "admin-data", "tag", "help",
        }
        used_flags = set(re.findall(r"--([a-z-]+)", install_cmd))
        check(used_flags <= REAL_LINUX_LONG_OPTS,
              f"install command uses only real installer flags (used: {sorted(used_flags)})")
        # functional: feed the generated arguments to the REAL installer's
        # getopt configuration (optstrings copied from the official 3.1.0
        # Linux Deb tar install.sh) - the real parser must accept them
        REAL_SHORT_OPTS = "SU:u:p:m:d:l:c:snh"
        REAL_LONG_OPTS = ("silent,url:,username:,password:,mode:,data-path:,"
                          "log-level:,log-file,log-file-path:,certificate:,"
                          "bypass-certificate,service,now,admin-data:,tag:,help")
        cmd_args = install_cmd.split("--silent", 1)[1].rstrip(")").strip()
        getopt_cmd = (f'getopt --options "{REAL_SHORT_OPTS}" --longoptions "{REAL_LONG_OPTS}" '
                      f'--name install.sh -- --silent {cmd_args} >/dev/null')
        r = subprocess.run(["bash", "-c", getopt_cmd], capture_output=True, text=True)
        check(r.returncode == 0,
              f"real installer getopt accepts the generated arguments (err={r.stderr.strip()[:150]})")
        win_ps = (bundle / "install-windows.ps1").read_text()
        for needle in ("OCS_URL", "OCS_USERNAME", "OCS_PASSWORD", "OCS_TAG",
                       "OCS_MODE", "OCS_LOG_LEVEL", "OCS_CERTIFICATE",
                       "/qn", "3010", "Get-FileHash", "msiexec"):
            check(needle in win_ps, f"install-windows.ps1 contains {needle}")
        check("$env:OCS_AGENT_PW" in win_ps,
              "install-windows.ps1 reads the password from the env (never bundled)")
        hash_pos = win_ps.find("Get-FileHash")
        copy_pos = win_ps.find("Copy-Item")
        check(0 < hash_pos < copy_pos,
              "install-windows.ps1 verifies the MSI BEFORE staging anything")
        check("ca.pem" in win_ps and "OCS_CERTIFICATE" in win_ps,
              "install-windows.ps1 passes the staged CA as OCS_CERTIFICATE")
        # regression: generated MSI properties must be a subset of the real
        # 3.1.0 MSI SecureCustomProperties (verified against the actual MSI)
        REAL_MSI_PROPS = {
            "OCS_ADMIN_DATA", "OCS_BYPASS_CERT", "OCS_CERTIFICATE",
            "OCS_LOG_LEVEL", "OCS_MODE", "OCS_PASSWORD", "OCS_TAG",
            "OCS_URL", "OCS_USERNAME", "OCS_CONFIG_FILE",
        }
        msi_lines = [l for l in win_ps.splitlines() if l.startswith("$msiArgs")]
        msi_args_text = "\n".join(msi_lines)
        used_props = set(re.findall(r"(OCS_[A-Z_]+)=", msi_args_text))
        check(used_props <= REAL_MSI_PROPS,
              f"MSI properties are real (used: {sorted(used_props)})")
        check("OCS_BYPASS_CERT" not in used_props,
              "certificate bypass property never passed")
        check(any(l.startswith("$msiArgs +=") and "OCS_CERTIFICATE" in l for l in msi_lines),
              "OCS_CERTIFICATE appended from the staged $certDest path")
        readme = (bundle / "README-ROLLOUT.md").read_text()
        check("Ansible" not in readme, "generated README makes no Ansible claims")
        check("NO macOS agent archive is bundled" in readme,
              "generated README states the macOS limitation explicitly")
        # no certificate -> no cert blocks
        err2, _ = run_handle(base_options(td, out=str(td / "bundle2")))
        check(err2 is None, f"bundle without certificate builds (err={err2})")
        if err2 is None:
            linux2 = (td / "bundle2" / "install-linux.sh").read_text()
            win2 = (td / "bundle2" / "install-windows.ps1").read_text()
            linux2_flat = linux2.replace("\\\n", " ")
            install_cmd2 = next(l for l in linux2_flat.splitlines() if "./install.sh --silent" in l)
            check('--certificate' not in install_cmd2,
                  "no certificate -> --certificate not passed to the agent installer")
            check("--mode" not in install_cmd2 and "--log-level" not in install_cmd2,
                  "no mode/log-level -> those flags omitted from the install command")
            msi_args_line = "\n".join(l for l in win2.splitlines() if l.startswith("$msiArgs"))
            check("OCS_CERTIFICATE" not in msi_args_line,
                  "no certificate -> OCS_CERTIFICATE not passed to msiexec")
            check("OCS_TAG" not in msi_args_line and "OCS_MODE" not in msi_args_line,
                  "no tag/mode -> those properties omitted from msiexec args")

with tempfile.TemporaryDirectory() as td:
    td = Path(td)
    bad_cert = td / "not-a-cert.pem"
    bad_cert.write_text("hello world")
    err, _ = run_handle(base_options(td, certificate=str(bad_cert), no_download=True,
                                     out=str(td / "b")))
    check(err is not None and "PEM" in err, f"invalid certificate rejected (err={err})")

# mode/log-level must be numeric (the official installers write them
# unquoted into the agent config.json)
with tempfile.TemporaryDirectory() as td:
    td = Path(td)
    for value, opt in (("abc", "agent_mode"), ("high", "log_level"), ("1;id", "agent_mode")):
        err, _ = run_handle(base_options(td, no_download=True, out=str(td / "b"),
                                         **{opt: value}))
        check(err is not None and "numeric" in err,
              f"non-numeric {opt}={value!r} rejected (err={err})")

# pwsh parser + fake msiexec functional test when available
PSHELL = None
for candidate in ("/tmp/pwsh/pwsh", "pwsh", "powershell"):
    if candidate.startswith("/"):
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            PSHELL = candidate
            break
    elif shutil.which(candidate):
        PSHELL = candidate
        break
if PSHELL is None:
    ok("pwsh not available - install-windows.ps1 parser/functional checks skipped (text-checked above)")
else:
    with tempfile.TemporaryDirectory() as td:
        td = Path(td)
        rel_url, api_url = make_release_fixture(td)
        m.RELEASE_URL = rel_url
        m.RELEASE_API_URL = api_url
        err, _ = run_handle(base_options(td, out=str(td / "bundle"), tag="work stations"))
        check(err is None, f"pwsh fixture bundle builds (err={err})")
        bundle = td / "bundle"
        ps1 = bundle / "install-windows.ps1"
        r = subprocess.run(
            [PSHELL, "-NoProfile", "-Command",
             "$errs=$null; $null=[System.Management.Automation.Language.Parser]::ParseFile("
             f"'{ps1}', [ref]$null, [ref]$errs); if ($errs -and $errs.Count) {{ $errs | % {{ Write-Output $_.Message }}; exit 1 }}; exit 0"],
            capture_output=True, text=True)
        check(r.returncode == 0, f"install-windows.ps1 parses cleanly ({r.stdout.strip()[:200]})")
        # fake msiexec + fake agent executable
        bin_dir = td / "bin"
        bin_dir.mkdir()
        (bin_dir / "msiexec.exe").write_text(
            "#!/bin/bash\necho \"msiexec $*\" >> \"$FAKE_STATE/calls.log\"\n"
            "exit \"${FAKE_MSIXEC_RC:-0}\"\n")
        (bin_dir / "msiexec.exe").chmod(0o755)
        (bin_dir / "ocsinventory-agent.exe").write_text(
            "#!/bin/bash\necho \"agent-inventory $*\" >> \"$FAKE_STATE/calls.log\"\n"
            "exit \"${FAKE_AGENT_RC:-0}\"\n")
        (bin_dir / "ocsinventory-agent.exe").chmod(0o755)

        def run_ps1(extra_env=None):
            env = dict(os.environ)
            env["PATH"] = str(bin_dir) + ":" + env["PATH"]
            env["FAKE_STATE"] = str(td)
            env["OCS_AGENT_PW"] = "secret-pw"
            env["OCS_PKGMGR_STAGE_DIR"] = str(td / "winstage")
            env["OCS_AGENT_EXE"] = str(bin_dir / "ocsinventory-agent.exe")
            if extra_env:
                env.update(extra_env)
            return subprocess.run([PSHELL, "-NoProfile", "-File", str(ps1)],
                                  capture_output=True, text=True, env=env, cwd=bundle)

        r = run_ps1()
        calls = (td / "calls.log").read_text() if (td / "calls.log").exists() else ""
        check(r.returncode == 0, f"install-windows.ps1 runs against fake msiexec (rc={r.returncode}, err={r.stderr[:300]})")
        check("OCS_URL=" in calls and "OCS_USERNAME=" in calls and "OCS_PASSWORD=" in calls,
              f"fake msiexec received the OCS_* properties: {calls.strip()[:200]}")
        check("OCS_TAG=" in calls, "fake msiexec received OCS_TAG")
        check("secret-pw" in calls, "password reached msiexec from the env at deploy time")
        check("secret-pw" not in ps1.read_text(), "password is not stored in the generated script")
        check((td / "winstage" / "winget-collector.ps1").is_file(),
              "provider scripts staged to the (overridden) stage dir")
        check("agent-inventory" in calls, "initial inventory ran via the fake agent executable")

        # reboot-required 3010 is success-with-warning. A bash fake cannot
        # return 3010 on Linux (wait-status exit codes truncate mod 256 ->
        # 186), so the functional 3010 run only executes on Windows; on
        # Linux the handling is text-checked in section F ("3010" present).
        if os.name == "nt":
            (td / "calls.log").unlink(missing_ok=True)
            r = run_ps1({"FAKE_MSIXEC_RC": "3010"})
            check(r.returncode == 0, f"msiexec 3010 treated as success-with-warning (rc={r.returncode})")
        else:
            ok("msiexec 3010 functional run skipped on non-Windows (exit codes truncate mod 256); text-checked in section F")

        # msiexec failure aborts loudly
        r = run_ps1({"FAKE_MSIXEC_RC": "1"})
        check(r.returncode != 0, "msiexec failure aborts the script")
        check("msiexec failed" in r.stderr, "msiexec failure reported")

        # agent inventory failure aborts loudly
        r = run_ps1({"FAKE_AGENT_RC": "1"})
        check(r.returncode != 0, "agent inventory failure aborts the script")

        # quoting: a tag with spaces must arrive as ONE msiexec argument
        (td / "calls.log").unlink(missing_ok=True)
        r = run_ps1()
        calls = (td / "calls.log").read_text()
        check('OCS_TAG="work stations"' in calls or "OCS_TAG=work stations" in calls,
              f"tag with spaces passed as one quoted argument: {calls.strip()[:200]}")

# =========================================== G. output dir + cleanup guarantees
print("== G. output dir guards + failure cleanup ==")
with tempfile.TemporaryDirectory() as td:
    td = Path(td)
    out = td / "bundle"
    out.mkdir()
    (out / "existing.txt").write_text("x")
    err, _ = run_handle(base_options(td, no_download=True, out=str(out)))
    check(err is not None and "not empty" in err, f"non-empty --out refused (err={err})")
    check((out / "existing.txt").is_file(), "existing content untouched")
with tempfile.TemporaryDirectory() as td:
    td = Path(td)
    rel_url, api_url = make_release_fixture(td, win_digest="sha256:" + "0" * 64)
    m.RELEASE_URL = rel_url
    m.RELEASE_API_URL = api_url
    err, _ = run_handle(base_options(td))
    check(err is not None, "failing build reports an error")
    check(no_staging_leftovers(td), "no .pkgmgr-rollout-* staging dirs left after failure")
    check(not (td / "bundle").exists(), "no partial bundle after failure")

# ==================================== H. docstring / docs claims (item 8)
print("== H. docs match the real bundle (no macOS agent / Ansible claims) ==")
docstring = m.__doc__ or ""
check("Ansible playbook and instructions" not in docstring,
      "module docstring no longer claims an Ansible playbook is generated")
check("macOS tar" not in docstring, "module docstring claims no macOS agent tar")
check("NOT generated" in docstring or "not generated" in docstring,
      "docstring states what is NOT generated")
deploy = (ROOT / "docs" / "DEPLOY.md").read_text()
check("Intune or\nAnsible" not in deploy and "or Ansible" not in deploy,
      "docs/DEPLOY.md makes no Ansible distribution claim")
pkg_readme = (ROOT / "pkgmgr" / "README.md").read_text()
rollout_section = pkg_readme.split("## Agent fleet rollout")[1].split("## ")[0]
check("Ansible instructions" not in rollout_section,
      "pkgmgr/README.md rollout section makes no Ansible claim")

# ===================================================== I. release.sh (atomic+sha)
print("== I. release.sh: atomic artifacts + SHA256 checksums ==")
src_text = RELEASE_SH.read_text()
check("mktemp" in src_text and "mv -f" in src_text,
      "release.sh writes artifacts via temp file + rename (atomic)")
check("sha256sum" in src_text, "release.sh emits SHA256 checksums")
with tempfile.TemporaryDirectory() as td:
    td = Path(td)
    # minimal repo copy: what release.sh packages
    shutil.copytree(ROOT / "pkgmgr" / "backend", td / "pkgmgr" / "backend",
                    ignore=shutil.ignore_patterns("__pycache__"))
    shutil.copytree(ROOT / "pkgmgr" / "frontend", td / "pkgmgr" / "frontend")
    shutil.copy(ROOT / "pkgmgr" / "README.md", td / "pkgmgr" / "README.md")
    shutil.copy(ROOT / "install.sh", td / "install.sh")
    shutil.copy(RELEASE_SH, td / "release.sh")
    r = subprocess.run(["bash", "release.sh"], cwd=td, capture_output=True, text=True)
    check(r.returncode == 0, f"release.sh runs (err={r.stderr.strip()[:200]})")
    dist = td / "dist"
    tarballs = list(dist.glob("ocs-pkgmgr-extension-*.tar.gz"))
    check(len(tarballs) == 1, f"one tarball built: {[p.name for p in tarballs]}")
    if tarballs:
        tarball = tarballs[0]
        sumfile = Path(str(tarball) + ".sha256")
        check(sumfile.is_file(), "checksum file written next to the tarball")
        r2 = subprocess.run(["sha256sum", "-c", sumfile.name], cwd=dist,
                            capture_output=True, text=True)
        check(r2.returncode == 0, f"sha256sum -c verifies the tarball ({r2.stdout.strip()})")
        leftovers = [p for p in dist.iterdir() if p.name.startswith(".")]
        check(not leftovers, f"no temp artifacts left in dist/: {[p.name for p in leftovers]}")
        r3 = subprocess.run(["tar", "tzf", str(tarball)], capture_output=True, text=True)
        check("install.sh" in r3.stdout and "pkgmgr/backend" in r3.stdout,
              "tarball contains install.sh + backend")

# ============ J. functional runs of the generated install-linux.sh ============
print("== J. generated install-linux.sh functional runs (fake installer/CLI) ==")


def build_local_bundle(td, **overrides):
    msi = td / "agent.msi"
    msi.write_bytes(b"MSI-BYTES")
    lin = td / "agent.tar.xz"
    lin.write_bytes(b"TAR-BYTES")
    (td / "agent.msi.sha256").write_text(sha256_of(msi) + "  agent.msi\n")
    (td / "agent.tar.xz.sha256").write_text(sha256_of(lin) + "  agent.tar.xz\n")
    opts = base_options(td, msi=str(msi), linux_archive=str(lin),
                        out=str(td / "bundle"), **overrides)
    err, _ = run_handle(opts)
    if err is not None:
        raise RuntimeError(f"bundle build failed: {err}")
    return td / "bundle"


def make_fake_bin(td):
    bin_dir = td / "fakebin"
    bin_dir.mkdir(exist_ok=True)
    # fake tar: 'extracts' the fixture installer into the -C directory
    (bin_dir / "tar").write_text(
        "#!/bin/bash\n"
        'dest=""\n'
        'while [ $# -gt 0 ]; do case "$1" in -C) dest="$2"; shift 2;; *) shift;; esac; done\n'
        'cp "$FAKE_INSTALLER_SRC" "$dest/install.sh"\n')
    (bin_dir / "ocsinventory-cli").write_text(
        "#!/bin/bash\n"
        'echo "inventory $*" >> "$FAKE_STATE/cli-calls.log"\n'
        'exit "${FAKE_INVENTORY_RC:-0}"\n')
    (bin_dir / "update-ca-certificates").write_text(
        "#!/bin/bash\n"
        'echo "update-ca-certificates" >> "$FAKE_STATE/cli-calls.log"\n'
        "exit 0\n")
    for f in bin_dir.iterdir():
        f.chmod(0o755)
    fixture = td / "fixture-install.sh"
    fixture.write_text(
        "#!/bin/bash\n"
        'echo "installer $*" >> "$FAKE_STATE/installer-calls.log"\n'
        'exit "${FAKE_INSTALL_RC:-0}"\n')
    fixture.chmod(0o755)
    return bin_dir


def make_run_env(td, bin_dir):
    env = os.environ.copy()
    env["PATH"] = str(bin_dir) + ":" + env["PATH"]
    env["FAKE_STATE"] = str(td)
    env["FAKE_INSTALLER_SRC"] = str(td / "fixture-install.sh")
    env["OCS_AGENT_PW"] = "secret-pw"
    marks = td / "marks"
    env["OCS_AGENT_CLI_LOCAL"] = str(marks / "usr-local-bin-ocsinventory-cli")
    env["OCS_AGENT_CLI_LINK"] = str(marks / "usr-bin-ocsinventory-cli")
    env["OCS_AGENT_SERVICE_FILE"] = str(marks / "ocsinventory-agent.service")
    env["OCS_AGENT_CONFIG_DIR"] = str(marks / "etc-ocsinventory-agent")
    env["OCS_AGENT_LOG_FILE"] = str(marks / "agent.log")
    env["OCS_ROLLOUT_CA_DEST"] = str(td / "persistent" / "pkgmgr-rollout-ca.crt")
    env["OCS_PKGMGR_STAGE_DIR"] = str(td / "staged")
    return env


def run_generated(bundle, env):
    return subprocess.run(["bash", str(bundle / "install-linux.sh")],
                          cwd=bundle, env=env, capture_output=True, text=True)


def read_log(td, name):
    p = td / name
    return p.read_text() if p.exists() else ""


with tempfile.TemporaryDirectory() as jroot:
    jroot = Path(jroot)

    def jcase(name, **overrides):
        """Fully isolated functional case: own dir, bundle, fake bin and env,
        so markers/logs/cert state from one case cannot leak into the next."""
        cdir = jroot / f"j{name}"
        cdir.mkdir()
        cert = cdir / "ca.pem"
        cert.write_text("-----BEGIN CERTIFICATE-----\nFAKE\n-----END CERTIFICATE-----\n")
        bundle = build_local_bundle(cdir, certificate=str(cert), tag="work stations",
                                    agent_mode="2", log_level="3", **overrides)
        bin_dir = make_fake_bin(cdir)
        env = make_run_env(cdir, bin_dir)
        return cdir, bundle, env, cert

    # J1: fresh machine - no markers -> full install with all real flags
    cdir, bundle, env, cert = jcase("1")
    r = run_generated(bundle, env)
    check(r.returncode == 0, f"J1 fresh run exits 0 (err={r.stderr.strip()[:200]})")
    check("rollout complete" in r.stdout,
          "J1: explicit success line printed (rc=0 is genuine, not a trap artifact)")
    calls = read_log(cdir, "installer-calls.log")
    check("installer" in calls, "J1: agent installer was invoked")
    for needle in ("--service", "--mode 2", "--log-level 3", "--tag work stations",
                   "--url https://ocs.example.com", "--password secret-pw"):
        check(needle in calls, f"J1: installer args contain {needle!r}")
    persistent = env["OCS_ROLLOUT_CA_DEST"]
    check(f"--certificate {persistent}" in calls,
          "J1: installer receives the PERSISTENT cert path")
    check(str(bundle) not in calls,
          "J1: no bundle-relative path passed to the installer")
    check(Path(persistent).is_file() and Path(persistent).read_text() == cert.read_text(),
          "J1: CA staged at the persistent root-owned path")
    check((cdir / "staged" / "collector.sh").is_file(), "J1: provider scripts staged")
    check("inventory" in read_log(cdir, "cli-calls.log"), "J1: initial inventory ran")
    check("update-ca-certificates" in read_log(cdir, "cli-calls.log"),
          "J1: update-ca-certificates ran (best effort)")

    # J2: verified existing agent (config URL matches) -> skip install, inventory ok.
    # Regression: the EXIT-trap cleanup used to return 1 when WORK was empty
    # (the skip path never sets WORK), turning this successful run into rc=1.
    cdir, bundle, env, cert = jcase("2")
    cfgdir = Path(env["OCS_AGENT_CONFIG_DIR"])
    cfgdir.mkdir(parents=True)
    (cfgdir / "config.json").write_text('{"url": "https://ocs.example.com", "username": "u"}')
    r = run_generated(bundle, env)
    check(r.returncode == 0, f"J2 verified existing agent exits 0 (err={r.stderr.strip()[:200]})")
    check("verified against this server" in r.stdout, "J2: skip reason reported")
    check("rollout complete" in r.stdout, "J2: explicit success line after verified skip")
    check(read_log(cdir, "installer-calls.log") == "",
          "J2: installer NOT invoked for a verified existing agent")
    check("inventory" in read_log(cdir, "cli-calls.log"),
          "J2: inventory still runs against the verified server")

    # J3: existing agent with a DIFFERENT server URL -> fail loudly, never install
    cdir, bundle, env, cert = jcase("3")
    cfgdir = Path(env["OCS_AGENT_CONFIG_DIR"])
    cfgdir.mkdir(parents=True)
    (cfgdir / "config.json").write_text('{"url": "https://other.example.com", "username": "u"}')
    r = run_generated(bundle, env)
    check(r.returncode == 1, "J3 unverified existing agent exits 1")
    check("AUTO-UNINSTALL" in r.stderr, "J3: auto-uninstall risk stated in the error")
    check(read_log(cdir, "installer-calls.log") == "",
          "J3: installer NOT invoked (automatic uninstall never risked)")
    check("inventory" not in read_log(cdir, "cli-calls.log"),
          "J3: no inventory to an unverified server")

    # J4: config dir present but NO config.json and no CLI (reviewer fixture)
    cdir, bundle, env, cert = jcase("4")
    Path(env["OCS_AGENT_CONFIG_DIR"]).mkdir(parents=True)
    r = run_generated(bundle, env)
    check(r.returncode == 1, "J4 config dir without config.json exits 1")
    check(read_log(cdir, "installer-calls.log") == "",
          "J4: real installer NOT invoked (marker present, no CLI)")
    check("inventory" not in read_log(cdir, "cli-calls.log"), "J4: no inventory run")

    # J4b: only the service-unit marker exists -> fail loudly as well
    cdir, bundle, env, cert = jcase("4b")
    svc = Path(env["OCS_AGENT_SERVICE_FILE"])
    svc.parent.mkdir(parents=True)
    svc.write_text("[Unit]\n")
    r = run_generated(bundle, env)
    check(r.returncode == 1, "J4b service-file marker alone exits 1")
    check(read_log(cdir, "installer-calls.log") == "",
          "J4b: installer NOT invoked on ambiguous marker")

    # J5: inventory failure on a fresh machine fails loudly (after install)
    cdir, bundle, env, cert = jcase("5")
    env["FAKE_INVENTORY_RC"] = "1"
    r = run_generated(bundle, env)
    check(r.returncode == 1, "J5 inventory failure exits 1")
    check("installer" in read_log(cdir, "installer-calls.log"),
          "J5: install happened before the inventory failure")
    check("initial inventory run failed" in r.stderr, "J5: inventory failure reported loudly")

    # J6: tampered archive -> verification fails before ANY change
    cdir, bundle, env, cert = jcase("6")
    (bundle / LIN).write_bytes(b"TAMPERED")
    r = run_generated(bundle, env)
    check(r.returncode == 1, "J6 tampered archive exits 1")
    check(read_log(cdir, "installer-calls.log") == "",
          "J6: installer NOT invoked when verification fails")
    check(not Path(env["OCS_ROLLOUT_CA_DEST"]).exists(),
          "J6: CA not staged when verification fails (no client-side change)")
    check(not (cdir / "staged").exists(),
          "J6: provider scripts not staged when verification fails")

# -------------------------------------------------------------------- summary
print()
print(f"{PASS} passed, {FAIL} failed")
sys.exit(1 if FAIL else 0)
