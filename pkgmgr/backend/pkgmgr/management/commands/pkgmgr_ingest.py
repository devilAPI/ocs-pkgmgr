"""Immediately poll changed PkgMgr inventory, or force a backfill."""

from django.core.management.base import BaseCommand, CommandError

from extensions.pkgmgr.ingestion import ingest_all_stale, ingest_asset


class Command(BaseCommand):
    help = (
        "Ingest changed PkgMgr InventorySection rows without waiting for the "
        "hourly scheduler. Use --force/--backfill to reprocess current rows."
    )

    def add_arguments(self, parser):
        parser.add_argument(
            "--asset",
            "--asset-id",
            dest="asset_id",
            type=int,
            default=None,
            help="Only ingest this InventoryBase id",
        )
        parser.add_argument(
            "--force",
            "--backfill",
            dest="force",
            action="store_true",
            help="Reprocess current sections even when last_inventory_id is current",
        )

    def handle(self, *args, **options):
        asset_id = options.get("asset_id")
        force = bool(options.get("force"))
        if asset_id is not None:
            from asset.inventory_base.models import InventoryBase

            asset = InventoryBase.objects.filter(pk=asset_id).first()
            if asset is None:
                raise CommandError(f"asset {asset_id} does not exist")
            states = ingest_asset(asset, force=force)
            self.stdout.write(
                self.style.SUCCESS(
                    f"pkgmgr ingest asset {asset_id}: {len(states)} provider state(s)"
                )
            )
            return
        count = ingest_all_stale(force=force)
        self.stdout.write(
            self.style.SUCCESS(f"pkgmgr ingest: examined {count} changed asset(s)")
        )
