"""Scheduled inventory ingestion and independent auto-upgrade automation."""

from collections import defaultdict
from contextlib import contextmanager
import logging

from automation.scheduler.models import Scheduler
from django.db import connection, transaction
from django.utils import timezone

from .models import PkgJob, PkgSettings

logger = logging.getLogger("extensions.pkgmgr")

TASK_NAME = "pkgmgrAutoUpgrade"
INVENTORY_TASK_NAME = "pkgmgrInventoryIngest"
QUICK_SCAN_TASK_NAME = "pkgmgrQuickScan"
CHUNK_SIZE = 500
# A signed bigint key in the pkgmgr-owned automation namespace.
AUTO_UPGRADE_LOCK_ID = 731942

# Exact scheduler row names owned by this extension. install.sh calls the
# helper below before removing the app so protected tasks cannot keep
# importing a deleted extension; other extensions' rows are never matched.
OWNED_SCHEDULER_NAMES = (TASK_NAME, INVENTORY_TASK_NAME, QUICK_SCAN_TASK_NAME)


def disable_owned_scheduler_rows():
    """Disable and delete only pkgmgr's own Scheduler rows."""
    affected = []
    for name in OWNED_SCHEDULER_NAMES:
        rows = Scheduler.objects.filter(name=name)
        for row in rows:
            row.active = False
            row.save(update_fields=["active"])
            affected.append(name)
        rows.delete()
    return affected


@contextmanager
def postgresql_advisory_lock(lock_id=AUTO_UPGRADE_LOCK_ID):
    """Hold a database-wide re-entrancy lock, never a LocMem cache lock.

    PostgreSQL session advisory locks are released in ``finally`` on the same
    connection.  The non-PostgreSQL branch is only a test/development fallback
    using a row lock; production OCS PostgreSQL always takes the branch above.
    """

    if connection.vendor == "postgresql":
        cursor = connection.cursor()
        try:
            cursor.execute("SELECT pg_try_advisory_lock(%s)", [lock_id])
            acquired = bool(cursor.fetchone()[0])
        finally:
            cursor.close()
        if not acquired:
            yield False
            return
        try:
            yield True
        finally:
            try:
                cursor = connection.cursor()
                try:
                    cursor.execute("SELECT pg_advisory_unlock(%s)", [lock_id])
                finally:
                    cursor.close()
            except Exception:
                # Never mask the body's error with an unlock failure; the
                # session-level lock is also released when the connection
                # is recycled or closed.
                logger.warning(
                    "pkgmgr auto-upgrade: advisory lock unlock failed",
                    exc_info=True,
                )
        return

    # SQLite/local test runs cannot execute pg_try_advisory_lock.  Keep the
    # fallback transactional and database-backed rather than reintroducing a
    # process-local cache lock which would be unsafe on the production rig.
    with transaction.atomic():
        locked = PkgSettings.objects.select_for_update().filter(pk=1).first()
        if locked is None:
            yield False
            return
        yield True


def run_inventory_ingest():
    """Entry point for the always-active hourly inventory scheduler row."""

    from .ingestion import ingest_all_stale

    from deployment.result.models import Result

    ingested = ingest_all_stale()
    # Orphaned runner/repo-definition FileManager rows are collected here,
    # not on every store call (see storage.store_script).
    try:
        from .cleanup import collect_orphan_file_entries

        collect_orphan_file_entries()
    except Exception:
        logger.exception("pkgmgr: orphaned file entry collection failed")
    # New agents: reconcile the collector bootstrap packages against every
    # OS-matching asset so machines that joined the fleet after the last
    # manual setup run receive the collectors automatically. Idempotent by
    # design: existing successful Results are never reset, only missing
    # pending rows are created (pkgmgr_setup --bootstrap-only --assign-to-all).
    bootstrap_assigned = 0
    try:
        from django.core.management import call_command

        before, after = Result.objects.count(), None
        call_command("pkgmgr_setup", "--bootstrap-only", "--assign-to-all")
        after = Result.objects.count()
        bootstrap_assigned = max(0, (after or before) - before)
        if bootstrap_assigned:
            logger.info(
                "pkgmgr: bootstrap auto-assignment created %d Result row(s)",
                bootstrap_assigned,
            )
    except Exception:
        logger.exception("pkgmgr: bootstrap auto-assignment failed")
    return {
        "ingested": ingested,
        "bootstrap_assigned": bootstrap_assigned,
        "task": INVENTORY_TASK_NAME,
    }


def _scope_asset_ids(settings):
    """Resolve every supported automation scope, failing closed on bad input."""

    from .services import TARGET_TYPES, TAG_TARGET_TYPES, resolve_target_assets

    scope_type = settings.auto_upgrade_scope_type
    scope_ids = settings.auto_upgrade_scope_ids
    if scope_type not in TARGET_TYPES:
        raise ValueError("invalid auto-upgrade scope type")
    if not isinstance(scope_ids, list) or not scope_ids:
        raise ValueError("auto-upgrade scope requires a non-empty list")
    if scope_type in TAG_TARGET_TYPES:
        # tag scopes hold tag values (strings), the rest hold ids
        if any(not isinstance(value, str) for value in scope_ids):
            raise ValueError("a tag scope requires a non-empty list of tag values")
    elif any(
        not isinstance(value, int) or isinstance(value, bool) for value in scope_ids
    ):
        raise ValueError("this scope requires a non-empty list of integer ids")
    candidate = PkgJob(target_type=scope_type, target_ids=scope_ids)
    return resolve_target_assets(candidate, strict=True)


def run_auto_upgrade(asset_ids=None):
    """Run auto-upgrade under the PostgreSQL advisory lock.

    ``asset_ids`` is the already resolved scope for a manual HTTP run.  The
    scheduled task leaves it None and resolves the configured scope itself.
    """

    settings = PkgSettings.load()
    if not settings.auto_upgrade_enabled:
        logger.info("pkgmgr auto-upgrade disabled, skipping")
        return {"created": 0, "skipped": "disabled"}
    try:
        with postgresql_advisory_lock() as acquired:
            if not acquired:
                logger.info("pkgmgr auto-upgrade: another run holds the lock, skipping")
                return {"created": 0, "skipped": "already running"}
            return _run_auto_upgrade_locked(settings, asset_ids=asset_ids)
    except Exception as exc:
        # A scheduler invocation gets an explicit failed result; no exception
        # is converted into a partially successful silent run.
        logger.exception("pkgmgr auto-upgrade failed")
        return {"created": 0, "skipped": "failed", "error": str(exc)[:2000]}


def _run_auto_upgrade_locked(settings, asset_ids=None):
    """Create independent per-manager jobs for the resolved scope."""

    from .ingestion import ingest_all_stale, prune_stale
    from .models import PkgMachineState
    from .services import (
        build_deployment_packages,
        create_job,
        prepare_job_build,
        runner_entries_for,
    )

    try:
        configured_ids = set(_scope_asset_ids(settings))
        if asset_ids is not None and set(asset_ids) != configured_ids:
            raise ValueError("resolved automation scope changed before execution")
        allowed_ids = configured_ids if asset_ids is None else set(asset_ids)
    except Exception as exc:
        logger.warning("pkgmgr auto-upgrade invalid scope: %s", exc)
        return {"created": 0, "skipped": "invalid scope", "error": str(exc)[:2000]}

    # Auto-upgrade may only ingest/prune/refresh inside its resolved scope.
    # The independent hourly inventory task remains the fleet-wide path.
    ingest_all_stale(asset_ids=allowed_ids)
    try:
        pruned = prune_stale(asset_ids=allowed_ids)
    except Exception:
        pruned = None
        logger.exception("pkgmgr prune_stale failed during auto-upgrade")

    states = (
        PkgMachineState.objects.filter(
            asset_id__in=allowed_ids,
            pm_available=True,
            pending_upgrade_count__gt=0,
            last_error="",
        )
        .defer("last_payload")
        .select_related("asset")
        .order_by("manager", "asset_id")
    )
    by_manager = defaultdict(list)
    for state in states:
        if not state.manager:
            logger.warning("pkgmgr auto-upgrade: blank manager state skipped")
            continue
        by_manager[state.manager].append(state.asset_id)
    if not by_manager:
        return {"created": 0, "reason": "no machines with pending upgrades", "pruned": pruned}

    # Refuse an unknown OS anywhere in the scope before creating the first
    # job.  Provider/OS compatibility is checked again for each manager job.
    from .services import group_assets_by_os

    all_targets = sorted({asset_id for ids in by_manager.values() for asset_id in ids})
    group_assets_by_os(all_targets)

    created, failed = 0, 0
    created_jobs = []
    manager_counts = {}
    for manager, target_ids in sorted(by_manager.items()):
        target_ids = sorted(set(target_ids))
        manager_counts[manager] = len(target_ids)
        for offset in range(0, len(target_ids), CHUNK_SIZE):
            chunk = target_ids[offset : offset + CHUNK_SIZE]
            job = None
            try:
                job = create_job(
                    "upgrade_all",
                    "",
                    "machine",
                    chunk,
                    automated=True,
                    manager=manager,
                )
                # Preflight every command before storing scripts or inserting
                # packages.  The same reviewed close map is passed to build.
                context = prepare_job_build(job)
                # Reuse the validated OS grouping instead of classifying the
                # targets a second time per chunk.
                files = runner_entries_for(
                    job.asset_ids, manager=job.manager, groups=context["groups"]
                )
                build_deployment_packages(
                    job,
                    files,
                    close_map=context["close_map"],
                    expected_asset_ids=chunk,
                    settings_obj=context["settings"],
                    groups=context["groups"],
                )
                created += 1
                created_jobs.append(job)
            except Exception as exc:
                failed += 1
                logger.exception("pkgmgr auto-upgrade: package creation failed for %s", manager)
                if job is not None:
                    job.status = "failed"
                    job.result_summary = {
                        "error": str(exc)[:2000] or "package creation failed"
                    }
                    job.save(update_fields=["status", "result_summary", "updated_at"])

    result = {
        "created": created,
        "targets": len(all_targets),
        "managers": manager_counts,
        "pruned": pruned,
    }
    if failed:
        result["failed"] = failed

    try:
        from .services import refresh_job_status

        for job in created_jobs:
            refresh_job_status(job)
        if settings.auto_upgrade_notify_enabled and settings.auto_upgrade_notify_email:
            historical_jobs = PkgJob.objects.filter(
                automated=True,
                status__in=("failed", "partial"),
                created_at__date=timezone.localdate(),
            ).exclude(id__in=[job.id for job in created_jobs])
            failed_jobs = [
                job for job in created_jobs if job.status in ("failed", "partial")
            ] + [
                job
                for job in historical_jobs
                if job.asset_ids and set(job.asset_ids).issubset(allowed_ids)
            ]
            if failed or failed_jobs:
                _notify_failure(settings, failed_jobs, failed, created, len(all_targets))
            result["notified"] = bool(failed or failed_jobs)
    except Exception:
        logger.exception("pkgmgr auto-upgrade: notification failed")

    try:
        from .cleanup import cleanup_packages

        stats = cleanup_packages(asset_ids=allowed_ids)
        if stats["packages_deleted"]:
            result["cleaned_packages"] = stats["packages_deleted"]
    except Exception:
        logger.exception("pkgmgr auto-upgrade: cleanup failed")
    return result


def _notify_failure(settings, failed_jobs, build_failures, packages_created, targets):
    """Best-effort email about failed automated upgrades; never raises."""

    from django.core.mail import send_mail

    lines = [
        "The PkgMgr extension auto-upgrade run had failures.",
        "",
        f"Targets with pending upgrades: {targets}",
        f"Packages created: {packages_created}",
        f"Package build failures: {build_failures}",
    ]
    if failed_jobs:
        lines.extend(["", "Failed / partial jobs:"])
        for job in failed_jobs:
            summary = job.result_summary or {}
            lines.append(
                f"  - Job #{job.id} [{job.status}] manager={job.manager} "
                f"targets={len(job.asset_ids or [])} "
                f"success={summary.get('success', '?')} "
                f"errors={summary.get('errors', '?')} "
                f"{(summary.get('error') or '')[:200]}"
            )
    lines.extend(["", "See the OCS console > PkgMgr > Jobs for details and retry options."])
    send_mail(
        subject="[OCS PkgMgr] automatic upgrade run reported failures",
        message="\n".join(lines),
        from_email=None,
        recipient_list=[settings.auto_upgrade_notify_email],
        fail_silently=True,
    )


class PkgmgrAutoUpgradeTask:
    def execute(self):
        return run_auto_upgrade()


class PkgmgrInventoryIngestTask:
    def execute(self):
        return run_inventory_ingest()


class PkgmgrQuickScanTask:
    """Assign the lightweight package scan to machines with stale data."""

    def execute(self):
        from .quickscan import run_quick_scan

        return run_quick_scan()


def _scheduler_defaults(settings, row, inventory=False, quick_scan=False):
    if quick_scan:
        return {
            "description": (
                "PkgMgr: assign the lightweight package scan to machines whose "
                "package data is older than the configured age"
            ),
            "active": bool(settings.quick_scan_enabled),
            "recurrence": "hourly",
            "hour": None,
            "day_of_week": None,
            "day_of_month": None,
            "is_protected": False,
        }
    if inventory:
        return {
            "description": "PkgMgr: hourly ingestion of changed inventory sections",
            "active": True,
            "recurrence": "hourly",
            "hour": None,
            "day_of_week": None,
            "day_of_month": None,
            "is_protected": True,
        }
    defaults = {
        "description": "PkgMgr: automatic upgrades of pending packages",
        "active": bool(settings.auto_upgrade_enabled),
        "recurrence": settings.auto_upgrade_recurrence or "daily",
        "hour": settings.auto_upgrade_hour,
        "day_of_week": None,
        "day_of_month": None,
        "is_protected": bool(settings.auto_upgrade_enabled),
    }
    if defaults["recurrence"] == "weekly":
        defaults["day_of_week"] = settings.auto_upgrade_day_of_week
    elif defaults["recurrence"] == "monthly":
        defaults["day_of_month"] = settings.auto_upgrade_day_of_month
    return defaults


def sync_scheduler_row(settings=None):
    """Synchronize separate inventory and auto-upgrade Scheduler rows."""

    settings = settings or PkgSettings.load()
    for name, inventory, quick_scan in (
        (INVENTORY_TASK_NAME, True, False),
        (TASK_NAME, False, False),
        (QUICK_SCAN_TASK_NAME, False, True),
    ):
        row = Scheduler.objects.filter(name=name).first()
        Scheduler.objects.update_or_create(
            name=name,
            defaults=_scheduler_defaults(
                settings, row, inventory=inventory, quick_scan=quick_scan
            ),
        )


def automation_status(request=None):
    """Lightweight status for GET /pkgmgr/automation/ (one settings load)."""

    settings = PkgSettings.load()
    rows = {
        row.name: row
        for row in Scheduler.objects.filter(name__in=OWNED_SCHEDULER_NAMES)
    }
    scheduler = rows.get(TASK_NAME)
    inventory_scheduler = rows.get(INVENTORY_TASK_NAME)
    quick_scan_scheduler = rows.get(QUICK_SCAN_TASK_NAME)
    last_jobs = PkgJob.objects.filter(automated=True).order_by("-created_at")
    if request is not None:
        from asset.inventory_base.scope import visible_asset_ids_for

        if visible_asset_ids_for(request) is not None:
            # Do not expose other users' automated job details to scoped users.
            last_jobs = last_jobs.filter(created_by=request.user)
    last_job = last_jobs.first()
    return {
        "enabled": bool(
            scheduler and scheduler.active and settings.auto_upgrade_enabled
        ),
        "scope_type": settings.auto_upgrade_scope_type,
        "scope_ids": settings.auto_upgrade_scope_ids or [],
        "hour": scheduler.hour if scheduler else None,
        "recurrence": scheduler.recurrence if scheduler else None,
        "day_of_week": scheduler.day_of_week if scheduler else None,
        "day_of_month": scheduler.day_of_month if scheduler else None,
        "last_execution": scheduler.last_execution if scheduler else None,
        "last_job": None
        if not last_job
        else {
            "id": last_job.id,
            "status": last_job.status,
            "manager": last_job.manager,
            "created_at": last_job.created_at,
            "targets": len(last_job.asset_ids or []),
            "summary": last_job.result_summary,
        },
        "quick_scan": {
            "enabled": bool(settings.quick_scan_enabled),
            "active": bool(quick_scan_scheduler and quick_scan_scheduler.active),
            "recurrence": quick_scan_scheduler.recurrence
            if quick_scan_scheduler
            else None,
            "max_age_hours": settings.quick_scan_max_age_hours,
            "last_execution": quick_scan_scheduler.last_execution
            if quick_scan_scheduler
            else None,
        },
        "inventory_ingest": {
            "active": bool(inventory_scheduler and inventory_scheduler.active),
            "recurrence": inventory_scheduler.recurrence if inventory_scheduler else None,
            "last_execution": inventory_scheduler.last_execution
            if inventory_scheduler
            else None,
        },
    }
