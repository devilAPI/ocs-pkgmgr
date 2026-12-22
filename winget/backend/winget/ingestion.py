"""Ingestion of the agent's Winget template section into winget tables.

The Dart agent runs the Template section "Winget" (a PowerShell command with
JSON output — see docs/FINDINGS.md (b)) and the server stores the payload in
asset.InventorySection / asset.InventoryField for that section. This module
parses the JSON payload into WingetMachineState + WingetInstalled rows.
"""

import json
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


def get_winget_payload(asset):
    """Return the parsed winget payload for an asset, or None."""
    sections = InventorySection.objects.filter(
        base=asset, template_section__name=SECTION_NAME
    ).select_related("template_section")
    for section in sections:
        for field in section.fields.all():
            value = (field.value or "").strip()
            if not value:
                continue
            try:
                data = json.loads(value)
            except (ValueError, TypeError):
                logger.warning("winget: non-JSON payload on asset %s", asset.id)
                continue
            if isinstance(data, dict):
                return data
    return None


def upsert_catalog_entries(installed_entries):
    """Make sure every seen package has a catalog row (auto-discovered)."""
    for entry in installed_entries:
        pid = entry.get("id") or entry.get("package_id")
        if not pid:
            continue
        WingetPackage.objects.get_or_create(
            package_id=pid,
            defaults={
                "name": entry.get("name", "")[:255],
                "publisher": entry.get("publisher", "")[:255],
            },
        )


def ingest_asset(asset, payload=None):
    """Update WingetMachineState and WingetInstalled for one asset."""
    if payload is None:
        payload = get_winget_payload(asset)

    state, _ = WingetMachineState.objects.get_or_create(asset=asset)

    if payload is None:
        state.winget_available = False
        state.last_error = "no winget section data reported"
        state.save()
        return state

    available = bool(payload.get("winget_available", True))
    state.winget_available = available
    state.winget_version = str(payload.get("winget_version", ""))[:64]
    state.last_error = str(payload.get("error", ""))[:2000]
    state.last_payload = payload
    state.last_scan = timezone.now()

    installed_entries = payload.get("installed") or []
    updatable = payload.get("upgrades") or []
    updatable_by_id = {u.get("id") or u.get("package_id"): u for u in updatable}

    if available:
        upsert_catalog_entries(installed_entries + updatable)

    seen_ids = set()
    for entry in installed_entries:
        pid = entry.get("id") or entry.get("package_id")
        if not pid:
            continue
        seen_ids.add(pid)
        upgrade = updatable_by_id.get(pid, {})
        scope = entry.get("scope", "") or ""
        WingetInstalled.objects.update_or_create(
            asset=asset,
            package_id=pid,
            defaults={
                "name": (entry.get("name") or "")[:255],
                "installed_version": (entry.get("version") or "")[:128],
                "available_version": (upgrade.get("available_version") or "")[:128],
                "scope": scope[:16],
                "is_upgradable": bool(upgrade),
                "user_scope_only": scope == "user",
            },
        )
    # upgrades seen for packages not in installed list (e.g. per-user only)
    for pid, upgrade in updatable_by_id.items():
        if pid in seen_ids:
            continue
        seen_ids.add(pid)
        WingetInstalled.objects.update_or_create(
            asset=asset,
            package_id=pid,
            defaults={
                "name": (upgrade.get("name") or pid)[:255],
                "installed_version": (upgrade.get("installed_version") or "")[:128],
                "available_version": (upgrade.get("available_version") or "")[:128],
                "is_upgradable": True,
            },
        )

    # prune rows not present in this scan
    WingetInstalled.objects.filter(asset=asset).exclude(package_id__in=seen_ids).delete()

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
    for asset in InventoryBase.objects.filter(id__in=asset_ids):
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
