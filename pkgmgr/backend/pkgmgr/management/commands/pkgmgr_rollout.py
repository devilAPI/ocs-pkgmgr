"""Generate a fleet rollout bundle for the pkgmgr extension.

Bundle contents (what is actually generated - no more, no less):
- Windows agent MSI + generated `install-windows.ps1` (silent msiexec with
  the official OCS_* properties, /qn, reboot-3010 handling, SHA256
  verification before any change, provider-script staging, initial
  inventory check)
- Linux agent deb tar.xz + generated `install-linux.sh` (SHA256
  verification BEFORE any client-side change, existing-agent guard that
  never risks the official installer's automatic uninstall, provider-script
  staging, silent agent install WITH `--service`, initial inventory check
  that fails loudly)
- all provider scripts under `stage/` (win: winget + choco + brew, linux:
  apt/apk/pacman/flatpak/snap/nix/dnf/pkg/brew, macos: brew)
- `stage-linux.sh`, `SHA256SUMS`, `MANIFEST.json`, `README-ROLLOUT.md`
- optional `ca.pem` (--certificate) staged to a persistent root-owned path
  and passed to the agent installer (--certificate on Linux, OCS_CERTIFICATE
  on Windows); certificate validation is never bypassed

NOT generated (documented as such): a macOS agent archive and an Ansible
playbook. The macOS brew provider scripts are staged as untested-on-real-
hardware only. FreeBSD/macOS agents have never been live-tested.

    python manage.py pkgmgr_rollout --url https://ocs.example.com \
        --username agent-svc [--password-env OCS_AGENT_PW] [--tag TAG] \
        [--agent-version 3.1.0] [--out DIR] [--certificate ca.pem] \
        [--msi /path/agent.msi [--msi-sha256 HEX]] \
        [--linux-archive /path/agent.tar.xz [--linux-archive-sha256 HEX]] \
        [--allow-unverified-local] [--no-download]

The agent password is never written into the bundle: it is read from an
environment variable at deployment time (default OCS_AGENT_PW).

Security properties:
- Downloads are BOUNDED: per-operation timeout, hard size cap, chunked
  streaming, and a TOTAL elapsed deadline across the whole download phase
  (a slow trickle cannot run indefinitely). urllib.request.urlretrieve is
  not used.
- Every downloaded archive is verified against the PUBLISHER digest from
  the official GitHub release-tag API (asset "digest": "sha256:<hex>",
  plus "size" when published) - bounded JSON. Fail closed when the digest
  is absent. (Sidecar .sha256 files are NOT published for these releases.)
- Local archives (--msi / --linux-archive) must be verified against a
  sibling .sha256 or an explicit --*-sha256 digest; the explicitly named
  insecure override --allow-unverified-local is never reported as
  "verified" (README/MANIFEST distinguish publisher-verified from merely
  hashed).
- --agent-version is validated against a conservative release-tag pattern
  before it is used in URLs, filenames or generated scripts.
- All values interpolated into generated scripts are quoted
  (shlex.quote for bash, validated + quoted for PowerShell).
- The bundle is built in a staging directory and moved into place
  atomically; any failure removes the staging directory.
"""

import hashlib
import json
import logging
import os
import re
import shlex
import shutil
import tempfile
import time
import urllib.request
from pathlib import Path

from django.core.management.base import BaseCommand, CommandError

from extensions.pkgmgr.ingestion import SECTION_NAMES as PKGMGR_SECTIONS

logger = logging.getLogger("extensions.pkgmgr")

DEFAULT_AGENT_VERSION = "3.1.0"
RELEASE_REPO = "OCSInventory-NG/OCSInventory-Agent-Rework"
RELEASE_URL = (
    f"https://github.com/{RELEASE_REPO}/releases/download/{{version}}/{{asset}}"
)
# Publisher digests come from the release-tag API: each asset carries
# "digest": "sha256:<64hex>" and "size". (The releases do NOT publish
# sidecar .sha256 files - requiring them made the default rollout
# impossible.)
RELEASE_API_URL = (
    f"https://api.github.com/repos/{RELEASE_REPO}/releases/tags/{{version}}"
)
ASSETS = {
    "win": "OCSInventory-Agent-Setup-Windows-{version}.msi",
    "linux": "OCSInventory-Agent-Setup-Linux-Deb-{version}.tar.xz",
}

DOWNLOAD_TIMEOUT_SECONDS = 60
MAX_DOWNLOAD_BYTES = 2 * 1024 * 1024 * 1024  # 2 GiB hard bound per asset
MAX_API_BYTES = 4 * 1024 * 1024              # bounded release-API JSON
DOWNLOAD_CHUNK_BYTES = 1024 * 1024
DEFAULT_TOTAL_DEADLINE_SECONDS = 30 * 60     # whole download phase
USER_AGENT = "ocs-pkgmgr-rollout"

# conservative release tag: digits/dots with optional -rc/-beta suffixes;
# no path separators, whitespace or shell metacharacters
VERSION_RE = re.compile(r"^[0-9]+(\.[0-9]+)*([.-][A-Za-z0-9]+)*$")
ENV_NAME_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
SHA256_RE = re.compile(r"^[0-9a-fA-F]{64}$")
# characters that are unsafe inside generated PowerShell strings/args or
# bash double-quoted strings (the raw server URL is embedded for the
# existing-agent verification comparison)
PS_FORBIDDEN_RE = re.compile(r"[\"'`$\\]")
# the official installers write mode/log-level UNQUOTED into the agent
# config.json ("mode": $INVENTORY_MODE, "log_level": $LOG_LEVEL), so only
# numeric values are safe on both OSes
NUMERIC_RE = re.compile(r"^[0-9]+$")

README_TEMPLATE = """# PkgMgr extension - agent fleet rollout bundle

Generated by `python manage.py pkgmgr_rollout` (pkgmgr extension {version}).

Server: {url}
Agent:   OCS Inventory Agent {agent_version}

## Contents

| File / dir | Purpose |
|---|---|
{asset_rows}| `SHA256SUMS` | SHA256 of every archive in this bundle (bundle integrity) |
| `MANIFEST.json` | Per-archive sha256, size and VERIFICATION STATUS |
| `stage/` | Provider scripts: `win/` (winget, choco, brew over WSL2), `linux/` (apt, apk, pacman/yay, flatpak, snap, nix, dnf, pkg, brew), `macos/` (brew - not verified on real hardware) |
| `stage-linux.sh` | Stages the Linux collector + runner into `/usr/local/lib/ocs-pkgmgr/` |
| `install-linux.sh` | One-shot Linux install (only when a Linux archive is bundled) |
{windows_row}| `README-ROLLOUT.md` | This file |

## Verification status of the archives

{verification_notes}
Every archive was checked at generation time; `MANIFEST.json` records the
exact status per archive. `install-linux.sh` / `install-windows.ps1`
re-verify against SHA256SUMS before changing anything on the target.

```bash
sha256sum -c SHA256SUMS --ignore-missing
```

## Linux (Debian family)

```bash
{password_env}=... ./install-linux.sh   # idempotent, run as root
```

The script verifies the archive against SHA256SUMS FIRST, then stages the
provider scripts, then installs the agent silently
(`--url {url} --username {username} --password "${password_env}"{tag_doc}`),
then runs one inventory - a failed inventory aborts with a non-zero exit.
{cert_note_linux}
## Windows

Run elevated:

```powershell
$env:{password_env} = '...'; .\\install-windows.ps1
```

The script verifies the MSI against SHA256SUMS FIRST, stages the provider
scripts into `C:\\ProgramData\\OCSInventory\\pkgmgr\\`, then runs
`msiexec /i <msi> /qn /norestart` with the official properties
`OCS_URL`, `OCS_USERNAME`, `OCS_PASSWORD` (read from the environment at
deployment time, never bundled){tag_doc_ps}{mode_doc}. Exit code 3010
(reboot required) is treated as success-with-warning. An initial inventory
run follows and fails loudly.
{cert_note_win}
## macOS (brew provider - not verified on real hardware)

Only the provider scripts are staged (`stage/macos/*.sh` into
`/usr/local/lib/ocs-pkgmgr/`). NO macOS agent archive is bundled and the
macOS agent has never been live-tested - install the agent manually from
the official release; the brew provider is covered by fixture tests only.

## Security notes

- The agent password transits the install command line briefly (standard
  for MSI/deb silent installs); use a dedicated low-privilege API user.
- The bundle itself contains no secrets; the password is read from the
  `{password_env}` environment variable at deployment time.
- Certificate validation is never bypassed; when `--certificate` was used,
  the CA PEM is staged before the agent installation on both OSes.
"""

STAGE_LINUX_TEMPLATE = """#!/bin/bash
# Stage the pkgmgr collector + runner where the template section expects them
set -eu
DEST="${OCS_PKGMGR_STAGE_DIR:-/usr/local/lib/ocs-pkgmgr}"
mkdir -p "$DEST"
cp "$(dirname "$0")/stage/linux/collector.sh" "$DEST/collector.sh"
cp "$(dirname "$0")/stage/linux/runner.sh" "$DEST/runner.sh"
chmod 0755 "$DEST/collector.sh" "$DEST/runner.sh"
echo "pkgmgr collector staged in $DEST"
"""

INSTALL_LINUX_TEMPLATE = """#!/bin/bash
# PkgMgr extension - one-shot Linux rollout (idempotent, run as root)
# Generated by pkgmgr_rollout. NOTHING is changed on this machine before
# the agent archive passes SHA256 verification.
set -eu
if [ -z "${{{password_env}:-}}" ]; then
    echo "ERROR: environment variable {password_env} is not set" >&2
    exit 1
fi
DIR="$(cd "$(dirname "$0")" && pwd)"
WORK=""
# cleanup MUST always return 0: bash lets an EXIT trap's return status
# override the script's exit status when the script ends at EOF, so a
# failing last test in the trap would turn a successful run into rc=1.
cleanup() {{
    if [ -n "$WORK" ]; then
        rm -rf "$WORK"
    fi
    return 0
}}
trap cleanup EXIT

ARCHIVE="$DIR/OCSInventory-Agent-Setup-Linux-Deb-{agent_version}.tar.xz"
# persistent root-owned destination for the bundled CA (env-overridable for
# fixture tests); the agent config references this path long-term
CERT_DEST="${{OCS_ROLLOUT_CA_DEST:-/usr/local/share/ca-certificates/pkgmgr-rollout-ca.crt}}"

# 1. VERIFY the agent archive FIRST - before any client-side change
if [ -f "$DIR/SHA256SUMS" ]; then
    if ! (cd "$DIR" && sha256sum -c --ignore-missing SHA256SUMS); then
        echo "ERROR: archive checksum verification failed - aborting before any change" >&2
        exit 1
    fi
else
    echo "ERROR: SHA256SUMS missing - refusing to install an unverified archive" >&2
    exit 1
fi

{cert_block}
# 2. stage the pkgmgr provider scripts
"$DIR/stage-linux.sh"

# 3. install the agent silently - but NEVER risk the official installer's
#    AUTOMATIC UNINSTALL of an existing agent. The official 3.1.0
#    install.sh auto-uninstalls when ANY of these markers exists
#    (check_installed_agent, after check_silent_parameters set the log
#    path default): the agent binary, the service unit, the config dir,
#    the configured log file. Paths are env-overridable for fixture tests.
AGENT_CLI_LOCAL="${{OCS_AGENT_CLI_LOCAL:-/usr/local/bin/ocsinventory-cli}}"
AGENT_CLI_LINK="${{OCS_AGENT_CLI_LINK:-/usr/bin/ocsinventory-cli}}"
AGENT_SERVICE_FILE="${{OCS_AGENT_SERVICE_FILE:-/etc/systemd/system/ocsinventory-agent.service}}"
AGENT_CONFIG_DIR="${{OCS_AGENT_CONFIG_DIR:-/etc/ocsinventory-agent}}"
AGENT_LOG_FILE="${{OCS_AGENT_LOG_FILE:-/var/log/ocsinventory-agent/ocsinventory-agent.log}}"

existing_marker=""
for marker in "$AGENT_CLI_LOCAL" "$AGENT_CLI_LINK" "$AGENT_SERVICE_FILE" "$AGENT_CONFIG_DIR" "$AGENT_LOG_FILE"; do
    if [ -e "$marker" ]; then existing_marker="$marker"; break; fi
done

if [ -n "$existing_marker" ]; then
    # Existing installation detected. The official silent installer would
    # AUTO-UNINSTALL it - skip ONLY when its config positively verifies
    # against THIS server; otherwise fail loudly and change nothing.
    existing_url=""
    if [ -r "$AGENT_CONFIG_DIR/config.json" ]; then
        existing_url=$(grep -o '"url"[[:space:]]*:[[:space:]]*"[^"]*"' "$AGENT_CONFIG_DIR/config.json" 2>/dev/null | head -1 | cut -d'"' -f4)
    fi
    if [ -n "$existing_url" ] && [ "$existing_url" = "{url_raw}" ]; then
        echo "agent already installed and verified against this server ($existing_url) - skipping install"
    else
        echo "ERROR: existing OCS agent installation detected (marker: $existing_marker) but its server URL is NOT verified as {url_raw} (found: '${{existing_url:-unreadable/missing}}')." >&2
        echo "       The official silent installer would AUTO-UNINSTALL it - refusing to invoke it." >&2
        echo "       Verify or remove the existing installation manually, then re-run." >&2
        exit 1
    fi
else
    # Flags verified against the official 3.1.0 Linux Deb install.sh:
    # --silent --url --username --password --tag --certificate --mode
    # --log-level --service (registers the ongoing systemd service)
    WORK=$(mktemp -d)
    tar xf "$ARCHIVE" -C "$WORK"
    installer=$(find "$WORK" -name install.sh | head -1)
    chmod +x "$installer"
    (cd "$(dirname "$installer")" && SILENT=true ./install.sh --silent \\
        --url {url} --username {username} --password "${{{password_env}}}"{tag_flag}{cert_flag}{mode_flag}{log_flag} --service)
fi

# 4. run one inventory now so the machine appears immediately - a failure
#    is NOT silently ignored: the rollout is incomplete without it
if ! ocsinventory-cli; then
    echo "ERROR: initial inventory run failed - the machine may not appear in the console; re-run ocsinventory-cli manually" >&2
    exit 1
fi

# 5. explicit success - only reachable after archive verification, staging,
#    install (or verified skip) and a successful inventory run
echo "OK: OCS agent rollout complete (archive verified, collector staged, inventory submitted)"
exit 0
"""

INSTALL_LINUX_CERT_BLOCK = """# 1b. stage the bundled CA certificate to a PERSISTENT root-owned path -
#     the agent config references it long-term, so a bundle-relative path
#     would dangle when the bundle is removed - and pass THAT path via
#     --certificate. Validation is never bypassed (--bypass-certificate
#     is never passed).
if [ -f "$DIR/ca.pem" ]; then
    mkdir -p "$(dirname "$CERT_DEST")"
    cp "$DIR/ca.pem" "$CERT_DEST"
    chmod 0644 "$CERT_DEST"
    if command -v update-ca-certificates >/dev/null 2>&1; then
        update-ca-certificates || echo "warning: update-ca-certificates failed (the CA is still passed via --certificate)" >&2
    fi
fi

"""

INSTALL_WINDOWS_TEMPLATE = """<#
.SYNOPSIS
  PkgMgr extension - one-shot Windows agent rollout (run elevated).

.DESCRIPTION
  Generated by pkgmgr_rollout. NOTHING is changed on this machine before
  the MSI passes SHA256 verification against the bundle's SHA256SUMS.
  The agent password is read from the environment at deployment time and
  is never stored in the bundle. Certificate validation is never
  bypassed; when ca.pem is bundled it is staged and passed as
  OCS_CERTIFICATE.
#>
$ErrorActionPreference = 'Stop'
$DIR = Split-Path -Parent $MyInvocation.MyCommand.Path
# staging path / agent executable are env-overridable (fixture tests on
# non-Windows hosts); the defaults are the official Windows locations
$stage = if ($env:OCS_PKGMGR_STAGE_DIR) {{ $env:OCS_PKGMGR_STAGE_DIR }} else {{ 'C:\\ProgramData\\OCSInventory\\pkgmgr' }}
$agentExe = if ($env:OCS_AGENT_EXE) {{ $env:OCS_AGENT_EXE }} else {{ 'C:\\Program Files\\OCS Inventory Agent\\ocsinventory-agent.exe' }}

if (-not $env:{password_env}) {{ throw "environment variable {password_env} is not set" }}

# 1. VERIFY the MSI against the bundle SHA256SUMS before any change
$msi = Join-Path $DIR '{msi_name}'
$sums = Join-Path $DIR 'SHA256SUMS'
if (-not (Test-Path -LiteralPath $sums)) {{ throw "SHA256SUMS missing - refusing to install an unverified MSI" }}
$leaf = Split-Path -Leaf $msi
$line = Get-Content -LiteralPath $sums | Where-Object {{ $_ -match [regex]::Escape($leaf) }} | Select-Object -First 1
if (-not $line) {{ throw "no SHA256SUMS entry for $leaf" }}
$expected = (($line -split '\\s+')[0]).ToLower()
$actual = (Get-FileHash -Algorithm SHA256 -LiteralPath $msi).Hash.ToLower()
if ($actual -ne $expected) {{ throw "MSI checksum mismatch - aborting before any change" }}

# 2. stage the provider scripts
New-Item -ItemType Directory -Force -Path $stage | Out-Null
Copy-Item -Path (Join-Path $DIR 'stage/win/*') -Destination $stage -Force

{cert_block_ps}
# 3. install the agent silently with the official OCS_* MSI properties
$msiArgs = @({msi_args}){cert_arg_ps}
$proc = Start-Process -FilePath msiexec.exe -ArgumentList $msiArgs -Wait -PassThru
if ($proc.ExitCode -eq 3010) {{
    Write-Warning "msiexec returned 3010 (reboot required) - install succeeded, reboot pending"
}} elseif ($proc.ExitCode -ne 0) {{
    throw "msiexec failed with exit code $($proc.ExitCode)"
}}

# 4. initial inventory - a failure is NOT silently ignored
if (Test-Path -LiteralPath $agentExe) {{
    $inv = Start-Process -FilePath $agentExe -Wait -PassThru -NoNewWindow
    if ($inv.ExitCode -ne 0) {{ throw "initial inventory run failed (exit $($inv.ExitCode))" }}
}} else {{
    Write-Warning "agent executable not found yet (reboot pending?) - run it manually after reboot"
}}
"""

INSTALL_WINDOWS_CERT_BLOCK = """# 2b. stage the bundled CA certificate to a persistent path and pass it as
#     OCS_CERTIFICATE (validation is never bypassed)
$certDest = Join-Path $stage 'ca.pem'
if (Test-Path -LiteralPath (Join-Path $DIR 'ca.pem')) {{
    Copy-Item -LiteralPath (Join-Path $DIR 'ca.pem') -Destination $certDest -Force
}}

"""

INSTALL_WINDOWS_CERT_ARG = '\n$msiArgs += "OCS_CERTIFICATE=`"$certDest`"""'


def sha256_file(path, chunk=DOWNLOAD_CHUNK_BYTES):
    """Return the sha256 hex digest of a file (streamed)."""
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        while True:
            block = fh.read(chunk)
            if not block:
                break
            h.update(block)
    return h.hexdigest()


def _check_deadline(deadline, what):
    if deadline is not None and time.monotonic() > deadline:
        raise CommandError(f"{what} exceeded the total download deadline - aborted")


def download_bounded(url, dest, timeout=DOWNLOAD_TIMEOUT_SECONDS,
                     max_bytes=MAX_DOWNLOAD_BYTES, deadline=None):
    """Stream ``url`` to ``dest``: per-operation timeout, hard size cap and
    an absolute total deadline (a slow trickle cannot run indefinitely).

    Replaces urllib.request.urlretrieve (no timeout, no size bound).
    Raises CommandError on any failure.
    """
    _check_deadline(deadline, f"download of {url}")
    try:
        req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
        with urllib.request.urlopen(req, timeout=timeout) as resp, \
                open(dest, "wb") as out:
            total = 0
            while True:
                block = resp.read(DOWNLOAD_CHUNK_BYTES)
                if not block:
                    break
                total += len(block)
                if total > max_bytes:
                    raise CommandError(
                        f"download of {url} exceeds the {max_bytes}-byte "
                        "bound - aborted"
                    )
                _check_deadline(deadline, f"download of {url}")
                out.write(block)
    except CommandError:
        raise
    except Exception as exc:
        raise CommandError(f"could not download {url}: {exc}")
    return total


def fetch_json_bounded(url, max_bytes=MAX_API_BYTES,
                       timeout=DOWNLOAD_TIMEOUT_SECONDS, deadline=None):
    """Fetch a JSON document with a hard size bound and total deadline."""
    _check_deadline(deadline, f"fetch of {url}")
    try:
        req = urllib.request.Request(
            url,
            headers={"User-Agent": USER_AGENT,
                     "Accept": "application/vnd.github+json"},
        )
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            data = resp.read(max_bytes + 1)
    except Exception as exc:
        raise CommandError(f"could not fetch {url}: {exc}")
    if len(data) > max_bytes:
        raise CommandError(f"{url} exceeds the {max_bytes}-byte bound")
    try:
        return json.loads(data.decode("utf-8"))
    except Exception as exc:
        raise CommandError(f"{url} returned invalid JSON: {exc}")


def fetch_release_assets(version, deadline=None):
    """Return {asset_name: {"digest": str, "size": int|None}} from the
    official release-tag API (publisher digests)."""
    url = RELEASE_API_URL.format(version=version)
    payload = fetch_json_bounded(url, deadline=deadline)
    if not isinstance(payload, dict):
        raise CommandError(f"release API for {version} returned no object")
    assets = {}
    for asset in payload.get("assets") or []:
        if not isinstance(asset, dict):
            continue
        name = asset.get("name")
        if name:
            assets[name] = {
                "digest": asset.get("digest") or "",
                "size": asset.get("size"),
            }
    return assets


def parse_checksum(text, asset_name):
    """Extract the expected sha256 for ``asset_name`` from checksum text.

    Accepts ``<hex>  <name>``, ``<hex> *<name>`` and bare ``<hex>`` lines.
    Returns None when the asset is not listed.
    """
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        if not parts or not SHA256_RE.match(parts[0]):
            continue
        if len(parts) == 1:
            return parts[0].lower()
        if parts[-1].lstrip("*") == asset_name:
            return parts[0].lower()
    return None


def parse_publisher_digest(digest):
    """Parse a GitHub asset digest ('sha256:<64hex>') -> hex or None."""
    if not isinstance(digest, str):
        return None
    if digest.startswith("sha256:"):
        hexdig = digest[len("sha256:"):]
        if SHA256_RE.match(hexdig):
            return hexdig.lower()
    return None


def validate_ps_value(value, what):
    """Reject values that are unsafe inside generated PowerShell."""
    if PS_FORBIDDEN_RE.search(value) or any(ord(c) < 32 for c in value):
        raise CommandError(
            f"{what} contains characters that are unsafe in generated "
            f"PowerShell scripts: {value!r}"
        )


class Command(BaseCommand):
    help = (
        "Generate a fleet rollout bundle (verified agents + provider "
        "scripts + one-shot installers) for the pkgmgr extension."
    )

    def add_arguments(self, parser):
        parser.add_argument("--url", required=True, help="OCS server URL")
        parser.add_argument("--username", required=True, help="API user the agents authenticate with")
        parser.add_argument("--password-env", default="OCS_AGENT_PW",
                            help="name of the env var holding the agent password at deploy time")
        parser.add_argument("--tag", default="", help="Administrative TAG for the machines")
        parser.add_argument("--agent-version", default=DEFAULT_AGENT_VERSION)
        parser.add_argument("--out", default="", help="Output directory (default: pkgmgr-rollout/ next to the extension)")
        parser.add_argument("--msi", default="", help="Use a locally provided Windows MSI instead of downloading")
        parser.add_argument("--msi-sha256", default="", help="Expected sha256 of the local MSI (publisher digest)")
        parser.add_argument("--linux-archive", default="", help="Use a locally provided Linux agent tar.xz instead of downloading")
        parser.add_argument("--linux-archive-sha256", default="", help="Expected sha256 of the local Linux archive (publisher digest)")
        parser.add_argument("--allow-unverified-local", action="store_true",
                            help="INSECURE: accept local archives without any checksum "
                                 "(they are marked UNVERIFIED, never 'verified')")
        parser.add_argument("--certificate", default="",
                            help="CA PEM staged to a persistent root-owned path and passed to the "
                                 "agent installer (--certificate <path> on Linux, OCS_CERTIFICATE "
                                 "on Windows); validation is never bypassed")
        parser.add_argument("--agent-mode", default="",
                            help="Optional OCS_MODE MSI property value (Windows)")
        parser.add_argument("--log-level", default="",
                            help="Optional OCS_LOG_LEVEL MSI property value (Windows)")
        parser.add_argument("--download-deadline", type=int,
                            default=DEFAULT_TOTAL_DEADLINE_SECONDS,
                            help="Total elapsed seconds allowed for the whole download phase")
        parser.add_argument("--no-download", action="store_true", help="Skip agent downloads, bundle scripts only")

    # ------------------------------------------------------------ helpers
    def _stage_local_archive(self, local_path, asset_name, expected_opt,
                             allow_unverified, tmp, archives, checksums,
                             verification, sizes):
        """Copy a local archive into the download temp dir and verify it.

        Verification requires a sibling ``<file>.sha256`` or an explicit
        expected digest option; the explicitly named insecure override
        --allow-unverified-local is accepted but marked UNVERIFIED.
        """
        local = Path(local_path)
        if not local.is_file():
            raise CommandError(f"local archive not found: {local}")
        expected = None
        status = None
        if expected_opt:
            if not SHA256_RE.match(expected_opt):
                raise CommandError(
                    f"expected digest for {local} must be 64 hex characters, "
                    f"got {expected_opt!r}"
                )
            expected = expected_opt.lower()
            status = "expected digest verified (explicit --*-sha256 option)"
        else:
            sibling = local.with_name(local.name + ".sha256")
            if sibling.is_file():
                expected = parse_checksum(
                    sibling.read_text(encoding="utf-8", errors="replace"),
                    local.name,
                )
                if expected is None:
                    raise CommandError(
                        f"sibling checksum file {sibling} lists no sha256 for "
                        f"{local.name} - refusing to bundle it as verified"
                    )
                status = "sibling checksum verified"
        dest = tmp / asset_name
        shutil.copyfile(local, dest)
        digest = sha256_file(dest)
        if expected is not None:
            if digest != expected:
                raise CommandError(
                    f"checksum mismatch for {local}: expected {expected}, got "
                    f"{digest} - archive rejected"
                )
        else:
            if not allow_unverified:
                raise CommandError(
                    f"local archive {local} has no sibling .sha256 and no "
                    "expected digest was given - refusing to bundle it as "
                    "verified. Pass --msi-sha256 / --linux-archive-sha256 "
                    "<hex> (the publisher digest) or the explicitly insecure "
                    "--allow-unverified-local (the archive will be marked "
                    "UNVERIFIED, never 'verified')."
                )
            status = "UNVERIFIED - local hash only (--allow-unverified-local)"
            self.stdout.write(self.style.WARNING(
                f"INSECURE: {local} accepted without publisher verification "
                "(--allow-unverified-local); it is marked UNVERIFIED in "
                "MANIFEST.json and README-ROLLOUT.md"
            ))
        archives[asset_name] = dest
        checksums[asset_name] = digest
        sizes[asset_name] = dest.stat().st_size
        verification[asset_name] = status
        self.stdout.write(f"staged local archive {local.name} ({status})")

    def _download_archive(self, asset_name, version, release_assets, tmp,
                          archives, checksums, verification, sizes, deadline):
        """Download one release asset bounded + verify the PUBLISHER digest
        from the release-tag API (fail closed when it is absent)."""
        meta = release_assets.get(asset_name)
        if meta is None:
            raise CommandError(
                f"the {version} release has no asset named {asset_name} "
                "(release API) - refusing to bundle an unverified archive"
            )
        expected = parse_publisher_digest(meta.get("digest"))
        if expected is None:
            raise CommandError(
                f"no publisher sha256 digest for {asset_name} in the release "
                "API - refusing to bundle an unverified archive"
            )
        asset_url = RELEASE_URL.format(version=version, asset=asset_name)
        self.stdout.write(f"downloading {asset_name} ...")
        dest = tmp / asset_name
        download_bounded(asset_url, dest, deadline=deadline)
        size = meta.get("size")
        if isinstance(size, int) and dest.stat().st_size != size:
            raise CommandError(
                f"size mismatch for {asset_name}: publisher says {size}, "
                f"downloaded {dest.stat().st_size} - archive rejected"
            )
        digest = sha256_file(dest)
        if digest != expected:
            raise CommandError(
                f"checksum mismatch for {asset_name}: publisher digest "
                f"{expected}, downloaded {digest} - archive rejected"
            )
        archives[asset_name] = dest
        checksums[asset_name] = digest
        sizes[asset_name] = dest.stat().st_size
        verification[asset_name] = "publisher digest verified (GitHub release API)"
        self.stdout.write(f"verified {asset_name} against the publisher digest")

    # -------------------------------------------------------------- build
    def _build(self, staging, ext_dir, scripts_dir, opts):
        url = opts["url"]
        username = opts["username"]
        version = opts["agent_version"]
        password_env = opts["password_env"]
        tag = opts["tag"]

        stage = staging / "stage"
        for sub in ("win", "linux", "macos"):
            (stage / sub).mkdir(parents=True, exist_ok=True)

        # 1. provider scripts from the extension
        copied = []
        for sub, names in (
            ("win", ("winget-collector.ps1", "pkgmgr-runner.ps1")),
            ("linux", ("collector.sh", "runner.sh")),
            ("macos", ("brew-collector.sh", "brew-runner.sh")),
        ):
            for name in names:
                src = scripts_dir / sub / name
                if src.exists():
                    (stage / sub / name).write_bytes(src.read_bytes())
                    copied.append(f"{sub}/{name}")
        self.stdout.write(f"provider scripts staged: {copied}")
        missing = [n for n in ("linux/collector.sh", "linux/runner.sh")
                   if n not in copied]
        if missing:
            self.stdout.write(self.style.WARNING(f"missing provider scripts: {missing}"))

        # 2. optional CA certificate (staged before agent installation)
        certificate = opts["certificate"]
        if certificate:
            cert_path = Path(certificate)
            if not cert_path.is_file():
                raise CommandError(f"--certificate not found: {certificate}")
            pem = cert_path.read_text(encoding="utf-8", errors="replace")
            if "BEGIN CERTIFICATE" not in pem:
                raise CommandError(
                    f"--certificate {certificate} does not look like a PEM "
                    "certificate (no BEGIN CERTIFICATE block)"
                )
            shutil.copyfile(cert_path, staging / "ca.pem")

        # 3. agent archives - bounded downloads verified against the
        #    PUBLISHER digest before any executable script is generated
        archives = {}      # asset name -> path in the download temp dir
        checksums = {}     # asset name -> sha256 hex
        sizes = {}         # asset name -> bytes
        verification = {}  # asset name -> human-readable status
        if not opts["no_download"]:
            deadline = time.monotonic() + opts["download_deadline"]
            with tempfile.TemporaryDirectory(prefix="pkgmgr-rollout-dl-") as tmpdir:
                tmp = Path(tmpdir)
                release_assets = None
                for key, asset in ASSETS.items():
                    asset_name = asset.format(version=version)
                    local = opts["msi"] if key == "win" else opts["linux_archive"]
                    expected_opt = (opts["msi_sha256"] if key == "win"
                                    else opts["linux_archive_sha256"])
                    if local:
                        self._stage_local_archive(
                            local, asset_name, expected_opt,
                            opts["allow_unverified_local"], tmp, archives,
                            checksums, verification, sizes,
                        )
                    else:
                        if release_assets is None:
                            self.stdout.write("fetching publisher digests (release API) ...")
                            release_assets = fetch_release_assets(version, deadline=deadline)
                        self._download_archive(
                            asset_name, version, release_assets, tmp, archives,
                            checksums, verification, sizes, deadline,
                        )
                for name, src in archives.items():
                    shutil.copyfile(src, staging / name)
            self.stdout.write("agents downloaded and verified")

        # 4. SHA256SUMS (bundle integrity) + MANIFEST.json (verification status)
        if checksums:
            lines = [f"{checksums[name]}  {name}" for name in sorted(checksums)]
            (staging / "SHA256SUMS").write_text("\n".join(lines) + "\n", encoding="utf-8")
        manifest = {
            "generated_by": "pkgmgr_rollout",
            "agent_version": version,
            "server_url": url,
            "archives": {
                name: {
                    "sha256": checksums[name],
                    "size": sizes.get(name),
                    "verification": verification.get(name, "unknown"),
                }
                for name in sorted(checksums)
            },
        }
        (staging / "MANIFEST.json").write_text(
            json.dumps(manifest, indent=2) + "\n", encoding="utf-8"
        )

        # 5. one-shot installers. They process the agent archives, so they
        #    are generated ONLY for archives actually bundled - and they
        #    verify before changing anything on the target.
        (staging / "stage-linux.sh").write_text(STAGE_LINUX_TEMPLATE, encoding="utf-8")
        os.chmod(staging / "stage-linux.sh", 0o755)

        linux_asset = ASSETS["linux"].format(version=version)
        win_asset = ASSETS["win"].format(version=version)
        tag_flag = f" --tag {shlex.quote(tag)}" if tag else ""

        if linux_asset in checksums:
            cert_block = INSTALL_LINUX_CERT_BLOCK if certificate else ""
            # flags verified against the official 3.1.0 Linux Deb install.sh;
            # the CA is staged to a persistent root-owned path ($CERT_DEST)
            # and THAT path is passed - never a bundle-relative one
            cert_flag = ' --certificate "$CERT_DEST"' if certificate else ""
            mode_flag = (f" --mode {shlex.quote(opts['agent_mode'])}"
                         if opts["agent_mode"] else "")
            log_flag = (f" --log-level {shlex.quote(opts['log_level'])}"
                        if opts["log_level"] else "")
            (staging / "install-linux.sh").write_text(
                INSTALL_LINUX_TEMPLATE.format(
                    agent_version=version,
                    url=shlex.quote(url),
                    url_raw=url,
                    username=shlex.quote(username),
                    password_env=password_env,
                    tag_flag=tag_flag,
                    cert_block=cert_block,
                    cert_flag=cert_flag,
                    mode_flag=mode_flag,
                    log_flag=log_flag,
                ),
                encoding="utf-8",
            )
            os.chmod(staging / "install-linux.sh", 0o755)
        else:
            self.stdout.write(self.style.WARNING(
                "no Linux agent archive bundled - install-linux.sh NOT generated"
            ))

        windows_row = ""
        if win_asset in checksums:
            msi_args = self._build_msi_args(opts, win_asset, password_env)
            cert_block_ps = INSTALL_WINDOWS_CERT_BLOCK if certificate else ""
            cert_arg_ps = INSTALL_WINDOWS_CERT_ARG if certificate else ""
            (staging / "install-windows.ps1").write_text(
                INSTALL_WINDOWS_TEMPLATE.format(
                    password_env=password_env,
                    msi_name=win_asset,
                    msi_args=msi_args,
                    cert_block_ps=cert_block_ps,
                    cert_arg_ps=cert_arg_ps,
                ),
                encoding="utf-8",
            )
            windows_row = "| `install-windows.ps1` | One-shot Windows install (verifies the MSI first) |\n"
        else:
            self.stdout.write(self.style.WARNING(
                "no Windows MSI bundled - install-windows.ps1 NOT generated"
            ))

        # 6. instructions
        ext_manifest = json.loads((ext_dir / "extension.json").read_text(encoding="utf-8"))
        asset_rows = "".join(
            f"| `{name}` | Agent archive - {verification.get(name, 'unknown')} |\n"
            for name in sorted(checksums)
        )
        verification_notes = "".join(
            f"- `{name}`: {verification.get(name, 'unknown')}\n"
            for name in sorted(checksums)
        ) or "- No agent archives bundled (--no-download).\n"
        tag_doc = f" --tag {shlex.quote(tag)}" if tag else ""
        tag_doc_ps = f", `OCS_TAG`" if tag else ""
        mode_doc = ""
        if opts["agent_mode"]:
            mode_doc += ", `OCS_MODE`"
        if opts["log_level"]:
            mode_doc += ", `OCS_LOG_LEVEL`"
        cert_note_linux = (
            "The bundled `ca.pem` is staged to the persistent root-owned path "
            "`/usr/local/share/ca-certificates/pkgmgr-rollout-ca.crt` and THAT "
            "path is passed to the agent installer via `--certificate` "
            "(a bundle-relative path would dangle when the bundle is removed); "
            "`--bypass-certificate` is never passed. The installer is invoked "
            "with `--service` so the ongoing systemd service is registered, "
            "and only when no existing-agent marker exists or the existing "
            "config verifies against this server (the official silent "
            "installer auto-uninstalls detected installations).\n"
            if certificate else
            "The installer is invoked with `--service` so the ongoing systemd "
            "service is registered, and only when no existing-agent marker "
            "exists or the existing config verifies against this server (the "
            "official silent installer auto-uninstalls detected "
            "installations).\n"
        )
        cert_note_win = (
            "The bundled `ca.pem` is staged to "
            "`C:\\ProgramData\\OCSInventory\\pkgmgr\\ca.pem` and passed as "
            "`OCS_CERTIFICATE`.\n"
            if certificate else ""
        )
        (staging / "README-ROLLOUT.md").write_text(
            README_TEMPLATE.format(
                version=ext_manifest.get("version", "?"),
                agent_version=version,
                url=url,
                username=username,
                asset_rows=asset_rows,
                windows_row=windows_row,
                verification_notes=verification_notes,
                password_env=password_env,
                tag_doc=tag_doc,
                tag_doc_ps=tag_doc_ps,
                mode_doc=mode_doc,
                cert_note_linux=cert_note_linux,
                cert_note_win=cert_note_win,
                sections=", ".join(PKGMGR_SECTIONS),
            ),
            encoding="utf-8",
        )

    def _build_msi_args(self, opts, win_asset, password_env):
        """Build the PowerShell array body for the msiexec ArgumentList.

        Values were validated to be free of PowerShell-metacharacters;
        property values are wrapped in literal double quotes so msiexec
        keeps them as single arguments. OCS_PASSWORD expands the env var at
        deployment time (double-quoted PowerShell string with backtick
        escapes) - the password itself is never bundled.
        """
        elements = [
            "'/i'",
            f"'{win_asset}'",
            "'/qn'",
            "'/norestart'",
            f"'OCS_URL=\"{opts['url']}\"'",
            f"'OCS_USERNAME=\"{opts['username']}\"'",
            '"OCS_PASSWORD=`"$env:' + password_env + '`""',
        ]
        if opts["tag"]:
            elements.append(f"'OCS_TAG=\"{opts['tag']}\"'")
        if opts["agent_mode"]:
            elements.append(f"'OCS_MODE=\"{opts['agent_mode']}\"'")
        if opts["log_level"]:
            elements.append(f"'OCS_LOG_LEVEL=\"{opts['log_level']}\"'")
        # OCS_CERTIFICATE is appended in the template from $certDest so the
        # env-overridable staging path flows through (see INSTALL_WINDOWS_CERT_ARG)
        return ", ".join(elements)

    # --------------------------------------------------------------- main
    def handle(self, *args, **options):
        url = options["url"].rstrip("/")
        username = options["username"]
        version = options["agent_version"]
        password_env = options["password_env"]
        tag = options["tag"].strip()

        # validate everything that lands in URLs, filenames or generated
        # scripts BEFORE any download or write
        if not VERSION_RE.match(version):
            raise CommandError(
                f"--agent-version must be a conservative release tag "
                f"(digits/dots with optional -suffix, e.g. 3.1.0), got {version!r}"
            )
        if not ENV_NAME_RE.match(password_env):
            raise CommandError(
                f"--password-env must be a valid environment variable name, "
                f"got {password_env!r}"
            )
        if not re.match(r"^https?://", url):
            raise CommandError(f"--url must be a plain http(s) URL, got {url!r}")
        if re.search(r"\s", url):
            raise CommandError("--url must not contain whitespace")
        for value, what in ((url, "--url"), (username, "--username"),
                            (tag, "--tag"),
                            (options["agent_mode"], "--agent-mode"),
                            (options["log_level"], "--log-level")):
            validate_ps_value(value, what)
        for value, what in ((options["agent_mode"], "--agent-mode"),
                            (options["log_level"], "--log-level")):
            if value and not NUMERIC_RE.match(value):
                raise CommandError(
                    f"{what} must be numeric (the official installers write it "
                    f"unquoted into the agent config), got {value!r}"
                )
        if options["download_deadline"] <= 0:
            raise CommandError("--download-deadline must be positive")

        opts = {
            "url": url,
            "username": username,
            "agent_version": version,
            "password_env": password_env,
            "tag": tag,
            "msi": options["msi"].strip(),
            "msi_sha256": options["msi_sha256"].strip(),
            "linux_archive": options["linux_archive"].strip(),
            "linux_archive_sha256": options["linux_archive_sha256"].strip(),
            "allow_unverified_local": options["allow_unverified_local"],
            "certificate": options["certificate"].strip(),
            "agent_mode": options["agent_mode"].strip(),
            "log_level": options["log_level"].strip(),
            "download_deadline": options["download_deadline"],
            "no_download": options["no_download"],
        }
        if opts["msi"] and not Path(opts["msi"]).is_file():
            raise CommandError(f"--msi not found: {opts['msi']}")
        if opts["linux_archive"] and not Path(opts["linux_archive"]).is_file():
            raise CommandError(f"--linux-archive not found: {opts['linux_archive']}")

        ext_dir = Path(__file__).resolve().parents[2]
        scripts_dir = ext_dir / "scripts"

        out = Path(options["out"]) if options["out"] else ext_dir.parent / "pkgmgr-rollout"
        if out.exists() and (not out.is_dir() or any(out.iterdir())):
            raise CommandError(
                f"output directory {out} exists and is not empty - refusing "
                "to overwrite (pick another --out or clear it)"
            )
        out.parent.mkdir(parents=True, exist_ok=True)

        # Build the whole bundle in a staging directory next to the target
        # so the final move is atomic; any failure removes the staging
        # directory and leaves no partial bundle behind.
        staging = Path(tempfile.mkdtemp(prefix=".pkgmgr-rollout-", dir=out.parent))
        try:
            self._build(staging, ext_dir, scripts_dir, opts)
            if out.exists():
                out.rmdir()  # empty (checked above)
            os.replace(staging, out)
        except Exception:
            shutil.rmtree(staging, ignore_errors=True)
            raise
        self.stdout.write(self.style.SUCCESS(f"rollout bundle ready in {out}/"))
