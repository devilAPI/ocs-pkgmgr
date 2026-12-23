"""Scheduled auto-upgrade task + scheduler row management.

The core automation runner (`manage.py automation`) imports
`automation.tasks.<Scheduler.name>` — a core package an extension cannot add
files to. We therefore register our task module at runtime under that dotted
name (sys.modules) from AppConfig.ready(): no core file is modified, and the
platform scheduler/history/Settings UI treat the task like any core one.
See docs/FINDINGS.md (d).
"""

import logging

from automation.scheduler.models import Scheduler
from django.utils import timezone

logger = logging.getLogger("extensions.pkgmgr")

TASK_NAME = "pkgmgrAutoUpgrade"

# Scheduler row names this extension owns. The uninstall path
# (install.sh --uninstall) disables/removes exactly these rows through
# disable_owned_scheduler_rows() before the app folder is removed, so
# protected automation tasks cannot keep importing a deleted extension.
# The filter is exact-name only: another extension's rows (e.g.
# windows-update) are never matched.
OWNED_SCHEDULER_NAMES = (TASK_NAME, "pkgmgrInventoryIngest")


def disable_owned_scheduler_rows():
    """Disable + delete ONLY this extension's own Scheduler rows.

    Extension-owned cleanup contract for uninstall: called by install.sh
    before the app is removed. Returns the list of affected row names.
    Never touches rows owned by other extensions (exact-name filter).
    """
    from automation.scheduler.models import Scheduler

    affected = []
    for name in OWNED_SCHEDULER_NAMES:
        rows = Scheduler.objects.filter(name=name)
        for row in rows:
            row.active = False
            row.save(update_fields=["active"])
            affected.append(name)
        rows.delete()
    return affected

# max targets per generated package: keeps each transaction bounded on
# large fleets (one package + one Result row per target)
CHUNK_SIZE = 500

# re-entrancy lock: overlapping scheduler runs (stale row + manual "Run
# now", or two schedulers) must not double-create upgrade jobs. The TTL
# is a failsafe for a run dying without reaching the finally release.
AUTO_UPGRADE_LOCK_KEY = "pkgmgr_auto_upgrade_running"
AUTO_UPGRADE_LOCK_TTL = 6 * 3600


def run_auto_upgrade():
    """Find machines with pending upgrades in the configured scope, create
    upgrade_all jobs and their deployment packages.

    Re-entrancy: a cache lock guards the run; a second invocation while
    one is running logs and returns immediately.

    Failsafe: every chunk is built independently and an error marks only
    that chunk's job failed; the task never raises to the scheduler.
    """
    from .models import PkgSettings

    settings = PkgSettings.load()
    if not settings.auto_upgrade_enabled:
        logger.info("pkgmgr auto-upgrade disabled, skipping")
        return {"created": 0, "skipped": "disabled"}

    from django.core.cache import cache

    if not cache.add(AUTO_UPGRADE_LOCK_KEY, 1, AUTO_UPGRADE_LOCK_TTL):
        logger.info("pkgmgr auto-upgrade: another run holds the lock, skipping")
        return {"created": 0, "skipped": "already running"}
    try:
        return _run_auto_upgrade_locked(settings)
    finally:
        cache.delete(AUTO_UPGRADE_LOCK_KEY)


def _run_auto_upgrade_locked(settings):
    """Body of run_auto_upgrade, executed under the re-entrancy lock."""
    from asset.asset_group.models import AssetGroup

    from .ingestion import ingest_all_stale, prune_stale
    from .models import PkgJob, PkgMachineState
    from .services import build_deployment_packages
    from .views import _runner_entries_for

    # refresh inventory-derived pending state first; drop stale rows
    ingest_all_stale()
    try:
        pruned = prune_stale()
    except Exception:
        pruned = None
        logger.exception("pkgmgr prune_stale failed during auto-upgrade")

    states = PkgMachineState.objects.filter(
        pm_available=True, pending_upgrade_count__gt=0
    ).select_related("asset")
    if settings.auto_upgrade_scope_type in ("tag", "multi_tag"):
        group_ids = settings.auto_upgrade_scope_ids or []
        try:
            allowed = set(
                AssetGroup.objects.filter(id__in=group_ids)
                .values_list("assets__id", flat=True)
            )
        except Exception:
            # a corrupt settings row must not crash every scheduled run:
            # fail closed (skip the run) rather than upgrade nothing
            logger.exception(
                "pkgmgr auto-upgrade: could not resolve the asset-group "
                "scope %r; skipping this run",
                group_ids,
            )
            return {"created": 0, "skipped": "scope resolution failed"}
        states = [s for s in states if s.asset_id in allowed]

    targets = [s.asset_id for s in states]
    if not targets:
        return {"created": 0, "reason": "no machines with pending upgrades"}

    created, failed = 0, 0
    created_jobs = []
    for chunk in (targets[i:i + CHUNK_SIZE] for i in range(0, len(targets), CHUNK_SIZE)):
        job = PkgJob.objects.create(
            type="upgrade_all",
            target_type="machine",
            target_ids=chunk,
            asset_ids=chunk,
            automated=True,
            status="pending",
        )
        try:
            file_entries = _runner_entries_for(job.asset_ids)
            build_deployment_packages(job, file_entries)
            created += 1
            created_jobs.append(job)
        except Exception:
            logger.exception(
                "pkgmgr auto-upgrade: package creation failed for job %s",
                job.id,
            )
            job.status = "failed"
            job.result_summary = {"error": "package creation failed; see server logs"}
            job.save(update_fields=["status", "result_summary", "updated_at"])
            failed += 1
    result = {"created": created, "targets": len(targets), "pruned": pruned}
    if failed:
        result["failed"] = failed

    # failure notification (opt-in): refresh job statuses from deployment
    # results and email the configured recipient when anything failed
    try:
        from .services import refresh_job_status

        for job in created_jobs:
            refresh_job_status(job)
        if settings.auto_upgrade_notify_enabled and settings.auto_upgrade_notify_email:
            failed_jobs = [
                j for j in created_jobs if j.status in ("failed", "partial")
            ] + list(
                PkgJob.objects.filter(
                    automated=True, status__in=("failed", "partial"),
                    created_at__date=timezone.localdate(),
                ).exclude(id__in=[j.id for j in created_jobs])
            )
            if failed or failed_jobs:
                _notify_failure(settings, failed_jobs, failed, created, len(targets))
            result["notified"] = bool(failed or failed_jobs)
    except Exception:
        logger.exception("pkgmgr auto-upgrade: notification failed")

    # retention cleanup so automated runs do not accumulate packages
    try:
        from .cleanup import cleanup_packages

        stats = cleanup_packages()
        if stats["packages_deleted"]:
            result["cleaned_packages"] = stats["packages_deleted"]
    except Exception:
        logger.exception("pkgmgr auto-upgrade: cleanup failed")

    return result


def _notify_failure(settings, failed_jobs, build_failures, packages_created, targets):
    """Best-effort email about failed automated upgrades; never raises."""
    from django.core.mail import send_mail

    lines = [
        "The winget extension auto-upgrade run had failures.",
        "",
        f"Targets with pending upgrades: {targets}",
        f"Packages created: {packages_created}",
        f"Package build failures: {build_failures}",
    ]
    if failed_jobs:
        lines.append("")
        lines.append("Failed / partial jobs:")
        for job in failed_jobs:
            summary = job.result_summary or {}
            lines.append(
                f"  - Job #{job.id} [{job.status}] "
                f"targets={len(job.asset_ids or [])} "
                f"success={summary.get('success', '?')} "
                f"errors={summary.get('errors', '?')} "
                f"{(summary.get('error') or '')[:200]}"
            )
    lines.append("")
    lines.append("See the OCS console > Winget > Jobs for details and retry options.")
    send_mail(
        subject="[OCS winget] automatic upgrade run reported failures",
        message="\n".join(lines),
        from_email=None,  # server default (DEFAULT_FROM_EMAIL)
        recipient_list=[settings.auto_upgrade_notify_email],
        fail_silently=True,
    )
    logger.info(
        "pkgmgr auto-upgrade: failure notification sent to %s",
        settings.auto_upgrade_notify_email,
    )


class PkgmgrAutoUpgradeTask:
    """Task class conforming to automation.tasks.AbstractTask."""

    def execute(self):
        return run_auto_upgrade()


def sync_scheduler_row(settings=None):
    """Create/activate/deactivate the Scheduler row for the auto-upgrade."""
    from .models import PkgSettings

    if settings is None:
        settings = PkgSettings.load()
    row = Scheduler.objects.filter(name=TASK_NAME).first()
    if settings.auto_upgrade_enabled:
        defaults = {
            "description": "Winget extension: automatic upgrades of pending packages",
            "active": True,
            "recurrence": settings.auto_upgrade_recurrence or "daily",
            "hour": settings.auto_upgrade_hour,
            "is_protected": True,
            "last_execution": row.last_execution if row else None,
        }
        # day_of_week / day_of_month only apply to their recurrence; pass
        # them only then so the core's own scheduling rules stay in charge
        if defaults["recurrence"] == "weekly":
            defaults["day_of_week"] = settings.auto_upgrade_day_of_week
        elif defaults["recurrence"] == "monthly":
            defaults["day_of_month"] = settings.auto_upgrade_day_of_month
        Scheduler.objects.update_or_create(name=TASK_NAME, defaults=defaults)
    elif row:
        # keep the configured schedule in sync even while disabled, so a
        # later re-enable does not silently run at the previous time
        row.active = False
        row.is_protected = False
        row.recurrence = settings.auto_upgrade_recurrence or "daily"
        row.hour = settings.auto_upgrade_hour
        if row.recurrence == "weekly":
            row.day_of_week = settings.auto_upgrade_day_of_week
        if row.recurrence == "monthly":
            row.day_of_month = settings.auto_upgrade_day_of_month
        row.save()
