"""Ingestion of the agent's Winget template section into winget tables.

The Dart agent runs the Template section "Winget" (a PowerShell command with
JSON output) and PUTs the rows as `template_inventory` data; the server
creates one asset.InventorySection row per package with one InventoryField
per template field (PACKAGE_ID, NAME, VERSION, AVAILABLE_VERSION,
IS_UPGRADABLE, SCOPE, WINGET_AVAILABLE, WINGET_VERSION, ERROR). Machine-level
state is repeated on every row by the collector (see
Invoke-WingetInventory.ps1). This module turns those rows into
WingetMachineState + WingetInstalled entries.
"""

import logging

from asset.inventory_base.models import InventoryBase
from asset.inventory_section.models import InventorySection
from django.utils import timezone
from inventory.section.models import Section

from .models import WingetInstalled, WingetMachineState, WingetPackage

logger = logging.getLogger("extensions.winget")

SECTION_NAME = "Winget"
# days after which an installation row not refreshed by a scan is pruned
STALE_DAYS = 35

# template field name -> payload key
FIELD_KEYS = {
    "PACKAGE_ID": "id",
    "NAME": "name",
    "VERSION": "version",
    "AVAILABLE_VERSION": "available_version",
    "IS_UPGRADABLE": "is_upgradable",
    "SCOPE": "scope",
    "WINGET_AVAILABLE": "winget_available",
    "WINGET_VERSION": "winget_version",
    "ERROR": "error",
}


def _as_bool(value):
    return str(value).strip().lower() in ("true", "1", "yes")


def get_winget_rows(asset):
    """Return the stored winget rows for an asset as a list of dicts."""
    rows = []
    sections = InventorySection.objects.filter(
        base=asset, template_section__name=SECTION_NAME
    ).prefetch_related("fields__template_field")
    for section in sections:
        row = {}
        for field in section.fields.all():
            key = field.template_field.name if field.template_field else None
            if key in FIELD_KEYS:
                row[FIELD_KEYS[key]] = field.value or ""
        if row:
            rows.append(row)
    return rows


def upsert_catalog_entry(entry):
    """Return the (auto-created) catalog row for one installed/upgrade entry."""
    pid = entry.get("id") or entry.get("package_id")
    if not pid:
        return None
    pkg, _ = WingetPackage.objects.get_or_create(
        package_id=pid,
        defaults={
            "name": (entry.get("name") or "")[:255],
            "publisher": (entry.get("publisher") or "")[:255],
        },
    )
    return pkg


def ingest_asset(asset, rows=None):
    """Update WingetMachineState and WingetInstalled for one asset.

    `rows` is the list of row dicts from the template section (see module
    docstring); when None it is read from the stored InventorySection rows.
    """
    if rows is None:
        rows = get_winget_rows(asset)

    state, _ = WingetMachineState.objects.get_or_create(asset=asset)

    if not rows:
        state.winget_available = False
        state.last_error = "no winget section data reported"
        state.save()
        return state

    # machine-level state is repeated on every row by the collector
    first = rows[0]
    available = _as_bool(first.get("winget_available", False))
    winget_version = str(first.get("winget_version", ""))[:64]
    error = str(first.get("error", ""))[:2000]

    state.winget_available = available
    state.winget_version = winget_version
    state.last_error = error
    state.last_payload = {"rows": rows}
    state.last_scan = timezone.now()

    seen_ids = set()
    package_rows = [r for r in rows if r.get("id")]
    # single catalog upsert pass: reuse the created/looked-up package objects
    catalog = {}
    for row in package_rows:
        pkg = upsert_catalog_entry(row)
        if pkg:
            catalog[row.get("id")] = pkg

    for row in package_rows:
        pid = row.get("id")
        if not pid:
            continue
        seen_ids.add(pid)
        scope = str(row.get("scope", ""))[:16]
        WingetInstalled.objects.update_or_create(
            asset=asset,
            package_identifier=pid,
            defaults={
                "package": catalog.get(pid),
                "name": (row.get("name") or "")[:255],
                "installed_version": (row.get("version") or "")[:128],
                "available_version": (row.get("available_version") or "")[:128],
                "is_upgradable": _as_bool(row.get("is_upgradable", False)),
                "scope": scope,
                "user_scope_only": scope == "user",
            },
        )

    # prune rows not present in this scan
    WingetInstalled.objects.filter(asset=asset).exclude(
        package_identifier__in=seen_ids
    ).delete()

    state.pending_upgrade_count = (
        WingetInstalled.objects.filter(asset=asset, is_upgradable=True).count()
        if available
        else 0
    )
    state.save()
    return state


def ingest_all_stale():
    """Sweep every asset having a winget section (used by automation task)."""
    section = Section.objects.filter(name=SECTION_NAME).first()
    if not section:
        return 0
    asset_ids = InventorySection.objects.filter(template_section=section).values_list(
        "base_id", flat=True
    )
    count = 0
    for asset in InventoryBase.objects.filter(id__in=asset_ids).distinct():
        try:
            ingest_asset(asset)
            count += 1
        except Exception:
            logger.exception("winget ingestion failed for asset %s", asset.id)
    return count


def prune_stale():
    """Remove installation rows not refreshed within STALE_DAYS."""
    from datetime import timedelta

    cutoff = timezone.now() - timedelta(days=STALE_DAYS)
    deleted, _ = WingetInstalled.objects.filter(last_seen__lt=cutoff).delete()
    return deleted
