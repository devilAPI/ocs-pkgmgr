"""Winget job orchestration: target resolution and deployment package creation.

Creates packages through the v3 deployment engine models (the same tables the
`/api/deployment/packages/` endpoint writes; nested create via the serializer
would be equivalent — see docs/FINDINGS.md (c)).

Package layout (verified live against the v3 agent):
- Action 1 (STORE): the agent downloads the attached file into the directory
  named by the action's `command` field (the directory must exist — the
  collector bootstrap/template create it). We store the runner into
  C:\\ProgramData\\OCSInventory\\winget\\ so generated packages refresh the
  staged copy.
- Action 2 (EXEC): runs the runner from its absolute path. The agent's EXEC
  working directory is the agent install dir, so absolute paths are required.
- one Result row per target asset (assignment, "waiting notification").
"""

import logging
import re
from pathlib import PureWindowsPath

from asset.asset_group.models import AssetGroup
from asset.inventory_base.models import InventoryBase
from deployment.action.models import DeploymentAction
from deployment.package.models import Package
from deployment.result.models import Result
from django.db import transaction
from django.utils import timezone

from .models import WingetJob, WingetPackage

logger = logging.getLogger("extensions.winget")

# default of the runner's -LogRetentionDays param; only passed when the
# settings differ, to stay inside the 200-char command budget
DEFAULT_LOG_RETENTION_DAYS = 30

# values interpolated into the agent-executed command line must be plain
# tokens: no whitespace, quotes or shell metacharacters (breaks the EXEC
# argument list and would allow injection into the powershell invocation)
SAFE_TOKEN_RE = re.compile(r"^[A-Za-z0-9._\-]+$")


def validate_command_token(value, what):
    """Raise ValueError unless `value` is a safe single token."""
    if not value or not SAFE_TOKEN_RE.match(value):
        raise ValueError(
            f"unsafe {what}: {value!r} (allowed: letters, digits, . _ - only)"
        )

RUNNER_LOCAL_PATH = (
    r"C:\ProgramData\OCSInventory\winget\Invoke-WingetAction.ps1"
)
RUNNER_DEST_DIR = str(PureWindowsPath(RUNNER_LOCAL_PATH).parent)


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
    # keep only existing assets, preserve order, deduplicate
    existing = set(
        InventoryBase.objects.filter(id__in=ids).values_list("id", flat=True)
    )
    return [i for i in dict.fromkeys(ids) if i in existing]


def _close_processes_for(job):
    """List of process names that will be closed for this job."""
    if job.type in ("install", "upgrade"):
        try:
            pkg = WingetPackage.objects.get(package_id=job.package_id)
            if pkg.close_before_install:
                return pkg.process_names()
        except WingetPackage.DoesNotExist:
            return []
    # upgrade_all: close processes of every flagged upgradable package on
    # the targets is decided per-machine by the runner; here we pass the
    # global flagged list so the confirmation modal can name them.
    names = []
    for pkg in WingetPackage.objects.filter(close_before_install=True):
        for p in pkg.process_names():
            if p not in names:
                names.append(p)
    return names


def runner_command(job):
    """Build the EXEC command line for the runner (max 200 chars in core).

    Raises ValueError for unsafe tokens or an over-long command; callers must
    catch it and mark the job failed instead of leaving it pending.
    """
    if job.type in ("install", "upgrade"):
        validate_command_token(job.package_id, "package id")
    parts = [
        "powershell",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
        RUNNER_LOCAL_PATH,
        "-Mode",
        {"install": "Install", "upgrade": "Upgrade", "upgrade_all": "UpgradeAll"}[
            job.type
        ],
    ]
    if job.type in ("install", "upgrade"):
        parts.append("-PackageId")
        parts.append(job.package_id)
    close = _close_processes_for(job)
    if close:
        for name in close:
            validate_command_token(name, "process name")
        parts.append("-CloseProcesses")
        parts.append(",".join(close))
    try:
        from .models import WingetSettings

        retention = WingetSettings.load().log_retention_days
        if retention and retention != DEFAULT_LOG_RETENTION_DAYS:
            validate_command_token(str(retention), "log retention days")
            parts.append("-LogRetentionDays")
            parts.append(str(retention))
    except Exception:
        logger.debug("winget: could not read log retention setting", exc_info=True)
    command = " ".join(parts)
    if len(command) > 200:
        raise ValueError(
            f"runner command exceeds the 200-char core limit ({len(command)} chars); "
            "shorten the package id or the close-process list"
        )
    return command


@transaction.atomic
def build_deployment_package(job, file_entry, runner_file_name="Invoke-WingetAction.ps1"):
    """Create the deployment Package + Actions + one Result per target asset.

    `file_entry` is a filemanager.FileManager row holding the (compressed)
    runner script; it is attached to the STORE action so the package is
    self-contained.
    """
    asset_ids = job.asset_ids or resolve_target_assets(job)
    job.asset_ids = asset_ids

    package = Package.objects.create(
        name=f"Winget {job.type} {job.package_id or 'all'} #{job.id}",
        description=(
            f"Generated by the winget extension (job #{job.id}). "
            f"Type: {job.type}, target: {job.target_type} {job.target_ids}"
        ),
        target_os="WIN",
    )

    DeploymentAction.objects.create(
        package=package,
        name="Store winget runner",
        priority=1,
        action_type="STORE",
        command=RUNNER_DEST_DIR,
        file=file_entry,
        original_file_name=runner_file_name,
    )
    DeploymentAction.objects.create(
        package=package,
        name="Run winget action",
        priority=2,
        action_type="EXEC",
        command=runner_command(job),
        file=None,
        original_file_name=None,
    )

    assets = InventoryBase.objects.filter(id__in=asset_ids)
    for asset in assets:
        Result.objects.create(
            package=package,
            asset=asset,
            name=f"Winget {job.type} {job.package_id or 'all'}",
            status=1,  # waiting notification
            comment="",
        )

    job.deployment_package = package
    job.status = "assigned"
    job.close_processes = _close_processes_for(job)
    job.result_summary = {
        "targets": len(asset_ids),
        "package_created": timezone.now().isoformat(),
    }
    job.save()
    logger.info("winget job %s created deployment package %s", job.id, package.id)
    return package


def create_job(type_, package_id, target_type, target_ids, user=None, automated=False):
    job = WingetJob.objects.create(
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
    """Aggregate deployment Results into the job status."""
    if not job.deployment_package_id:
        return job.status
    results = Result.objects.filter(package=job.deployment_package)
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
