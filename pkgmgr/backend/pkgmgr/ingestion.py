"""Ingestion of the agent's PkgMgr template sections into pkgmgr tables.

The Dart agent runs the Template sections "PkgMgr WIN" (PowerShell),
"PkgMgr LIN" / "PkgMgr MAC" (bash) - JSON output - and PUTs the rows as
`template_inventory` data; the server creates one asset.InventorySection
row per package with one InventoryField per template field (PACKAGE_ID,
NAME, VERSION, AVAILABLE_VERSION, IS_UPGRADABLE, SOURCE, MANAGER, SCOPE,
PM_AVAILABLE, PM_VERSION, ERROR). Machine-level state is repeated on
every row by the collectors (scripts/win, scripts/linux, scripts/macos).
This module turns those rows into PkgMachineState + PkgInstalled entries.
"""

import json
import logging
import re

from asset.inventory_base.models import InventoryBase
from asset.inventory_section.models import InventorySection
from django.db import transaction
from django.utils import timezone
from inventory.section.models import Section

from .models import PkgInstalled, PkgMachineState, PkgPackage

logger = logging.getLogger("extensions.pkgmgr")

# agent-reported package ids must be plain tokens: they flow into the
# catalog (Search & deploy) and from there into job creation. The command
# builder validates again before anything executes, but the catalog must
# not be pollutable in the first place.
SAFE_ID_RE = re.compile(r"^[A-Za-z0-9._+:~-]{1,255}$")

# serialized last_payload larger than this is stored truncated so a
# hostile agent cannot bloat the DB on every scan
MAX_LAST_PAYLOAD_BYTES = 64 * 1024

SECTION_NAMES = ("PkgMgr WIN", "PkgMgr LIN", "PkgMgr MAC")
SECTION_NAME = SECTION_NAMES[0]  # compat alias
# days after which an installation row not refreshed by a scan is pruned
STALE_DAYS = 35

# template field name -> payload key
FIELD_KEYS = {
    "PACKAGE_ID": "id",
    "NAME": "name",
    "VERSION": "version",
    "AVAILABLE_VERSION": "available_version",
    "IS_UPGRADABLE": "is_upgradable",
    "SOURCE": "source",
    "MANAGER": "manager",
    "SCOPE": "scope",
    "PM_AVAILABLE": "pm_available",
    "PM_VERSION": "pm_version",
    "ERROR": "error",
}


def _as_bool(value):
    return str(value).strip().lower() in ("true", "1", "yes")


def get_winget_rows(asset):
    """Return the stored winget rows for an asset as a list of dicts."""
    rows = []
    sections = InventorySection.objects.filter(
        base=asset, template_section__name__in=SECTION_NAMES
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
    """Return the (auto-created) catalog row for one installed/upgrade entry.

    None when the entry has no id or the agent-reported id is not a plain
    token (compromised agent / collector garbage): the row is skipped with
    a log line instead of polluting the catalog.
    """
    pid = entry.get("id") or entry.get("package_id")
    if not pid:
        return None
    if not SAFE_ID_RE.match(str(pid)):
        logger.warning(
            "pkgmgr: skipping agent-reported row with unsafe package id %r",
            str(pid)[:100],
        )
        return None
    manager = str(entry.get("manager", ""))[:16]
    pkg, _ = PkgPackage.objects.get_or_create(
        manager=manager,
        package_id=pid,
        defaults={"name": (entry.get("name") or "")[:255]},
    )
    return pkg


def _capped_last_payload(rows):
    """Serialize the scan rows for state.last_payload, capped in size.

    A hostile agent can report arbitrarily many/large rows; a payload
    beyond MAX_LAST_PAYLOAD_BYTES is stored as the leading rows that fit
    plus a "truncated" marker, so the DB row stays bounded per scan.
    """
    payload = {"rows": rows}
    try:
        if len(json.dumps(payload).encode("utf-8")) <= MAX_LAST_PAYLOAD_BYTES:
            return payload
    except (TypeError, ValueError):
        return {"rows": [], "truncated": True}
    kept, used = [], 0
    # headroom for the wrapper keys ("rows": [...], "truncated": true)
    row_budget = MAX_LAST_PAYLOAD_BYTES - 512
    for row in rows:
        try:
            size = len(json.dumps(row).encode("utf-8")) + 1  # comma/bracket
        except (TypeError, ValueError):
            break
        if used + size > row_budget:
            break
        kept.append(row)
        used += size
    return {"rows": kept, "truncated": True}


def ingest_asset(asset, rows=None):
    """Update PkgMachineState and PkgInstalled for one asset.

    `rows` is the list of row dicts from the template section (see module
    docstring); when None it is read from the stored InventorySection rows.
    """
    if rows is None:
        rows = get_winget_rows(asset)

    state, _ = PkgMachineState.objects.get_or_create(asset=asset)

    if not rows:
        state.pm_available = False
        state.last_error = "no package manager section data reported"
        state.save()
        return state

    # machine-level state is repeated on every row by the collector
    first = rows[0]
    available = _as_bool(first.get("pm_available", False))
    manager = str(first.get("manager", ""))[:16]
    pm_version = str(first.get("pm_version", ""))[:64]
    error = str(first.get("error", ""))[:2000]

    state.pm_available = available
    state.manager = manager
    state.pm_version = pm_version
    state.last_error = error
    state.last_payload = _capped_last_payload(rows)
    state.last_scan = timezone.now()

    seen_ids = set()
    package_rows = [r for r in rows if r.get("id")]
    # single catalog upsert pass: reuse the created/looked-up package
    # objects; rows with an unsafe id are dropped here (upsert returned
    # None) so they never reach PkgInstalled either
    catalog = {}
    for row in package_rows:
        pkg = upsert_catalog_entry(row)
        if pkg:
            catalog[row.get("id")] = pkg
    package_rows = [r for r in package_rows if r.get("id") in catalog]

    with transaction.atomic():
        for row in package_rows:
            pid = row.get("id")
            if not pid:
                continue
            # truncate once and use the same value for the prune exclusion and
            # the stored row: an untruncated seen_ids value would let the
            # exclusion miss the freshly-stored row and delete it
            row_manager = str(row.get("manager", ""))[:16]
            seen_ids.add((row_manager, pid))
            scope = str(row.get("scope", ""))[:16]
            PkgInstalled.objects.update_or_create(
                asset=asset,
                manager=row_manager,
                package_identifier=pid,
                defaults={
                    "source": str(row.get("source", ""))[:64],
                    "package": catalog.get(pid),
                    "name": (row.get("name") or "")[:255],
                    "installed_version": (row.get("version") or "")[:128],
                    "available_version": (row.get("available_version") or "")[:128],
                    "is_upgradable": _as_bool(row.get("is_upgradable", False)),
                    "scope": scope,
                    "user_scope_only": scope == "user",
                },
            )

    # prune rows not present in this scan: keep only the exact
    # (manager, package id) pairs reported by this scan
    stale = PkgInstalled.objects.filter(asset=asset)
    for m, pid in seen_ids:
        stale = stale.exclude(manager=m, package_identifier=pid)
    stale.delete()

    state.pending_upgrade_count = (
        PkgInstalled.objects.filter(asset=asset, is_upgradable=True).count()
        if available
        else 0
    )
    state.save()
    return state


def ingest_all_stale():
    """Sweep every asset having a winget section (used by automation task)."""
    sections = list(Section.objects.filter(name__in=SECTION_NAMES))
    if not sections:
        return 0
    asset_ids = InventorySection.objects.filter(
        template_section__in=sections
    ).values_list("base_id", flat=True)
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
    deleted, _ = PkgInstalled.objects.filter(last_seen__lt=cutoff).delete()
    return deleted
