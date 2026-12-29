"""AppConfig for the PkgMgr extension."""

import logging

from django.apps import AppConfig

logger = logging.getLogger("extensions.pkgmgr")


class PkgmgrConfig(AppConfig):
    default_auto_field = "django.db.models.BigAutoField"
    name = "extensions.pkgmgr"
    verbose_name = "PkgMgr"

    def ready(self):
        # Register our automation task under the core dotted path the
        # automation runner imports (`automation.tasks.<Scheduler.name>`).
        # This is a runtime registration: no core file is modified.
        # See docs/FINDINGS.md (d).
        try:
            import automation.tasks as core_tasks

            from . import automation_task

            # `manage.py automation` resolves the task with
            # import_string("automation.tasks.<Scheduler.name>") and then
            # instantiates it: expose both task classes as attributes of the
            # core package module. Runtime-only, no core file modified.
            setattr(
                core_tasks,
                automation_task.TASK_NAME,
                automation_task.PkgmgrAutoUpgradeTask,
            )
            setattr(
                core_tasks,
                automation_task.INVENTORY_TASK_NAME,
                automation_task.PkgmgrInventoryIngestTask,
            )
            setattr(
                core_tasks,
                automation_task.QUICK_SCAN_TASK_NAME,
                automation_task.PkgmgrQuickScanTask,
            )
            logger.debug(
                "pkgmgr tasks registered as %s and %s",
                automation_task.TASK_NAME,
                automation_task.INVENTORY_TASK_NAME,
            )
        except Exception:
            logger.exception("pkgmgr: automation task registration failed.")
