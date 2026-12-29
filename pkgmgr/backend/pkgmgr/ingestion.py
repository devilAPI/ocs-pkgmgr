"""Poll and ingest the agent's PkgMgr inventory sections.

The core collection endpoint uses ``bulk_create`` for InventorySection and
InventoryField rows, so Django signals are not a reliable ingestion trigger.
The hourly scheduler and ``pkgmgr_ingest`` command call this module instead.

A payload can contain several providers.  Each provider is processed as an
independent group, while the asset row is locked for the whole transaction so
two workers cannot prune each other's freshly written rows.  The collector's
new ``manager_available``/``manager_version``/``manager_error`` fields are
preferred; legacy ``pm_*``/``error`` rows are accepted with deliberately
conservative pruning rules.
"""

from collections import defaultdict
import json
import logging

from asset.inventory_base.models import InventoryBase
from asset.inventory_section.models import InventorySection
from django.db import IntegrityError, transaction
from django.db.models import Exists, Max, OuterRef
from django.utils import timezone
from inventory.section.models import Section

from .models import PkgInstalled, PkgMachineState, PkgPackage, PkgSettings
from .validation import SAFE_ID_RE, SAFE_TOKEN_RE, is_safe_token, validate_package_id

# Compatibility imports for callers of the original ingestion module.  Both
# names are the very same combined ordinary+scoped expression as validation.

logger = logging.getLogger("extensions.pkgmgr")

MAX_LAST_PAYLOAD_BYTES = 64 * 1024
SECTION_NAMES = ("PkgMgr WIN", "PkgMgr LIN", "PkgMgr MAC")
SECTION_NAME = SECTION_NAMES[0]  # compatibility alias for older callers
STALE_DAYS = 35

# Template field name -> payload key.  The first eleven are the original
# collector contract; the final three are optional during rolling upgrades.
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
    "MANAGER_AVAILABLE": "manager_available",
    "MANAGER_VERSION": "manager_version",
    "MANAGER_ERROR": "manager_error",
}


class IngestResult(list):
    """List of per-manager states with a small legacy convenience proxy.

    New callers should iterate the result or use ``by_manager``.  Existing
    integrations which expected one state can still read ``result.manager``,
    ``result.pm_available`` etc.; those attributes proxy to the first state.
    """

    @property
    def primary(self):
        return self[0] if len(self) else None

    @property
    def by_manager(self):
        return {state.manager: state for state in self}

    def __getattr__(self, name):
        primary = self.primary
        if primary is not None:
            return getattr(primary, name)
        raise AttributeError(name)


def _as_bool(value):
    return str(value).strip().lower() in ("true", "1", "yes")


def _parse_bool(value):
    """Parse collector booleans, returning None for ambiguous values."""

    if isinstance(value, bool):
        return value
    if isinstance(value, int) and not isinstance(value, bool) and value in (0, 1):
        return bool(value)
    if isinstance(value, str):
        normalized = value.strip().lower()
        if normalized in ("true", "1", "yes", "on"):
            return True
        if normalized in ("false", "0", "no", "off"):
            return False
        if not normalized:
            return None
    return None


def _text(value, limit):
    if value is None:
        return ""
    if not isinstance(value, str):
        value = str(value)
    return value[:limit]


def get_package_row_entries(asset):
    """Return ``(InventorySection.id, row)`` pairs in stable id order."""

    entries = []
    sections = (
        InventorySection.objects.filter(
            base=asset, template_section__name__in=SECTION_NAMES
        )
        .order_by("id")
        .prefetch_related("fields__template_field")
    )
    for section in sections:
        row = {}
        for field in section.fields.all():
            key = field.template_field.name if field.template_field else None
            if key in FIELD_KEYS:
                row[FIELD_KEYS[key]] = field.value or ""
        if row:
            entries.append((section.id, row))
    return entries


def get_package_rows(asset):
    """Return stored rows as dicts (the pre-polling public helper)."""

    return [row for _, row in get_package_row_entries(asset)]


def get_max_inventory_section_id(asset):
    """Read only the latest section id, without prefetching any fields."""

    return InventorySection.objects.filter(
        base=asset, template_section__name__in=SECTION_NAMES
    ).order_by().aggregate(max_id=Max("id")).get("max_id")


def inventory_has_changes(asset, latest_inventory_id=None):
    """Cheap change check used before the expensive field prefetch path."""

    if latest_inventory_id is None:
        latest_inventory_id = get_max_inventory_section_id(asset)
    if latest_inventory_id is None:
        return False
    last_ids = list(
        PkgMachineState.objects.filter(asset=asset)
        .order_by()
        .values_list("last_inventory_id", flat=True)
    )
    if not last_ids:
        return True
    # Section ids are a global, monotonically increasing high-water mark.  If
    # any provider has incorporated the latest id, the asset payload has been
    # seen; ingest_asset still performs the finer per-manager check while
    # holding the lock.  Using max() also avoids reprocessing forever when a
    # provider is legitimately absent from the newest payload.
    return max((last_id or 0) for last_id in last_ids) < latest_inventory_id


def upsert_catalog_entry(entry, close_before_install_default=None):
    """Create/reuse one catalog row keyed by ``(manager, package id)``.

    Invalid ids and malformed id types are rejected rather than stringified.
    ``None`` is returned for an invalid row so ingestion can skip it without
    polluting the catalog or weakening the prune safety checks.
    """

    if not isinstance(entry, dict):
        logger.warning("pkgmgr: skipping non-object catalog entry")
        return None
    pid = entry.get("id") if "id" in entry else entry.get("package_id")
    try:
        validate_package_id(pid)
    except (TypeError, ValueError):
        logger.warning(
            "pkgmgr: skipping agent-reported row with invalid package id %r",
            str(pid)[:100],
        )
        return None
    raw_manager = entry.get("manager", "")
    if not isinstance(raw_manager, str):
        logger.warning("pkgmgr: skipping row with non-string manager")
        return None
    manager = raw_manager[:16]
    if not manager or not is_safe_token(manager, 16):
        logger.warning("pkgmgr: skipping row with invalid manager %r", manager)
        return None
    if close_before_install_default is None:
        close_before_install_default = PkgSettings.load().close_before_install_default
    try:
        pkg, _ = PkgPackage.objects.get_or_create(
            manager=manager,
            package_id=pid,
            defaults={
                "name": _text(entry.get("name"), 255),
                "close_before_install": bool(close_before_install_default),
            },
        )
    except IntegrityError:
        # Another worker ingested the same catalog row between our get and
        # create; reuse the winner instead of failing this asset's whole
        # ingest transaction (which would only retry an hour later).
        pkg = PkgPackage.objects.get(manager=manager, package_id=pid)
    return pkg


def _capped_last_payload(rows):
    """Return a bounded JSON payload for one provider's diagnostic state."""

    payload = {"rows": rows}
    try:
        if len(json.dumps(payload).encode("utf-8")) <= MAX_LAST_PAYLOAD_BYTES:
            return payload
    except (TypeError, ValueError):
        return {"rows": [], "truncated": True}
    kept, used = [], 0
    row_budget = MAX_LAST_PAYLOAD_BYTES - 512
    for row in rows:
        try:
            size = len(json.dumps(row).encode("utf-8")) + 1
        except (TypeError, ValueError):
            break
        if used + size > row_budget:
            break
        kept.append(row)
        used += size
    return {"rows": kept, "truncated": True}


def _row_pid(row):
    """Return ``(has_package_id, pid, valid)`` without coercing bad types."""

    if "id" in row:
        pid = row.get("id")
    else:
        pid = row.get("package_id")
    if pid is None or pid == "":
        return False, None, True
    return True, pid, is_safe_token(pid)


def _values(rows, key):
    return [row[key] for row in rows if key in row]


def _first_text(rows, keys, limit):
    for key in keys:
        for value in _values(rows, key):
            if value is not None and value != "":
                return _text(value, limit)
    return ""


def _analyse_group(rows):
    """Build availability/completeness metadata for one manager group.

    ``complete`` is the prune authorization bit.  It is true only for an
    explicit, internally consistent successful (or explicitly unavailable)
    scan.  Package rows alone can establish that a provider exists, but are
    not enough to authorize deletion when the collector gave no scan state.
    """

    package_rows = []
    state_rows = []
    invalid_row = False
    for row in rows:
        has_pid, pid, valid = _row_pid(row)
        if has_pid and not valid:
            invalid_row = True
            continue
        if has_pid:
            package_rows.append((pid, row))
        else:
            state_rows.append(row)

    explicit_state_rows = [
        row
        for row in state_rows
        if any(
            key in row
            for key in (
                "pm_available",
                "pm_version",
                "error",
                "manager_available",
                "manager_version",
                "manager_error",
            )
        )
    ]

    modern_available = _values(rows, "manager_available")
    legacy_available = _values(rows, "pm_available")
    modern_error_present = any("manager_error" in row for row in rows)
    modern_errors = _values(rows, "manager_error")
    legacy_errors = _values(rows, "error")

    # New fields win when present.  A mixture of new availability and an old
    # error is ambiguous unless the new error field explicitly clears it.
    if modern_error_present:
        error_values = modern_errors
    else:
        error_values = legacy_errors
    error = next((_text(value, 2000) for value in error_values if _text(value, 2000)), "")
    if modern_available and not modern_error_present and any(
        _text(value, 2000) for value in legacy_errors
    ):
        error = next(
            (_text(value, 2000) for value in legacy_errors if _text(value, 2000)),
            error,
        )

    available_values = modern_available if modern_available else legacy_available
    parsed_available = [_parse_bool(value) for value in available_values]
    invalid_availability = any(value is None for value in parsed_available)
    conflicting_availability = len(set(parsed_available)) > 1
    explicit_availability = bool(available_values)

    if parsed_available and not invalid_availability and not conflicting_availability:
        available = parsed_available[0]
    elif package_rows:
        # A package row is positive evidence of a provider, but not proof of
        # a complete scan (and therefore never enough to prune by itself).
        available = True
    elif explicit_state_rows:
        available = not bool(error)
    else:
        available = False

    availability_package_conflict = bool(
        parsed_available
        and not invalid_availability
        and not conflicting_availability
        and parsed_available[0] is False
        and package_rows
    )
    if error or invalid_availability or conflicting_availability or availability_package_conflict:
        available = False
    # An invalid package row blocks completeness/pruning, but does not prove
    # that an otherwise explicitly available provider is down.

    # manager_version wins whenever the new key is present, including an
    # explicit empty value; do not resurrect a stale legacy pm_version.
    if any("manager_version" in row for row in rows):
        # "manager_version" is itself one of the explicit state keys, so any
        # row carrying it is in explicit_state_rows when that list is
        # non-empty; a single scan over the right list is sufficient.
        version = next(
            (
                _text(row["manager_version"], 64)
                for row in (explicit_state_rows or rows)
                if "manager_version" in row
            ),
            "",
        )
    else:
        version = _first_text(rows, ("pm_version",), 64)
    complete = (
        explicit_availability
        and not invalid_availability
        and not conflicting_availability
        and not availability_package_conflict
        and not invalid_row
        and not error
    )
    # An explicit modern state row with manager_version/manager_error but no
    # availability flag is useful diagnostically, but remains non-prunable.
    if invalid_availability or conflicting_availability:
        error = error or "invalid or conflicting manager availability"
    if invalid_row:
        error = error or "invalid package row; scan completeness unconfirmed"
    if availability_package_conflict:
        error = error or "manager availability conflicts with package rows; prior rows retained"

    return {
        "package_rows": package_rows,
        "state_rows": state_rows,
        "available": bool(available),
        "version": version,
        "error": error,
        "complete": bool(complete),
        "invalid": invalid_row
        or invalid_availability
        or conflicting_availability
        or availability_package_conflict,
        "modern": bool(
            modern_available or modern_error_present or any("manager_version" in row for row in rows)
        ),
    }


def _global_legacy_error(entries, groups):
    """Return an error when legacy data does not identify its provider scope."""

    errors = []
    for _, row in entries:
        if not isinstance(row, dict):
            return "malformed inventory row"
        manager = row.get("manager", "")
        legacy_error = _text(row.get("error"), 2000)
        modern_error = _text(row.get("manager_error"), 2000)
        if modern_error and not isinstance(manager, str) or modern_error and not manager:
            return modern_error
        if legacy_error and "manager_error" not in row:
            errors.append((manager, legacy_error))
    if not errors:
        return ""
    # An error without a manager is global by definition.  With several
    # provider groups, an old collector's repeated error is also ambiguous:
    # it may describe the whole collection rather than just its row manager.
    if any(not isinstance(manager, str) or not manager for manager, _ in errors):
        return next(error for _, error in errors)
    if len(groups) > 1:
        return errors[0][1]
    return ""


def _state_queryset(asset):
    return PkgMachineState.objects.filter(asset=asset).order_by("manager")


def _result_for(asset):
    return IngestResult(_state_queryset(asset))


def ingest_asset(
    asset, rows=None, force=False, inventory_id=None, latest_inventory_id=None
):
    """Ingest one asset and return an :class:`IngestResult` of its states.

    With ``rows=None`` the current core sections are read and only managers
    whose newest section id exceeds ``last_inventory_id`` are processed.
    Explicit ``rows`` are treated as a complete caller-supplied snapshot;
    scheduled callers therefore use the former form.  Empty input is a no-op:
    absence of section data is not evidence that every provider is down.
    """

    explicit_rows = rows is not None
    if not explicit_rows and not force:
        # This aggregate is deliberately before get_package_row_entries(): the
        # hourly path must not prefetch/serialize every field for an unchanged
        # asset merely to discover that there is nothing to write.
        if latest_inventory_id is None:
            latest_inventory_id = get_max_inventory_section_id(asset)
        if latest_inventory_id is None or not inventory_has_changes(
            asset, latest_inventory_id
        ):
            return _result_for(asset)
    if explicit_rows:
        entries = []
        for row in rows:
            if isinstance(row, dict):
                section_id = row.get("_inventory_id", inventory_id)
            else:
                section_id = inventory_id
            entries.append((section_id, row))
    else:
        entries = get_package_row_entries(asset)

    with transaction.atomic():
        # Serializes all state/catalog/installed changes for this asset.  The
        # lock is taken before reading last_inventory_id or making prune choices.
        locked_asset = InventoryBase.objects.select_for_update().get(pk=asset.pk)
        existing = {
            state.manager: state
            for state in PkgMachineState.objects.select_for_update().filter(
                asset=locked_asset
            )
        }
        if not entries:
            return IngestResult(existing.values())

        groups = defaultdict(list)
        group_inventory_ids = defaultdict(list)
        malformed_global = False
        for section_id, row in entries:
            if not isinstance(row, dict):
                malformed_global = True
                continue
            raw_manager = row.get("manager", "")
            if not isinstance(raw_manager, str):
                malformed_global = True
                continue
            manager = raw_manager[:16]
            if not manager:
                # A blank-manager package row or error cannot be assigned to a
                # provider safely.  Blank state-only rows are ignored below.
                has_pid, _, valid = _row_pid(row)
                if has_pid or _text(row.get("error"), 2000) or _text(
                    row.get("manager_error"), 2000
                ):
                    malformed_global = True
                continue
            if not is_safe_token(manager, 16):
                malformed_global = True
                continue
            groups[manager].append(row)
            if isinstance(section_id, int) and not isinstance(section_id, bool):
                group_inventory_ids[manager].append(section_id)

        global_error = _global_legacy_error(entries, groups)
        if malformed_global or global_error:
            # Fail closed for an ambiguous payload.  In particular, do not
            # update last_inventory_id: a later valid inventory must retry it.
            logger.warning(
                "pkgmgr: ambiguous inventory payload for asset %s; no rows pruned (%s)",
                asset.pk,
                global_error or "malformed row",
            )
            return IngestResult(existing.values())

        # Load the setting once per asset, not once per package row.
        close_default = PkgSettings.load().close_before_install_default
        now = timezone.now()
        for manager, manager_rows in groups.items():
            newest_inventory_id = max(group_inventory_ids.get(manager) or [0])
            previous = existing.get(manager)
            if not explicit_rows and not force and previous is not None:
                last_id = previous.last_inventory_id or 0
                if newest_inventory_id and newest_inventory_id <= last_id:
                    continue
                if not newest_inventory_id:
                    # Without a section id there is no reliable change token.
                    continue

            info = _analyse_group(manager_rows)
            # A legacy error scoped to one manager must not authorize pruning
            # that manager.  Other managers absent from the payload retain
            # their prior state and rows.
            manager_error = info["error"]
            complete = info["complete"] and not manager_error
            state = previous or PkgMachineState(asset=locked_asset, manager=manager)
            state.pm_available = info["available"]
            state.pm_version = info["version"]
            state.last_error = manager_error[:2000]
            state.last_payload = _capped_last_payload(manager_rows)
            state.last_scan = now
            if newest_inventory_id:
                state.last_inventory_id = newest_inventory_id
            elif inventory_id is not None:
                state.last_inventory_id = inventory_id

            catalog = {}
            # Last row for a duplicated id wins, matching the previous
            # per-row update_or_create semantics.
            upserts = {}
            for pid, row in info["package_rows"]:
                # _analyse_group has already validated the id and its type.
                key = (manager, pid)
                if key not in catalog:
                    catalog[key] = upsert_catalog_entry(row, close_default)
                pkg = catalog[key]
                if pkg is None:
                    complete = False
                    continue
                upserts[pid] = row
            seen_ids = set(upserts)
            if upserts:
                # One bounded bulk upsert instead of two queries per package
                # row per asset per hourly ingest.  "last_seen" is auto_now,
                # but it must be listed in update_fields so the
                # conflict-update path refreshes it too; prune_stale relies
                # on it for age-based staleness.  update_conflicts requires
                # PostgreSQL/SQLite/MySQL 8+; the rig is PostgreSQL.
                PkgInstalled.objects.bulk_create(
                    [
                        PkgInstalled(
                            asset=locked_asset,
                            manager=manager,
                            package_identifier=pid,
                            package=catalog[(manager, pid)],
                            source=_text(row.get("source"), 64),
                            name=_text(row.get("name"), 255),
                            installed_version=_text(row.get("version"), 128),
                            available_version=_text(
                                row.get("available_version"), 128
                            ),
                            is_upgradable=_as_bool(
                                row.get("is_upgradable", False)
                            ),
                            scope=_text(row.get("scope"), 16),
                            user_scope_only=_text(row.get("scope"), 16) == "user",
                        )
                        for pid, row in upserts.items()
                    ],
                    update_conflicts=True,
                    unique_fields=["asset", "manager", "package_identifier"],
                    update_fields=[
                        "source",
                        "package",
                        "name",
                        "installed_version",
                        "available_version",
                        "is_upgradable",
                        "scope",
                        "user_scope_only",
                        "last_seen",
                    ],
                )

            if complete:
                # Only this manager, and only after an explicit complete scan,
                # may have rows pruned.  Never build a chain of excludes for
                # every other provider on the asset.
                stale = PkgInstalled.objects.filter(asset=locked_asset, manager=manager)
                if seen_ids:
                    stale = stale.exclude(package_identifier__in=seen_ids)
                stale.delete()
                state.pending_upgrade_count = PkgInstalled.objects.filter(
                    asset=locked_asset, manager=manager, is_upgradable=True
                ).count()
            else:
                # Transient errors and ambiguous/partial scans preserve the
                # last good rows.  Do not advertise a fresh pending count from
                # an incomplete scan; the previous count remains diagnostic.
                if previous is None:
                    state.pending_upgrade_count = 0
                if not state.last_error:
                    state.last_error = "scan completeness unconfirmed; prior rows retained"

            state.save()
            existing[manager] = state

        return IngestResult(existing.values())


def ingest_all_stale(force=False, asset_ids=None):
    """Poll changed core sections for every asset, then refresh job status.

    ``asset_ids`` is an optional trusted scope for HTTP callers; ``None`` is
    the unrestricted scheduler path and an explicit empty list examines no
    assets.  The return value is the number of assets whose payload was
    examined, not the number of providers.  Individual asset failures are
    isolated and logged; a failed transaction cannot turn into a partial prune.
    """

    requested_asset_ids = None if asset_ids is None else list(asset_ids)
    sections = list(Section.objects.filter(name__in=SECTION_NAMES))
    if not sections:
        section_asset_ids = []
    else:
        section_rows = InventorySection.objects.filter(template_section__in=sections)
        if requested_asset_ids is not None:
            section_rows = section_rows.filter(base_id__in=requested_asset_ids)
        section_asset_ids = (
            section_rows.order_by()
            .values_list("base_id", flat=True)
            .distinct()
        )
    assets = InventoryBase.objects.filter(id__in=section_asset_ids)
    if requested_asset_ids is not None:
        assets = assets.filter(id__in=requested_asset_ids)
    count = 0
    # Id-only streaming iteration: only asset.pk is needed below, so the
    # fleet loop does not hold fully materialized InventoryBase rows.
    for asset in assets.distinct().only("id").iterator():
        try:
            latest_inventory_id = get_max_inventory_section_id(asset)
            if not force and (
                latest_inventory_id is None
                or not inventory_has_changes(asset, latest_inventory_id)
            ):
                continue
            ingest_asset(
                asset, force=force, latest_inventory_id=latest_inventory_id
            )
            count += 1
        except Exception:
            logger.exception("pkgmgr ingestion failed for asset %s", asset.id)

    # Deployment status is independent of inventory signals and must also be
    # refreshed during periodic ingestion/cleanup.
    try:
        from .services import refresh_nonterminal_jobs

        refresh_nonterminal_jobs(asset_ids=requested_asset_ids)
    except Exception:
        logger.exception("pkgmgr: nonterminal job refresh failed after ingestion")
    return count


def prune_stale(asset_ids=None):
    """Remove old rows only when no recent provider error protects them.

    ``asset_ids=None`` means unrestricted (used by trusted scheduler/cleanup
    callers).  An explicit empty list prunes nothing, which lets HTTP callers
    pass a scoped empty queryset without accidentally selecting the fleet.
    """

    from datetime import timedelta

    cutoff = timezone.now() - timedelta(days=STALE_DAYS)
    stale = PkgInstalled.objects.filter(last_seen__lt=cutoff)
    if asset_ids is not None:
        asset_ids = list(asset_ids)
        if not asset_ids:
            return 0
        stale = stale.filter(asset_id__in=asset_ids)

    # A transient provider error must not become a delayed deletion through
    # the age-based sweeper either.  Correlate on both asset and manager so a
    # single constant-size NOT EXISTS protects exactly the errored pairs.  No
    # Python loop, fleet-wide errored-row read, or large OR tree is built.
    errored = PkgMachineState.objects.filter(
        asset_id=OuterRef("asset_id"),
        manager=OuterRef("manager"),
    ).exclude(last_error="")
    if asset_ids is not None:
        errored = errored.filter(asset_id__in=asset_ids)
    stale = stale.annotate(pkgmgr_errored=Exists(errored)).filter(
        pkgmgr_errored=False
    )
    deleted, _ = stale.delete()
    return deleted
