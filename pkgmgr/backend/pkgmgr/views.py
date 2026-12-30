"""DRF endpoints for the PkgMgr extension."""

from collections.abc import Mapping
import csv
from datetime import datetime
import functools
import json
import logging
from pathlib import Path

from asset.inventory_base.models import InventoryBase
from asset.inventory_base.scope import AssetScopeMixin, visible_asset_ids_for
from django.conf import settings as django_settings
from django.db import connections, transaction
from django.db.models import Count, Max, Q, Sum
from django.http import StreamingHttpResponse
from deployment.result.models import Result
from rest_framework import viewsets
from rest_framework.decorators import action
from rest_framework.exceptions import ValidationError as DRFValidationError
from rest_framework.filters import OrderingFilter, SearchFilter, search_smart_split
from rest_framework.pagination import LimitOffsetPagination
from rest_framework.permissions import AllowAny
from rest_framework.response import Response
from rest_framework.throttling import UserRateThrottle
from rest_framework.views import APIView

from permission.permissions import DefaultModelPermissions

from .ingestion import ingest_asset, ingest_all_stale, prune_stale
from .models import (
    MANAGER_ORDER,
    PkgInstalled,
    PkgJob,
    PkgMachineState,
    PkgPackage,
    PkgRepository,
    PkgSettings,
)
from .search import PkgmgrSearchThrottle
from .serializers import (
    DeploymentResultSerializer,
    PkgInstalledSerializer,
    PkgJobSerializer,
    PkgMachineStateSerializer,
    PkgPackageSerializer,
    PkgRepositorySerializer,
    PkgSettingsSerializer,
)
from . import services
from .services import (
    MAX_MANUAL_TARGETS,
    PACMAN_FULL_SYNC_NOTICE,
    ManualTargetLimitExceeded,
    PendingResultsError,
    TargetResolutionError,
    UpstreamSearchUnavailable,
    apk_index_path,
    brew_index_path,
    build_repository_rollout,
    cached_upstream_search,
    close_processes_by_os_for,
    failed_asset_ids_for_retry,
    group_assets_by_os,
    normalize_close_processes_by_os,
    prepare_job_build,
    precheck_manual_target_count,
    preview_for_job,
    validate_manual_target_count,
    refresh_job_status,
    resolve_target_assets,
    runner_entries_for,
)
from .storage import package_dir as _package_dir
from .storage import store_content as _store_content
from .storage import store_script as _store_script
from .validation import validate_process_name

logger = logging.getLogger("extensions.pkgmgr")

RUNNER_FILES = {
    "WIN": "win/pkgmgr-runner.ps1",
    "LIN": "linux/runner.sh",
    "MAC": "macos/brew-runner.sh",
}
COLLECTOR_FILE = "linux/collector.sh"
OS_KEYS = ("WIN", "LIN", "MAC")
CONFIRMATION_FIELDS = (
    "confirmed_asset_ids",
    "confirmed_close_processes",
    "confirmed_close_processes_by_os",
)

# Streaming CSV exports: rows are pulled from the database in chunks, so a
# fleet-wide export never materialises its full result set in memory.
CSV_STREAM_CHUNK = 500
# Spreadsheet formula-injection prefixes (=, +, @), plus leading tab/CR/LF
# which spreadsheets also interpret as formula/start-of-cell markers. A bare
# leading '-' is NOT prefixed: it is common in legitimate data (machine names,
# version strings) and is not a formula trigger in Excel or Google Sheets.
CSV_DANGEROUS_PREFIXES = ("=", "+", "@", "\t", "\r", "\n")

# The search/ordering contract of the machines list, shared with its export.
MACHINE_SEARCH_FIELDS = ("asset__name", "manager")
MACHINE_ORDERING_FIELDS = ("last_scan", "pending_upgrade_count", "manager")
MACHINE_DEFAULT_ORDERING = ("asset_id", "manager")
# the installed list contract, shared with its export
INSTALLED_ORDERING_FIELDS = (
    "package_identifier",
    "name",
    "last_seen",
    "installed_version",
)
INSTALLED_DEFAULT_ORDERING = ("package_identifier",)


def _operator(request):
    """The acting user, for audit records: a username, never the object."""

    user = getattr(request, "user", None)
    if user is None or not getattr(user, "is_authenticated", False):
        return "anonymous"
    username = getattr(user, "username", "")
    return username or f"user#{getattr(user, 'pk', '?')}"


# --- shared list filters (list endpoints and exports use the same ones) -----


def _search_terms(params):
    """DRF SearchFilter term splitting: quoted phrases stay one term."""

    raw = str(params.get("search") or "")
    return [term for term in search_smart_split(raw) if term]


def _apply_search(queryset, params, fields):
    """SearchFilter semantics: terms are ANDed, fields within a term ORed."""

    for term in _search_terms(params):
        term_filter = Q()
        for field in fields:
            term_filter |= Q(**{f"{field}__icontains": term})
        queryset = queryset.filter(term_filter)
    return queryset


def _apply_ordering(queryset, params, allowed, default):
    """OrderingFilter semantics on a whitelist, always ending with a unique
    ``id`` tiebreaker so a streaming export is deterministic and resumable."""

    ordering = str(params.get("ordering") or "").strip()
    fields = []
    for term in ordering.split(","):
        term = term.strip()
        if not term:
            continue
        name = term[1:] if term.startswith("-") else term
        if name in allowed:
            fields.append(term)
    if not fields:
        fields = list(default)
    if not any(field.lstrip("-") == "id" for field in fields):
        fields.append("id")
    return queryset.order_by(*fields)


def _apply_machine_filters(queryset, params):
    """The PkgMachineStateViewSet filters, shared with the machines export."""

    asset = params.get("asset")
    if asset:
        if not asset.isdigit():
            raise DRFValidationError({"asset": ["must be an integer asset id"]})
        queryset = queryset.filter(asset_id=int(asset))
    manager = params.get("manager")
    if manager:
        queryset = queryset.filter(manager=manager)
    return queryset


def _installed_search_filter(queryset, raw, fields, max_terms):
    """The installed free-text search: words are ANDed, fields ORed.

    ``?search=`` is matched against the package identity, both versions, the
    provider, the source and the machine name, and the query is split into
    words that are ANDed: "winget edge" finds Microsoft Edge rows reported by
    winget, in any word order.  DRF's SearchFilter cannot express that (it
    matches one string against one field list).  A pathological query must
    not turn into an unbounded OR/AND tree, hence ``max_terms``.
    """

    terms = [term for term in str(raw).replace(",", " ").split() if term]
    for term in terms[:max_terms]:
        term_filter = Q()
        for field in fields:
            term_filter |= Q(**{f"{field}__icontains": term})
        queryset = queryset.filter(term_filter)
    return queryset


def _apply_installed_filters(queryset, params, search_fields, max_terms):
    """The PkgInstalledViewSet filters, shared with the installed export."""

    asset = (params.get("asset") or "").strip()
    if asset:
        # an id, or the machine name: "PPMX" is what users have at hand
        if asset.isdigit():
            queryset = queryset.filter(asset_id=int(asset))
        else:
            queryset = queryset.filter(asset__name__icontains=asset)
    search = (params.get("search") or "").strip()
    if search:
        queryset = _installed_search_filter(queryset, search, search_fields, max_terms)
    upgradable = params.get("upgradable")
    if upgradable is not None:
        if upgradable.lower() not in ("true", "false", "1", "0"):
            raise DRFValidationError({"upgradable": ["must be true or false"]})
        queryset = queryset.filter(is_upgradable=upgradable.lower() in ("true", "1"))
    manager = params.get("manager")
    if manager:
        queryset = queryset.filter(manager=manager)
    return queryset


def _runner_entries_for(asset_ids, manager="", groups=None):
    """Compatibility wrapper; storage lives outside the view layer."""

    return runner_entries_for(asset_ids, manager=manager, groups=groups)


def _failure_detail(prefix, exc, limit=300):
    """Name the cause of an unexpected failure in the API response.

    "see server logs" made every failure a log hunt; the traceback still goes
    to the log, but the response now carries the exception text.
    """

    reason = " ".join(str(exc).strip().split()) or exc.__class__.__name__
    return f"{prefix}: {reason[:limit]} (full traceback in the server log)"


class JobBuildError(Exception):
    """A build failure inside the job's creation transaction."""

    def __init__(self, message, status_code=400):
        super().__init__(message)
        self.message = message
        self.status_code = status_code


def _fail_job_response(job_fields, exc):
    """Report a build failure after the job transaction has rolled back.

    The PkgJob row and any partial packages were rolled back, so no orphan
    ``pending`` job can remain.  A fresh audit-only ``failed`` row (without
    deployment packages) is persisted so operators keep the failure record
    the previous inline-failure behaviour provided; terminal rows are
    retention-cleanable, unlike stuck pending ones.
    """

    logger.error("pkgmgr job build failed: %s", exc.message)
    try:
        job = PkgJob.objects.create(
            **job_fields,
            status="failed",
            result_summary={"error": str(exc.message)[:2000]},
        )
        logger.error("pkgmgr job %s recorded as failed", job.id)
        detail_response = {"detail": str(exc.message), "job": job.id}
    except Exception:
        logger.exception("pkgmgr: failed-job audit row could not be created")
        detail_response = {"detail": str(exc.message)}
    return Response(detail_response, status=exc.status_code)


def _build_and_assign(job, request, context=None):
    """Preflight all commands before storing files or creating packages.

    Raises :class:`JobBuildError` so the caller's transaction (job creation
    plus this build) rolls back atomically.
    """

    if not job.asset_ids:
        raise JobBuildError("no machines resolve for this target")
    try:
        if context is None:
            context = prepare_job_build(job)
        else:
            # Revalidate the saved job and the exact reviewed snapshot/map.
            context = prepare_job_build(
                job,
                asset_ids=context["asset_ids"],
                close_map=context["close_map"],
                settings_obj=context["settings"],
                expected_asset_ids=context["asset_ids"],
                groups=context.get("groups"),
            )
        files = _runner_entries_for(
            job.asset_ids, manager=job.manager, groups=context["groups"]
        )
        from .services import build_deployment_packages

        build_deployment_packages(
            job,
            files,
            close_map=context["close_map"],
            expected_asset_ids=context["asset_ids"],
            settings_obj=context["settings"],
            groups=context["groups"],
        )
    except (ValueError, TargetResolutionError) as exc:
        raise JobBuildError(exc, 400)
    except Exception as exc:
        logger.exception("pkgmgr job %s: package creation failed", job.id)
        # An opaque "see server logs" forced a log hunt for every build
        # failure; name the cause and keep the traceback in the log.
        raise JobBuildError(_failure_detail("package creation failed", exc), 500)


class BoundedLimitOffsetPagination(LimitOffsetPagination):
    default_limit = 100
    max_limit = 500


class SettingsChangePermissions(DefaultModelPermissions):
    """Map action POSTs to change permission instead of add_pkgjob."""

    perms_map = {
        "GET": ["%(app_label)s.view_%(model_name)s"],
        "OPTIONS": ["%(app_label)s.view_%(model_name)s"],
        "HEAD": ["%(app_label)s.view_%(model_name)s"],
        "POST": ["%(app_label)s.change_%(model_name)s"],
        "PUT": ["%(app_label)s.change_%(model_name)s"],
        "PATCH": ["%(app_label)s.change_%(model_name)s"],
        "DELETE": ["%(app_label)s.delete_%(model_name)s"],
    }


class PkgPackageViewSet(viewsets.ModelViewSet):
    permission_classes = [DefaultModelPermissions]
    serializer_class = PkgPackageSerializer
    pagination_class = BoundedLimitOffsetPagination
    filter_backends = [SearchFilter, OrderingFilter]
    search_fields = ["package_id", "name", "publisher"]
    ordering_fields = ["package_id", "name", "updated_at"]
    queryset = PkgPackage.objects.all()


class PkgMachineStateViewSet(AssetScopeMixin, viewsets.ReadOnlyModelViewSet):
    permission_classes = [DefaultModelPermissions]
    serializer_class = PkgMachineStateSerializer
    pagination_class = BoundedLimitOffsetPagination
    asset_scope_field = "asset"
    filter_backends = [SearchFilter, OrderingFilter]
    search_fields = ["asset__name", "manager"]
    ordering_fields = ["last_scan", "pending_upgrade_count", "manager"]
    queryset = PkgMachineState.objects.select_related("asset").defer("last_payload")

    def get_queryset(self):
        return _apply_machine_filters(
            super().get_queryset(), self.request.query_params
        )

    def list(self, request, *args, **kwargs):
        queryset = self.filter_queryset(self.get_queryset())
        if request.query_params.get("asset"):
            # Asset detail needs the complete per-manager array, not just the
            # first state from a paginated machine list.
            return Response(self.get_serializer(queryset, many=True).data)
        page = self.paginate_queryset(queryset)
        serializer = self.get_serializer(page if page is not None else queryset, many=True)
        if page is not None:
            return self.get_paginated_response(serializer.data)
        return Response(serializer.data)


class PkgInstalledViewSet(AssetScopeMixin, viewsets.ReadOnlyModelViewSet):
    """Installed package rows with a free-text search over everything visible.

    ``?search=`` is matched against the package identity, both versions, the
    provider, the source and the machine name, and the query is split into
    words that are ANDed: "winget edge" finds Microsoft Edge rows reported by
    winget, in any word order.  DRF's SearchFilter is not used because it
    matches one string against one field list and cannot express that.

    The filter implementation lives in ``_apply_installed_filters`` so the
    streaming CSV export applies exactly the same filters.
    """

    permission_classes = [DefaultModelPermissions]
    serializer_class = PkgInstalledSerializer
    pagination_class = BoundedLimitOffsetPagination
    asset_scope_field = "asset"
    # ordering only: the free-text search is applied in get_queryset
    filter_backends = [OrderingFilter]
    ordering_fields = ["package_identifier", "name", "last_seen", "installed_version"]
    queryset = PkgInstalled.objects.select_related("asset", "package").all()

    # Everything a human would type to find a package row.  ``package__name``
    # is the catalog display name ("Microsoft Edge"), ``package_identifier``
    # the provider id ("Microsoft.Edge"), so either spelling works.
    SEARCH_FIELDS = (
        "package_identifier",
        "name",
        "package__name",
        "installed_version",
        "available_version",
        "manager",
        "source",
        "asset__name",
    )
    # a pathological query must not turn into an unbounded OR/AND tree
    MAX_SEARCH_TERMS = 6

    def _search_filter(self, queryset, raw):
        return _installed_search_filter(
            queryset, raw, self.SEARCH_FIELDS, self.MAX_SEARCH_TERMS
        )

    def get_queryset(self):
        return _apply_installed_filters(
            super().get_queryset(),
            self.request.query_params,
            self.SEARCH_FIELDS,
            self.MAX_SEARCH_TERMS,
        )


# --- streaming CSV exports -------------------------------------------------
#
# Both exports serve the complete filtered result set of their list endpoint
# (same scoping, same filters, deterministic ordering, no pagination) as one
# streamed CSV file.  The response is produced one line at a time and the
# database is read through ``.iterator()`` in CSV_STREAM_CHUNK batches, so a
# fleet-wide export never holds every row in memory.  Driver cursor buffering
# is backend-dependent and is not claimed to be bounded on every database.
# Throttling is per process with Django's default LocMemCache; a shared cache
# is required for a fleet-global limit.


def _csv_cell(value):
    """One CSV cell, with spreadsheet formula-injection mitigation.

    Cells beginning with = + @ or a leading tab/CR/LF are prefixed with an
    apostrophe so Excel and Google Sheets treat them as text instead of a
    formula or control marker.
    """

    if value is None:
        return ""
    if isinstance(value, datetime):
        text = value.isoformat()
    elif isinstance(value, bool):
        text = "true" if value else "false"
    else:
        text = str(value)
    if text[:1] in CSV_DANGEROUS_PREFIXES:
        return "'" + text
    return text


class _Echo:
    """Pseudo-buffer: csv.writer returns the string passed to write()."""

    def write(self, value):
        return value


def _stream_csv(header, rows):
    """Yield CSV lines: the header first, then one line per row."""

    writer = csv.writer(_Echo())
    yield writer.writerow([_csv_cell(cell) for cell in header])
    for row in rows:
        yield writer.writerow([_csv_cell(cell) for cell in row])


class PkgmgrExportThrottle(UserRateThrottle):
    """Bounds unpaginated streaming exports (full filtered result sets)."""

    scope = "pkgmgr_export"
    rate = "30/min"


class MachinesExportPermission(DefaultModelPermissions):
    """Machines export reads state rows: requires the state view permission."""

    def has_permission(self, request, view):
        return super().has_permission(request, view) and request.user.has_perm(
            "pkgmgr.view_pkgmachinestate"
        )


class InstalledExportPermission(DefaultModelPermissions):
    """Installed export reads installed rows: requires its view permission."""

    def has_permission(self, request, view):
        return super().has_permission(request, view) and request.user.has_perm(
            "pkgmgr.view_pkginstalled"
        )


class _BaseExportView(APIView):
    """Scoped, permissioned, streaming CSV export (unpaginated by design)."""

    throttle_classes = [PkgmgrExportThrottle]
    filename = "pkgmgr-export.csv"
    header = ()

    def get_queryset(self):
        raise NotImplementedError

    def get_rows(self, queryset):
        raise NotImplementedError

    def get(self, request):
        queryset = self.get_queryset()
        response = StreamingHttpResponse(
            _stream_csv(self.header, self.get_rows(queryset)),
            content_type="text/csv; charset=utf-8",
        )
        response["Content-Disposition"] = f'attachment; filename="{self.filename}"'
        return response


class PkgMachinesExportView(_BaseExportView):
    """Streaming CSV export of machine states (machines list filters)."""

    permission_classes = [MachinesExportPermission]
    filename = "pkgmgr-machines-export.csv"
    header = (
        "id",
        "asset",
        "asset_name",
        "manager",
        "pm_available",
        "pm_version",
        "last_scan",
        "pending_upgrade_count",
        "last_error",
        "last_inventory_id",
    )

    def get_queryset(self):
        params = self.request.query_params
        queryset = _scoped(
            PkgMachineState.objects.select_related("asset").defer("last_payload"),
            self.request,
        )
        queryset = _apply_machine_filters(queryset, params)
        queryset = _apply_search(queryset, params, MACHINE_SEARCH_FIELDS)
        return _apply_ordering(
            queryset, params, MACHINE_ORDERING_FIELDS, MACHINE_DEFAULT_ORDERING
        )

    def get_rows(self, queryset):
        for state in queryset.iterator(chunk_size=CSV_STREAM_CHUNK):
            yield (
                state.id,
                state.asset_id,
                state.asset.name if state.asset_id else "",
                state.manager,
                state.pm_available,
                state.pm_version,
                state.last_scan,
                state.pending_upgrade_count,
                state.last_error,
                state.last_inventory_id,
            )


class PkgInstalledExportView(_BaseExportView):
    """Streaming CSV export of installed rows (installed list filters)."""

    permission_classes = [InstalledExportPermission]
    filename = "pkgmgr-installed-export.csv"
    header = (
        "id",
        "asset",
        "asset_name",
        "package_id",
        "manager",
        "source",
        "name",
        "installed_version",
        "available_version",
        "scope",
        "is_upgradable",
        "user_scope_only",
        "close_before_install",
        "process_list",
        "last_seen",
    )

    def get_queryset(self):
        params = self.request.query_params
        queryset = _scoped(
            PkgInstalled.objects.select_related("asset", "package"), self.request
        )
        queryset = _apply_installed_filters(
            queryset,
            params,
            PkgInstalledViewSet.SEARCH_FIELDS,
            PkgInstalledViewSet.MAX_SEARCH_TERMS,
        )
        return _apply_ordering(
            queryset, params, INSTALLED_ORDERING_FIELDS, INSTALLED_DEFAULT_ORDERING
        )

    def get_rows(self, queryset):
        for row in queryset.iterator(chunk_size=CSV_STREAM_CHUNK):
            package = row.package
            yield (
                row.id,
                row.asset_id,
                row.asset.name if row.asset_id else "",
                row.package_identifier,
                row.manager,
                row.source,
                row.name,
                row.installed_version,
                row.available_version,
                row.scope,
                row.is_upgradable,
                row.user_scope_only,
                bool(package and package.close_before_install),
                package.process_list if package else "",
                row.last_seen,
            )


def _target_error(exc):
    status = 403 if getattr(exc, "out_of_scope_ids", None) else 400
    return Response(
        {
            "detail": str(exc),
            "unknown_ids": getattr(exc, "unknown_ids", []),
            "out_of_scope_ids": getattr(exc, "out_of_scope_ids", []),
        },
        status=status,
    )


def _manual_limit_error(exc):
    return Response(
        {
            "detail": str(exc),
            "limit": MAX_MANUAL_TARGETS,
            "target_count": exc.target_count,
        },
        status=413,
    )


def _candidate_from_payload(data, request):
    if not isinstance(data, Mapping):
        raise ValueError("a JSON object payload is required")
    type_ = data.get("type")
    if type_ not in ("upgrade_all", "install", "upgrade", "uninstall", "reinstall"):
        raise ValueError("type must be upgrade_all, install, upgrade, uninstall or reinstall")
    target_type = data.get("target_type")
    if target_type not in services.TARGET_TYPES:
        raise ValueError(
            "target_type must be machine, asset_group, multi_group, tag or multi_tag"
        )
    target_ids = data.get("target_ids")
    if not isinstance(target_ids, list) or not target_ids:
        raise ValueError("target_ids must be a non-empty list")
    if target_type in services.TAG_TARGET_TYPES:
        # a tag is a name from administrative data, not an id
        target_ids = services.normalise_tag_targets(target_ids)
    elif any(
        not isinstance(value, int) or isinstance(value, bool) for value in target_ids
    ):
        raise ValueError("target_ids must be a list of integers for this target type")
    package_id = data.get("package_id", "")
    if not isinstance(package_id, str):
        raise ValueError("package_id must be a string")
    if type_ != "upgrade_all" and not package_id:
        raise ValueError("package_id is required for this job type")
    manager = data.get("manager", "")
    if not isinstance(manager, str):
        raise ValueError("manager must be a string")
    if manager and manager not in MANAGER_ORDER:
        raise ValueError(f"manager must be one of {', '.join(MANAGER_ORDER)}")
    candidate = PkgJob(
        type=type_,
        package_id=package_id,
        manager=manager,
        target_type=target_type,
        target_ids=list(dict.fromkeys(target_ids)),
    )
    # Validate package id through the same shared rule used by the runner.
    from .validation import validate_package_id

    if package_id or type_ != "upgrade_all":
        validate_package_id(package_id)
    # Fail fast on oversized manual targets before the member list of a
    # tag/multi_tag target is resolved at all.
    precheck_manual_target_count(target_type, target_ids)
    candidate.asset_ids = resolve_target_assets(candidate, request=request, strict=True)
    validate_manual_target_count(candidate.asset_ids)
    return candidate


def _confirmed_values(data):
    missing = [field for field in CONFIRMATION_FIELDS if field not in data]
    if missing:
        raise ValueError("missing confirmation fields: " + ", ".join(missing))
    asset_ids = data.get("confirmed_asset_ids")
    if not isinstance(asset_ids, list) or any(
        not isinstance(value, int) or isinstance(value, bool) for value in asset_ids
    ):
        raise ValueError("confirmed_asset_ids must be a list of integers")
    union = data.get("confirmed_close_processes")
    if not isinstance(union, list):
        raise ValueError("confirmed_close_processes must be a list")
    for name in union:
        validate_process_name(name)
    by_os = normalize_close_processes_by_os(
        data.get("confirmed_close_processes_by_os")
    )
    return {
        "asset_ids": sorted(set(asset_ids)),
        "close_processes": sorted(set(union)),
        "close_processes_by_os": by_os,
    }


def _confirmation_matches(fresh, confirmed):
    return (
        sorted(set(fresh["asset_ids"])) == confirmed["asset_ids"]
        and sorted(set(fresh["close_processes"])) == confirmed["close_processes"]
        and normalize_close_processes_by_os(fresh["close_processes_by_os"])
        == confirmed["close_processes_by_os"]
    )


def _preview_mismatch(fresh):
    return Response(
        {
            "detail": "the target or close-process preview is stale; review the fresh preview again",
            "preview": fresh,
        },
        status=409,
    )


def _candidate_for_retry(old, request):
    """Build the only retry candidate accepted by preview and confirm.

    Target IDs always come from failed server-side Results, never request
    data.  Both retry endpoints therefore share failed-only selection, the
    manual ceiling, and the requesting user's asset-scope checks.
    """

    failed_ids = failed_asset_ids_for_retry(old)
    validate_manual_target_count(failed_ids)
    candidate = PkgJob(
        type=old.type,
        package_id=old.package_id,
        manager=old.manager,
        target_type="machine",
        target_ids=failed_ids,
        asset_ids=failed_ids,
    )
    candidate.asset_ids = resolve_target_assets(
        candidate, request=request, strict=True
    )
    validate_manual_target_count(candidate.asset_ids)
    return candidate


class PkgJobViewSet(viewsets.ReadOnlyModelViewSet):
    """List/retrieve plus POST create/preview/refresh/retry only."""

    permission_classes = [DefaultModelPermissions]
    serializer_class = PkgJobSerializer
    pagination_class = BoundedLimitOffsetPagination
    http_method_names = ["get", "post", "head", "options"]
    filter_backends = [SearchFilter, OrderingFilter]
    search_fields = ["package_id", "created_by__username", "manager"]
    ordering_fields = ["created_at", "updated_at", "status"]
    queryset = PkgJob.objects.select_related("created_by").prefetch_related(
        "deployment_packages"
    ).all()

    def get_queryset(self):
        queryset = super().get_queryset()
        # JSON asset_ids containment is not portable across supported DBs.
        # Own jobs is a safe, deterministic subset for scoped users.
        if visible_asset_ids_for(self.request) is not None:
            queryset = queryset.filter(created_by=self.request.user)
        return queryset

    def get_permissions(self):
        if getattr(self, "action", None) in ("refresh", "retry", "retry_preview"):
            # Refresh/retry use change-style permission, not add_pkgjob;
            # retry-preview deliberately shares retry's authorization.
            return [SettingsChangePermissions()]
        return super().get_permissions()

    @action(detail=False, methods=["post"], url_path="preview")
    def preview(self, request):
        try:
            candidate = _candidate_from_payload(request.data, request)
            fresh = preview_for_job(candidate)
        except ManualTargetLimitExceeded as exc:
            return _manual_limit_error(exc)
        except TargetResolutionError as exc:
            return _target_error(exc)
        except (ValueError, TypeError) as exc:
            return Response({"detail": str(exc)}, status=400)
        # No PkgJob, Package, Result, or FileManager is created here.
        return Response(fresh)

    def create(self, request, *args, **kwargs):
        try:
            candidate = _candidate_from_payload(request.data, request)
            confirmed = _confirmed_values(request.data)
        except ManualTargetLimitExceeded as exc:
            return _manual_limit_error(exc)
        except TargetResolutionError as exc:
            return _target_error(exc)
        except (ValueError, TypeError) as exc:
            return Response({"detail": str(exc)}, status=400)

        try:
            # Re-resolve both targets and per-OS lists at confirm time.  The
            # union alone is deliberately not considered sufficient.  This is
            # intentionally a second resolution after payload validation.
            candidate.asset_ids = resolve_target_assets(
                candidate, request=request, strict=True
            )
            validate_manual_target_count(candidate.asset_ids)
            fresh = preview_for_job(candidate)
        except ManualTargetLimitExceeded as exc:
            return _manual_limit_error(exc)
        except TargetResolutionError as exc:
            return _target_error(exc)
        except (ValueError, TypeError) as exc:
            return Response({"detail": str(exc)}, status=400)
        if not _confirmation_matches(fresh, confirmed):
            return _preview_mismatch(fresh)
        try:
            context = prepare_job_build(
                candidate,
                asset_ids=fresh["asset_ids"],
                close_map=fresh["close_processes_by_os"],
                expected_asset_ids=fresh["asset_ids"],
                require_saved=False,
            )
        except (ValueError, TypeError, TargetResolutionError) as exc:
            return Response({"detail": str(exc)}, status=400)

        job_fields = dict(
            type=candidate.type,
            package_id=candidate.package_id,
            manager=candidate.manager,
            target_type=candidate.target_type,
            target_ids=candidate.target_ids,
            asset_ids=fresh["asset_ids"],
            created_by=request.user if request.user.is_authenticated else None,
            automated=False,
            close_processes=fresh["close_processes"],
        )
        try:
            # One transaction: a crash between job creation and the package
            # build can no longer leave an orphan pending job that neither
            # the status refresher nor the retention cleanup ever resolves.
            with transaction.atomic():
                job = PkgJob.objects.create(status="pending", **job_fields)
                _build_and_assign(job, request, context=context)
        except JobBuildError as exc:
            return _fail_job_response(job_fields, exc)
        return Response(PkgJobSerializer(job, context={"request": request}).data, 201)

    @action(detail=True, methods=["post"])
    def refresh(self, request, pk=None):
        job = self.get_object()
        refresh_job_status(job)
        return Response(PkgJobSerializer(job, context={"request": request}).data)

    @action(detail=True, methods=["get"])
    def results(self, request, pk=None):
        if not request.user.has_perm("result.view_result"):
            return Response({"detail": "result.view_result is required"}, status=403)
        job = self.get_object()
        package_ids = [package.id for package in job.deployment_packages.all()]
        results = Result.objects.filter(package_id__in=package_ids).select_related("asset")
        visible = visible_asset_ids_for(request)
        if visible is not None:
            results = results.filter(asset_id__in=visible)
        results = results.order_by("id")
        # Opening the results is an observation point too: record status
        # transitions so "finished" reflects the newest state, not the last
        # scheduled sweep.
        rows = list(results)
        services.observe_result_statuses(job, rows)
        finished = services.result_finished_at(job)
        page = self.paginate_queryset(rows)
        serializer = DeploymentResultSerializer(
            page if page is not None else rows,
            many=True,
            context={"request": request, "status_changed_at": finished},
        )
        if page is not None:
            return self.get_paginated_response(serializer.data)
        return Response(serializer.data)

    @action(detail=True, methods=["post"], url_path="retry-preview")
    def retry_preview(self, request, pk=None):
        """Review the current failed-only retry without creating any rows."""

        old = self.get_object()
        try:
            candidate = _candidate_for_retry(old, request)
            fresh = preview_for_job(candidate)
        except PendingResultsError as exc:
            return Response({"detail": str(exc)}, status=409)
        except ManualTargetLimitExceeded as exc:
            return _manual_limit_error(exc)
        except TargetResolutionError as exc:
            return _target_error(exc)
        except (ValueError, TypeError) as exc:
            return Response({"detail": str(exc)}, status=400)
        return Response(fresh)

    @action(detail=True, methods=["post"])
    def retry(self, request, pk=None):
        old = self.get_object()
        try:
            # This is the exact same server-derived candidate used by
            # retry-preview; arbitrary request target lists are ignored.
            candidate = _candidate_for_retry(old, request)
            fresh = preview_for_job(candidate)
            if fresh["close_processes"] or any(
                field in request.data for field in CONFIRMATION_FIELDS
            ):
                confirmed = _confirmed_values(request.data)
                if not _confirmation_matches(fresh, confirmed):
                    return _preview_mismatch(fresh)
            context = prepare_job_build(
                candidate,
                asset_ids=fresh["asset_ids"],
                close_map=fresh["close_processes_by_os"],
                expected_asset_ids=fresh["asset_ids"],
                require_saved=False,
            )
        except PendingResultsError as exc:
            return Response({"detail": str(exc)}, status=409)
        except ManualTargetLimitExceeded as exc:
            return _manual_limit_error(exc)
        except TargetResolutionError as exc:
            return _target_error(exc)
        except (ValueError, TypeError) as exc:
            return Response({"detail": str(exc)}, status=400)
        job_fields = dict(
            type=candidate.type,
            package_id=candidate.package_id,
            manager=candidate.manager,
            target_type="machine",
            target_ids=candidate.target_ids,
            asset_ids=fresh["asset_ids"],
            created_by=request.user if request.user.is_authenticated else None,
            automated=False,
            # Preserve exactly the reviewed union; _build_and_assign() also
            # rechecks the per-OS map before creating any deployment rows.
            close_processes=fresh["close_processes"],
        )
        try:
            # Same transactional guarantee as create(): no orphan pending
            # retry job can survive a mid-build crash.
            with transaction.atomic():
                job = PkgJob.objects.create(status="pending", **job_fields)
                _build_and_assign(job, request, context=context)
        except JobBuildError as exc:
            return _fail_job_response(job_fields, exc)
        return Response(PkgJobSerializer(job, context={"request": request}).data, 201)


class PkgSettingsView(APIView):
    permission_classes = [DefaultModelPermissions]
    queryset = PkgSettings.objects.all()

    def get(self, request):
        data = dict(PkgSettingsSerializer(PkgSettings.load()).data)
        # The Settings panel shows the running version and offers a manual
        # update check; the value is read-only and never saved back.
        data["installed_version"] = _installed_extension_version()
        return Response(data)

    def _update(self, request, partial=False):
        settings = PkgSettings.load()
        serializer = PkgSettingsSerializer(settings, data=request.data, partial=partial)
        serializer.is_valid(raise_exception=True)
        serializer.save()
        from .automation_task import sync_scheduler_row

        sync_scheduler_row(settings)
        data = dict(serializer.data)
        data["installed_version"] = _installed_extension_version()
        return Response(data)

    def put(self, request):
        return self._update(request, partial=False)

    def patch(self, request):
        return self._update(request, partial=True)


class PkgmgrRefreshIndexView(APIView):
    permission_classes = [SettingsChangePermissions]
    queryset = PkgSettings.objects.all()

    def post(self, request):
        from .services import (
            refresh_apk_index,
            refresh_brew_index,
            refresh_package_index,
        )
        from .storage import IndexLockUnavailable

        try:
            winget_ok, winget_message = refresh_package_index(force=True)
            brew_ok, brew_message = refresh_brew_index()
            apk_ok, apk_message = refresh_apk_index()
        except IndexLockUnavailable:
            # A concurrent refresh holds the index lock; this is neither an
            # upstream failure nor a stale index - report it as a conflict.
            return Response(
                {"detail": "an index refresh is already running"}, status=409
            )
        ok = winget_ok and brew_ok and apk_ok
        payload = {
            "detail": f"{winget_message}; {brew_message}; {apk_message}",
            "winget_ok": winget_ok,
            "brew_ok": brew_ok,
            "apk_ok": apk_ok,
            "partial": not ok and (winget_ok or brew_ok or apk_ok),
            "last_index_refresh": PkgSettings.load().last_index_refresh,
        }
        # Never turn a failed/partial refresh into a green success.
        return Response(payload, status=200 if ok else 502)


def _truthy_flag(raw):
    """Parse an optional boolean body flag; ``None`` means "invalid"."""

    if isinstance(raw, bool):
        return raw
    if raw in (0, "0", "false"):
        return False
    if raw in (1, "1", "true"):
        return True
    return None


class PkgmgrRepoIndexRefreshView(APIView):
    """Rebuild the searchable indexes of custom repositories.

    Never raises for a single broken repository: every repository reports its
    own ``ok``/``status``/``message`` row, so one dead mirror cannot turn the
    whole action into an error.
    """

    permission_classes = [SettingsChangePermissions]
    queryset = PkgRepository.objects.all()

    def post(self, request):
        from .repoindex import refresh_repository_indices, refresh_summary

        data = request.data if isinstance(request.data, dict) else {}
        raw_ids = data.get("repo_ids")
        if raw_ids is None:
            repo_ids = None
        else:
            if not isinstance(raw_ids, list) or any(
                not isinstance(value, int) or isinstance(value, bool)
                for value in raw_ids
            ):
                return Response({"repo_ids": ["must be a list of integers"]}, status=400)
            repo_ids = raw_ids
        force = _truthy_flag(data.get("force", False))
        if force is None:
            return Response({"force": ["must be a boolean"]}, status=400)
        if repo_ids is not None:
            known = set(
                PkgRepository.objects.filter(id__in=repo_ids).values_list(
                    "id", flat=True
                )
            )
            unknown = sorted(set(repo_ids) - known)
            if unknown:
                return Response({"repo_ids": ["unknown ids", unknown]}, status=400)
        try:
            results = refresh_repository_indices(repo_ids=repo_ids, force=force)
        except Exception as exc:  # pragma: no cover - defensive envelope
            logger.exception("pkgmgr: repository index refresh failed")
            return Response(
                {"detail": _failure_detail("repository index refresh failed", exc)},
                status=500,
            )
        summary = refresh_summary(results)
        summary["force"] = force
        # Audit record: who rebuilt which repository indexes, and the outcome.
        logger.info(
            "pkgmgr repository index refresh by %s: repositories=%s force=%s "
            "refreshed=%s recent=%s skipped=%s failed=%s",
            _operator(request),
            "all" if repo_ids is None else sorted(repo_ids),
            force,
            summary["refreshed"],
            summary["recent"],
            summary["skipped"],
            summary["failed"],
        )
        succeeded = summary["refreshed"] + summary["recent"] + summary["skipped"]
        # Honest status: a run where every repository failed is a failure,
        # a partial run stays 200 with the failed rows in the body.
        status = 200 if succeeded or not summary["failed"] else 502
        return Response(summary, status=status)


class PkgRepositoryViewSet(viewsets.ModelViewSet):
    permission_classes = [DefaultModelPermissions]
    serializer_class = PkgRepositorySerializer
    pagination_class = BoundedLimitOffsetPagination
    filter_backends = [SearchFilter, OrderingFilter]
    search_fields = ["name", "url", "notes"]
    ordering_fields = ["name", "manager", "updated_at"]
    queryset = PkgRepository.objects.all()

    def perform_create(self, serializer):
        super().perform_create(serializer)
        repo = serializer.instance
        # Audit record: who registered which repository.  The URL is never
        # logged - a mirror URL can carry embedded credentials.
        logger.info(
            "pkgmgr repository #%s (%s) %r registered by %s",
            repo.pk,
            repo.manager,
            repo.name,
            _operator(self.request),
        )


class RolloutPermissions(DefaultModelPermissions):
    perms_map = {
        "GET": ["%(app_label)s.view_%(model_name)s"],
        "OPTIONS": ["%(app_label)s.view_%(model_name)s"],
        "HEAD": ["%(app_label)s.view_%(model_name)s"],
        "POST": ["%(app_label)s.rollout_%(model_name)s"],
        "PUT": ["%(app_label)s.change_%(model_name)s"],
        "PATCH": ["%(app_label)s.change_%(model_name)s"],
        "DELETE": ["%(app_label)s.delete_%(model_name)s"],
    }


class PkgmgrRepoRolloutView(APIView):
    permission_classes = [RolloutPermissions]
    queryset = PkgRepository.objects.all()

    def post(self, request):
        repo_ids = request.data.get("repo_ids") or []
        if not isinstance(repo_ids, list) or any(
            not isinstance(value, int) or isinstance(value, bool) for value in repo_ids
        ):
            return Response({"repo_ids": ["must be a list of integers"]}, status=400)
        target_type = request.data.get("target_type") or "machine"
        if target_type not in services.TARGET_TYPES + ("all",):
            return Response(
                {
                    "target_type": [
                        "invalid target type: machine, asset_group, multi_group, "
                        "tag, multi_tag or all"
                    ]
                },
                status=400,
            )
        override_raw = request.data.get("override", False)
        if isinstance(override_raw, bool):
            override = override_raw
        elif override_raw in (0, 1, "0", "1", "true", "false"):
            override = override_raw in (1, "1", "true")
        else:
            return Response({"override": ["must be a boolean"]}, status=400)

        if target_type == "all" and not repo_ids:
            repo_ids = list(
                PkgRepository.objects.filter(enabled=True).values_list("id", flat=True)
            )
        repos = list(PkgRepository.objects.filter(id__in=repo_ids))
        found_ids = {repo.id for repo in repos}
        unknown = set(repo_ids) - found_ids
        if unknown:
            return Response({"repo_ids": ["unknown ids", sorted(unknown)]}, status=400)
        if not repos:
            return Response({"repo_ids": ["no repository given"]}, status=400)
        disabled = [repo.name for repo in repos if not repo.enabled]
        if disabled:
            return Response({"repo_ids": [f"disabled: {', '.join(disabled)}"]}, status=400)

        visible = visible_asset_ids_for(request)
        if target_type == "all":
            assets = InventoryBase.objects.all()
            if visible is not None:
                assets = assets.filter(id__in=visible)
            asset_ids = list(assets.values_list("id", flat=True))
        else:
            target_ids = request.data.get("target_ids")
            candidate = PkgJob(target_type=target_type, target_ids=target_ids)
            try:
                # Fail fast on oversized tag targets before resolution.
                precheck_manual_target_count(target_type, target_ids)
                asset_ids = resolve_target_assets(candidate, request=request, strict=True)
            except ManualTargetLimitExceeded as exc:
                return _manual_limit_error(exc)
            except TargetResolutionError as exc:
                return _target_error(exc)
            except (TypeError, ValueError) as exc:
                return Response({"target_ids": [str(exc)]}, status=400)
        try:
            validate_manual_target_count(asset_ids)
        except ManualTargetLimitExceeded as exc:
            return _manual_limit_error(exc)
        if not asset_ids:
            return Response({"target_ids": ["no machines resolve"]}, status=400)
        try:
            packages, skipped = build_repository_rollout(repos, asset_ids, override=override)
        except ValueError as exc:
            return Response({"detail": str(exc)}, status=400)
        except Exception as exc:
            logger.exception("pkgmgr: repository rollout failed")
            return Response({"detail": _failure_detail("rollout failed", exc)}, status=500)
        notices = [
            f"{repo.name}: {PACMAN_FULL_SYNC_NOTICE}"
            for repo in repos
            if repo.manager == "pacman"
        ]
        # Audit record: who rolled out which repositories, to how many
        # targets.  The target ids themselves are deliberately not logged.
        logger.info(
            "pkgmgr rollout by %s: repositories=%s target_type=%s targets=%s "
            "packages=%s skipped=%s override=%s",
            _operator(request),
            [repo.id for repo in repos],
            target_type,
            len(asset_ids),
            len(packages),
            len(skipped or []),
            override,
        )
        return Response(
            {
                "packages": [package.id for package in packages],
                "targets": len(asset_ids),
                "skipped": skipped,
                "notices": notices,
            },
            status=201,
        )


def _scoped(queryset, request, field="asset_id"):
    visible = visible_asset_ids_for(request)
    if visible is not None:
        queryset = queryset.filter(**{f"{field}__in": visible})
    return queryset


DASHBOARD_BUCKET_NAMES = (
    "no_updates",
    "lt_5",
    "lt_10",
    "lt_20",
    "lt_50",
    "gte_50",
)


def _per_asset_totals(states, include_details=False):
    """Annotate one pending total per asset across available providers."""

    values = ("asset_id", "asset__name") if include_details else ("asset_id",)
    annotations = {
        "total_pending": Sum(
            "pending_upgrade_count", filter=Q(pm_available=True)
        ),
        "available_providers": Count("id", filter=Q(pm_available=True)),
    }
    if include_details:
        # An unavailable provider's stale scan must not make an asset look
        # recently inventoried in the global drill-down.
        annotations["last_scan"] = Max(
            "last_scan", filter=Q(pm_available=True)
        )
    return states.order_by().values(*values).annotate(**annotations)


def _machine_bucket_counts(states):
    """Aggregate all six global buckets in SQL over one row per asset.

    The inner ORM query supplies the same per-asset totals as drill-down.
    Only its compiled SQL is embedded; bucket thresholds and aliases are
    constants, while all data values remain query parameters.  The outer
    aggregate returns one row, never one result row per asset.
    """

    totals = _per_asset_totals(states).order_by()
    db = connections[totals.db]
    inner_sql, params = totals.query.get_compiler(using=totals.db).as_sql()
    pending = f"COALESCE({db.ops.quote_name('total_pending')}, 0)"
    available = db.ops.quote_name("available_providers")
    conditions = {
        "no_updates": f"{pending} = 0",
        "lt_5": f"({pending} > 0 AND {pending} < 5)",
        "lt_10": f"({pending} >= 5 AND {pending} < 10)",
        "lt_20": f"({pending} >= 10 AND {pending} < 20)",
        "lt_50": f"({pending} >= 20 AND {pending} < 50)",
        "gte_50": f"{pending} >= 50",
    }
    aggregates = ", ".join(
        "COALESCE(SUM(CASE WHEN "
        + conditions[name]
        + " THEN 1 ELSE 0 END), 0)"
        for name in DASHBOARD_BUCKET_NAMES
    )
    alias = db.ops.quote_name("pkgmgr_dashboard_asset_totals")
    sql = (
        f"SELECT {aggregates} FROM ({inner_sql}) AS {alias} "
        f"WHERE {available} > 0"
    )
    with db.cursor() as cursor:
        cursor.execute(sql, params)
        row = cursor.fetchone()
    return {
        name: int(value or 0)
        for name, value in zip(DASHBOARD_BUCKET_NAMES, row)
    }


def _machine_coverage(states, request):
    """Headline machine numbers for the dashboard cards.

    ``states`` must be the *unfiltered* state queryset (only visibility
    scoping applied): a machine that reports package data but has no usable
    provider is a real machine and has to be counted, not hidden.

    - ``machines_reporting``: every machine with at least one state row, which
      includes machines whose rows all say ``pm_available = False`` (no
      supported package manager installed, e.g. a bare Windows install
      without App Installer / winget).
    - ``machines_with_manager`` / ``machines_without_manager``: the split by
      whether any row reports an available provider.
    - ``manager_coverage_percent``: share of reporting machines with at least
      one supported package manager, rounded to one decimal (0 without data).
    - ``machines_with_updates`` / ``pending_upgrades``: machines with at least
      one upgradable package and the fleet-wide sum of pending upgrades.

    Four aggregate queries, no per-machine rows cross into Python.
    """

    reporting = states.order_by().values("asset_id").distinct().count()
    with_manager = (
        states.filter(pm_available=True)
        .exclude(manager="")
        .order_by()
        .values("asset_id")
        .distinct()
        .count()
    )
    # Same visibility scoping as the state rows the cards describe.
    upgradable = _scoped(PkgInstalled.objects.filter(is_upgradable=True), request)
    machines_with_updates = (
        upgradable.order_by().values("asset_id").distinct().count()
    )
    pending_upgrades = upgradable.count()
    without_manager = max(0, reporting - with_manager)
    percent = round(with_manager * 100.0 / reporting, 1) if reporting else 0.0
    return {
        "machines_reporting": reporting,
        "machines_with_manager": with_manager,
        "machines_without_manager": without_manager,
        "manager_coverage_percent": percent,
        "machines_with_updates": machines_with_updates,
        "pending_upgrades": pending_upgrades,
    }


def _pending_bucket(pending):
    if pending == 0:
        return "no_updates"
    if pending < 5:
        return "lt_5"
    if pending < 10:
        return "lt_10"
    if pending < 20:
        return "lt_20"
    if pending < 50:
        return "lt_50"
    return "gte_50"


def _installed_extension_version():
    """Version of the extension code that is actually running, '' if unknown.

    The manifest next to the app wins: it ships with the deployed files, while
    the core registry row keeps whatever version was recorded when the
    extension was installed and goes stale after an upgrade (observed in
    practice: files at 1.1.0, registry still at 0.1.0). The registry is only a
    fallback for a missing/unreadable manifest. Every failure degrades to an
    empty string - this runs on every dashboard request and must never raise.
    """

    try:
        manifest = Path(__file__).resolve().parent / "extension.json"
        data = json.loads(manifest.read_text(encoding="utf-8"))
        version = str(data.get("version") or "").strip()
        if version:
            return version
    except Exception:  # pragma: no cover - defensive
        pass
    try:
        from django.apps import apps

        extension_model = apps.get_model("extension", "Extension")
        row = extension_model.objects.filter(django_app="pkgmgr").first()
        return str(getattr(row, "version", "") or "") if row else ""
    except Exception:  # pragma: no cover - defensive
        return ""


class PkgmgrDashboardView(APIView):
    """Aggregate-only dashboard payload for the console dashboard.

    Everything here is a fleet aggregate: the console renders the headline
    numbers and the charts.  The per-machine list is the Machines tab
    (`/pkgmgr/machines/`); `dashboard/machines/` remains a read API but the
    console no longer duplicates that table.
    """

    permission_classes = [DefaultModelPermissions]
    queryset = PkgMachineState.objects.all()

    def get(self, request):
        # Exactly one settings load per dashboard request.
        pkg_settings = PkgSettings.load()
        disabled = set(pkg_settings.disabled_managers or [])
        managers = [manager for manager in MANAGER_ORDER if manager not in disabled]
        states = _scoped(PkgMachineState.objects.all(), request)
        installed = _scoped(PkgInstalled.objects.all(), request)
        # Provider coverage describes the machines themselves, so it is
        # measured before the enabled/disabled filter: a machine whose only
        # package manager is switched off in Settings still *has* one.
        coverage = _machine_coverage(states, request)
        if disabled:
            states = states.exclude(manager__in=disabled)
            installed = installed.exclude(manager__in=disabled)

        # Aggregate the six buckets over the per-asset subquery in one SQL
        # statement.  Available, enabled providers only; each asset contributes
        # to exactly one bucket and no per-asset rows cross the Python boundary.
        machines_stats = _machine_bucket_counts(states)

        by_manager = {}
        manager_rows = (
            states.order_by()
            .values("manager", "pm_available")
            .annotate(count=Count("asset", distinct=True))
            .order_by("manager", "pm_available")
        )
        for row in manager_rows:
            manager = row["manager"]
            if manager:
                # A machine where this package manager is not available has no
                # packages for it, so counting it would overstate provider
                # coverage in the pie chart.
                if not row["pm_available"]:
                    continue
                key = manager
            else:
                key = "unknown" if row["pm_available"] else "none"
            if key in disabled:
                continue
            by_manager[key] = by_manager.get(key, 0) + row["count"]

        # Clear Meta.ordering before distinct values; otherwise PostgreSQL
        # adds package_identifier/last_scan to SELECT DISTINCT and sorts them.
        present = set(
            installed.order_by().values_list("manager", flat=True).distinct()
        )
        present.update(states.order_by().values_list("manager", flat=True).distinct())
        present.discard("")
        managers_with_data = [manager for manager in managers if manager in present]

        # Provider tops have a hard SQL bound.  There are at most eight
        # enabled providers, so this is a constant small query count rather
        # than either an unbounded stream or one query per catalog row.
        top_by_manager = {}
        for manager in managers:
            top_by_manager[manager] = list(
                installed.filter(is_upgradable=True, manager=manager)
                .order_by()
                .values("manager", "package_identifier", "name")
                .annotate(count=Count("asset", distinct=True))
                .order_by("-count", "package_identifier", "name")[:20]
            )

        # Compute the global ranking independently from every scoped
        # upgradable row.  Combining only per-provider top tens can omit a
        # package ranked below the per-provider cut-off but first fleet-wide.
        # Identity is the provider's package identifier alone: a display name
        # is not stable, because vendors embed the build in it (winget reports
        # "IrfanView 4.70 (64-bit)" and "IrfanView 4.72 (64-bit)" for the same
        # IrfanView.IrfanView package).  Grouping by name therefore split one
        # package into several chart entries and undercounted its machines.
        top_packages = list(
            installed.filter(is_upgradable=True)
            .order_by()
            .values("package_identifier")
            .annotate(count=Count("asset", distinct=True))
            .order_by("-count", "package_identifier")[:20]
        )
        for row in top_packages:
            # A global row can span providers; retain the old response key
            # without falsely attributing it to one arbitrary manager.
            row["manager"] = ""
            # The chart labels the bar with this value: the stable package
            # identifier, never an arbitrary versioned display name.
            row["name"] = row["package_identifier"]
        return Response(
            {
                "machines": machines_stats,
                # Headline numbers for the dashboard cards: how many machines
                # report at all (including those without any package manager),
                # how many of those have at least one, and how much work is
                # pending fleet-wide.
                "coverage": coverage,
                "top_packages": top_packages,
                "top_packages_by_manager": top_by_manager,
                "by_manager": by_manager,
                "managers": managers,
                "managers_with_data": managers_with_data,
                # The console compares this with the latest GitHub release to
                # show an update notice; unknown stays an empty string.
                "installed_version": _installed_extension_version(),
            }
        )


class PkgmgrDashboardMachinesView(APIView):
    """Per-machine rows for one dashboard bucket or provider (read only).

    The console dashboard no longer renders this list - the Machines tab is
    the single per-machine table, with its own sorting and filtering - but the
    endpoint stays as a documented read API and keeps the bucket aggregates
    verifiable against the rows they were derived from.
    """

    permission_classes = [DefaultModelPermissions]
    queryset = PkgMachineState.objects.all()

    def get(self, request):
        pkg_settings = PkgSettings.load()
        disabled = set(pkg_settings.disabled_managers or [])
        states = _scoped(
            PkgMachineState.objects.select_related("asset").defer("last_payload"),
            request,
        )
        if disabled:
            states = states.exclude(manager__in=disabled)
        asset = request.query_params.get("asset")
        if asset:
            if not asset.isdigit():
                return Response({"asset": ["must be an integer"]}, status=400)
            states = states.filter(asset_id=int(asset))
        manager = request.query_params.get("manager")
        bucket = request.query_params.get("bucket")
        bucket_names = {
            "no_updates",
            "lt_5",
            "lt_10",
            "lt_20",
            "lt_50",
            "gte_50",
            "unavailable",
        }
        if bucket and bucket not in bucket_names:
            return Response({"bucket": ["unknown bucket"]}, status=400)

        paginator = BoundedLimitOffsetPagination()
        if manager:
            # Provider-specific drill-down intentionally retains one row per
            # asset+manager state.
            queryset = states
            if manager == "none":
                queryset = queryset.filter(manager="", pm_available=False)
            else:
                queryset = queryset.filter(manager=manager)
            ranges = {
                "no_updates": Q(pending_upgrade_count=0),
                "lt_5": Q(pending_upgrade_count__gt=0) & Q(pending_upgrade_count__lt=5),
                "lt_10": Q(pending_upgrade_count__gte=5) & Q(pending_upgrade_count__lt=10),
                "lt_20": Q(pending_upgrade_count__gte=10) & Q(pending_upgrade_count__lt=20),
                "lt_50": Q(pending_upgrade_count__gte=20) & Q(pending_upgrade_count__lt=50),
                "gte_50": Q(pending_upgrade_count__gte=50),
            }
            if bucket == "unavailable":
                queryset = queryset.filter(pm_available=False)
            elif bucket:
                queryset = queryset.filter(pm_available=True).filter(ranges[bucket])
            queryset = queryset.order_by("-pending_upgrade_count", "asset_id", "manager")
            page = paginator.paginate_queryset(queryset, request)
            rows = [
                {
                    "asset": state.asset_id,
                    "asset_name": state.asset.name,
                    "manager": state.manager,
                    "pm_available": state.pm_available,
                    "pending_upgrade_count": state.pending_upgrade_count,
                    "last_scan": state.last_scan,
                }
                for state in (page if page is not None else queryset)
            ]
        else:
            # Global drill-down uses the exact same per-asset total as the
            # pie, so an asset cannot appear in two update-status buckets.
            queryset = _per_asset_totals(states, include_details=True)
            ranges = {
                "no_updates": Q(total_pending=0),
                "lt_5": Q(total_pending__gt=0) & Q(total_pending__lt=5),
                "lt_10": Q(total_pending__gte=5) & Q(total_pending__lt=10),
                "lt_20": Q(total_pending__gte=10) & Q(total_pending__lt=20),
                "lt_50": Q(total_pending__gte=20) & Q(total_pending__lt=50),
                "gte_50": Q(total_pending__gte=50),
            }
            if bucket == "unavailable":
                queryset = queryset.filter(available_providers=0)
            elif bucket:
                queryset = queryset.filter(available_providers__gt=0).filter(ranges[bucket])
            queryset = queryset.order_by("-total_pending", "asset_id")
            page = paginator.paginate_queryset(queryset, request)
            rows = [
                {
                    "asset": row["asset_id"],
                    "asset_name": row["asset__name"],
                    "manager": "",
                    "pm_available": bool(row["available_providers"]),
                    "pending_upgrade_count": row["total_pending"] or 0,
                    "last_scan": row["last_scan"],
                }
                for row in (page if page is not None else queryset)
            ]
        if page is not None:
            return paginator.get_paginated_response(rows)
        return Response(rows)


class PkgmgrProvidersView(APIView):
    permission_classes = [DefaultModelPermissions]
    queryset = PkgPackage.objects.all()

    def get(self, request):
        disabled = set(PkgSettings.load().disabled_managers or [])
        return Response(
            {
                "managers": [manager for manager in MANAGER_ORDER if manager not in disabled],
                "repository_managers": [
                    choice[0]
                    for choice in PkgRepository.MANAGER_CHOICES
                    if choice[0] not in disabled
                ],
            }
        )


class PkgmgrTagsView(APIView):
    """The administrative-data tag values an operator can target.

    A tag is *not* an asset group: it is the value of the administrative-data
    field TAG on a machine. The picker lists values (strings), not ids, and the
    count tells the operator how many machines carry each one.
    """

    permission_classes = [DefaultModelPermissions]
    queryset = PkgInstalled.objects.all()

    def get(self, request):
        from .tags import asset_tags, tag_config_ids

        if not tag_config_ids():
            # no TAG field configured: an empty list, not an error - the UI
            # explains that the installation has no tags yet
            return Response({"tags": [], "configured": False})
        counts = {}
        display = {}
        for tags in asset_tags().values():
            for tag in tags:
                key = tag.casefold()
                counts[key] = counts.get(key, 0) + 1
                display.setdefault(key, tag)
        values = [
            {"value": display[key], "machines": counts[key]}
            for key in sorted(display)
        ]
        values.sort(key=lambda entry: entry["value"].casefold())
        return Response({"tags": values, "configured": True})


class PkgmgrAutomationView(APIView):
    permission_classes = [DefaultModelPermissions]
    queryset = PkgSettings.objects.all()

    def get(self, request):
        from .automation_task import automation_status

        return Response(automation_status(request))


def winget_index_path():
    media = Path(django_settings.MEDIA_ROOT) / "pkgmgr" / "winget-index.json"
    if media.exists():
        return media
    return _package_dir() / "scripts" / "winget-index.json"


@functools.lru_cache(maxsize=8)
def _load_index(path_str, mtime):
    try:
        return json.loads(Path(path_str).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None


SEARCH_RESULT_LIMIT = 50


def _repository_search_data(manager, query):
    """Cached repository index hits and per-repository status; never raises.

    A broken repository index must not be able to break Search & deploy, so
    every failure of this helper degrades to "no repository hits" plus a
    logged exception.
    """
    from .repoindex import repository_statuses_for, search_repository_entries

    try:
        if not query:
            return [], repository_statuses_for(manager)
        return search_repository_entries(
            manager, query, limit=SEARCH_RESULT_LIMIT
        )
    except Exception:
        logger.exception("pkgmgr: repository index search failed for %s", manager)
        return [], []


def _merge_repository_hits(results, seen, repo_entries, limit=SEARCH_RESULT_LIMIT):
    """Append repository hits, deduped by package identifier, bounded by limit."""
    for entry in repo_entries:
        if len(results) >= limit:
            break
        identifier = str(entry.get("PackageIdentifier") or "")
        if not identifier or identifier in seen:
            continue
        seen.add(identifier)
        results.append(entry)
    return results


# Providers whose searchable catalog is a file this console builds itself
# (Settings -> refresh index).  An empty result set for them can mean "the
# index was never built", which the console must be able to tell apart from
# "no package matches".
_INDEX_BACKED_MANAGERS = {
    "brew": brew_index_path,
    "apk": apk_index_path,
}


def _merge_index_hits(results, seen, index_entries, query, limit=SEARCH_RESULT_LIMIT):
    """Append matches from a cached provider index, deduped and bounded."""

    for entry in index_entries or []:
        if len(results) >= limit:
            break
        package_id = str(entry.get("PackageIdentifier") or "")
        if not package_id or package_id in seen:
            continue
        if query not in package_id.lower() and not (
            query in str(entry.get("Name") or "").lower()
            or query in str(entry.get("Publisher") or "").lower()
        ):
            continue
        seen.add(package_id)
        results.append(entry)
    return results


class PkgmgrSearchView(APIView):
    permission_classes = [DefaultModelPermissions]
    queryset = PkgPackage.objects.all()
    throttle_classes = [PkgmgrSearchThrottle]

    def get(self, request):
        query = (request.query_params.get("q") or "").strip().lower()
        manager = (request.query_params.get("manager") or "winget").strip().lower()
        if len(query) > 200:
            return Response({"q": ["query is too long"]}, status=400)
        disabled = set(PkgSettings.load().disabled_managers or [])
        if manager in disabled:
            return Response({"manager": ["provider is disabled"]}, status=400)
        repo_entries, repo_statuses = _repository_search_data(manager, query)
        if manager in ("", "winget"):
            index_path = winget_index_path()
            results = []
            index_available = index_path.exists()
            if index_available:
                index = _load_index(str(index_path), index_path.stat().st_mtime)
                index_available = index is not None
                if index is not None:
                    results = [
                        entry
                        for entry in index
                        if query in entry.get("PackageIdentifier", "").lower()
                        or query in entry.get("Name", "").lower()
                        or query in entry.get("Publisher", "").lower()
                    ][:SEARCH_RESULT_LIMIT]
            seen = {entry.get("PackageIdentifier") for entry in results}
            _merge_repository_hits(results, seen, repo_entries)
            return Response(
                {
                    "results": results[:SEARCH_RESULT_LIMIT],
                    "index_available": index_available,
                    "repositories": repo_statuses,
                }
            )
        if manager not in MANAGER_ORDER:
            return Response({"manager": [f"must be one of {', '.join(MANAGER_ORDER)}"]}, status=400)
        catalog = PkgPackage.objects.filter(manager=manager)
        if query:
            catalog = catalog.filter(
                Q(package_id__icontains=query)
                | Q(name__icontains=query)
                | Q(publisher__icontains=query)
            )
        results = [
            {
                "PackageIdentifier": package.package_id,
                "Name": package.name or package.package_id,
                "Version": "",
                "Publisher": package.publisher,
            }
            for package in catalog.order_by("package_id")[:SEARCH_RESULT_LIMIT]
        ]
        seen = {entry["PackageIdentifier"] for entry in results}
        # The operator's own repositories come before the generic upstream
        # catalogs: a package that only exists there is exactly what they are
        # looking for, and it keeps the 50-result cap honest.
        _merge_repository_hits(results, seen, repo_entries)
        upstream = []
        # Index-backed providers build their own catalog file (Settings ->
        # refresh index); everything else is queried live.
        index_path_fn = _INDEX_BACKED_MANAGERS.get(manager)
        upstream_note = ""
        if len(query) >= 2 and index_path_fn is None:
            try:
                upstream = cached_upstream_search(manager, query)
            except UpstreamSearchUnavailable as exc:
                # The source refused/could not be reached: say so, do not let
                # it look like "this package does not exist".
                upstream_note = str(exc)
            except Exception:
                logger.exception("pkgmgr: cached upstream search failed")
        for entry in upstream:
            if len(results) >= SEARCH_RESULT_LIMIT:
                break
            if entry["PackageIdentifier"] in seen:
                continue
            results.append(entry)
            seen.add(entry["PackageIdentifier"])
        index_available = True
        index_key = ""
        if index_path_fn is not None:
            index_key = f"{manager}_index_available"
            index_path = index_path_fn()
            index_available = index_path.exists()
            if index_available:
                _merge_index_hits(
                    results,
                    seen,
                    _load_index(str(index_path), index_path.stat().st_mtime),
                    query,
                )
        payload = {
            "results": results[:SEARCH_RESULT_LIMIT],
            "index_available": True,
            # Per-repository state so the console can explain a repository
            # whose packages are not searchable (and never a silent hole).
            "repositories": repo_statuses,
        }
        if index_key:
            payload[index_key] = index_available
            payload["partial"] = not index_available
        if upstream_note:
            payload["upstream_note"] = upstream_note
        return Response(payload)


class PkgmgrIngestView(APIView):
    permission_classes = [SettingsChangePermissions]
    queryset = PkgSettings.objects.all()

    def post(self, request):
        asset_id = request.data.get("asset")
        visible = visible_asset_ids_for(request)
        if asset_id is None:
            if visible is not None:
                # Fleet-wide ingestion is restricted to the visible subset.
                count = ingest_all_stale(asset_ids=list(visible))
                return Response({"ingested": count})
            # No force here: an unscoped operator's HTTP request must not
            # synchronously reprocess the whole fleet (the hourly ingest
            # task owns forced backfills); only changed assets are polled.
            count = ingest_all_stale()
            return Response({"ingested": count})
        if not isinstance(asset_id, int) or isinstance(asset_id, bool):
            return Response({"asset": ["must be an integer asset id"]}, status=400)
        if visible is not None and asset_id not in set(visible):
            return Response({"detail": "asset is outside your scope"}, status=403)
        asset = InventoryBase.objects.filter(id=asset_id).first()
        if not asset:
            return Response({"asset": ["not found"]}, status=404)
        states = ingest_asset(asset, force=True)
        return Response(PkgMachineStateSerializer(states, many=True).data)


class PkgmgrAutomationRunView(APIView):
    permission_classes = [SettingsChangePermissions]
    queryset = PkgSettings.objects.all()

    def post(self, request):
        from .automation_task import run_auto_upgrade

        settings = PkgSettings.load()
        resolved_scope = None
        if settings.auto_upgrade_enabled:
            candidate = PkgJob(
                target_type=settings.auto_upgrade_scope_type,
                target_ids=settings.auto_upgrade_scope_ids,
            )
            try:
                # Resolve for every manual run, and for scoped users require
                # the configured scope to be wholly visible.  The same set is
                # passed through to all side-effecting automation work.
                resolved_scope = resolve_target_assets(
                    candidate, request=request, strict=True
                )
            except TargetResolutionError as exc:
                return _target_error(exc)
            except (TypeError, ValueError) as exc:
                return Response({"detail": str(exc)}, status=400)
        try:
            result = run_auto_upgrade(asset_ids=resolved_scope)
        except Exception as exc:
            logger.exception("pkgmgr: manual automation run failed")
            return Response({"detail": _failure_detail("run failed", exc)}, status=500)
        # Audit record: who started the automation run and what it produced.
        outcome = result if isinstance(result, dict) else {}
        logger.info(
            "pkgmgr automation run by %s: scope=%s targets=%s created=%s "
            "failed=%s skipped=%s",
            _operator(request),
            "settings" if resolved_scope is None else "resolved",
            "unresolved" if resolved_scope is None else len(resolved_scope),
            outcome.get("created", "?"),
            outcome.get("failed", 0),
            outcome.get("skipped", ""),
        )
        return Response(result)


class PkgmgrPruneView(APIView):
    permission_classes = [SettingsChangePermissions]
    queryset = PkgSettings.objects.all()

    def post(self, request):
        visible = visible_asset_ids_for(request)
        requested = request.data.get("asset_ids")
        if requested is None and request.data.get("asset") is not None:
            requested = [request.data.get("asset")]
        if requested is not None:
            if not isinstance(requested, list) or any(
                not isinstance(value, int) or isinstance(value, bool) for value in requested
            ):
                return Response({"asset_ids": ["must be a list of integers"]}, status=400)
            if visible is not None and set(requested) - set(visible):
                return Response({"detail": "asset is outside your scope"}, status=403)
            asset_ids = requested
        else:
            asset_ids = visible
        deleted = prune_stale(asset_ids=asset_ids)
        # Audit record: who pruned, inside which scope, and how much went.
        logger.info(
            "pkgmgr prune by %s: scope=%s targets=%s deleted=%s",
            _operator(request),
            "all" if asset_ids is None else "explicit",
            "unrestricted" if asset_ids is None else len(asset_ids),
            deleted,
        )
        return Response({"deleted": deleted})


class PkgmgrScanView(APIView):
    """Token-authenticated write endpoint for the pkgmgr quick scan.

    The packaged scan script runs the collectors on the client and posts the
    rows here, so package data can refresh without a reboot and without a full
    inventory.  Authentication is the shared scan token from Settings plus the
    machine's own name/serial: an enrolled machine could forge rows for another
    serial, which is accepted because a payload can only describe *packages*
    (no commands, no jobs, no scheduling) and every request is bounded and
    logged.  Disabled unless Settings -> quick scan is switched on.
    """

    authentication_classes = []
    permission_classes = [AllowAny]

    MAX_BODY_BYTES = 4 * 1024 * 1024
    MAX_ROWS = 5000
    MIN_INTERVAL_SECONDS = 30

    def post(self, request):
        from django.core.cache import cache

        from .quickscan import verify_scan_request

        settings_obj = PkgSettings.load()
        if not settings_obj.quick_scan_enabled:
            return Response({"detail": "quick scan is disabled"}, status=403)
        token = request.headers.get("X-PkgMgr-Scan-Token", "")
        if not verify_scan_request(settings_obj, token):
            logger.warning(
                "pkgmgr scan: rejected request with an invalid scan token (from %s)",
                request.META.get("REMOTE_ADDR", "?"),
            )
            return Response({"detail": "invalid scan token"}, status=403)

        length = request.META.get("CONTENT_LENGTH") or 0
        try:
            length = int(length)
        except (TypeError, ValueError):
            length = 0
        if length > self.MAX_BODY_BYTES:
            return Response({"detail": "payload too large"}, status=413)

        data = request.data
        if not isinstance(data, dict):
            return Response({"rows": ["payload must be an object"]}, status=400)
        rows = data.get("rows")
        if not isinstance(rows, list):
            return Response({"rows": ["must be a list"]}, status=400)
        if len(rows) > self.MAX_ROWS:
            return Response({"rows": ["too many rows"]}, status=413)
        if any(not isinstance(row, dict) for row in rows):
            return Response({"rows": ["every row must be an object"]}, status=400)

        name = str(data.get("name") or "").strip()[:64]
        serial = str(data.get("serial") or "").strip()[:255]
        if not name and not serial:
            return Response({"name": ["name or serial is required"]}, status=400)

        asset = None
        if serial:
            asset = InventoryBase.objects.filter(serial=serial).first()
        if asset is None and name:
            asset = InventoryBase.objects.filter(name=name).first()
        if asset is None:
            return Response({"detail": "unknown machine"}, status=404)

        cache_key = f"pkgmgr-scan-{asset.pk}"
        if cache.get(cache_key):
            return Response({"detail": "scan already accepted just now"}, status=429)
        cache.set(cache_key, 1, self.MIN_INTERVAL_SECONDS)

        if not rows:
            # An empty scan is not evidence that every provider is down.
            return Response(
                {"status": "ok", "asset": asset.pk, "rows": 0, "managers": []}
            )

        states = ingest_asset(asset, rows=rows, force=True)
        managers = sorted({state.manager for state in states})
        logger.info(
            "pkgmgr scan: asset %s posted %s row(s) for %s",
            asset.pk,
            len(rows),
            ", ".join(managers) or "no manager",
        )
        return Response(
            {
                "status": "ok",
                "asset": asset.pk,
                "rows": len(rows),
                "managers": managers,
                "pending_upgrades": sum(
                    state.pending_upgrade_count or 0 for state in states
                ),
            }
        )


class PkgmgrScanRunView(APIView):
    """Assign the quick scan now (Settings button / automation run)."""

    permission_classes = [SettingsChangePermissions]
    queryset = PkgSettings.objects.all()

    def post(self, request):
        from .quickscan import assign_scan, stale_asset_ids

        settings_obj = PkgSettings.load()
        visible = visible_asset_ids_for(request)
        requested = request.data.get("asset_ids")
        if requested is not None:
            if not isinstance(requested, list) or any(
                not isinstance(value, int) or isinstance(value, bool)
                for value in requested
            ):
                return Response(
                    {"asset_ids": ["must be a list of integers"]}, status=400
                )
            if visible is not None and set(requested) - set(visible):
                return Response({"detail": "asset is outside your scope"}, status=403)
            asset_ids = requested
        else:
            asset_ids = stale_asset_ids(settings_obj)
            if visible is not None:
                asset_ids = [pk for pk in asset_ids if pk in set(visible)]
        summary = assign_scan(settings_obj, asset_ids=asset_ids)
        # Audit record: who requested a quick scan, over how many machines.
        logger.info(
            "pkgmgr quick scan requested by %s: targets=%s assigned=%s",
            _operator(request),
            summary.get("targets"),
            summary.get("assigned"),
        )
        return Response({"status": "ok", **summary})
