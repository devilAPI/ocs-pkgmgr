"""Retention cleanup for pkgmgr-generated deployment packages.

No package is deleted while any of its core Result rows is pending.  This is
checked both during candidate selection and again under a row lock immediately
before deletion, including jobless repository rollout packages.
"""

from datetime import timedelta
import logging

from django.db import transaction
from django.db.models import Exists, OuterRef, Q
from django.utils import timezone

from .models import PkgJob, PkgSettings
from .storage import PKGMGR_FILE_LINKED_MODEL

logger = logging.getLogger("extensions.pkgmgr")

PACKAGE_NAME_PREFIX = "PkgMgr "
BOOTSTRAP_PACKAGE_NAMES = (
    "PkgMgr collector bootstrap [WIN]",
    "PkgMgr collector bootstrap [LIN]",
    "PkgMgr collector bootstrap [MAC]",
)
TERMINAL_JOB_STATES = ("done", "failed", "partial")
SCRIPT_FILE_NAMES = (
    "win/winget-runner.ps1",
    "win/brew-runner.ps1",
    "linux/runner.sh",
    "macos/brew-runner.sh",
    "win/repo-add.ps1",
    "linux/repo-add.sh",
)
REPO_DEF_PREFIX = "pkgmgr-repo-"


def _pending_q():
    # Result.status is normally non-null; the explicit null arm keeps the
    # safety rule fail-closed if a legacy/corrupt row contains NULL.
    return Q(status__isnull=True) | ~Q(status__in=(0, 3))


def _has_pending_results(package_id):
    from deployment.result.models import Result

    return Result.objects.filter(package_id=package_id).filter(_pending_q()).exists()


def _stats(retention_days, dry_run):
    return {
        "retention_days": retention_days,
        "dry_run": bool(dry_run),
        "packages_deleted": 0,
        "jobs_deleted": 0,
        "file_entries_deleted": 0,
        "packages_skipped_pending": 0,
        "jobs_skipped_pending": 0,
        "refreshed_jobs": 0,
        "refresh_failed": False,
    }


def _job_in_scope(job, scope):
    if scope is None:
        return True
    assets = set(job.asset_ids or [])
    return bool(assets) and assets.issubset(scope)


def _package_in_scope(package, scope):
    if scope is None:
        return True
    from deployment.result.models import Result

    assets = set(
        Result.objects.filter(package=package)
        .exclude(asset__isnull=True)
        .values_list("asset_id", flat=True)
    )
    # No Results or group-only Results cannot prove that a jobless package is
    # inside the operator's scope, so fail closed and retain it.
    return bool(assets) and assets.issubset(scope)


def collect_orphan_file_entries(dry_run=False):
    """Delete pkgmgr-owned FileManager rows nothing references (>=1h old).

    Only files carrying our explicit ownership marker are eligible; legacy or
    generic rows and other extensions' files never enter this GC path.  This
    used to run on every store_script()/store_content() call; it now lives in
    the cleanup/retention path only.
    """

    from deployment.action.models import DeploymentAction
    from filemanager.models import FileManager

    orphan_cutoff = timezone.now() - timedelta(hours=1)
    orphans = FileManager.objects.filter(
        Q(name__in=SCRIPT_FILE_NAMES) | Q(name__startswith=REPO_DEF_PREFIX),
        linked_model=PKGMGR_FILE_LINKED_MODEL,
        created_at__lt=orphan_cutoff,
    ).exclude(id__in=DeploymentAction.objects.values_list("file_id", flat=True))
    if dry_run:
        return orphans.count()
    deleted, _ = orphans.delete()
    if deleted:
        logger.info("pkgmgr cleanup: collected %d orphaned file entries", deleted)
    return deleted


def cleanup_packages(retention_days=None, dry_run=False, asset_ids=None):
    """Delete eligible old pkgmgr packages/jobs and owned orphan files.

    Dry-run is side-effect free and reports the same eligible counts in the
    existing ``*_deleted`` keys (they mean "would delete" in that mode).
    ``asset_ids`` restricts all package/job writes to a wholly contained
    scope; global orphan-file GC is only performed for the unscoped trusted
    cleanup path.
    """

    from deployment.package.models import Package
    from deployment.result.models import Result

    if retention_days is None:
        retention_days = PkgSettings.load().package_retention_days
    if (
        not isinstance(retention_days, int)
        or isinstance(retention_days, bool)
        or retention_days < 1
    ):
        raise ValueError("retention_days must be a positive integer")
    stats = _stats(retention_days, dry_run)
    scope = None if asset_ids is None else set(asset_ids)
    if scope is not None and not scope:
        return stats
    cutoff = timezone.now() - timedelta(days=retention_days)

    if not dry_run:
        # Refresh before selecting terminal jobs.  If this fails, do not fall
        # back to stale status labels and delete potentially active packages.
        try:
            from .services import refresh_nonterminal_jobs

            stats["refreshed_jobs"] = refresh_nonterminal_jobs(asset_ids=scope)
        except Exception:
            stats["refresh_failed"] = True
            logger.exception("pkgmgr cleanup: status refresh failed; nothing deleted")
            return stats

    # One bounded query for every package with a pending Result replaces
    # the per-package _has_pending_results() calls during candidate
    # selection.  The count is bounded by currently pending results, not by
    # the retention window's package count.
    pending_package_ids = set(
        Result.objects.filter(_pending_q()).values_list("package_id", flat=True)
    )

    stale_jobs = (
        PkgJob.objects.filter(created_at__lt=cutoff, status__in=TERMINAL_JOB_STATES)
        .prefetch_related("deployment_packages")
        .order_by("id")
    )
    for candidate in stale_jobs:
        if not _job_in_scope(candidate, scope):
            continue
        packages = list(candidate.deployment_packages.all())
        pending_packages = [
            package for package in packages if package.id in pending_package_ids
        ]
        if pending_packages:
            stats["jobs_skipped_pending"] += 1
            stats["packages_skipped_pending"] += len(pending_packages)
            continue
        if dry_run:
            stats["packages_deleted"] += len(packages)
            stats["jobs_deleted"] += 1
            continue
        with transaction.atomic():
            job = PkgJob.objects.select_for_update().get(pk=candidate.pk)
            if not _job_in_scope(job, scope):
                continue
            package_ids = list(job.deployment_packages.values_list("id", flat=True))
            locked_packages = list(
                Package.objects.select_for_update().filter(id__in=package_ids)
            )
            # Recheck under the lock with one query for all of the job's
            # packages instead of one query per package.
            still_pending_ids = set(
                Result.objects.filter(package_id__in=package_ids)
                .filter(_pending_q())
                .values_list("package_id", flat=True)
            )
            if still_pending_ids:
                # No package or job in this candidate is touched when any one
                # of its Results is pending.
                stats["jobs_skipped_pending"] += 1
                stats["packages_skipped_pending"] += len(still_pending_ids)
                continue
            for package in locked_packages:
                package.delete()
                stats["packages_deleted"] += 1
            job.delete()
            stats["jobs_deleted"] += 1

    referenced = set(
        PkgJob.objects.exclude(deployment_packages__isnull=True).values_list(
            "deployment_packages__id", flat=True
        )
    )
    referenced.discard(None)
    jobless = (
        Package.objects.filter(name__startswith=PACKAGE_NAME_PREFIX)
        .exclude(name__in=BOOTSTRAP_PACKAGE_NAMES)
        .exclude(id__in=referenced)
        .order_by("id")
    )
    if scope is not None:
        # Prove package scope in SQL instead of one Result query per
        # candidate package.  A jobless package is in scope only when it has
        # at least one concrete asset Result and none outside the scope,
        # matching _package_in_scope()'s fail-closed rule.
        has_assets = Result.objects.filter(
            package=OuterRef("pk"), asset__isnull=False
        )
        has_out_of_scope = Result.objects.filter(
            package=OuterRef("pk"), asset__isnull=False
        ).exclude(asset_id__in=scope)
        jobless = jobless.annotate(
            _pkgmgr_has_assets=Exists(has_assets),
            _pkgmgr_out_of_scope=Exists(has_out_of_scope),
        ).filter(_pkgmgr_has_assets=True, _pkgmgr_out_of_scope=False)
    jobless = jobless.annotate(
        _pkgmgr_pending=Exists(
            Result.objects.filter(package=OuterRef("pk")).filter(_pending_q())
        )
    )
    for candidate in jobless:
        created = getattr(candidate, "date_created", None)
        if not created:
            logger.warning("pkgmgr cleanup: package %s has no date_created; skipping", candidate.id)
            continue
        if created >= cutoff:
            continue
        if candidate._pkgmgr_pending:
            stats["packages_skipped_pending"] += 1
            continue
        if dry_run:
            stats["packages_deleted"] += 1
            continue
        with transaction.atomic():
            package = Package.objects.select_for_update().get(pk=candidate.pk)
            if not _package_in_scope(package, scope):
                continue
            if _has_pending_results(package.id):
                stats["packages_skipped_pending"] += 1
                continue
            package.delete()
            stats["packages_deleted"] += 1

    if scope is None:
        stats["file_entries_deleted"] = collect_orphan_file_entries(
            dry_run=dry_run
        )

    if stats["packages_deleted"] or stats["file_entries_deleted"]:
        logger.info("pkgmgr cleanup: %s", stats)
    return stats
