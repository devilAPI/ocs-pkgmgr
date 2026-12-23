"""pkgmgr job orchestration: target resolution and deployment package creation.

Creates packages through the v3 deployment engine models (the same tables
the `/api/deployment/packages/` endpoint writes).

Multi-OS design (differs from the single-OS winget extension):
- resolved targets are grouped by OS (Windows / Linux) using the reported
  package-manager state first and the inventory `osname` as fallback;
- one deployment package is created per OS present in the target set
  (WIN: powershell winget runner; LIN: bash runner handling apt, pacman,
  flatpak, snap, dnf, pkg), each with its own STORE + EXEC actions and one
  Result row per target asset;
- the job links all its packages via a M2M; status aggregation reads the
  Results of every linked package.

Package layout (verified live against the v3 agent):
- Action 1 (STORE): downloads the runner into the directory named by the
  action's `command` field (the directory must exist - the collector
  bootstrap/template create it).
- Action 2 (EXEC): runs the runner from its absolute path. The agent's EXEC
  working directory is the agent install dir, so absolute paths are required.
"""

import json
import logging
import re
from pathlib import Path

from asset.asset_group.models import AssetGroup
from asset.inventory_base.models import InventoryBase
from deployment.action.models import DeploymentAction
from deployment.package.models import Package
from deployment.result.models import Result
from django.db import transaction
from django.utils import timezone

from .models import PkgJob, PkgMachineState, PkgPackage, PkgSettings

logger = logging.getLogger("extensions.pkgmgr")

# default of the runner log-retention params; only passed when the settings
# differ, to stay inside the 200-char command budget
DEFAULT_LOG_RETENTION_DAYS = 30

# values interpolated into the agent-executed command line must be plain
# tokens: no whitespace, quotes or shell metacharacters (breaks the EXEC
# argument list and would allow injection). + and : appear in some Linux
# package names/versions but are safe as single tokens.
SAFE_TOKEN_RE = re.compile(r"^[A-Za-z0-9._+:~-]+$")

WIN_RUNNER_PATH = r"C:\ProgramData\OCSInventory\pkgmgr\winget-runner.ps1"
WIN_STAGE_DIR = r"C:\ProgramData\OCSInventory\pkgmgr"
LIN_RUNNER_PATH = "/usr/local/lib/ocs-pkgmgr/runner.sh"
LIN_STAGE_DIR = "/usr/local/lib/ocs-pkgmgr"
MAC_RUNNER_PATH = "/usr/local/lib/ocs-pkgmgr/brew-runner.sh"
MAC_STAGE_DIR = "/usr/local/lib/ocs-pkgmgr"

OS_WIN = "WIN"
OS_LIN = "LIN"
OS_MAC = "MAC"


def validate_command_token(value, what):
    """Raise ValueError unless `value` is a safe single token."""
    if not value or not SAFE_TOKEN_RE.match(value):
        raise ValueError(
            f"unsafe {what}: {value!r} "
            "(allowed: letters, digits and . _ + : ~ - only)"
        )


def resolve_target_assets(job):
    """Snapshot the target machine set at trigger time.

    machine: target_ids = [asset_id]
    tag:     target_ids = [asset_group_id]
    multi_tag: target_ids = [asset_group_id, ...] -> union, deduplicated.
    """
    ids = []
    if job.target_type == "machine":
        ids = [int(i) for i in job.target_ids]
    else:
        groups = AssetGroup.objects.filter(id__in=job.target_ids).prefetch_related(
            "assets"
        )
        seen = set()
        for group in groups:
            for asset in group.assets.all():
                if asset.id not in seen:
                    seen.add(asset.id)
                    ids.append(asset.id)
    existing = set(
        InventoryBase.objects.filter(id__in=ids).values_list("id", flat=True)
    )
    return [i for i in dict.fromkeys(ids) if i in existing]


def group_assets_by_os(asset_ids):
    """Split asset ids into {WIN: [...], LIN: [...]}.

    The reported manager (PkgMachineState) wins; the inventory osname is the
    fallback for machines that never ran a scan. Machines with an unknown OS
    land in LIN (Linux runner exits 2 harmlessly on unsupported systems).
    """
    win_ids, lin_ids, mac_ids = [], [], []
    known = {
        s.asset_id: (s.manager or "").lower()
        for s in PkgMachineState.objects.filter(asset_id__in=asset_ids)
    }
    assets = {
        a.id: (a.osname or "").lower()
        for a in InventoryBase.objects.filter(id__in=asset_ids)
    }
    for aid in asset_ids:
        manager = known.get(aid, "")
        if manager == "winget" or "windows" in assets.get(aid, ""):
            win_ids.append(aid)
        elif manager == "brew" and (
            "mac" in assets.get(aid, "") or "darwin" in assets.get(aid, "")
        ):
            # Homebrew on macOS runs the MAC runner; Homebrew on Linux
            # (Linuxbrew) runs the LIN runner, which also handles brew
            mac_ids.append(aid)
        elif manager in ("apt", "pacman", "flatpak", "snap", "dnf", "pkg", "brew"):
            lin_ids.append(aid)
        elif "linux" in assets.get(aid, "") or "debian" in assets.get(aid, "") \
                or "ubuntu" in assets.get(aid, "") or "arch" in assets.get(aid, ""):
            lin_ids.append(aid)
        elif "freebsd" in assets.get(aid, ""):
            lin_ids.append(aid)
        elif "mac" in assets.get(aid, "") or "darwin" in assets.get(aid, ""):
            mac_ids.append(aid)
        else:
            # unknown OS: the LIN runner detects the managers available on
            # the machine and exits 2 harmlessly if it supports none
            lin_ids.append(aid)
    return {OS_WIN: win_ids, OS_LIN: lin_ids, OS_MAC: mac_ids}


def _close_processes_for(job):
    """List of process/service names that will be stopped for this job."""
    if job.type in ("install", "upgrade", "reinstall"):
        # uninstall lets the runner kill what it must stop anyway
        pkgs = PkgPackage.objects.filter(package_id=job.package_id)
        if job.manager:
            # the job's provider is authoritative: without the filter an
            # arbitrary other provider's catalog entry could win
            pkgs = pkgs.filter(manager=job.manager)
        if pkgs and pkgs[0].close_before_install:
            return pkgs[0].process_names()
        return []
    # upgrade_all: the runner decides per machine; pass the global flagged
    # list so the confirmation modal can name them.
    names = []
    for pkg in PkgPackage.objects.filter(close_before_install=True):
        for p in pkg.process_names():
            if p not in names:
                names.append(p)
    return names


def runner_command(job, os_key):
    """Build the EXEC command line for the runner (max 200 chars in core).

    Raises ValueError for unsafe tokens or an over-long command; callers
    must catch it and mark the job failed instead of leaving it pending.
    """
    if job.type in ("install", "upgrade", "uninstall", "reinstall"):
        validate_command_token(job.package_id, "package id")
    mode = {
        "install": "Install",
        "upgrade": "Upgrade",
        "upgrade_all": "UpgradeAll",
        "uninstall": "Uninstall",
        "reinstall": "Reinstall",
    }[job.type]
    if os_key == OS_WIN:
        parts = [
            "powershell",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
            WIN_RUNNER_PATH,
            "-Mode",
            mode,
        ]
        stop_flag = "-CloseProcesses"
    else:
        runner = MAC_RUNNER_PATH if os_key == OS_MAC else LIN_RUNNER_PATH
        parts = ["/bin/bash", runner, "-Mode", mode]
        stop_flag = "-StopServices"
    if job.type in ("install", "upgrade", "uninstall", "reinstall"):
        parts.append("-PackageId")
        parts.append(job.package_id)
    # explicit provider hint: the Linux runner probes managers in a fixed
    # order otherwise, which could resolve a different manager's package
    # of the same name (e.g. a flatpak deployed through apt)
    if (
        os_key == OS_LIN
        and job.type in ("install", "upgrade", "uninstall", "reinstall")
        and job.manager
    ):
        validate_command_token(job.manager, "manager")
        parts.append("-Manager")
        parts.append(job.manager)
    close = _close_processes_for(job)
    # the log-retention params are part of the command budget too: resolve
    # them before fitting the close list
    retention_parts = []
    try:
        from .models import PkgSettings

        retention = PkgSettings.load().log_retention_days
        if retention and retention != DEFAULT_LOG_RETENTION_DAYS:
            validate_command_token(str(retention), "log retention days")
            retention_parts = ["-LogRetentionDays", str(retention)]
    except Exception:
        logger.debug("pkgmgr: could not read log retention setting", exc_info=True)
    if close and job.type == "upgrade_all":
        # the fleet-wide flagged list can exceed the 200-char core limit,
        # which would fail EVERY automated upgrade. The runners have no
        # per-machine close logic, so keep as many names as fit instead
        # of dropping the list entirely.
        prefix = " ".join(parts)
        budget = 200 - len(prefix) - 1 - len(stop_flag) - 1
        if retention_parts:
            budget -= len(" ".join(retention_parts)) + 1
        kept, dropped, used = [], [], 0
        for name in close:
            cost = len(name) + (1 if kept else 0)
            if used + cost > budget:
                dropped.append(name)
                continue
            kept.append(name)
            used += cost
        if dropped:
            logger.warning(
                "pkgmgr: close-process list for job %s exceeds the 200-char "
                "command limit; dropping: %s",
                job.id,
                ", ".join(dropped),
            )
        close = kept
    if close:
        for name in close:
            validate_command_token(name, "process/service name")
        parts.append(stop_flag)
        parts.append(",".join(close))
    parts.extend(retention_parts)
    command = " ".join(parts)
    if len(command) > 200:
        raise ValueError(
            f"runner command exceeds the 200-char core limit ({len(command)} chars); "
            "shorten the package id or the stop-service list"
        )
    return command


OS_RUNNER_FILES = {
    OS_WIN: "winget-runner.ps1",
    OS_LIN: "linux/runner.sh",
    OS_MAC: "macos/brew-runner.sh",
}


@transaction.atomic
def build_deployment_packages(job, file_entries):
    """Create one deployment package per target OS.

    `file_entries` maps os_key -> FileManager row holding that OS's runner
    script (skipped OS keys are not built).
    """
    asset_ids = job.asset_ids or resolve_target_assets(job)
    job.asset_ids = asset_ids
    groups = group_assets_by_os(asset_ids)

    packages = []
    for os_key, os_asset_ids in groups.items():
        if not os_asset_ids or os_key not in file_entries:
            continue
        runner_file_name = OS_RUNNER_FILES[os_key]
        file_entry = file_entries[os_key]

        package = Package.objects.create(
            name=f"PkgMgr {job.type} {job.package_id or 'all'} #{job.id} [{os_key}]",
            description=(
                f"Generated by the pkgmgr extension (job #{job.id}). "
                f"Type: {job.type}, target: {job.target_type} {job.target_ids}, "
                f"os: {os_key}"
            ),
            target_os=os_key,
        )
        DeploymentAction.objects.create(
            package=package,
            name=f"Store {os_key} runner",
            priority=1,
            action_type="STORE",
            command=(
                WIN_STAGE_DIR
                if os_key == OS_WIN
                else (MAC_STAGE_DIR if os_key == OS_MAC else LIN_STAGE_DIR)
            ),
            file=file_entry,
            original_file_name=runner_file_name,
        )
        DeploymentAction.objects.create(
            package=package,
            name=f"Run {os_key} action",
            priority=2,
            action_type="EXEC",
            command=runner_command(job, os_key),
            file=None,
            original_file_name=None,
        )
        for asset in InventoryBase.objects.filter(id__in=os_asset_ids):
            Result.objects.create(
                package=package,
                asset=asset,
                name=f"PkgMgr {job.type} {job.package_id or 'all'}",
                status=1,  # waiting notification
                comment="",
            )
        packages.append(package)

    if not packages:
        raise ValueError("no buildable target OS for this job")

    job.deployment_packages.set(packages)
    job.status = "assigned"
    job.close_processes = _close_processes_for(job)
    job.result_summary = {
        "targets": len(asset_ids),
        "packages": [p.id for p in packages],
        "package_created": timezone.now().isoformat(),
    }
    job.save()
    logger.info(
        "pkgmgr job %s created deployment packages %s", job.id, [p.id for p in packages]
    )
    return packages


# backwards-compatible alias for single-call sites
def build_deployment_package(job, file_entry, runner_file_name=None):
    """Single-OS convenience wrapper (kept for the winget-style call sites)."""
    return build_deployment_packages(job, {OS_WIN: file_entry})[0]


def create_job(type_, package_id, target_type, target_ids, user=None, automated=False):
    job = PkgJob.objects.create(
        type=type_,
        package_id=package_id or "",
        target_type=target_type,
        target_ids=[int(t) for t in target_ids],
        created_by=user,
        automated=automated,
        status="pending",
    )
    job.asset_ids = resolve_target_assets(job)
    job.save(update_fields=["asset_ids"])
    return job


def refresh_job_status(job):
    """Aggregate deployment Results across all of the job's packages."""
    package_ids = list(job.deployment_packages.values_list("id", flat=True))
    if not package_ids:
        return job.status
    results = Result.objects.filter(package_id__in=package_ids)
    total = results.count()
    if not total:
        return job.status
    success = results.filter(status=0).count()
    errors = results.filter(status=3).count()
    pending = total - success - errors
    if errors and success:
        status = "partial"
    elif errors:
        status = "failed"
    elif pending:
        status = "assigned"
    else:
        status = "done"
    job.status = status
    job.result_summary = {
        **(job.result_summary or {}),
        "success": success,
        "errors": errors,
        "pending": pending,
        "total": total,
    }
    job.save(update_fields=["status", "result_summary", "updated_at"])
    return status


# community-maintained winget package index export (fallback for Search &
# deploy; winget itself can only search on clients)
DEFAULT_INDEX_URL = (
    "https://raw.githubusercontent.com/svrooij/winget-pkgs-index/main/index.json"
)


def _download_file(url, dest):
    """Download `url` into the `dest` path (no urlretrieve: it has no timeout).

    Reads the response fully (bounded by UPSTREAM_TIMEOUT) and writes via
    a .tmp + rename so a partial download never replaces the target file.
    """
    import urllib.request

    req = urllib.request.Request(url)  # nosec - extension setting / fixed URL
    with urllib.request.urlopen(req, timeout=UPSTREAM_TIMEOUT) as resp:
        data = resp.read()
    tmp = dest.with_name(dest.name + ".tmp")
    tmp.write_bytes(data)
    tmp.replace(dest)


def refresh_package_index(force=False, url=None):
    """Refresh the local package source index used by Search & deploy.

    Returns (ok, message). Downloads a JSON index of package metadata and
    writes it to MEDIA_ROOT/pkgmgr/winget-index.json.
    """
    import json
    import tempfile
    from datetime import timedelta
    from pathlib import Path

    from django.conf import settings as django_settings

    settings = PkgSettings.load()
    if not force and settings.last_index_refresh:
        interval = timedelta(hours=settings.index_refresh_interval_hours)
        if timezone.now() - settings.last_index_refresh < interval:
            return True, "index is recent"

    if url is None:
        url = DEFAULT_INDEX_URL
    try:
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp) / "index.json"
            _download_file(url, dest)
            entries = json.loads(dest.read_text(encoding="utf-8"))
    except Exception as exc:
        logger.exception("package index refresh failed")
        return False, f"index refresh failed: {exc}"

    if not isinstance(entries, list):
        return False, "unexpected index format"

    normalized = [
        {
            "PackageIdentifier": e.get("PackageIdentifier") or e.get("PackageId", ""),
            "Name": e.get("Name", ""),
            "Version": e.get("Version", ""),
            "Publisher": e.get("Publisher", ""),
        }
        for e in entries
        if e.get("PackageIdentifier") or e.get("PackageId")
    ]
    out = Path(django_settings.MEDIA_ROOT) / "pkgmgr" / "winget-index.json"
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(normalized[:50000]), encoding="utf-8")
    settings.last_index_refresh = timezone.now()
    settings.save(update_fields=["last_index_refresh"])
    logger.info("pkgmgr: %s", f"package index refreshed: {len(normalized)} entries")
    return True, f"index refreshed: {len(normalized)} entries"


BREW_FORMULA_URL = "https://formulae.brew.sh/api/formula.json"
BREW_CASK_URL = "https://formulae.brew.sh/api/cask.json"


def brew_index_path():
    """Path of the cached Homebrew index (built by refresh_brew_index)."""
    from django.conf import settings as django_settings

    return Path(django_settings.MEDIA_ROOT) / "pkgmgr" / "brew-index.json"


def refresh_brew_index():
    """Build the cached Homebrew search index.

    Homebrew has no keyword search API; formulae.brew.sh publishes the full
    formula + cask dumps. Both are downloaded, reduced to the minimal entry
    shape and written to MEDIA_ROOT/pkgmgr/brew-index.json. Returns (ok,
    message).
    """
    import tempfile

    from django.conf import settings as django_settings

    entries = []
    try:
        with tempfile.TemporaryDirectory() as tmp:
            for url, kind in ((BREW_FORMULA_URL, "Homebrew core"),
                              (BREW_CASK_URL, "Homebrew Cask")):
                dest = Path(tmp) / ("brew-" + kind.replace(" ", "") + ".json")
                _download_file(url, dest)
                data = json.loads(dest.read_text(encoding="utf-8"))
                for item in data:
                    # formulae: name is the identifier string; casks: the
                    # identifier is "token" while "name" is a list of
                    # display names
                    if kind == "Homebrew Cask":
                        name = item.get("token") or ""
                        display = ", ".join(item.get("name") or []) or name
                        version = item.get("version") or ""
                    else:
                        name = item.get("name") or ""
                        display = item.get("full_name") or name
                        version = (item.get("versions") or {}).get("stable") or ""
                    if not name:
                        continue
                    entries.append(
                        {
                            "PackageIdentifier": name,
                            "Name": display,
                            "Version": version,
                            "Publisher": kind,
                        }
                    )
    except Exception as exc:
        logger.exception("pkgmgr: brew index refresh failed")
        return False, f"brew index refresh failed: {exc}"

    out = Path(django_settings.MEDIA_ROOT) / "pkgmgr" / "brew-index.json"
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(entries), encoding="utf-8")
    logger.info("pkgmgr: %s", f"brew index refreshed: {len(entries)} entries")
    return True, f"brew index refreshed: {len(entries)} entries"


# ---------------------------------------------------------------- repositories
# custom repository rollout: one deployment package per repository, carrying
# the definition JSON + the per-OS register script, one Result per target
REPO_OS = {
    "winget": "WIN",
    "apt": "LIN",
    "pacman": "LIN",
    "dnf": "LIN",
    "flatpak": "LIN",
}
REPO_SCRIPTS = {
    "WIN": "win/repo-add.ps1",
    "LIN": "linux/repo-add.sh",
}


@transaction.atomic
def build_repository_rollout(repos, asset_ids, override=False):
    """Register the given custom repositories on the target machines.

    override=False (the default) leaves any already-registered
    repository on a client untouched; override=True re-registers it.
    Returns the created deployment packages; a repo whose OS has no
    target in the snapshot is skipped (listed in the skipped return
    value). The whole rollout is one transaction: a per-repo validation
    error (e.g. an over-long register command) must not leave the
    earlier repos already assigned to machines.
    """
    from deployment.action.models import DeploymentAction
    from deployment.result.models import Result

    from .models import PkgRepository  # noqa: F401  (type hint clarity)
    from .views import _store_content, _store_script

    groups = group_assets_by_os(asset_ids)
    packages, skipped = [], []
    for repo in repos:
        os_key = REPO_OS.get(repo.manager)
        if not os_key:
            skipped.append(f"{repo.name} (unsupported manager)")
            continue
        targets = groups.get(os_key, [])
        if not targets:
            skipped.append(f"{repo.name} (no {os_key} target)")
            continue
        stage = WIN_STAGE_DIR if os_key == OS_WIN else LIN_STAGE_DIR
        def_name = f"pkgmgr-repo-{repo.name}.json"
        def_content = json.dumps(
            {
                "name": repo.name,
                "manager": repo.manager,
                "url": repo.url,
                "key_url": repo.key_url,
                "suite": repo.suite,
                "components": repo.components,
                "extra_args": repo.extra_args,
                "override": bool(override),
            }
        )
        if os_key == OS_WIN:
            command = (
                "powershell -ExecutionPolicy Bypass "
                f"-File {stage}\\repo-add.ps1 -DefFile {stage}\\{def_name}"
            )
        else:
            # absolute def path: the agent runs EXEC with its own install
            # dir as CWD, a relative name would miss the staged file
            command = f"/bin/bash {stage}/repo-add.sh {stage}/{def_name}"
        if len(command) > 200:
            raise ValueError(
                f"register command for repo '{repo.name}' exceeds the 200-char "
                "core limit; shorten the repository name"
            )

        package = Package.objects.create(
            name=f"PkgMgr repo {repo.name} [{os_key}]",
            description=(
                f"Registers the custom repository '{repo.name}' "
                f"({repo.manager}). Generated by the pkgmgr extension."
                + (" Override: re-registers an existing configuration."
                   if override else
                   " Leaves an already-registered repository untouched.")
                + (" PRECONDITION: this package never runs 'pacman -Sy' "
                   "alone (partial-upgrade risk). Until a FULL upgrade "
                   "(pacman -Syu) runs on the target, the sync databases "
                   "stay stale and packages from this repo remain "
                   "invisible to pacman -Si/-S - run that full upgrade "
                   "explicitly after this package succeeds."
                   if repo.manager == "pacman" else "")
            ),
            target_os=os_key,
        )
        fm_def = _store_content(def_name, def_content)
        DeploymentAction.objects.create(
            package=package,
            name="Store repo definition",
            priority=1,
            action_type="STORE",
            command=stage,
            file=fm_def,
            original_file_name=def_name,
        )
        fm_script = _store_script(REPO_SCRIPTS[os_key])
        DeploymentAction.objects.create(
            package=package,
            name="Store register script",
            priority=2,
            action_type="STORE",
            command=stage,
            file=fm_script,
            original_file_name=Path(REPO_SCRIPTS[os_key]).name,
        )
        DeploymentAction.objects.create(
            package=package,
            name="Register repository",
            priority=3,
            action_type="EXEC",
            command=command,
            file=None,
            original_file_name=None,
        )
        for asset in InventoryBase.objects.filter(id__in=targets):
            Result.objects.create(
                package=package,
                asset=asset,
                name=f"PkgMgr repo {repo.name}",
                status=1,  # waiting notification
                comment="",
            )
        repo.last_rollout = timezone.now()
        repo.save(update_fields=["last_rollout", "updated_at"])
        packages.append(package)
        logger.info(
            "pkgmgr: repository rollout %s -> package %s (%d targets)",
            repo.name,
            package.id,
            len(targets),
        )
    if not packages:
        raise ValueError("no repository could be rolled out: " + "; ".join(skipped))
    return packages, skipped


# ------------------------------------------------------- upstream search
# server-side search against the distro / AUR package APIs so Search &
# deploy finds packages nobody has installed yet
UPSTREAM_TIMEOUT = 10  # seconds


def _http_get_json(url, headers=None):
    import urllib.request

    req = urllib.request.Request(url, headers=headers or {})  # nosec
    try:
        with urllib.request.urlopen(req, timeout=UPSTREAM_TIMEOUT) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except Exception:
        logger.warning("pkgmgr: upstream search failed: %s", url)
        return None


def _http_post_json(url, body):
    import urllib.request

    data = json.dumps(body).encode("utf-8")
    req = urllib.request.Request(  # nosec
        url,
        data=data,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=UPSTREAM_TIMEOUT) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except Exception:
        logger.warning("pkgmgr: upstream search failed: %s", url)
        return None


def _http_get_text(url, headers=None):
    import urllib.request

    req = urllib.request.Request(url, headers=headers or {})  # nosec
    try:
        with urllib.request.urlopen(req, timeout=UPSTREAM_TIMEOUT) as resp:
            return resp.read().decode("utf-8", errors="replace")
    except Exception:
        logger.warning("pkgmgr: upstream search failed: %s", url)
        return None


def upstream_search(manager, query):
    """Search the upstream package source of a provider.

    apt: Debian sources API; pacman: AUR RPC; flatpak: Flathub search;
    snap: Snap Store find API; dnf: src.fedoraproject.org (Pagure) pattern
    search; pkg: FreeBSD ports search. brew uses the cached
    formulae.brew.sh index (see refresh_brew_index).

    Returns entries in the same shape as the local winget index:
    {PackageIdentifier, Name, Version, Publisher}.
    """
    import urllib.parse

    query = (query or "").strip()
    if len(query) < 2:
        return []
    if manager == "apt":
        data = _http_get_json(
            "https://sources.debian.org/api/search/"
            + urllib.parse.quote(query)
            + "/"
        )
        if not data:
            return []
        results = []
        res = data.get("results") or {}
        exact = res.get("exact") or {}
        if exact.get("name"):
            results.append(
                {
                    "PackageIdentifier": exact["name"],
                    "Name": exact["name"],
                    "Version": "",
                    "Publisher": "Debian",
                }
            )
        for other in res.get("other") or []:
            name = other.get("name") or ""
            if not name or len(results) >= 50:
                continue
            if name == exact.get("name"):
                continue
            results.append(
                {
                    "PackageIdentifier": name,
                    "Name": name,
                    "Version": "",
                    "Publisher": "Debian",
                }
            )
        return results
    if manager == "pacman":
        data = _http_get_json(
            "https://aur.archlinux.org/rpc/?v=5&type=search&arg="
            + urllib.parse.quote(query)
        )
        results = []
        for entry in (data or {}).get("results") or []:
            name = entry.get("Name") or ""
            if not name or len(results) >= 50:
                continue
            results.append(
                {
                    "PackageIdentifier": name,
                    "Name": name,
                    "Version": entry.get("Version") or "",
                    "Publisher": "AUR",
                }
            )
        return results
    if manager == "flatpak":
        # Flathub v2 search is a POST endpoint returning {hits: [...]}
        data = _http_post_json(
            "https://flathub.org/api/v2/search?locale=en-US",
            {"query": query},
        )
        results = []
        for hit in (data or {}).get("hits") or []:
            app_id = hit.get("app_id") or ""
            if not app_id or len(results) >= 50:
                continue
            results.append(
                {
                    "PackageIdentifier": app_id,
                    "Name": hit.get("name") or app_id,
                    "Version": "",
                    "Publisher": "Flathub",
                }
            )
        return results
    if manager == "snap":
        # Snap Store find API; requires the device-series header
        data = _http_get_json(
            "https://api.snapcraft.io/v2/snaps/find?fields=title,summary,"
            "publisher,version&q="
            + urllib.parse.quote(query),
            headers={"Snap-Device-Series": "16"},
        )
        results = []
        for item in (data or {}).get("results") or []:
            name = item.get("name") or ""
            if not name or len(results) >= 50:
                continue
            snap = item.get("snap") or {}
            results.append(
                {
                    "PackageIdentifier": name,
                    "Name": snap.get("title") or name,
                    "Version": (item.get("revision") or {}).get("version") or "",
                    "Publisher": "Snap Store",
                }
            )
        return results
    if manager == "dnf":
        # src.fedoraproject.org (Pagure) pattern search over the rpms
        # namespace; mdapi has no keyword search
        data = _http_get_json(
            "https://src.fedoraproject.org/api/0/projects?namespace=rpms"
            "&pattern="
            + urllib.parse.quote(f"*{query}*")
            + "&short=1"
        )
        results, seen = [], set()
        for proj in (data or {}).get("projects") or []:
            name = proj.get("name") or ""
            if not name or name in seen or len(results) >= 50:
                continue
            seen.add(name)
            results.append(
                {
                    "PackageIdentifier": name,
                    "Name": name,
                    "Version": "",
                    "Publisher": "Fedora",
                }
            )
        return results
    if manager == "pkg":
        # FreeBSD ports search (ports.freebsd.org CGI); no JSON API exists,
        # the result rows have a stable <dt><b><a>NAME-VER</a></b></dt>
        # <dd>SUMMARY structure
        html = _http_get_text(
            "https://ports.freebsd.org/cgi/ports.cgi?query="
            + urllib.parse.quote(query)
            + "&stype=name"
        ) or ""
        results = []
        for match in re.finditer(
            r'<dt><b><a href="[^"]*cgit\.FreeBSD\.org/ports/tree/[^"]*">'
            r"([^<]+)</a></b></dt>\s*<dd>([^<]*)",
            html,
        ):
            if len(results) >= 50:
                break
            name_ver = match.group(1)
            # strip the trailing -version (last hyphen followed by a digit)
            name = re.sub(r"-[0-9][^-/]*$", "", name_ver)
            if not name:
                continue
            summary = (match.group(2) or "").strip()
            results.append(
                {
                    "PackageIdentifier": name,
                    "Name": name,
                    "Version": "",
                    "Publisher": "FreeBSD",
                    "Comment": summary[:200],
                }
            )
        return results
    if manager == "brew":
        # Homebrew has no keyword search API; the formulae.brew.sh index
        # is cached server-side (see refresh_brew_index) and searched in
        # the view. Nothing to do live here.
        return []
    return []
