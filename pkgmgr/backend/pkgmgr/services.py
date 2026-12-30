"""pkgmgr job orchestration: target resolution and deployment package creation.

Creates packages through the v3 deployment engine models (the same tables
the `/api/deployment/packages/` endpoint writes).

Multi-OS design (the extension started as a winget-only one, the shape below
is what it generalised to):
- resolved targets are grouped by OS (Windows / Linux) using the reported
  package-manager state first and the inventory `osname` as fallback;
- one deployment package is created per OS present in the target set
  (WIN: powershell runner handling winget and Chocolatey, plus the explicit
  WSL2 brew runner; LIN: bash runner handling apt, apk, pacman, flatpak, snap,
  nix, dnf, pkg), each with its own STORE + EXEC actions and one Result row per
  target asset;
- the job links all its packages via a M2M; status aggregation reads the
  Results of every linked package.

Package layout (verified live against the v3 agent):
- Action 1 (STORE): downloads the runner into the directory named by the
  action's `command` field (the directory must exist - the collector
  bootstrap/template create it).
- Action 2 (EXEC): runs the runner from its absolute path. The agent's EXEC
  working directory is the agent install dir, so absolute paths are required.
"""

from collections import defaultdict
import json
import logging
import os
import re
from pathlib import Path

from asset.asset_group.models import AssetGroup
from asset.inventory_base.models import InventoryBase
from deployment.action.models import DeploymentAction
from deployment.package.models import Package
from deployment.result.models import Result
from django.db import transaction
from django.db.models import Count, Q
from django.utils import timezone

from .models import (
    MANAGER_ORDER,
    PkgInstalled,
    PkgJob,
    PkgMachineState,
    PkgPackage,
    PkgSettings,
)
from .storage import (
    IndexLockUnavailable,
    atomic_write_json,
    download_file as storage_download_file,
    index_lock,
    read_bounded,
    store_content as _store_content,
    store_script as _store_script,
)
from .validation import (
    SAFE_TOKEN_RE,
    is_safe_process_name,
    is_safe_token,
    validate_package_id,
    validate_process_name,
)

logger = logging.getLogger("extensions.pkgmgr")

# default of the runner log-retention params; only passed when the settings
# differ, to stay inside the 200-char command budget
DEFAULT_LOG_RETENTION_DAYS = 30
# Explicit synchronous HTTP contract.  This is intentionally enforced in the
# HTTP layer, not in build_deployment_packages(), so scheduled automation can
# continue to process larger scopes in CHUNK_SIZE jobs.
MAX_MANUAL_TARGETS = 500
MANUAL_TARGET_LIMIT = MAX_MANUAL_TARGETS
RESULT_BATCH_SIZE = 100


class ManualTargetLimitExceeded(ValueError):
    def __init__(self, target_count, limit=MAX_MANUAL_TARGETS):
        self.target_count = target_count
        self.limit = limit
        super().__init__(
            f"manual request resolves {target_count} assets; the synchronous limit is {limit}"
        )


def validate_manual_target_count(asset_ids):
    count = len(set(asset_ids))
    if count > MAX_MANUAL_TARGETS:
        raise ManualTargetLimitExceeded(count)
    return count


def precheck_manual_target_count(target_type, target_ids):
    """Reject oversized manual targets before resolving member lists.

    ``resolve_target_assets`` materializes the full member list of an asset
    group or tag target, so a scope containing the whole fleet would be fully
    resolved before ``validate_manual_target_count`` could reject it.  This
    cheap SQL count fails fast instead.  Deliberately not enforced inside
    ``resolve_target_assets`` itself: the automation path legitimately
    resolves scopes larger than the synchronous manual ceiling and chunks
    them.
    """

    if target_type not in TARGET_TYPES:
        return
    if not isinstance(target_ids, (list, tuple)):
        return
    if target_type == "machine":
        ids = {
            value
            for value in target_ids
            if isinstance(value, int) and not isinstance(value, bool)
        }
        count = len(ids)
    elif target_type in TAG_TARGET_TYPES:
        # a tag is a name: the cheap count is the number of machines carrying
        # it, which is what the limit is about
        from .tags import assets_for_tags

        try:
            count = len(assets_for_tags(target_ids)[0])
        except (TypeError, ValueError, AttributeError):
            # Malformed values are rejected by resolve_target_assets anyway.
            return
    else:
        try:
            count = AssetGroup.objects.filter(id__in=list(target_ids)).aggregate(
                total=Count("assets", distinct=True)
            )["total"]
        except (TypeError, ValueError):
            # Malformed ids are rejected by resolve_target_assets anyway.
            return
    if count and count > MAX_MANUAL_TARGETS:
        raise ManualTargetLimitExceeded(count)


def _bulk_create_results(rows):
    """Insert Result rows in bounded batches, never in one fleet-sized SQL."""

    rows = list(rows)
    for offset in range(0, len(rows), RESULT_BATCH_SIZE):
        Result.objects.bulk_create(rows[offset : offset + RESULT_BATCH_SIZE])


# SAFE_TOKEN_RE is imported from validation.py; do not define a second,
# drifting command-line regex in this module.

WIN_RUNNER_PATH = r"C:\ProgramData\OCSInventory\pkgmgr\pkgmgr-runner.ps1"
WIN_BREW_RUNNER_PATH = r"C:\ProgramData\OCSInventory\pkgmgr\brew-runner.ps1"
WIN_STAGE_DIR = r"C:\ProgramData\OCSInventory\pkgmgr"
LIN_RUNNER_PATH = "/usr/local/lib/ocs-pkgmgr/runner.sh"
LIN_STAGE_DIR = "/usr/local/lib/ocs-pkgmgr"
MAC_RUNNER_PATH = "/usr/local/lib/ocs-pkgmgr/brew-runner.sh"
MAC_STAGE_DIR = "/usr/local/lib/ocs-pkgmgr"

OS_WIN = "WIN"
OS_LIN = "LIN"
OS_MAC = "MAC"

# UpgradeAll jobs carry the operator's package blacklist in a staged policy
# file: a command line is capped at 200 characters by core, so the list cannot
# travel as an argument.
# One package identifier per line: bash and PowerShell both read that without
# a JSON parser, and the identifiers are validated to contain no whitespace.
UPGRADE_POLICY_FILE_NAME = "pkgmgr-upgrade-policy.txt"


def upgrade_policy_payload(settings_obj):
    """Return the blacklisted identifiers to stage, or ``None`` when empty."""

    entries = [
        str(entry) for entry in (getattr(settings_obj, "upgrade_blacklist", None) or [])
    ]
    entries = [entry for entry in entries if entry]
    return entries or None


def upgrade_policy_content(entries):
    """Return the staged policy file body for ``entries``."""

    return "\n".join(entries) + "\n"


def upgrade_policy_path(os_key):
    """Absolute path the runner reads the policy file from (it is STOREd there)."""

    if os_key == OS_WIN:
        return WIN_STAGE_DIR + "\\" + UPGRADE_POLICY_FILE_NAME
    if os_key in (OS_LIN, OS_MAC):
        return LIN_STAGE_DIR + "/" + UPGRADE_POLICY_FILE_NAME
    raise ValueError("unknown runner OS")


class TargetResolutionError(ValueError):
    """A target was unknown, malformed, or outside the caller's asset scope."""

    def __init__(self, message, unknown_ids=None, out_of_scope_ids=None):
        super().__init__(message)
        self.unknown_ids = sorted(set(unknown_ids or []))
        self.out_of_scope_ids = sorted(set(out_of_scope_ids or []))


class UnknownOSError(ValueError):
    """No safe runner can be selected for an asset."""


class PendingResultsError(ValueError):
    """A job still has at least one nonterminal deployment Result."""


def validate_command_token(value, what):
    """Raise ValueError unless *value* is safe for its specific runner use."""

    if "process" in what.lower() or "service" in what.lower():
        validate_process_name(value)
        return value
    if what.lower() == "package id":
        validate_package_id(value)
        return value
    if not is_safe_token(value, 255):
        raise ValueError(
            f"unsafe {what}: {value!r} "
            "(ordinary safe token or one @scope/package form; no paths; "
            "ordinary IDs cannot start -, ~, / or @)"
        )
    return value


# target types that address objects by id (machines, asset groups) and types
# that address them by name (administrative-data tag values)
ID_TARGET_TYPES = ("machine", "asset_group", "multi_group")
TAG_TARGET_TYPES = ("tag", "multi_tag")
TARGET_TYPES = ID_TARGET_TYPES + TAG_TARGET_TYPES


def _normalise_target_ids(target_ids):
    """Normalise *machine/asset-group* ids (ints only, unchanged)."""

    if not isinstance(target_ids, (list, tuple)) or not target_ids:
        raise TargetResolutionError("target_ids must be a non-empty list of integers")
    if any(not isinstance(value, int) or isinstance(value, bool) for value in target_ids):
        raise TargetResolutionError("target_ids must be a list of integers")
    # Preserve order for stable snapshots while removing duplicates.
    return list(dict.fromkeys(target_ids))


def normalise_tag_targets(target_ids):
    """Normalise administrative-data tag values (strings, not ids).

    A tag is a name, not an id. The rule lives in tags.normalise_tag_values so
    the API, the automation and the deployment builder agree on what a valid
    tag is.
    """

    from .tags import normalise_tag_values

    if not isinstance(target_ids, (list, tuple)) or not target_ids:
        raise TargetResolutionError("tag targets require at least one tag value")
    try:
        return normalise_tag_values(target_ids)
    except ValueError as exc:
        raise TargetResolutionError(str(exc)) from exc


def _visible_ids(request):
    if request is None:
        return None
    from asset.inventory_base.scope import visible_asset_ids_for

    ids = visible_asset_ids_for(request)
    return None if ids is None else set(ids)


def resolve_target_assets(job, request=None, strict=True):
    """Resolve and validate a target snapshot without silently dropping IDs.

    ``request`` enables the core asset-scope check.  Out-of-scope and unknown
    IDs raise :class:`TargetResolutionError` before a job/package can be
    created.  ``strict=False`` is retained only for trusted legacy callers;
    security-sensitive HTTP and automation paths use the default.  Unknown
    and out-of-scope IDs raise even when strict=False; the flag only controls
    whether an empty resolved set is an error.
    """

    target_type = job.target_type
    if target_type not in TARGET_TYPES:
        raise TargetResolutionError("invalid target_type")
    # single-select types address exactly one object, whether that object is an
    # asset group or an administrative-data tag value
    if target_type in TAG_TARGET_TYPES:
        target_ids = normalise_tag_targets(job.target_ids)
    else:
        target_ids = _normalise_target_ids(job.target_ids)
    if target_type in ("asset_group", "tag") and len(target_ids) != 1:
        raise TargetResolutionError(
            "single targets require exactly one asset group id or one tag value"
        )

    ids = []
    unknown_ids = set()
    unknown_tags = set()
    if target_type == "machine":
        ids = target_ids
        existing = set(
            InventoryBase.objects.filter(id__in=ids).values_list("id", flat=True)
        )
        unknown_ids = set(ids) - existing
    elif target_type in TAG_TARGET_TYPES:
        # an administrative-data tag means "every machine whose TAG field
        # carries this value" - resolved through pkgmgr.tags, never through
        # AssetGroup (that was the bug this split fixes)
        from .tags import assets_for_tags

        ids, unknown_tags = assets_for_tags(target_ids)
    else:
        # an asset group: the union of its members, static or dynamic
        groups = list(AssetGroup.objects.filter(id__in=target_ids).prefetch_related("assets"))
        found_group_ids = {group.id for group in groups}
        unknown_ids = set(target_ids) - found_group_ids
        by_id = {group.id: group for group in groups}
        seen = set()
        for group_id in target_ids:
            group = by_id.get(group_id)
            if group is None:
                continue
            for asset in group.assets.all():
                if asset.id not in seen:
                    seen.add(asset.id)
                    ids.append(asset.id)

    if unknown_tags:
        # an unknown tag is never silently dropped: it usually means the value
        # was typed wrong, or those machines lost their administrative data
        raise TargetResolutionError(
            "unknown tag values: " + ", ".join(sorted(unknown_tags))
        )
    if unknown_ids:
        # Unknown IDs are never silently discarded, including for legacy
        # callers which pass strict=False.
        raise TargetResolutionError(
            "unknown target ids: " + ", ".join(map(str, sorted(unknown_ids))),
            unknown_ids=unknown_ids,
        )
    existing = set(
        InventoryBase.objects.filter(id__in=ids).values_list("id", flat=True)
    )
    unknown_ids.update(set(ids) - existing)
    if unknown_ids:
        # Unknown IDs are never silently discarded, including for legacy
        # callers which pass strict=False.
        raise TargetResolutionError(
            "unknown target ids: " + ", ".join(map(str, sorted(unknown_ids))),
            unknown_ids=unknown_ids,
        )
    ids = [asset_id for asset_id in dict.fromkeys(ids) if asset_id in existing]

    visible = _visible_ids(request)
    out_of_scope = set(ids) - visible if visible is not None else set()
    if out_of_scope:
        raise TargetResolutionError(
            "target assets outside your scope: "
            + ", ".join(map(str, sorted(out_of_scope))),
            out_of_scope_ids=out_of_scope,
        )
    if visible is not None:
        ids = [asset_id for asset_id in ids if asset_id in visible]
    if strict and not ids:
        raise TargetResolutionError("no machines resolve for this target")
    return ids


def group_assets_by_os(asset_ids):
    """Return ``{WIN: [...], LIN: [...], MAC: [...]}`` or fail closed.

    An absent/unrecognised ``osname`` is never silently treated as Linux.
    Manager state can add context but cannot make an unknown operating system
    safe to execute on.  All IDs are checked before any package is built.
    """

    asset_ids = list(dict.fromkeys(asset_ids))
    assets = {
        asset.id: asset
        for asset in InventoryBase.objects.filter(id__in=asset_ids)
    }
    missing = set(asset_ids) - set(assets)
    if missing:
        raise TargetResolutionError(
            "unknown target ids: " + ", ".join(map(str, sorted(missing))),
            unknown_ids=missing,
        )
    states = PkgMachineState.objects.filter(
        asset_id__in=asset_ids, pm_available=True
    ).values_list("asset_id", "manager")
    managers = defaultdict(set)
    for asset_id, manager in states:
        if manager:
            managers[asset_id].add(manager.lower())

    groups = {OS_WIN: [], OS_LIN: [], OS_MAC: []}
    unknown = []
    for asset_id in asset_ids:
        osname = (assets[asset_id].osname or "").lower()
        asset_managers = managers.get(asset_id, set())
        if "windows" in osname:
            # Homebrew on Windows is provided explicitly through WSL2.  The
            # collector reports it only when the per-user distro is usable;
            # blank-manager Windows jobs remain winget-only.
            if asset_managers - {"winget", "choco", "brew"}:
                raise UnknownOSError(
                    f"unsupported provider/OS combination for Windows asset {asset_id}"
                )
            groups[OS_WIN].append(asset_id)
        elif (
            "darwin" in osname
            or "macos" in osname
            or "mac os" in osname
            or osname.strip() in ("mac", "osx")
        ):
            if asset_managers - {"brew"}:
                raise UnknownOSError(
                    f"unsupported provider/OS combination for macOS asset {asset_id}"
                )
            groups[OS_MAC].append(asset_id)
        elif any(
            token in osname
            for token in ("linux", "debian", "ubuntu", "arch", "freebsd", "fedora", "rhel", "centos")
        ):
            if "winget" in asset_managers:
                raise UnknownOSError(
                    f"conflicting Windows provider state for Linux asset {asset_id}"
                )
            groups[OS_LIN].append(asset_id)
        else:
            unknown.append(asset_id)
    if unknown:
        raise UnknownOSError(
            "unknown OS for asset ids: " + ", ".join(map(str, unknown))
        )
    return groups


OS_KEYS = (OS_WIN, OS_LIN, OS_MAC)


def _ensure_manager_os_compatible(manager, os_key):
    """Reject unsupported provider/OS pairs instead of selecting a fallback."""

    if not manager:
        return
    # winget and Chocolatey are Windows-only: each has a Windows runner and
    # must never be routed to the Linux or macOS scripts.
    if manager in ("winget", "choco") and os_key != OS_WIN:
        raise ValueError(f"{manager} on {os_key} is an unsupported provider/OS combination")
    # brew is supported on Linux/macOS and on Windows through the explicit
    # WSL2 runner.  Other providers remain Linux-only.
    if manager not in ("winget", "choco", "brew") and os_key != OS_LIN:
        raise ValueError(f"{manager} on {os_key} is an unsupported provider/OS combination")


def _single_package_catalog(job):
    """Resolve exact catalog metadata for install/upgrade/reinstall."""

    if job.manager:
        # Search & deploy can name a brand-new upstream package which has
        # never been installed and therefore has no catalog row yet.  An
        # explicit manager+id is unambiguous; absence of metadata simply
        # means there are no processes to close.  Existing exact metadata
        # still wins when present.
        return PkgPackage.objects.filter(
            manager=job.manager, package_id=job.package_id
        ).first()
    matches = list(PkgPackage.objects.filter(package_id=job.package_id)[:2])
    if len(matches) != 1 or not matches[0].manager:
        raise ValueError(
            "blank manager requires exactly one catalog match with an explicit manager"
        )
    return matches[0]


def close_processes_by_os_for(job, asset_ids=None, groups=None):
    """Compute reviewed close lists for each actual target OS.

    Single-package actions use exact catalog metadata even for a new install.
    Installed rows are still checked for catalog/row manager disagreement.
    ``upgrade_all`` uses only relevant installed/upgradable rows, never a
    fleet-wide arbitrary catalog list.  The map always has WIN/LIN/MAC keys.
    """

    if asset_ids is None:
        asset_ids = job.asset_ids or resolve_target_assets(job)
    asset_ids = list(asset_ids)
    groups = groups if groups is not None else group_assets_by_os(asset_ids)
    result = {os_key: [] for os_key in OS_KEYS}
    if job.manager:
        for os_key, os_asset_ids in groups.items():
            if os_asset_ids:
                _ensure_manager_os_compatible(job.manager, os_key)
    if job.type == "uninstall":
        return result

    catalog_package = None
    if job.type in ("install", "upgrade", "reinstall"):
        catalog_package = _single_package_catalog(job)
        if catalog_package is None:
            # Explicit manager+id with no catalog metadata is a valid new
            # install and has an empty close list.  Never fall through to a
            # different provider's same-ID installed/catalog row.
            return result
        manager = job.manager or catalog_package.manager
        for os_key, os_asset_ids in groups.items():
            if os_asset_ids:
                _ensure_manager_os_compatible(manager, os_key)

    for os_key, os_asset_ids in groups.items():
        if not os_asset_ids or job.type not in (
            "install",
            "upgrade",
            "reinstall",
            "upgrade_all",
        ):
            continue
        rows = PkgInstalled.objects.filter(asset_id__in=os_asset_ids).select_related(
            "package"
        )
        if job.type == "upgrade_all":
            if job.manager:
                rows = rows.filter(manager=job.manager)
            rows = rows.filter(is_upgradable=True)
        else:
            # Check all same-ID installed rows, including a new-install target
            # set with no rows, for provider/catalog disagreement.
            rows = rows.filter(package_identifier=job.package_id)
        rows = list(rows.order_by("id"))
        names = set()
        if catalog_package is not None:
            manager = job.manager or catalog_package.manager
            for row in rows:
                if row.manager != manager:
                    raise ValueError("installed row and catalog manager disagree")
                if row.package and row.package.manager != row.manager:
                    raise ValueError("installed row and catalog manager disagree")
            if catalog_package.close_before_install:
                for name in catalog_package.process_names():
                    validate_process_name(name)
                    names.add(name)
        else:
            if not job.manager and job.type != "upgrade_all":
                manager_names = {row.manager for row in rows}
                if len(manager_names) > 1:
                    raise ValueError("ambiguous package manager for close-process confirmation")
            for row in rows:
                _ensure_manager_os_compatible(row.manager, os_key)
                package = row.package
                if not package or not package.close_before_install:
                    continue
                if package.manager != row.manager:
                    raise ValueError("installed row and catalog manager disagree")
                for name in package.process_names():
                    validate_process_name(name)
                    names.add(name)
        result[os_key] = sorted(names)
    return result


def normalize_close_processes_by_os(value):
    """Validate and normalize a confirmation map for exact comparison."""

    if not isinstance(value, dict):
        raise ValueError("confirmed_close_processes_by_os must be an object")
    unknown = set(value) - set(OS_KEYS)
    if unknown:
        raise ValueError("unknown OS keys in confirmed_close_processes_by_os")
    normalized = {}
    for os_key in OS_KEYS:
        names = value.get(os_key, [])
        if not isinstance(names, (list, tuple)):
            raise ValueError("per-OS close processes must be lists")
        for name in names:
            validate_process_name(name)
        normalized[os_key] = sorted(set(names))
    return normalized


def already_installed_summary(job, asset_ids):
    """How many targets already report this exact package installed.

    ``install`` is idempotent: on a machine that already carries the package the
    runner exits 0 immediately ("ALREADY-INSTALLED") without changing anything,
    and the console can only show that plain "Success". Counting the targets
    that already have it lets the preview *say so* before the operator deploys
    an install that turns out to be a no-op on most of the fleet.
    """

    targets = len(asset_ids or [])
    package_id = (job.package_id or "").strip()
    if not targets or not package_id:
        return {"count": 0, "targets": targets}
    rows = PkgInstalled.objects.filter(
        asset_id__in=asset_ids, package_identifier=package_id
    )
    if job.manager:
        rows = rows.filter(manager=job.manager)
    return {
        "count": rows.values("asset_id").distinct().count(),
        "targets": targets,
    }


def preview_for_job(job):
    """Return the side-effect-free job preview contract."""

    asset_ids = sorted(set(job.asset_ids or resolve_target_assets(job)))
    by_os = close_processes_by_os_for(job, asset_ids=asset_ids)
    union = sorted({name for names in by_os.values() for name in names})
    return {
        "asset_ids": asset_ids,
        "target_count": len(asset_ids),
        "close_processes": union,
        "close_processes_by_os": by_os,
        # an install that changes nothing on most targets must be visible
        # before the operator confirms it
        "already_installed": already_installed_summary(job, asset_ids),
        # "does this winget id exist at all?" - a typo used to surface only as
        # a wall of failures on the fleet (winget: no package found)
        "package_id_known": (
            package_id_known(job.package_id) if job.manager == "winget" else None
        ),
    }


def _close_processes_for(job):
    """Compatibility wrapper returning the union of the per-OS lists."""

    by_os = close_processes_by_os_for(job)
    return sorted({name for names in by_os.values() for name in names})


# winget sources the extension addresses by id. The source a package belongs
# to decides which shop an action must name; Store apps are not reachable
# through the winget-repo source and vice versa.
WINGET_SOURCES = ("winget", "msstore")


def winget_package_source(job):
    """Return the winget source that owns this job's package, or ""."""

    package_id = (job.package_id or "").strip()
    if not package_id:
        return ""
    asset_ids = [value for value in (job.asset_ids or []) if isinstance(value, int)]
    if not asset_ids:
        return ""
    sources = {
        str(value or "").strip().lower()
        for value in PkgInstalled.objects.filter(
            asset_id__in=asset_ids, manager="winget", package_identifier=package_id
        ).values_list("source", flat=True)
    }
    sources.discard("")
    # Mixed targets: keep the historical winget-repo behaviour rather than
    # guessing a shop.
    if sources == {"msstore"}:
        return "msstore"
    return ""


def _runner_command(job, os_key, close, settings_obj):
    if os_key not in OS_KEYS:
        raise ValueError("unknown runner OS")
    if job.type not in ("install", "upgrade", "upgrade_all", "uninstall", "reinstall"):
        raise ValueError("invalid job type")
    if job.type in ("install", "upgrade", "uninstall", "reinstall"):
        validate_command_token(job.package_id, "package id")
    mode = {
        "install": "Install",
        "upgrade": "Upgrade",
        "upgrade_all": "UpgradeAll",
        "uninstall": "Uninstall",
        "reinstall": "Reinstall",
    }[job.type]
    if os_key == OS_WIN:
        if job.manager not in ("", "winget", "choco", "brew"):
            raise ValueError(
                "Windows jobs require winget, chocolatey or explicit WSL2 brew"
            )
        # Blank-manager Windows jobs intentionally retain the original
        # winget-only behavior.  Brew must be explicit so its per-user WSL2
        # runner is never selected accidentally for a winget package.
        runner = WIN_BREW_RUNNER_PATH if job.manager == "brew" else WIN_RUNNER_PATH
        parts = [
            "powershell",
            "-ExecutionPolicy",
            "Bypass",
            "-File",
            runner,
            "-Mode",
            mode,
        ]
        # Chocolatey runs through the same Windows runner, so the provider must
        # be named explicitly; a blank manager stays winget-only.
        if job.manager == "choco":
            parts.extend(["-Manager", "choco"])
        stop_flag = "-CloseProcesses"
    else:
        runner = MAC_RUNNER_PATH if os_key == OS_MAC else LIN_RUNNER_PATH
        parts = ["/bin/bash", runner, "-Mode", mode]
        stop_flag = "-StopServices"
    if job.type in ("install", "upgrade", "uninstall", "reinstall"):
        parts.extend(["-PackageId", job.package_id])
        # Store packages exist only in the msstore source; naming the wrong
        # shop makes winget report "no package found". The runner defaults to
        # the winget-repo source, so only the Store case is spelled out.
        if os_key == OS_WIN and job.manager in ("", "winget"):
            if winget_package_source(job) == "msstore":
                parts.extend(["-Source", "msstore"])
    # An UpgradeAll job must know which packages the operator excluded.  The
    # list itself is staged as a file (a command line is capped at 200 chars);
    # only its path travels here.
    if job.type == "upgrade_all" and upgrade_policy_payload(settings_obj):
        parts.extend(["-UpgradePolicyFile", upgrade_policy_path(os_key)])
    # A per-manager UpgradeAll job must retain its provider hint too; without
    # it the Linux runner may select a different provider with the same ID.
    if os_key == OS_LIN and job.manager:
        if job.manager not in MANAGER_ORDER or job.manager == "winget":
            raise ValueError("invalid Linux package manager")
        parts.extend(["-Manager", job.manager])

    close = list(close or [])
    for name in close:
        validate_process_name(name)
    if close:
        parts.extend([stop_flag, ",".join(close)])
        grace = settings_obj.close_grace_period
        if not isinstance(grace, int) or isinstance(grace, bool) or not 0 <= grace <= 3600:
            raise ValueError("close grace period must be between 0 and 3600 seconds")
        # The runtime runners share this option name during the rolling
        # backend/runtime update.  Omit only the documented default (30).
        if grace != 30:
            parts.extend(["-CloseGracePeriodSeconds", str(grace)])
    retention = settings_obj.log_retention_days
    if not isinstance(retention, int) or isinstance(retention, bool) or retention < 1:
        raise ValueError("log retention must be a positive integer")
    if retention != DEFAULT_LOG_RETENTION_DAYS:
        parts.extend(["-LogRetentionDays", str(retention)])
    command = " ".join(parts)
    if len(command) > 200:
        raise ValueError(
            f"runner command exceeds the 200-char core limit ({len(command)} chars); "
            "shorten the package id or the stop-service list"
        )
    return command


def runner_command(job, os_key, close_processes=None, settings_obj=None):
    """Build one bounded EXEC command without dropping any close names."""

    if close_processes is None:
        close_processes = close_processes_by_os_for(job).get(os_key, [])
    settings_obj = settings_obj or PkgSettings.load()
    return _runner_command(job, os_key, close_processes, settings_obj)


OS_RUNNER_FILES = {
    OS_WIN: "pkgmgr-runner.ps1",
    OS_LIN: "linux/runner.sh",
    OS_MAC: "macos/brew-runner.sh",
}


RUNNER_FILES = {
    OS_WIN: "win/pkgmgr-runner.ps1",
    OS_LIN: "linux/runner.sh",
    OS_MAC: "macos/brew-runner.sh",
}
WIN_BREW_RUNNER_FILE = "win/brew-runner.ps1"


def runner_file_for_manager(manager, os_key):
    """Return the staged runner for an explicit manager and target OS."""
    if os_key not in RUNNER_FILES:
        raise ValueError("unknown runner OS")
    if os_key == OS_WIN and manager == "brew":
        return WIN_BREW_RUNNER_FILE
    return RUNNER_FILES[os_key]


def runner_file_for(job, os_key):
    return runner_file_for_manager(job.manager, os_key)


def prepare_job_build(
    job,
    file_entries=None,
    asset_ids=None,
    close_map=None,
    settings_obj=None,
    expected_asset_ids=None,
    require_saved=True,
    groups=None,
):
    """Validate a complete build before any package or result is created.

    ``groups`` lets a caller pass an already computed OS grouping through so
    the (two-query) ``group_assets_by_os`` classification does not run once
    per layer for the same job.
    """

    if require_saved and job.pk is None:
        raise ValueError("job must be saved before building packages")
    if asset_ids is None:
        asset_ids = job.asset_ids if job.asset_ids else resolve_target_assets(job)
    asset_ids = list(asset_ids)
    if not asset_ids:
        raise ValueError("no machines resolve for this target")
    if expected_asset_ids is not None and sorted(set(asset_ids)) != sorted(
        set(expected_asset_ids)
    ):
        raise TargetResolutionError("target snapshot changed after confirmation")
    if groups is None:
        groups = group_assets_by_os(asset_ids)
    if not any(groups.values()):
        raise ValueError("no buildable target OS for this job")
    if job.manager:
        for os_key, os_asset_ids in groups.items():
            if os_asset_ids:
                _ensure_manager_os_compatible(job.manager, os_key)
    fresh_close_map = close_processes_by_os_for(
        job, asset_ids=asset_ids, groups=groups
    )
    if close_map is not None:
        by_os = normalize_close_processes_by_os(close_map)
        if by_os != fresh_close_map:
            raise ValueError("close-process map changed after confirmation")
    else:
        by_os = fresh_close_map
    settings_obj = settings_obj or PkgSettings.load()
    commands = {}
    for os_key, os_asset_ids in groups.items():
        if not os_asset_ids:
            continue
        if file_entries is not None and os_key not in file_entries:
            raise ValueError(f"missing runner file for {os_key} targets")
        # This is intentionally completed for every OS before the first insert.
        commands[os_key] = _runner_command(
            job, os_key, by_os.get(os_key, []), settings_obj
        )
    return {
        "asset_ids": asset_ids,
        "groups": groups,
        "close_map": by_os,
        "commands": commands,
        "settings": settings_obj,
    }


def runner_entries_for(asset_ids, manager="", groups=None):
    """Store only the runner files needed by the validated OS groups."""

    if groups is None:
        groups = group_assets_by_os(asset_ids)
    return {
        os_key: _store_script(runner_file_for_manager(manager, os_key))
        for os_key in RUNNER_FILES
        if groups.get(os_key)
    }


@transaction.atomic
def build_deployment_packages(
    job,
    file_entries,
    close_map=None,
    expected_asset_ids=None,
    settings_obj=None,
    groups=None,
):
    """Create one short-named deployment package per validated target OS."""

    context = prepare_job_build(
        job,
        file_entries=file_entries,
        close_map=close_map,
        settings_obj=settings_obj,
        expected_asset_ids=expected_asset_ids,
        groups=groups,
    )
    asset_ids = context["asset_ids"]
    groups = context["groups"]
    commands = context["commands"]
    by_os = context["close_map"]
    job.asset_ids = asset_ids
    policy_payload = upgrade_policy_payload(context["settings"])
    if policy_payload is not None and job.type != "upgrade_all":
        # Only UpgradeAll consults the blacklist; other job types would carry
        # a file their runner never reads.
        policy_payload = None
    policy_entry = (
        _store_content(UPGRADE_POLICY_FILE_NAME, upgrade_policy_content(policy_payload))
        if policy_payload is not None
        else None
    )

    packages = []
    for os_key, os_asset_ids in groups.items():
        if not os_asset_ids:
            continue
        runner_file_name = runner_file_for(job, os_key)
        file_entry = file_entries[os_key]
        # Core Package.name and Result.name are both VARCHAR(128).  Do not
        # put an arbitrary-length package id in either field.
        package_name = f"PkgMgr job {job.id} {os_key}"
        result_name = f"PkgMgr job {job.id} {os_key}"
        description = (
            f"Generated by pkgmgr job #{job.id}. Type: {job.type}; "
            f"manager: {job.manager or '*'}; package_id: {job.package_id or '*'}; "
            f"target_type: {job.target_type}; target_ids: "
            f"{json.dumps(job.target_ids)}; asset_ids: {json.dumps(asset_ids)}; "
            f"os: {os_key}"
        )
        package = Package.objects.create(
            name=package_name,
            description=description,
            target_os=os_key,
        )
        DeploymentAction.objects.create(
            package=package,
            name=f"Store {os_key} runner",
            priority=1,
            action_type="STORE",
            command=(
                WIN_STAGE_DIR
                if os_key == OS_WIN
                else (MAC_STAGE_DIR if os_key == OS_MAC else LIN_STAGE_DIR)
            ),
            file=file_entry,
            original_file_name=Path(runner_file_name).name,
        )
        exec_priority = 2
        if policy_payload is not None:
            # The runner reads the blacklist from this staged file, so it must
            # land before the EXEC action runs.
            DeploymentAction.objects.create(
                package=package,
                name=f"Store {os_key} upgrade policy",
                priority=2,
                action_type="STORE",
                command=(
                    WIN_STAGE_DIR
                    if os_key == OS_WIN
                    else (MAC_STAGE_DIR if os_key == OS_MAC else LIN_STAGE_DIR)
                ),
                file=policy_entry,
                original_file_name=UPGRADE_POLICY_FILE_NAME,
            )
            exec_priority = 3
        DeploymentAction.objects.create(
            package=package,
            name=f"Run {os_key} action",
            priority=exec_priority,
            action_type="EXEC",
            command=commands[os_key],
            file=None,
            original_file_name=None,
        )
        _bulk_create_results(
            [
                Result(
                    package=package,
                    asset_id=asset_id,
                    name=result_name,
                    status=1,
                    comment="",
                )
                for asset_id in os_asset_ids
            ]
        )
        packages.append(package)

    if not packages:
        raise ValueError("no buildable target OS for this job")
    job.deployment_packages.set(packages)
    job.status = "assigned"
    job.close_processes = sorted(
        {name for names in by_os.values() for name in names}
    )
    job.result_summary = {
        "targets": len(asset_ids),
        "asset_ids": asset_ids,
        "package_id": job.package_id,
        "manager": job.manager,
        "packages": [package.id for package in packages],
        "close_processes_by_os": by_os,
        "package_created": timezone.now().isoformat(),
    }
    job.save(
        update_fields=[
            "asset_ids",
            "status",
            "close_processes",
            "result_summary",
            "updated_at",
        ]
    )
    logger.info(
        "pkgmgr job %s created deployment packages %s",
        job.id,
        [package.id for package in packages],
    )
    return packages


# backwards-compatible alias for single-call sites
def build_deployment_package(job, file_entry, runner_file_name=None):
    """Single-OS convenience wrapper (kept for older call sites)."""

    return build_deployment_packages(job, {OS_WIN: file_entry})[0]


def create_job(
    type_,
    package_id,
    target_type,
    target_ids,
    user=None,
    automated=False,
    manager="",
    request=None,
):
    """Validate targets first, then create a job with an immutable snapshot."""

    if type_ not in ("upgrade_all", "install", "upgrade", "uninstall", "reinstall"):
        raise ValueError("invalid job type")
    if package_id is None:
        package_id = ""
    if not isinstance(package_id, str):
        raise ValueError("package_id must be a string")
    if package_id or type_ != "upgrade_all":
        validate_package_id(package_id)
    if manager and manager not in MANAGER_ORDER:
        raise ValueError("invalid package manager")
    candidate = PkgJob(
        type=type_,
        package_id=package_id,
        manager=manager or "",
        target_type=target_type,
        target_ids=target_ids,
    )
    asset_ids = resolve_target_assets(candidate, request=request, strict=True)
    # a tag target stores tag VALUES, an id target stores ids
    stored_targets = (
        normalise_tag_targets(target_ids)
        if target_type in TAG_TARGET_TYPES
        else _normalise_target_ids(target_ids)
    )
    return PkgJob.objects.create(
        type=type_,
        package_id=package_id,
        manager=manager or "",
        target_type=target_type,
        target_ids=stored_targets,
        asset_ids=asset_ids,
        created_by=user,
        automated=automated,
        status="pending",
    )


REBOOT_REQUIRED_PREFIX = "REBOOT-REQUIRED:"
# Only a small prefix window is inspected.  The marker must be the exact,
# case-sensitive first token; log tails and arbitrary later mentions do not
# turn an ordinary failure into a reboot outcome.
REBOOT_PREFIX_SCAN_CHARS = 64


def is_reboot_required_result(result):
    """Return whether a core status-3 Result carries the runner reboot marker.

    Core Result intentionally keeps its 0/1/2/3 statuses.  Exit 3010 arrives
    as status 3, so the extension classifies the bounded comment prefix rather
    than inventing a persistence-incompatible status 4.
    """

    comment = getattr(result, "comment", None)
    return (
        getattr(result, "status", None) == 3
        and isinstance(comment, str)
        and comment[:REBOOT_PREFIX_SCAN_CHARS].startswith(REBOOT_REQUIRED_PREFIX)
    )


def result_outcome(result):
    """Map a core Result to the extension's explicit terminal/pending outcome."""

    if is_reboot_required_result(result):
        return "reboot_required"
    if result.status == 0:
        return "success"
    if result.status == 3:
        return "error"
    # Waiting, notified, NULL and unknown values all fail closed as pending.
    return "pending"


# Core's Result.date_created is the deploy time, identical for every target of
# a job (auto_now_add). The extension records what it can observe instead: when
# each machine's result status last changed. Observation granularity is the
# refresh interval, so the UI labels it as observed, not measured.
RESULT_TERMINAL_STATUSES = (0, 3)


def observe_result_statuses(job, results=None):
    """Record the moment each machine's core result status last changed.

    ``results`` may be a queryset or an iterable of ``Result`` rows; when it is
    omitted the job's own deployment packages are scanned. Only status changes
    (and first sightings) write rows, so a refresh on an idle job is cheap and
    never moves a timestamp.
    """

    from .models import PkgResultObservation

    if results is None:
        package_ids = list(
            job.deployment_packages.values_list("id", flat=True)
        )
        if not package_ids:
            return {}
        results = Result.objects.filter(package_id__in=package_ids)
    rows = [row for row in results if row.asset_id is not None]
    if not rows:
        return {}
    known = {
        observation.asset_id: observation
        for observation in PkgResultObservation.objects.filter(job=job)
    }
    now = timezone.now()
    to_create = []
    to_update = []
    for row in rows:
        observation = known.get(row.asset_id)
        if observation is None:
            to_create.append(
                PkgResultObservation(
                    job=job,
                    asset_id=row.asset_id,
                    status=row.status,
                    observed_at=now,
                )
            )
        elif observation.status != row.status:
            observation.status = row.status
            observation.observed_at = now
            to_update.append(observation)
    if to_create:
        PkgResultObservation.objects.bulk_create(
            to_create, ignore_conflicts=True, batch_size=RESULT_BATCH_SIZE
        )
    if to_update:
        PkgResultObservation.objects.bulk_update(
            to_update, ["status", "observed_at", "updated_at"], batch_size=RESULT_BATCH_SIZE
        )
    return None


def result_finished_at(job, results=None):
    """``{asset_id: datetime}`` for targets whose result reached a terminal status.

    Pending machines have no finish time: core cannot tell us one and we only
    know that nothing changed yet.
    """

    from .models import PkgResultObservation

    finished = {}
    observations = PkgResultObservation.objects.filter(job=job).values_list(
        "asset_id", "status", "observed_at"
    )
    for asset_id, status, observed_at in observations:
        if status in RESULT_TERMINAL_STATUSES:
            finished[asset_id] = observed_at
    return finished


def refresh_job_status(job):
    """Aggregate Results; pending wins and reboot is not an ordinary error.

    The job row is locked for the read-compute-write cycle so two concurrent
    refreshers (HTTP refresh action, hourly ingestion, retry precheck)
    cannot interleave their writes.
    """

    with transaction.atomic():
        locked = (
            PkgJob.objects.select_for_update()
            .prefetch_related("deployment_packages")
            .get(pk=job.pk)
        )
        package_ids = [package.id for package in locked.deployment_packages.all()]
        if not package_ids:
            return job.status
        results = list(Result.objects.filter(package_id__in=package_ids))
        total = len(results)
        if not total:
            return job.status
        # record status transitions while the results are already in memory
        observe_result_statuses(locked, results)
        outcomes = [result_outcome(result) for result in results]
        success = outcomes.count("success")
        reboots = outcomes.count("reboot_required")
        errors = outcomes.count("error")
        pending = outcomes.count("pending")
        if pending:
            status = "assigned"
            outcome = "pending"
        elif errors:
            status = "partial" if success or reboots else "failed"
            outcome = "partial" if success or reboots else "failed"
        elif reboots:
            # 3010 can mean that the operation completed but the machine needs a
            # reboot.  Keep the existing job vocabulary, but do not call it done
            # or failed; the explicit outcome and count drive operator handling.
            status = "partial"
            outcome = "reboot_required"
        else:
            status = "done"
            outcome = "success"
        locked.status = status
        locked.result_summary = {
            **(locked.result_summary or {}),
            "success": success,
            "errors": errors,
            "reboot_required": reboots,
            "pending": pending,
            "total": total,
            "outcome": outcome,
        }
        locked.save(update_fields=["status", "result_summary", "updated_at"])
        # Mirror onto the caller's instance so serializers see the fresh
        # values even when the caller reuses the passed object.
        job.status = status
        job.result_summary = locked.result_summary
        return status


def _pending_result_q():
    return Q(status__isnull=True) | ~Q(status__in=(0, 3))


def refresh_nonterminal_jobs(asset_ids=None):
    """Refresh active jobs and terminal-looking jobs with pending Results.

    Historical terminal jobs with only success/error Results are not rewritten
    on every hourly poll.  When ``asset_ids`` is supplied, only jobs whose
    complete snapshot is contained in that scope are touched.
    """

    from deployment.result.models import Result

    scope = None if asset_ids is None else set(asset_ids)
    if scope is not None and not scope:
        return 0
    pending_packages = Result.objects.filter(_pending_result_q()).values("package_id")
    active = Q(status__in=("pending", "packaged", "assigned"))
    jobs = (
        PkgJob.objects.filter(deployment_packages__isnull=False)
        .filter(active | Q(deployment_packages__id__in=pending_packages))
        .distinct()
        .prefetch_related("deployment_packages")
    )
    count = 0
    for job in list(jobs):
        if scope is not None:
            job_assets = set(job.asset_ids or [])
            if not job_assets or not job_assets.issubset(scope):
                continue
        refresh_job_status(job)
        count += 1
    return count


def failed_asset_ids_for_retry(job):
    """Return only failed assets, or raise when retry is ambiguous/unsafe."""

    refresh_job_status(job)
    package_ids = [package.id for package in job.deployment_packages.all()]
    results = list(Result.objects.filter(package_id__in=package_ids))
    outcomes_by_result = {
        result.id: result_outcome(result) for result in results
    }
    if any(outcome == "pending" for outcome in outcomes_by_result.values()):
        raise PendingResultsError("a pending Result blocks retry")
    if not results:
        raise ValueError("the original job has no deployment Results to retry")
    snapshot = list(job.asset_ids or [])
    if not snapshot:
        raise ValueError("the original job has no target snapshot to retry")
    by_asset = defaultdict(list)
    for result in results:
        if result.asset_id is None:
            raise ValueError("group-only/ambiguous Results cannot be retried safely")
        by_asset[result.asset_id].append(outcomes_by_result[result.id])
    if set(by_asset) != set(snapshot):
        raise ValueError("the original Result snapshot is incomplete")
    failed = []
    reboot_assets = []
    for asset_id in snapshot:
        outcomes = set(by_asset[asset_id])
        if len(outcomes) != 1:
            raise ValueError("conflicting Results for an asset block retry")
        if outcomes == {"error"}:
            failed.append(asset_id)
        elif outcomes == {"reboot_required"}:
            reboot_assets.append(asset_id)
        # Success and reboot-required assets are deliberately never retried as
        # ordinary failures; pending was rejected above.
    if not failed:
        if reboot_assets:
            raise ValueError(
                "there are no ordinary failed assets to retry; "
                "reboot-required assets need operator handling"
            )
        raise ValueError("there are no failed assets to retry")
    return failed


# community-maintained winget package index export (fallback for Search &
# deploy; winget itself can only search on clients)
DEFAULT_INDEX_URL = (
    "https://raw.githubusercontent.com/svrooij/winget-pkgs-index/main/index.json"
)


MAX_DOWNLOAD_BYTES = 64 * 1024 * 1024
MAX_HTTP_BYTES = 8 * 1024 * 1024


def winget_index_ids():
    """Normalised ids from the cached winget index, or ``None`` when absent.

    The index is the console's own search source, so it can answer "does this
    package id exist at all?" before a fleet deployment is built. ``None``
    means the question cannot be answered (no index yet), never "not found".
    """

    from pathlib import Path

    from django.conf import settings as django_settings

    path = Path(django_settings.MEDIA_ROOT) / "pkgmgr" / "winget-index.json"
    try:
        entries = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    if not isinstance(entries, list):
        return None
    return {
        str(entry.get("PackageIdentifier") or "").casefold()
        for entry in entries
        if isinstance(entry, dict) and entry.get("PackageIdentifier")
    }


def package_id_known(package_id):
    """``True``/``False`` when the cached index can judge, ``None`` when it cannot."""

    package_id = (package_id or "").strip()
    if not package_id:
        return None
    ids = winget_index_ids()
    if ids is None:
        return None
    return package_id.casefold() in ids


def _download_file(url, dest, max_bytes=MAX_DOWNLOAD_BYTES):
    """Bounded timeout download with an atomic destination replacement."""

    return storage_download_file(
        url, dest, timeout=UPSTREAM_TIMEOUT, max_bytes=max_bytes
    )


def refresh_package_index(force=False, url=None):
    """Refresh the winget index without ever destroying a good old file."""

    import tempfile
    from datetime import timedelta

    from django.conf import settings as django_settings

    settings = PkgSettings.load()
    if not force and settings.last_index_refresh:
        interval = timedelta(hours=settings.index_refresh_interval_hours)
        if timezone.now() - settings.last_index_refresh < interval:
            return True, "index is recent"
    url = url or DEFAULT_INDEX_URL
    out = Path(django_settings.MEDIA_ROOT) / "pkgmgr" / "winget-index.json"
    try:
        with index_lock(out):
            # Reload settings after waiting for/acquiring the lock: a worker
            # blocked on the lock must see the winner's last_index_refresh,
            # not the snapshot taken before waiting, or it repeats a
            # completed refresh.
            settings = PkgSettings.load()
            if not force and settings.last_index_refresh:
                interval = timedelta(hours=settings.index_refresh_interval_hours)
                if timezone.now() - settings.last_index_refresh < interval:
                    return True, "index is recent"
            with tempfile.TemporaryDirectory() as tmp:
                dest = Path(tmp) / "index.json"
                _download_file(url, dest)
                entries = json.loads(dest.read_text(encoding="utf-8"))
            if not isinstance(entries, list) or any(
                not isinstance(entry, dict) for entry in entries
            ):
                return False, "unexpected index format; previous index preserved"
            normalized = [
                {
                    "PackageIdentifier": entry.get("PackageIdentifier")
                    or entry.get("PackageId", ""),
                    "Name": entry.get("Name", ""),
                    "Version": entry.get("Version", ""),
                    "Publisher": entry.get("Publisher", ""),
                }
                for entry in entries
                if entry.get("PackageIdentifier") or entry.get("PackageId")
            ]
            # Serialize and replace only after the complete download/parse has
            # succeeded.  atomic_write_json uses a same-directory temp + replace.
            atomic_write_json(out, normalized[:50000])
            settings.last_index_refresh = timezone.now()
            settings.save(update_fields=["last_index_refresh"])
    except IndexLockUnavailable:
        # A concurrent worker holds the lock.  Surface this distinctly so
        # callers can map it to 409 instead of a misleading upstream failure;
        # the previous index is untouched.
        raise
    except Exception as exc:
        logger.exception("package index refresh failed")
        return False, f"index refresh failed; previous index preserved: {exc}"
    logger.info("pkgmgr: package index refreshed: %d entries", len(normalized))
    suffix = " (output capped at 50000)" if len(normalized) > 50000 else ""
    return True, f"index refreshed: {len(normalized)} entries{suffix}"


BREW_FORMULA_URL = "https://formulae.brew.sh/api/formula.json"
BREW_CASK_URL = "https://formulae.brew.sh/api/cask.json"


def brew_index_path():
    """Path of the cached Homebrew index (built by refresh_brew_index)."""
    from django.conf import settings as django_settings

    return Path(django_settings.MEDIA_ROOT) / "pkgmgr" / "brew-index.json"


def refresh_brew_index():
    """Build brew's index, preserving the old file on any partial failure."""

    import tempfile

    from django.conf import settings as django_settings

    out = Path(django_settings.MEDIA_ROOT) / "pkgmgr" / "brew-index.json"
    entries = []
    try:
        with index_lock(out):
            with tempfile.TemporaryDirectory() as tmp:
                for url, kind in (
                    (BREW_FORMULA_URL, "Homebrew core"),
                    (BREW_CASK_URL, "Homebrew Cask"),
                ):
                    dest = Path(tmp) / ("brew-" + kind.replace(" ", "") + ".json")
                    try:
                        _download_file(url, dest)
                        data = json.loads(dest.read_text(encoding="utf-8"))
                        if not isinstance(data, list) or any(
                            not isinstance(item, dict) for item in data
                        ):
                            raise ValueError("unexpected brew index format")
                        for item in data:
                            if kind == "Homebrew Cask":
                                name = item.get("token") or ""
                                display = ", ".join(item.get("name") or []) or name
                                version = item.get("version") or ""
                            else:
                                name = item.get("name") or ""
                                display = item.get("full_name") or name
                                version = (item.get("versions") or {}).get("stable") or ""
                            if not name:
                                continue
                            entries.append(
                                {
                                    "PackageIdentifier": name,
                                    "Name": display,
                                    "Version": version,
                                    "Publisher": kind,
                                }
                            )
                    except Exception as exc:
                        # Do not write a half formula/half cask index and do
                        # not label the refresh as successful.  The old file
                        # remains untouched because the final write is below.
                        logger.exception("pkgmgr: %s refresh failed", kind)
                        return False, (
                            f"brew index partial failure in {kind}: {exc}; "
                            "previous index preserved"
                        )
            atomic_write_json(out, entries)
    except IndexLockUnavailable:
        # Distinct from an upstream failure: another worker is refreshing.
        raise
    except Exception as exc:
        logger.exception("pkgmgr: brew index refresh failed")
        return False, f"brew index refresh failed; previous index preserved: {exc}"
    logger.info("pkgmgr: brew index refreshed: %d entries", len(entries))
    return True, f"brew index refreshed: {len(entries)} entries"


# Alpine: the official download CDN serves APKINDEX tarballs, a documented
# format, so the index is built from them instead of scraping the
# pkgs.alpinelinux.org web UI (which is paged and has no query API).
# Only x86_64 is read: Alpine package *names* are architecture independent and
# each machine resolves its own architecture when it installs.  edge comes
# first so a package that exists in both branches appears once, at the newest
# version.
APK_INDEX_SOURCE = (
    "https://dl-cdn.alpinelinux.org/alpine/{branch}/{repo}/x86_64/APKINDEX.tar.gz"
)
APK_INDEX_BRANCHES = ("edge", "latest-stable")
APK_INDEX_REPOS = ("main", "community")
APK_INDEX_MAX_ENTRIES = 60000


def apk_index_path():
    """Path of the cached Alpine index (built by refresh_apk_index)."""
    from django.conf import settings as django_settings

    return Path(django_settings.MEDIA_ROOT) / "pkgmgr" / "apk-index.json"


def _parse_apkindex(text, limit=APK_INDEX_MAX_ENTRIES):
    """Return (name, version) pairs from an APKINDEX file body.

    APKINDEX is a blank-line separated list of stanzas with one-letter keys;
    P is the package name, V the version.  Stanzas without both are skipped.
    """

    pairs = []
    for stanza in text.split("\n\n"):
        if len(pairs) >= limit:
            break
        name = version = ""
        for line in stanza.splitlines():
            if line.startswith("P:"):
                name = line[2:].strip()
            elif line.startswith("V:"):
                version = line[2:].strip()
        if name and version:
            pairs.append((name, version))
    return pairs


def refresh_apk_index():
    """Build apk's index, preserving the old file on any partial failure."""

    import tarfile
    import tempfile

    out = apk_index_path()
    entries = []
    seen = set()
    try:
        with index_lock(out):
            with tempfile.TemporaryDirectory() as tmp:
                for branch in APK_INDEX_BRANCHES:
                    for repo in APK_INDEX_REPOS:
                        label = f"Alpine {branch} {repo}"
                        url = APK_INDEX_SOURCE.format(branch=branch, repo=repo)
                        dest = Path(tmp) / f"{branch}-{repo}.tar.gz"
                        try:
                            _download_file(url, dest)
                            with tarfile.open(dest, "r:gz") as archive:
                                member = archive.extractfile("APKINDEX")
                                if member is None:
                                    raise ValueError("APKINDEX member is missing")
                                text = member.read().decode("utf-8", "replace")
                            for name, version in _parse_apkindex(text):
                                if name in seen or not is_safe_token(name):
                                    continue
                                if len(entries) >= APK_INDEX_MAX_ENTRIES:
                                    break
                                seen.add(name)
                                entries.append(
                                    {
                                        "PackageIdentifier": name,
                                        "Name": name,
                                        "Version": version,
                                        "Publisher": label,
                                    }
                                )
                        except Exception as exc:
                            # Never write a partial index and never report a
                            # partial refresh as success: the old file stays.
                            logger.exception("pkgmgr: apk index %s failed", label)
                            return False, (
                                f"apk index partial failure in {label}: {exc}; "
                                "previous index preserved"
                            )
            if not entries:
                return False, "apk index refresh produced no entries; previous index preserved"
            atomic_write_json(out, entries)
    except IndexLockUnavailable:
        raise
    except Exception as exc:
        logger.exception("pkgmgr: apk index refresh failed")
        return False, f"apk index refresh failed; previous index preserved: {exc}"
    logger.info("pkgmgr: apk index refreshed: %d entries", len(entries))
    return True, f"apk index refreshed: {len(entries)} entries"


# ---------------------------------------------------------------- repositories
# custom repository rollout: one deployment package per repository, carrying
# the definition JSON + the per-OS register script, one Result per target.
# nix and apk are deliberately absent: channels/flakes are configured per
# machine (and pinning them needs a root-owned channels/registry decision),
# and /etc/apk/repositories is a plain per-machine file that the apk index
# cache must be refreshed for - neither is a repository object this extension
# can roll out safely.  Chocolatey sources would need 'choco source add' plus
# an admin-owned configuration, so it is out of scope too.
REPO_OS = {
    "winget": "WIN",
    "apt": "LIN",
    "pacman": "LIN",
    "dnf": "LIN",
    "flatpak": "LIN",
}
REPO_SCRIPTS = {
    "WIN": "win/repo-add.ps1",
    "LIN": "linux/repo-add.sh",
}
PACMAN_FULL_SYNC_NOTICE = (
    "Arch Linux: this rollout does not synchronize package databases. Until "
    "a full explicit pacman -Syu runs on each target, packages from the new "
    "repository remain invisible to pacman -Si/-S. Run that full upgrade "
    "before resolving or installing them; never attempt a partial upgrade."
)


@transaction.atomic
def build_repository_rollout(repos, asset_ids, override=False):
    """Build repository packages after validating every target and command."""

    repos = list(repos)
    asset_ids = list(asset_ids)
    if not asset_ids:
        raise ValueError("no repository targets resolve")
    groups = group_assets_by_os(asset_ids)
    packages, skipped, plans = [], [], []
    # Plan and validate the complete rollout before the first Package or
    # FileManager insert.  This avoids a long later repo leaving earlier ones
    # assigned after a validation error.
    for repo in repos:
        os_key = REPO_OS.get(repo.manager)
        if not os_key:
            skipped.append(f"{repo.name} (unsupported manager)")
            continue
        targets = groups.get(os_key, [])
        if not targets:
            skipped.append(f"{repo.name} (no {os_key} target)")
            continue
        if repo.pk is None:
            raise ValueError("repository must be saved before rollout")
        stage = WIN_STAGE_DIR if os_key == OS_WIN else LIN_STAGE_DIR
        def_name = f"pkgmgr-repo-{repo.name}.json"
        def_content = json.dumps(
            {
                "name": repo.name,
                "manager": repo.manager,
                "url": repo.url,
                "key_url": repo.key_url,
                "suite": repo.suite,
                "components": repo.components,
                "extra_args": repo.extra_args,
                "override": bool(override),
            }
        )
        if os_key == OS_WIN:
            command = (
                "powershell -ExecutionPolicy Bypass "
                f"-File {stage}\\repo-add.ps1 -DefFile {stage}\\{def_name}"
            )
        else:
            command = f"/bin/bash {stage}/repo-add.sh {stage}/{def_name}"
        if len(command) > 200:
            raise ValueError(
                f"register command for repo '{repo.name}' exceeds the 200-char "
                "core limit; shorten the repository name"
            )
        plans.append((repo, os_key, targets, stage, def_name, def_content, command))

    for repo, os_key, targets, stage, def_name, def_content, command in plans:
        package_name = f"PkgMgr repo {repo.id} {os_key}"
        result_name = f"PkgMgr repo {repo.id} {os_key}"
        description = (
            f"Registers pkgmgr repository id={repo.id}; name={repo.name}; "
            f"manager={repo.manager}; url={repo.url}; key_url={repo.key_url}; "
            f"suite={repo.suite}; components={repo.components}; "
            f"extra_args={repo.extra_args}; override={bool(override)}; "
            f"target_ids={json.dumps(targets)}; os={os_key}"
        )
        if repo.manager == "pacman":
            description += " Operator requirement: " + PACMAN_FULL_SYNC_NOTICE
        package = Package.objects.create(
            name=package_name, description=description, target_os=os_key
        )
        fm_def = _store_content(def_name, def_content)
        DeploymentAction.objects.create(
            package=package,
            name="Store repo definition",
            priority=1,
            action_type="STORE",
            command=stage,
            file=fm_def,
            original_file_name=def_name,
        )
        fm_script = _store_script(REPO_SCRIPTS[os_key])
        DeploymentAction.objects.create(
            package=package,
            name="Store register script",
            priority=2,
            action_type="STORE",
            command=stage,
            file=fm_script,
            original_file_name=Path(REPO_SCRIPTS[os_key]).name,
        )
        DeploymentAction.objects.create(
            package=package,
            name="Register repository",
            priority=3,
            action_type="EXEC",
            command=command,
            file=None,
            original_file_name=None,
        )
        _bulk_create_results(
            [
                Result(
                    package=package,
                    asset_id=asset_id,
                    name=result_name,
                    status=1,
                    comment="",
                )
                for asset_id in targets
            ]
        )
        repo.last_rollout = timezone.now()
        repo.save(update_fields=["last_rollout", "updated_at"])
        packages.append(package)
        logger.info(
            "pkgmgr: repository rollout %s -> package %s (%d targets)",
            repo.name,
            package.id,
            len(targets),
        )
    if not packages:
        raise ValueError("no repository could be rolled out: " + "; ".join(skipped))
    return packages, skipped


# ------------------------------------------------------- upstream search
# server-side search against the distro / AUR package APIs so Search &
# deploy finds packages nobody has installed yet
UPSTREAM_TIMEOUT = 10  # seconds


class UpstreamSearchUnavailable(Exception):
    """A provider's search source could not be queried.

    This is deliberately not an empty result list: "the search backend is
    down/refusing us" and "no package matches" must never look the same in
    the console, or an operator concludes the package does not exist.
    """


def _http_get_json(url, headers=None):
    import urllib.request

    req = urllib.request.Request(url, headers=headers or {})  # nosec
    try:
        with urllib.request.urlopen(req, timeout=UPSTREAM_TIMEOUT) as resp:
            return json.loads(read_bounded(resp, MAX_HTTP_BYTES).decode("utf-8"))
    except Exception:
        logger.warning("pkgmgr: upstream search failed: %s", url)
        return None


def _http_post_json(url, body, headers=None):
    import urllib.request

    data = json.dumps(body).encode("utf-8")
    request_headers = {"Content-Type": "application/json"}
    request_headers.update(headers or {})
    req = urllib.request.Request(  # nosec
        url,
        data=data,
        headers=request_headers,
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=UPSTREAM_TIMEOUT) as resp:
            return json.loads(read_bounded(resp, MAX_HTTP_BYTES).decode("utf-8"))
    except Exception:
        logger.warning("pkgmgr: upstream search failed: %s", url)
        return None


def _http_get_text(url, headers=None, max_bytes=MAX_HTTP_BYTES):
    import urllib.request

    req = urllib.request.Request(url, headers=headers or {})  # nosec
    try:
        with urllib.request.urlopen(req, timeout=UPSTREAM_TIMEOUT) as resp:
            return read_bounded(resp, max_bytes).decode("utf-8", errors="replace")
    except Exception:
        logger.warning("pkgmgr: upstream search failed: %s", url)
        return None


APT_SEARCH_MAX_HTML_BYTES = 1024 * 1024
UPSTREAM_SEARCH_RESULT_LIMIT = 50

# nix: the Elasticsearch backend that powers search.nixos.org.  nixpkgs has no
# documented query API, so this is treated as a best-effort source rather than
# a contract: one bounded request per uncached query (the shared search cache
# and the per-user throttle bound the rate), no retries, and a failure raises
# UpstreamSearchUnavailable instead of pretending "no such package".  The
# index name is wildcarded on the mapping schema version and the only channel
# this console deploys from (nixpkgs-unstable), so a schema bump does not
# silently empty the catalog.  The upstream console also rotates its read-only
# credentials, so the whole URL and the credentials can be overridden without
# a code change (OCS_PKGMGR_NIX_SEARCH_URL / _USER / _PASSWORD).
NIX_SEARCH_URL = os.environ.get(
    "OCS_PKGMGR_NIX_SEARCH_URL",
    "https://search.nixos.org/backend/latest-*-nixos-unstable/_search",
)
NIX_SEARCH_USER = os.environ.get("OCS_PKGMGR_NIX_SEARCH_USER", "aWVSALXpZv")
NIX_SEARCH_PASSWORD = os.environ.get(
    "OCS_PKGMGR_NIX_SEARCH_PASSWORD", "X8gPHnzL52wFEekuxsfQ9cSh"
)


def _nix_search(query):
    """Query the nixpkgs search backend; returns nixpkgs attribute names.

    An attribute name is exactly what the runner acts on
    (``nix profile install nixpkgs#<attr>`` / ``nix-env -iA nixpkgs.<attr>``),
    so it is the package identifier here - never the pname or the store name.
    """

    import base64

    body = {
        "from": 0,
        # The index name is wildcarded, so the same package can come back from
        # several index snapshots; ask for more than the result cap and dedupe
        # by attribute name below.
        "size": UPSTREAM_SEARCH_RESULT_LIMIT * 4,
        "query": {
            "bool": {
                "filter": [{"term": {"type": "package"}}],
                "must": [
                    {
                        "multi_match": {
                            "query": query,
                            "fields": [
                                "package_attr_name^9",
                                "package_attr_name.*",
                                "package_pname^6",
                                "package_description",
                                "package_longDescription",
                            ],
                        }
                    }
                ],
            }
        },
    }
    token = base64.b64encode(
        f"{NIX_SEARCH_USER}:{NIX_SEARCH_PASSWORD}".encode("utf-8")
    ).decode("ascii")
    data = _http_post_json(
        NIX_SEARCH_URL, body, headers={"Authorization": f"Basic {token}"}
    )
    if data is None:
        raise UpstreamSearchUnavailable(
            "the nixpkgs search backend could not be queried; deploy a nix "
            "package by naming its attribute in Deploy by Package ID "
            "(e.g. nixpkgs#firefox)"
        )
    entries = []
    seen = set()
    for hit in (data.get("hits") or {}).get("hits") or []:
        source = hit.get("_source") or {}
        attr = str(source.get("package_attr_name") or "").strip()
        if not attr or attr in seen or not is_safe_token(attr):
            continue
        if len(entries) >= UPSTREAM_SEARCH_RESULT_LIMIT:
            break
        seen.add(attr)
        entries.append(
            {
                "PackageIdentifier": attr,
                "Name": source.get("package_pname") or attr,
                "Version": source.get("package_pversion") or "",
                "Publisher": "nixpkgs",
            }
        )
    return entries


def _parse_debian_binary_names(html):
    """Parse only bounded packages.debian.org binary-name result headings."""

    from html.parser import HTMLParser

    class Parser(HTMLParser):
        def __init__(self):
            super().__init__(convert_charrefs=True)
            self.in_results = False
            self.div_depth = 0
            self.in_package_heading = False
            self.heading_parts = []
            self.names = []
            self.seen = set()

        def handle_starttag(self, tag, attrs):
            attributes = dict(attrs)
            if tag == "div":
                if self.in_results:
                    self.div_depth += 1
                elif attributes.get("id") == "psearchres":
                    self.in_results = True
                    self.div_depth = 1
            if (
                tag == "h3"
                and self.in_results
                and len(self.names) < UPSTREAM_SEARCH_RESULT_LIMIT
            ):
                self.in_package_heading = True
                self.heading_parts = []

        def handle_data(self, data):
            if self.in_package_heading:
                self.heading_parts.append(data)

        def handle_endtag(self, tag):
            if tag == "h3" and self.in_package_heading:
                text = "".join(self.heading_parts).strip()
                match = re.fullmatch(r"Package\s+(\S+)", text)
                if match:
                    name = match.group(1)
                    if is_safe_token(name) and name not in self.seen:
                        self.seen.add(name)
                        self.names.append(name)
                self.in_package_heading = False
                self.heading_parts = []
            if tag == "div" and self.in_results:
                self.div_depth -= 1
                if self.div_depth == 0:
                    self.in_results = False
                    self.in_package_heading = False

    parser = Parser()
    # _http_get_text enforces the byte cap before decoding; the parser also
    # stops collecting at 50 names.  No source-package links or arbitrary
    # page headings are accepted as installable binary IDs.
    parser.feed(html[:APT_SEARCH_MAX_HTML_BYTES])
    parser.close()
    return parser.names


def upstream_search(manager, query):
    """Search the upstream package source of a provider.

    apt: packages.debian.org binary-package name results (bounded HTML);
    pacman: AUR RPC; flatpak: Flathub search; snap: Snap Store find API.
    dnf searches source projects (Pagure) and pkg the FreeBSD ports tree;
    those source/port names are not represented as resolved binary versions.
    brew uses the cached formulae.brew.sh index (see refresh_brew_index).
    apk uses the cached APKINDEX index (see refresh_apk_index) - the Alpine
    web UI is not a query API and APKINDEX is a documented format, so the
    index carries the catalog and nothing is fetched live here.
    nix queries the nixpkgs search backend and returns attribute names (see
    _nix_search); it raises UpstreamSearchUnavailable when that backend
    cannot be reached, so a refused request never reads as "no such package".

    Returns entries in the same shape as the local winget index:
    {PackageIdentifier, Name, Version, Publisher}.
    """
    import urllib.parse

    query = (query or "").strip()
    if len(query) < 2:
        return []
    if manager == "apt":
        url = "https://packages.debian.org/search?" + urllib.parse.urlencode(
            {
                "keywords": query,
                "searchon": "names",
                "suite": "stable",
                "section": "all",
            }
        )
        html = _http_get_text(
            url, max_bytes=APT_SEARCH_MAX_HTML_BYTES
        ) or ""
        return [
            {
                "PackageIdentifier": name,
                "Name": name,
                "Version": "",
                "Publisher": "Debian",
            }
            for name in _parse_debian_binary_names(html)
        ]
    if manager == "pacman":
        data = _http_get_json(
            "https://aur.archlinux.org/rpc/?v=5&type=search&arg="
            + urllib.parse.quote(query)
        )
        results = []
        for entry in (data or {}).get("results") or []:
            name = entry.get("Name") or ""
            if not name or len(results) >= 50:
                continue
            results.append(
                {
                    "PackageIdentifier": name,
                    "Name": name,
                    "Version": entry.get("Version") or "",
                    "Publisher": "AUR",
                }
            )
        return results
    if manager == "flatpak":
        # Flathub v2 search is a POST endpoint returning {hits: [...]}
        data = _http_post_json(
            "https://flathub.org/api/v2/search?locale=en-US",
            {"query": query},
        )
        results = []
        for hit in (data or {}).get("hits") or []:
            app_id = hit.get("app_id") or ""
            if not app_id or len(results) >= 50:
                continue
            results.append(
                {
                    "PackageIdentifier": app_id,
                    "Name": hit.get("name") or app_id,
                    "Version": "",
                    "Publisher": "Flathub",
                }
            )
        return results
    if manager == "snap":
        # Snap Store find API; requires the device-series header
        data = _http_get_json(
            "https://api.snapcraft.io/v2/snaps/find?fields=title,summary,"
            "publisher,version&q="
            + urllib.parse.quote(query),
            headers={"Snap-Device-Series": "16"},
        )
        results = []
        for item in (data or {}).get("results") or []:
            name = item.get("name") or ""
            if not name or len(results) >= 50:
                continue
            snap = item.get("snap") or {}
            results.append(
                {
                    "PackageIdentifier": name,
                    "Name": snap.get("title") or name,
                    "Version": (item.get("revision") or {}).get("version") or "",
                    "Publisher": "Snap Store",
                }
            )
        return results
    if manager == "dnf":
        # src.fedoraproject.org (Pagure) pattern search over the rpms
        # namespace; mdapi has no keyword search
        data = _http_get_json(
            "https://src.fedoraproject.org/api/0/projects?namespace=rpms"
            "&pattern="
            + urllib.parse.quote(f"*{query}*")
            + "&short=1"
        )
        results, seen = [], set()
        for proj in (data or {}).get("projects") or []:
            name = proj.get("name") or ""
            if not name or name in seen or len(results) >= 50:
                continue
            seen.add(name)
            results.append(
                {
                    "PackageIdentifier": name,
                    "Name": name,
                    "Version": "",
                    "Publisher": "Fedora",
                }
            )
        return results
    if manager == "pkg":
        # FreeBSD ports search (ports.freebsd.org CGI); no JSON API exists,
        # the result rows have a stable <dt><b><a>NAME-VER</a></b></dt>
        # <dd>SUMMARY structure
        html = _http_get_text(
            "https://ports.freebsd.org/cgi/ports.cgi?query="
            + urllib.parse.quote(query)
            + "&stype=name"
        ) or ""
        results = []
        for match in re.finditer(
            r'<dt><b><a href="[^"]*cgit\.FreeBSD\.org/ports/tree/[^"]*">'
            r"([^<]+)</a></b></dt>\s*<dd>([^<]*)",
            html,
        ):
            if len(results) >= 50:
                break
            name_ver = match.group(1)
            # strip the trailing -version (last hyphen followed by a digit)
            name = re.sub(r"-[0-9][^-/]*$", "", name_ver)
            if not name:
                continue
            summary = (match.group(2) or "").strip()
            results.append(
                {
                    "PackageIdentifier": name,
                    "Name": name,
                    "Version": "",
                    "Publisher": "FreeBSD",
                    "Comment": summary[:200],
                }
            )
        return results
    if manager == "choco":
        # Chocolatey's public OData v2 feed.  The filter restricts the result
        # to latest versions, so one package appears once; $top caps the page
        # and the shared search cache/throttle bound the request rate.
        # The search term is an OData quoted literal, so an apostrophe in the
        # query would end it early (and could inject further OData syntax).
        # Doubling it is the OData escape; the length cap keeps the URL bounded.
        term = query.replace("'", "''")[:120]
        url = (
            "https://community.chocolatey.org/api/v2/Search()?"
            "%24filter=IsLatestVersion&%24search="
            + urllib.parse.quote("'" + term + "'")
            + "&%24top=20&%24skip=0"
        )
        data = _http_get_json(url, headers={"Accept": "application/json"})
        results = []
        for entry in (data or {}).get("d", {}).get("results") or []:
            # The id is what a deployment names, so an entry without one is
            # useless - a display title is never a substitute for it.
            name = (entry.get("Id") or "").strip()
            if not name or len(results) >= 50:
                continue
            results.append(
                {
                    "PackageIdentifier": name,
                    "Name": entry.get("Title") or name,
                    "Version": entry.get("Version") or "",
                    "Publisher": "Chocolatey",
                }
            )
        return results
    if manager == "brew":
        # Homebrew has no keyword search API; the formulae.brew.sh index
        # is cached server-side (see refresh_brew_index) and searched in
        # the view. Nothing to do live here.
        return []
    if manager == "nix":
        # Attribute-name search against the nixpkgs search backend; failures
        # surface as UpstreamSearchUnavailable, never as an empty catalog.
        return _nix_search(query)
    if manager == "apk":
        # Index-based like brew: the catalog comes from the official APKINDEX
        # tarballs (refresh_apk_index) and is searched in the view.
        return []
    return []


UPSTREAM_CACHE_TTL_SECONDS = 60


def cached_upstream_search(manager, query):
    """Compatibility wrapper for the extension's shared DB-backed cache."""

    from .search import cached_upstream_search as database_cached_search

    return database_cached_search(
        manager,
        query,
        search_fn=upstream_search,
        ttl_seconds=UPSTREAM_CACHE_TTL_SECONDS,
    )
