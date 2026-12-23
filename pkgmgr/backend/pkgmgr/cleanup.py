"""Retention cleanup for winget-generated deployment packages.

Every winget job creates one deployment package (one Result row per target
machine) so each job's status can be aggregated independently - but without
cleanup the OCS installation accumulates packages forever. This module
removes winget-generated packages (and their jobs) older than the
configured retention, plus orphaned script file entries.

Safe by construction:
- only packages whose job is in a terminal state (done/failed/partial) are
  removed, or winget-named packages with no job at all;
- each package owns its script file entry (no sharing), so the core's
  delete cascade cannot affect other packages;
- never touches packages the deployment UI created manually.
"""

import logging
from datetime import timedelta

from django.utils import timezone

from .models import PkgJob, PkgSettings

logger = logging.getLogger("extensions.pkgmgr")

# winget-generated package names all start with this prefix (services.py)
PACKAGE_NAME_PREFIX = "PkgMgr "
TERMINAL_JOB_STATES = ("done", "failed", "partial")


def cleanup_packages(retention_days=None, dry_run=False):
    """Delete winget packages/jobs older than the retention.

    Returns a dict with the deletion counts.
    """
    from deployment.action.models import DeploymentAction
    from deployment.package.models import Package
    from filemanager.models import FileManager

    if retention_days is None:
        retention_days = PkgSettings.load().package_retention_days
    cutoff = timezone.now() - timedelta(days=retention_days)

    stats = {
        "retention_days": retention_days,
        "packages_deleted": 0,
        "jobs_deleted": 0,
        "file_entries_deleted": 0,
    }

    # 1. jobs in a terminal state older than the cutoff: delete their
    #    package, then the (now audit-only) job row itself
    stale_jobs = PkgJob.objects.filter(
        created_at__lt=cutoff, status__in=TERMINAL_JOB_STATES
    ).prefetch_related("deployment_packages")
    for job in stale_jobs:
        pkgs = list(job.deployment_packages.all())
        if dry_run:
            logger.info("pkgmgr cleanup: would delete job %s (%s)", job.id, [p.id for p in pkgs])
        else:
            for package in pkgs:
                package.delete()
                stats["packages_deleted"] += 1
            job.delete()
            stats["jobs_deleted"] += 1
        if dry_run:
            stats["packages_deleted"] += len(pkgs)

    # 2. pkgmgr-named packages without any job row (orphans from older
    #    installations or manual deletion of jobs)
    referenced = set(
        PkgJob.objects.values_list("deployment_packages__id", flat=True)
    )
    jobless = Package.objects.filter(name__startswith=PACKAGE_NAME_PREFIX).exclude(
        id__in=referenced
    )
    for package in jobless:
        # the core stores date_created on packages
        created = getattr(package, "date_created", None)
        if created and created >= cutoff:
            continue
        if not dry_run:
            package.delete()
        stats["packages_deleted"] += 1

    # 3. orphaned script file entries (not referenced by any action, older
    #    than 1h so in-flight transactions are never touched)
    orphan_cutoff = timezone.now() - timedelta(hours=1)
    orphans = FileManager.objects.filter(
        name__in=("winget-runner.ps1", "runner.sh", "brew-runner.sh"),
        created_at__lt=orphan_cutoff,
    ).exclude(id__in=DeploymentAction.objects.values_list("file_id", flat=True))
    if dry_run:
        stats["file_entries_deleted"] = orphans.count()
    else:
        deleted, _ = orphans.delete()
        stats["file_entries_deleted"] = deleted

    if stats["packages_deleted"] or stats["file_entries_deleted"]:
        logger.info("winget cleanup: %s", stats)
    return stats
