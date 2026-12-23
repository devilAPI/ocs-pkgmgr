"""Remove winget-generated deployment packages older than the retention.

Usage:
    python manage.py pkgmgr_cleanup [--retention-days N] [--dry-run]

Runs automatically at the end of every auto-upgrade run; use this command
for manual/on-demand cleanup (e.g. from cron after switching off the
automation).
"""

import logging

from django.core.management.base import BaseCommand

from extensions.pkgmgr.cleanup import cleanup_packages

logger = logging.getLogger("extensions.pkgmgr")


class Command(BaseCommand):
    help = (
        "Delete winget-generated deployment packages and jobs older than the "
        "package retention setting (terminal-state jobs only), plus orphaned "
        "script file entries."
    )

    def add_arguments(self, parser):
        parser.add_argument(
            "--retention-days",
            type=int,
            default=None,
            help="Override the retention setting (default: pkgmgr settings)",
        )
        parser.add_argument(
            "--dry-run",
            action="store_true",
            help="Only report what would be deleted",
        )

    def handle(self, *args, **options):
        stats = cleanup_packages(
            retention_days=options["retention_days"],
            dry_run=options["dry_run"],
        )
        prefix = "would delete" if options["dry_run"] else "deleted"
        self.stdout.write(
            self.style.SUCCESS(
                f"pkgmgr cleanup ({prefix}): "
                f"{stats['packages_deleted']} package(s), "
                f"{stats['jobs_deleted']} job(s), "
                f"{stats['file_entries_deleted']} file entrie(s) "
                f"(retention {stats['retention_days']} day(s))"
            )
        )
