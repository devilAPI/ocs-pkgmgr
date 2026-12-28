"""Refresh the local winget source index JSON used by Search & deploy.

Downloads the pkgmgr community repository index (a static JSON of package
metadata) so the console can search packages server-side (winget itself can
only search on clients — see plan §5.3). The logic lives in
extensions.pkgmgr.services.refresh_package_index so the Settings tab can
trigger it via the API.
"""

import logging

from django.core.management.base import BaseCommand

from extensions.pkgmgr.services import DEFAULT_INDEX_URL, refresh_package_index
from extensions.pkgmgr.storage import IndexLockUnavailable

logger = logging.getLogger("extensions.pkgmgr")


class Command(BaseCommand):
    help = "Download/refresh the local package index for Search & deploy."

    def add_arguments(self, parser):
        parser.add_argument("--url", default=DEFAULT_INDEX_URL)
        parser.add_argument(
            "--force", action="store_true", help="Ignore the refresh interval"
        )

    def handle(self, *args, **options):
        try:
            ok, message = refresh_package_index(
                force=options["force"], url=options["url"]
            )
        except IndexLockUnavailable:
            # Another worker holds the index lock; not an upstream failure.
            self.stdout.write(
                self.style.WARNING("index refresh already running; nothing to do")
            )
            return
        if ok:
            self.stdout.write(self.style.SUCCESS(message))
        else:
            self.stdout.write(self.style.ERROR(message))
            logger.error("package index refresh failed: %s", message)
