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

logger = logging.getLogger("extensions.winget")

TASK_NAME = "wingetAutoUpgrade"

# max targets per generated package: keeps each transaction bounded on
# large fleets (one package + one Result row per target)
CHUNK_SIZE = 500


def run_auto_upgrade():
    """Find machines with pending upgrades in the configured scope, create
    upgrade_all jobs and their deployment packages.

    Failsafe: every chunk is built independently and an error marks only
    that chunk's job failed; the task never raises to the scheduler.
    """
    from asset.asset_group.models import AssetGroup

    from .ingestion import ingest_all_stale, prune_stale
    from .models import WingetJob, WingetMachineState, WingetSettings
    from .services import build_deployment_package
    from .views import RUNNER_FILE, _store_script

    settings = WingetSettings.load()
    if not settings.auto_upgrade_enabled:
        logger.info("winget auto-upgrade disabled, skipping")
        return {"created": 0, "skipped": "disabled"}

    # refresh inventory-derived pending state first; drop stale rows
    ingest_all_stale()
    try:
        pruned = prune_stale()
    except Exception:
        pruned = None
        logger.exception("winget prune_stale failed during auto-upgrade")

    states = WingetMachineState.objects.filter(
        winget_available=True, pending_upgrade_count__gt=0
    ).select_related("asset")
    if settings.auto_upgrade_scope_type in ("tag", "multi_tag"):
        group_ids = settings.auto_upgrade_scope_ids or []
        allowed = set(
            AssetGroup.objects.filter(id__in=group_ids)
            .values_list("assets__id", flat=True)
        )
        states = [s for s in states if s.asset_id in allowed]

    targets = [s.asset_id for s in states]
    if not targets:
        return {"created": 0, "reason": "no machines with pending upgrades"}

    created, failed = 0, 0
    for chunk in (targets[i:i + CHUNK_SIZE] for i in range(0, len(targets), CHUNK_SIZE)):
        job = WingetJob.objects.create(
            type="upgrade_all",
            target_type="machine",
            target_ids=chunk,
            asset_ids=chunk,
            automated=True,
            status="pending",
        )
        try:
            build_deployment_package(job, _store_script(RUNNER_FILE), RUNNER_FILE)
            created += 1
        except Exception:
            logger.exception(
                "winget auto-upgrade: package creation failed for job %s",
                job.id,
            )
            job.status = "failed"
            job.result_summary = {"error": "package creation failed; see server logs"}
            job.save(update_fields=["status", "result_summary", "updated_at"])
            failed += 1
    result = {"created": created, "targets": len(targets), "pruned": pruned}
    if failed:
        result["failed"] = failed
    return result


class WingetAutoUpgradeTask:
    """Task class conforming to automation.tasks.AbstractTask."""

    def execute(self):
        return run_auto_upgrade()


def sync_scheduler_row(settings=None):
    """Create/activate/deactivate the Scheduler row for the auto-upgrade."""
    from .models import WingetSettings

    if settings is None:
        settings = WingetSettings.load()
    row = Scheduler.objects.filter(name=TASK_NAME).first()
    if settings.auto_upgrade_enabled:
        Scheduler.objects.update_or_create(
            name=TASK_NAME,
            defaults={
                "description": "Winget extension: automatic upgrades of pending packages",
                "active": True,
                "recurrence": "daily",
                "hour": settings.auto_upgrade_hour,
                "is_protected": True,
                "last_execution": row.last_execution if row else None,
            },
        )
    elif row:
        # keep the configured hour in sync even while disabled, so a later
        # re-enable does not silently run at the previous time
        row.active = False
        row.is_protected = False
        row.hour = settings.auto_upgrade_hour
        row.save(update_fields=["active", "is_protected", "hour"])
