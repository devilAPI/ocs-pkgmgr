"""DRF endpoints for the winget extension, mounted at /api/winget/."""

import functools
import json
import logging
import mimetypes
from datetime import timedelta
from pathlib import Path

from asset.asset_group.models import AssetGroup
from asset.inventory_base.models import InventoryBase
from django.conf import settings as django_settings
from django.core.files.base import ContentFile
from django.db.models import Count
from django.utils import timezone
from deployment.result.models import Result
from filemanager.models import FileManager
from rest_framework import viewsets
from rest_framework.decorators import action
from rest_framework.filters import OrderingFilter, SearchFilter
from rest_framework.pagination import LimitOffsetPagination
from rest_framework.response import Response
from rest_framework.views import APIView

from permission.permissions import DefaultModelPermissions

from .ingestion import ingest_asset, prune_stale
from .models import (
    MANAGER_ORDER,
    PkgInstalled,
    PkgJob,
    PkgMachineState,
    PkgPackage,
    PkgRepository,
    PkgSettings,
)
from .serializers import (
    DeploymentResultSerializer,
    PkgInstalledSerializer,
    PkgJobSerializer,
    PkgRepositorySerializer,
    PkgMachineStateSerializer,
    PkgPackageSerializer,
    PkgSettingsSerializer,
)
from .services import (
    brew_index_path,
    build_deployment_packages,
    build_repository_rollout,
    group_assets_by_os,
    upstream_search,
    create_job,
    refresh_job_status,
    resolve_target_assets,
)

logger = logging.getLogger("extensions.pkgmgr")

# runner script per OS, shipped under the extension's scripts/ tree
RUNNER_FILES = {
    "WIN": "win/winget-runner.ps1",
    "LIN": "linux/runner.sh",
    "MAC": "macos/brew-runner.sh",
}
COLLECTOR_FILE = "linux/collector.sh"


def _package_dir():
    return Path(__file__).resolve().parent


def _store_script(file_name, linked_model="DeploymentAction"):
    """Create a FileManager entry holding a shipped script (one per package).

    Entries are NOT reused across packages: DeploymentAction.file is
    on_delete=CASCADE, so deleting one package would delete the shared
    entry and break every other not-yet-downloaded package. Instead,
    orphaned entries (from failed builds, not referenced by any action)
    are garbage-collected here, keeping media storage bounded.
    """
    # GC: same-name entries no action references anymore (older than 1h,
    # so a just-created entry of an in-flight transaction is never touched)
    from deployment.action.models import DeploymentAction

    cutoff = timezone.now() - timedelta(hours=1)
    orphans = FileManager.objects.filter(
        name=file_name, linked_model=linked_model, created_at__lt=cutoff
    ).exclude(id__in=DeploymentAction.objects.values_list("file_id", flat=True))
    deleted, _ = orphans.delete()
    if deleted:
        logger.info("pkgmgr: collected %d orphaned %s file entries", deleted, file_name)

    source = _package_dir() / "scripts" / file_name
    content = source.read_bytes()
    fm = FileManager.objects.create(
        name=file_name,
        filesize=len(content),
        mimetype=mimetypes.guess_type(file_name)[0] or "application/octet-stream",
        linked_model=linked_model,
    )
    fm.file.save(file_name, ContentFile(content), save=True)
    return fm


def _store_content(file_name, content, linked_model="DeploymentAction"):
    """Create a FileManager entry from string content (repo definitions)."""
    from deployment.action.models import DeploymentAction

    cutoff = timezone.now() - timedelta(hours=1)
    orphans = FileManager.objects.filter(
        name=file_name, linked_model=linked_model, created_at__lt=cutoff
    ).exclude(id__in=DeploymentAction.objects.values_list("file_id", flat=True))
    deleted, _ = orphans.delete()
    if deleted:
        logger.info("pkgmgr: collected %d orphaned %s file entries", deleted, file_name)

    fm = FileManager.objects.create(
        name=file_name,
        filesize=len(content),
        mimetype="application/json",
        linked_model=linked_model,
    )
    fm.file.save(file_name, ContentFile(content.encode("utf-8")), save=True)
    return fm


def _fail_job(job, message, status_code=400):
    """Mark a job failed and build the error response (never leaves it pending)."""
    job.status = "failed"
    job.result_summary = {"error": str(message)[:2000]}
    job.save(update_fields=["status", "result_summary", "updated_at"])
    logger.error("winget job %s failed: %s", job.id, message)
    return Response({"detail": str(message)}, status_code)


def _runner_entries_for(asset_ids):
    """Store only the runner scripts the job's target OSes need.

    The OS grouping is the same one build_deployment_packages uses, so
    exactly the runners whose OS group has at least one target asset are
    stored (instead of all three on every job build).
    """
    groups = group_assets_by_os(asset_ids)
    return {
        os_key: _store_script(file_name)
        for os_key, file_name in RUNNER_FILES.items()
        if groups.get(os_key)
    }


def _build_and_assign(job, request):
    """Create the deployment package for a job; on failure mark it failed.

    Returns a Response on error, or None on success (job saved by the service).
    """
    if not job.asset_ids:
        return _fail_job(job, "no machines resolve for this target")
    try:
        file_entries = _runner_entries_for(job.asset_ids)
        build_deployment_packages(job, file_entries)
    except ValueError as exc:
        # unsafe tokens / command over-long: operator-fixable input
        return _fail_job(job, exc, 400)
    except Exception:
        logger.exception("winget job %s: package creation failed", job.id)
        return _fail_job(job, "package creation failed; see server logs", 500)
    return None


class BoundedLimitOffsetPagination(LimitOffsetPagination):
    """LimitOffsetPagination with an upper bound on the limit param.

    The frontend always passes explicit limit/offset and follows res.next
    (unchanged LimitOffsetPagination semantics); the bound keeps direct
    API calls from pulling unbounded responses.
    """

    max_limit = 10000


class PkgPackageViewSet(viewsets.ModelViewSet):
    permission_classes = [DefaultModelPermissions]
    serializer_class = PkgPackageSerializer
    filter_backends = [SearchFilter, OrderingFilter]
    search_fields = ["package_id", "name", "publisher"]
    ordering_fields = ["package_id", "name", "updated_at"]
    queryset = PkgPackage.objects.all()


class PkgMachineStateViewSet(viewsets.ReadOnlyModelViewSet):
    permission_classes = [DefaultModelPermissions]
    serializer_class = PkgMachineStateSerializer
    pagination_class = BoundedLimitOffsetPagination
    filter_backends = [SearchFilter, OrderingFilter]
    search_fields = ["asset__name"]
    ordering_fields = ["last_scan", "pending_upgrade_count"]
    queryset = PkgMachineState.objects.select_related("asset").all()

    def get_queryset(self):
        queryset = super().get_queryset()
        asset = self.request.query_params.get("asset")
        if asset:
            queryset = queryset.filter(asset_id=asset)
        return queryset


class PkgInstalledViewSet(viewsets.ReadOnlyModelViewSet):
    permission_classes = [DefaultModelPermissions]
    serializer_class = PkgInstalledSerializer
    pagination_class = BoundedLimitOffsetPagination
    filter_backends = [SearchFilter, OrderingFilter]
    search_fields = ["package_identifier", "name", "asset__name"]
    ordering_fields = ["package_identifier", "name", "last_seen", "installed_version"]
    queryset = (
        PkgInstalled.objects.select_related("asset", "package").all()
    )

    def get_queryset(self):
        queryset = super().get_queryset()
        params = self.request.query_params
        asset = params.get("asset")
        if asset:
            queryset = queryset.filter(asset_id=asset)
        upgradable = params.get("upgradable")
        if upgradable is not None:
            queryset = queryset.filter(is_upgradable=(upgradable == "true"))
        manager = params.get("manager")
        if manager:
            queryset = queryset.filter(manager=manager)
        return queryset


class PkgJobViewSet(viewsets.ModelViewSet):
    permission_classes = [DefaultModelPermissions]
    serializer_class = PkgJobSerializer
    filter_backends = [SearchFilter, OrderingFilter]
    search_fields = ["package_id", "created_by__username"]
    ordering_fields = ["created_at", "updated_at", "status"]
    queryset = PkgJob.objects.select_related("created_by").prefetch_related(
        "deployment_packages"
    ).all()

    def create(self, request, *args, **kwargs):
        """Create a job, snapshot its targets and build+assign the package."""
        type_ = request.data.get("type")
        if type_ not in ("upgrade_all", "install", "upgrade", "uninstall", "reinstall"):
            return Response(
                {"type": ["must be upgrade_all, install, upgrade, uninstall or reinstall"]},
                400,
            )
        target_type = request.data.get("target_type")
        if target_type not in ("machine", "tag", "multi_tag"):
            return Response(
                {"target_type": ["must be machine, tag or multi_tag"]}, 400
            )
        target_ids = request.data.get("target_ids") or []
        if not target_ids:
            return Response({"target_ids": ["required"]}, 400)
        if not isinstance(target_ids, list) or not all(
            isinstance(t, int) and not isinstance(t, bool) for t in target_ids
        ):
            # int() further down must never raise into a 500
            return Response({"target_ids": ["must be a list of integers"]}, 400)
        package_id = request.data.get("package_id") or ""
        if type_ in ("install", "upgrade", "uninstall", "reinstall") and not package_id:
            return Response(
                {"package_id": ["required for install/upgrade/uninstall/reinstall"]}, 400
            )
        manager = request.data.get("manager") or ""
        if manager and manager not in MANAGER_ORDER:
            return Response({"manager": [f"must be one of {', '.join(MANAGER_ORDER)}"]}, 400)

        job = create_job(
            type_,
            package_id,
            target_type,
            target_ids,
            user=request.user if request.user.is_authenticated else None,
        )
        if manager:
            job.manager = manager
            job.save(update_fields=["manager"])
        error = _build_and_assign(job, request)
        if error:
            return error
        return Response(PkgJobSerializer(job).data, 201)

    @action(detail=True, methods=["post"])
    def refresh(self, request, pk=None):
        """Re-aggregate deployment results into the job status."""
        job = self.get_object()
        status = refresh_job_status(job)
        return Response(PkgJobSerializer(job).data)

    @action(detail=True, methods=["get"])
    def results(self, request, pk=None):
        """Deployment Results of the package generated for this job."""
        job = self.get_object()
        package_ids = list(job.deployment_packages.values_list("id", flat=True))
        if not package_ids:
            return Response([])
        results = Result.objects.filter(package_id__in=package_ids).select_related(
            "asset"
        )
        return Response(DeploymentResultSerializer(results, many=True).data)

    @action(detail=True, methods=["post"])
    def retry(self, request, pk=None):
        """Re-run a failed/partial job: new job, same snapshot of targets."""
        old = self.get_object()
        if old.status not in ("failed", "partial"):
            return Response({"detail": "only failed or partial jobs can be retried"}, 400)
        if not old.asset_ids:
            return Response(
                {"detail": "the original job has no target snapshot to retry"}, 400
            )
        job = PkgJob.objects.create(
            type=old.type,
            package_id=old.package_id,
            # keep the original provider: without it a retried Linux job
            # re-probes managers and could install a DIFFERENT provider's
            # package with the same id
            manager=old.manager,
            target_type="machine",
            target_ids=old.asset_ids,
            created_by=request.user if request.user.is_authenticated else None,
            status="pending",
        )
        job.asset_ids = old.asset_ids
        job.save(update_fields=["asset_ids"])
        error = _build_and_assign(job, request)
        if error:
            return error
        return Response(PkgJobSerializer(job).data, 201)


class PkgSettingsView(APIView):
    # DefaultModelPermissions maps GET->view / PUT->change on winget.pkgsettings
    permission_classes = [DefaultModelPermissions]
    queryset = PkgSettings.objects.all()

    def get(self, request):
        return Response(PkgSettingsSerializer(PkgSettings.load()).data)

    def _update(self, request, partial=False):
        settings = PkgSettings.load()
        serializer = PkgSettingsSerializer(
            settings, data=request.data, partial=partial
        )
        serializer.is_valid(raise_exception=True)
        serializer.save()
        # keep the automation Scheduler row in sync with the toggle
        from .automation_task import sync_scheduler_row

        sync_scheduler_row(settings)
        return Response(serializer.data)

    def put(self, request):
        return self._update(request, partial=False)

    def patch(self, request):
        # the frontend's generic API client has get/post/patch/delete
        # (no put); Settings and Schedule both save via patch
        return self._update(request, partial=True)


class SettingsChangePermissions(DefaultModelPermissions):
    """Model permissions treating POST as a settings change (not add).

    Used by action endpoints on the settings singleton: an operator with
    change_pkgsettings (Settings tab access) can trigger them.
    """

    perms_map = {
        "GET": ["%(app_label)s.view_%(model_name)s"],
        "OPTIONS": ["%(app_label)s.view_%(model_name)s"],
        "HEAD": ["%(app_label)s.view_%(model_name)s"],
        "POST": ["%(app_label)s.change_%(model_name)s"],
        "PUT": ["%(app_label)s.change_%(model_name)s"],
        "PATCH": ["%(app_label)s.change_%(model_name)s"],
        "DELETE": ["%(app_label)s.delete_%(model_name)s"],
    }


class PkgmgrRefreshIndexView(APIView):
    """Update all package sources on demand (Settings button).

    Refreshes the local package index used by Search & deploy. The other
    providers (apt, pacman, flatpak, ...) resolve their sources on the
    machines themselves during each scan.
    """

    permission_classes = [SettingsChangePermissions]
    queryset = PkgSettings.objects.all()

    def post(self, request):
        from .services import refresh_brew_index, refresh_package_index

        ok, message = refresh_package_index(force=True)
        # the Homebrew index is cached server-side (no keyword search API);
        # keep it fresh together with the winget index. brew is a beta
        # provider: a failure there must not fail the whole refresh, it is
        # reported alongside the winget result.
        _, brew_message = refresh_brew_index()
        message = f"{message}; {brew_message}"
        if not ok:
            return Response({"detail": message}, status=502)
        return Response(
            {
                "detail": message,
                "last_index_refresh": PkgSettings.load().last_index_refresh,
            }
        )


class PkgRepositoryViewSet(viewsets.ModelViewSet):
    """CRUD for custom repositories rolled out to clients."""

    permission_classes = [DefaultModelPermissions]
    serializer_class = PkgRepositorySerializer
    filter_backends = [SearchFilter, OrderingFilter]
    search_fields = ["name", "url", "notes"]
    ordering_fields = ["name", "manager", "updated_at"]
    queryset = PkgRepository.objects.all()


class RolloutPermissions(DefaultModelPermissions):
    """Model permissions mapping POST to the dedicated rollout perm.

    PkgRepository defines the "rollout_pkgrepository" permission; rolling
    out is not a repository-create action, so POST must not require
    add_pkgrepository (which the default mapping would demand).
    """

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
    """Roll out (register) custom repositories on target machines.

    Body: {"repo_ids": [...], "target_type": "machine|tag|multi_tag|all",
    "target_ids": [...], "override": false} - "all" ignores target_ids and
    resolves every machine in the inventory; each repository is then only
    delivered to machines of its own OS (per-repo OS grouping in
    build_repository_rollout). This is also the "re-register on all
    clients" action. override (default false) must be set explicitly to
    replace a repository configuration that a client already has; without
    it, clients that already have the repo are left untouched.
    """

    permission_classes = [RolloutPermissions]
    queryset = PkgRepository.objects.all()  # POST -> rollout_pkgrepository

    def post(self, request):
        repo_ids = request.data.get("repo_ids") or []
        if not isinstance(repo_ids, list) or not all(
            isinstance(t, int) and not isinstance(t, bool) for t in repo_ids
        ):
            # id__in below must never raise into a 500
            return Response({"repo_ids": ["must be a list of integers"]}, 400)
        target_type = request.data.get("target_type") or "machine"
        # explicit coercion: bool("false") is True, which would silently
        # re-register every client that already has the repository
        override_raw = request.data.get("override", False)
        override = override_raw is True or override_raw == "true" or override_raw == 1
        if target_type not in ("machine", "tag", "multi_tag", "all"):
            return Response(
                {"target_type": ["must be machine, tag, multi_tag or all"]}, 400
            )
        if target_type == "all":
            repo_ids = list(
                PkgRepository.objects.filter(enabled=True).values_list(
                    "id", flat=True
                )
            ) if not repo_ids else repo_ids
        repos = list(PkgRepository.objects.filter(id__in=repo_ids))
        if not repos:
            return Response({"repo_ids": ["no repository given"]}, 400)
        disabled = [r.name for r in repos if not r.enabled]
        if disabled:
            return Response(
                {"repo_ids": [f"disabled: {', '.join(disabled)}"]}, 400
            )

        if target_type == "all":
            asset_ids = list(
                InventoryBase.objects.values_list("id", flat=True)
            )
        else:
            target_ids = request.data.get("target_ids") or []
            if not target_ids:
                return Response({"target_ids": ["required"]}, 400)
            if not isinstance(target_ids, list) or not all(
                isinstance(t, int) and not isinstance(t, bool)
                for t in target_ids
            ):
                # int() below must never raise into a 500
                return Response(
                    {"target_ids": ["must be a list of integers"]}, 400
                )
            job = PkgJob(
                target_type=target_type, target_ids=[int(t) for t in target_ids]
            )
            asset_ids = resolve_target_assets(job)
        if not asset_ids:
            return Response({"target_ids": ["no machines resolve"]}, 400)

        try:
            packages, skipped = build_repository_rollout(
                repos, asset_ids, override=override
            )
        except ValueError as exc:
            return Response({"detail": str(exc)}, 400)
        except Exception:
            logger.exception("pkgmgr: repository rollout failed")
            return Response({"detail": "rollout failed; see server logs"}, 500)
        return Response(
            {
                "packages": [p.id for p in packages],
                "targets": len(asset_ids),
                "skipped": skipped,
            },
            201,
        )


class PkgmgrDashboardView(APIView):
    """Aggregated statistics for the dashboard pies and drill-down."""

    permission_classes = [DefaultModelPermissions]
    queryset = PkgMachineState.objects.all()

    def get(self, request):
        machines = PkgMachineState.objects.select_related("asset").all()

        # machines by pending-update bucket; "unavailable" (no package
        # manager) is NOT a bucket here - those machines are counted in
        # the by-manager chart instead (manager key "none")
        def bucket(pending):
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

        machines_stats = {
            "no_updates": 0,
            "lt_5": 0,
            "lt_10": 0,
            "lt_20": 0,
            "lt_50": 0,
            "gte_50": 0,
        }
        for m in machines:
            if m.pm_available:
                machines_stats[bucket(m.pending_upgrade_count)] += 1

        # provider tabs: every enabled provider is listed (tabs stay
        # visible even without data); managers_with_data marks the ones
        # that actually reported something
        winget_settings = PkgSettings.load()
        disabled = set(winget_settings.disabled_managers or [])
        present = set(
            PkgInstalled.objects.values_list("manager", flat=True).distinct()
        )
        present.update(machines.values_list("manager", flat=True).distinct())
        present.discard("")
        managers = [m for m in MANAGER_ORDER if m not in disabled]
        managers_with_data = [m for m in managers if m in present]
        by_manager = {}
        for m in machines:
            key = m.manager or ("unknown" if m.pm_available else "none")
            if key in disabled:
                continue
            by_manager[key] = by_manager.get(key, 0) + 1

        top = (
            PkgInstalled.objects.filter(is_upgradable=True)
            .values("package_identifier", "name")
            .annotate(count=Count("asset"))
            .order_by("-count")[:10]
        )

        # automation status for the dashboard card (plan §6)
        from .automation_task import TASK_NAME
        from .models import PkgJob

        winget_settings = PkgSettings.load()
        scheduler = None
        try:
            from automation.scheduler.models import Scheduler

            scheduler = Scheduler.objects.filter(name=TASK_NAME).first()
        except Exception:
            logger.debug("winget: scheduler row unavailable", exc_info=True)
        last_job = (
            PkgJob.objects.filter(automated=True).order_by("-created_at").first()
        )
        automation = {
            "enabled": bool(
                scheduler and scheduler.active and winget_settings.auto_upgrade_enabled
            ),
            "scope_type": winget_settings.auto_upgrade_scope_type,
            "scope_ids": winget_settings.auto_upgrade_scope_ids or [],
            "hour": scheduler.hour if scheduler else None,
            "recurrence": scheduler.recurrence if scheduler else None,
            "day_of_week": scheduler.day_of_week if scheduler else None,
            "day_of_month": scheduler.day_of_month if scheduler else None,
            "last_execution": scheduler.last_execution if scheduler else None,
            "last_job": None
            if not last_job
            else {
                "id": last_job.id,
                "status": last_job.status,
                "created_at": last_job.created_at,
                "targets": len(last_job.asset_ids or []),
                "summary": last_job.result_summary,
            },
        }

        return Response(
            {
                "machines": machines_stats,
                "top_packages": list(top),
                "by_manager": by_manager,
                "managers": managers,
                "managers_with_data": managers_with_data,
                "automation": automation,
                # every machine with its pending count; the frontend filters
                # this per clicked pie slice (bucket drill-down)
                "machines_detail": [
                    {
                        "asset": m.asset_id,
                        "asset_name": m.asset.name,
                        "manager": m.manager,
                        "pm_available": m.pm_available,
                        "pending_upgrade_count": m.pending_upgrade_count,
                        "last_scan": m.last_scan,
                    }
                    for m in sorted(
                        machines,
                        key=lambda m: -(m.pending_upgrade_count or 0),
                    )
                ],
            }
        )


def winget_index_path():
    """Location of the package search index (writable, media-based).

    Falls back to the legacy scripts/ location for installs provisioned
    before the media path existed.
    """
    media = Path(django_settings.MEDIA_ROOT) / "pkgmgr" / "winget-index.json"
    if media.exists():
        return media
    return _package_dir() / "scripts" / "winget-index.json"


@functools.lru_cache(maxsize=8)
def _load_index(path_str, mtime):
    """Load the search index; cached per file mtime (re-parses on refresh)."""
    try:
        return json.loads(Path(path_str).read_text(encoding="utf-8"))
    except ValueError:
        return None


class PkgmgrSearchView(APIView):
    """Search packages per provider.

    winget: the local source index (refreshed via Settings / management
    command) - winget itself can only search on clients.
    other providers: the ingested catalog (auto-populated from the fleet's
    scans), so everything the fleet has installed is searchable.
    """

    permission_classes = [DefaultModelPermissions]
    queryset = PkgPackage.objects.all()

    def get(self, request):
        query = (request.query_params.get("q") or "").strip().lower()
        manager = (request.query_params.get("manager") or "winget").strip().lower()

        if manager in ("", "winget"):
            index_path = winget_index_path()
            if not index_path.exists():
                return Response({"results": [], "index_available": False})
            index = _load_index(str(index_path), index_path.stat().st_mtime)
            if index is None:
                return Response({"results": [], "index_available": False})
            results = [
                entry
                for entry in index
                if query in entry.get("PackageIdentifier", "").lower()
                or query in entry.get("Name", "").lower()
                or query in entry.get("Publisher", "").lower()
            ][:50]
            return Response({"results": results, "index_available": True})

        if manager not in MANAGER_ORDER:
            return Response(
                {"manager": [f"must be one of {', '.join(MANAGER_ORDER)}"]}, 400
            )
        catalog = PkgPackage.objects.filter(manager=manager)
        if query:
            from django.db.models import Q

            catalog = catalog.filter(
                Q(package_id__icontains=query)
                | Q(name__icontains=query)
                | Q(publisher__icontains=query)
            )
        # same entry shape as the winget index so the frontend table works
        # for every provider unchanged
        results = [
            {
                "PackageIdentifier": p.package_id,
                "Name": p.name or p.package_id,
                "Version": "",
                "Publisher": p.publisher,
            }
            for p in catalog.order_by("package_id")[:50]
        ]
        # upstream distro/OS search: packages nobody has installed yet
        # (apt: Debian sources API, pacman: AUR RPC, flatpak: Flathub,
        # snap: Snap Store, dnf: Fedora Pagure, pkg: FreeBSD ports)
        upstream = upstream_search(manager, query)
        seen = {r["PackageIdentifier"] for r in results}
        for entry in upstream:
            if entry["PackageIdentifier"] in seen:
                continue
            results.append(entry)
            seen.add(entry["PackageIdentifier"])
        # brew: keyword search over the cached formulae.brew.sh index
        # (built by the "update all package sources" action)
        if manager == "brew":
            brew_path = brew_index_path()
            if brew_path.exists():
                brew_index = _load_index(
                    str(brew_path), brew_path.stat().st_mtime
                )
                for entry in brew_index or []:
                    if len(results) >= 60:
                        break
                    pid = entry.get("PackageIdentifier", "")
                    if not pid or pid in seen:
                        continue
                    if not (
                        query in pid.lower()
                        or query in entry.get("Name", "").lower()
                        or query in entry.get("Publisher", "").lower()
                    ):
                        continue
                    results.append(entry)
                    seen.add(pid)
        # custom repositories always match the search as well
        repos = PkgRepository.objects.filter(manager=manager, enabled=True)
        if query:
            repos = repos.filter(
                Q(name__icontains=query) | Q(url__icontains=query)
            )
        repo_results = [
            {
                "PackageIdentifier": r.name,
                "Name": r.name,
                "Version": r.manager,
                "Publisher": "pkgmgr-repository",
                "URL": r.url,
                "Repository": r.id,
            }
            for r in repos.order_by("name")[:10]
        ]
        return Response(
            {"results": (repo_results + results)[:60], "index_available": True}
        )


class PkgmgrIngestView(APIView):
    """Force ingestion of an asset's winget section (admin/debug helper)."""

    permission_classes = [DefaultModelPermissions]
    queryset = PkgJob.objects.all()

    def post(self, request):
        asset_id = request.data.get("asset")
        if not isinstance(asset_id, int) or isinstance(asset_id, bool):
            # filter(id=...) below must never raise into a 500
            return Response({"asset": ["must be an integer (asset id)"]}, 400)
        asset = InventoryBase.objects.filter(id=asset_id).first()
        if not asset:
            return Response({"asset": ["not found"]}, 404)
        state = ingest_asset(asset)
        return Response(PkgMachineStateSerializer(state).data)


class PkgmgrAutomationRunView(APIView):
    """Run the auto-upgrade task immediately (Schedule tab 'Run now')."""

    permission_classes = [DefaultModelPermissions]
    queryset = PkgJob.objects.all()  # POST -> add_pkgjob

    def post(self, request):
        from .automation_task import run_auto_upgrade

        try:
            result = run_auto_upgrade()
        except Exception:
            logger.exception("winget: manual automation run failed")
            return Response({"detail": "run failed; see server logs"}, 500)
        return Response(result)


class PkgmgrPruneView(APIView):
    permission_classes = [DefaultModelPermissions]
    queryset = PkgJob.objects.all()

    def post(self, request):
        deleted = prune_stale()
        return Response({"deleted": deleted})
