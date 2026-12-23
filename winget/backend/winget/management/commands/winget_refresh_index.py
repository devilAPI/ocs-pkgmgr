"""Refresh the local winget source index JSON used by Search & deploy.

Downloads the winget community repository index (a static JSON of package
metadata) so the console can search packages server-side (winget itself can
only search on clients — see plan §5.3).
"""

import json
import logging
import tempfile
import urllib.request
from pathlib import Path

from django.core.management.base import BaseCommand
from django.utils import timezone

from extensions.winget.models import WingetSettings

logger = logging.getLogger("extensions.winget")

# The community-maintained winget-pkgs index export (JSON list of packages).
DEFAULT_INDEX_URL = (
    "https://raw.githubusercontent.com/svrooij/winget-pkgs-index/main/index.json"
)


class Command(BaseCommand):
    help = "Download/refresh the local winget package index for Search & deploy."

    def add_arguments(self, parser):
        parser.add_argument("--url", default=DEFAULT_INDEX_URL)
        parser.add_argument(
            "--force", action="store_true", help="Ignore the refresh interval"
        )

    def handle(self, *args, **options):
        settings = WingetSettings.load()
        if not options["force"] and settings.last_index_refresh:
            from datetime import timedelta

            interval = timedelta(hours=settings.index_refresh_interval_hours)
            if timezone.now() - settings.last_index_refresh < interval:
                self.stdout.write("index is recent, use --force to refresh anyway")
                return

        url = options["url"]
        self.stdout.write(f"downloading winget index from {url} ...")
        try:
            with tempfile.TemporaryDirectory() as tmp:
                dest = Path(tmp) / "index.json"
                urllib.request.urlretrieve(url, dest)  # nosec - admin command
                entries = json.loads(dest.read_text(encoding="utf-8"))
        except Exception as exc:
            self.stdout.write(self.style.ERROR(f"index refresh failed: {exc}"))
            logger.exception("winget index refresh failed")
            return

        if not isinstance(entries, list):
            self.stdout.write(self.style.ERROR("unexpected index format"))
            return

        # normalize to the schema used by the search endpoint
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
        # write to MEDIA_ROOT: the extension install dir may be read-only
        from django.conf import settings as django_settings

        out = Path(django_settings.MEDIA_ROOT) / "winget" / "winget-index.json"
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(json.dumps(normalized[:50000]), encoding="utf-8")
        settings.last_index_refresh = timezone.now()
        settings.save(update_fields=["last_index_refresh"])
        self.stdout.write(
            self.style.SUCCESS(f"index refreshed: {len(entries)} entries -> {out}")
        )
