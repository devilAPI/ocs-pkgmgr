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
from filemanager.models import FileManager
from rest_framework import viewsets
from rest_framework.decorators import action
from rest_framework.filters import OrderingFilter, SearchFilter
from rest_framework.response import Response
from rest_framework.views import APIView

from permission.permissions import DefaultModelPermissions

from .ingestion import ingest_asset, prune_stale
from .models import (
    WingetInstalled,
    WingetJob,
    WingetMachineState,
    WingetPackage,
    WingetSettings,
)
from .serializers import (
    DeploymentResultSerializer,
    WingetInstalledSerializer,
    WingetJobSerializer,
    WingetMachineStateSerializer,
    WingetPackageSerializer,
    WingetSettingsSerializer,
)
from .services import (
    build_deployment_package,
    create_job,
    refresh_job_status,
    resolve_target_assets,
)

logger = logging.getLogger("extensions.winget")

RUNNER_FILE = "Invoke-WingetAction.ps1"
COLLECTOR_FILE = "Invoke-WingetInventory.ps1"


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
        logger.info("winget: collected %d orphaned %s file entries", deleted, file_name)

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


def _fail_job(job, message, status_code=400):
    """Mark a job failed and build the error response (never leaves it pending)."""
    job.status = "failed"
    job.result_summary = {"error": str(message)[:2000]}
    job.save(update_fields=["status", "result_summary", "updated_at"])
    logger.error("winget job %s failed: %s", job.id, message)
    return Response({"detail": str(message)}, status_code)


def _build_and_assign(job, request):
    """Create the deployment package for a job; on failure mark it failed.

    Returns a Response on error, or None on success (job saved by the service).
    """
    if not job.asset_ids:
        return _fail_job(job, "no machines resolve for this target")
    try:
        file_entry = _store_script(RUNNER_FILE)
        build_deployment_package(job, file_entry, RUNNER_FILE)
    except ValueError as exc:
        # unsafe tokens / command over-long: operator-fixable input
        return _fail_job(job, exc, 400)
    except Exception:
        logger.exception("winget job %s: package creation failed", job.id)
        return _fail_job(job, "package creation failed; see server logs", 500)
    return None


class WingetPackageViewSet(viewsets.ModelViewSet):
    permission_classes = [DefaultModelPermissions]
    serializer_class = WingetPackageSerializer
    filter_backends = [SearchFilter, OrderingFilter]
    search_fields = ["package_id", "name", "publisher"]
    ordering_fields = ["package_id", "name", "updated_at"]
    queryset = WingetPackage.objects.all()


class WingetMachineStateViewSet(viewsets.ReadOnlyModelViewSet):
    permission_classes = [DefaultModelPermissions]
    serializer_class = WingetMachineStateSerializer
    filter_backends = [SearchFilter, OrderingFilter]
    search_fields = ["asset__name"]
    ordering_fields = ["last_scan", "pending_upgrade_count"]
    queryset = WingetMachineState.objects.select_related("asset").all()

    def get_queryset(self):
        queryset = super().get_queryset()
        asset = self.request.query_params.get("asset")
        if asset:
            queryset = queryset.filter(asset_id=asset)
        return queryset


class WingetInstalledViewSet(viewsets.ReadOnlyModelViewSet):
    permission_classes = [DefaultModelPermissions]
    serializer_class = WingetInstalledSerializer
    filter_backends = [SearchFilter, OrderingFilter]
    search_fields = ["package_identifier", "name", "asset__name"]
    ordering_fields = ["package_identifier", "name", "last_seen", "installed_version"]
    queryset = (
        WingetInstalled.objects.select_related("asset", "package").all()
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
        return queryset


class WingetJobViewSet(viewsets.ModelViewSet):
    permission_classes = [DefaultModelPermissions]
    serializer_class = WingetJobSerializer
    filter_backends = [SearchFilter, OrderingFilter]
    search_fields = ["package_id", "created_by__username"]
    ordering_fields = ["created_at", "updated_at", "status"]
    queryset = WingetJob.objects.select_related(
        "deployment_package", "created_by"
    ).all()

    def create(self, request, *args, **kwargs):
        """Create a job, snapshot its targets and build+assign the package."""
        type_ = request.data.get("type")
        if type_ not in ("upgrade_all", "install", "upgrade"):
            return Response({"type": ["must be upgrade_all, install or upgrade"]}, 400)
        target_type = request.data.get("target_type")
        if target_type not in ("machine", "tag", "multi_tag"):
            return Response(
                {"target_type": ["must be machine, tag or multi_tag"]}, 400
            )
        target_ids = request.data.get("target_ids") or []
        if not target_ids:
            return Response({"target_ids": ["required"]}, 400)
        package_id = request.data.get("package_id") or ""
        if type_ in ("install", "upgrade") and not package_id:
            return Response({"package_id": ["required for install/upgrade"]}, 400)

        job = create_job(
            type_,
            package_id,
            target_type,
            target_ids,
            user=request.user if request.user.is_authenticated else None,
        )
        error = _build_and_assign(job, request)
        if error:
            return error
        return Response(WingetJobSerializer(job).data, 201)

    @action(detail=True, methods=["post"])
    def refresh(self, request, pk=None):
        """Re-aggregate deployment results into the job status."""
        job = self.get_object()
        status = refresh_job_status(job)
        return Response(WingetJobSerializer(job).data)

    @action(detail=True, methods=["get"])
    def results(self, request, pk=None):
        """Deployment Results of the package generated for this job."""
        job = self.get_object()
        if not job.deployment_package_id:
            return Response([])
        results = job.deployment_package.result.select_related("asset").all()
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
        job = WingetJob.objects.create(
            type=old.type,
            package_id=old.package_id,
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
        return Response(WingetJobSerializer(job).data, 201)


class WingetSettingsView(APIView):
    # DefaultModelPermissions maps GET->view / PUT->change on winget.wingetsettings
    permission_classes = [DefaultModelPermissions]
    queryset = WingetSettings.objects.all()

    def get(self, request):
        return Response(WingetSettingsSerializer(WingetSettings.load()).data)

    def put(self, request):
        settings = WingetSettings.load()
        serializer = WingetSettingsSerializer(settings, data=request.data)
        serializer.is_valid(raise_exception=True)
        serializer.save()
        # keep the automation Scheduler row in sync with the toggle
        from .automation_task import sync_scheduler_row

        sync_scheduler_row(settings)
        return Response(serializer.data)


class WingetDashboardView(APIView):
    """Aggregated statistics for the dashboard pies and drill-down."""

    permission_classes = [DefaultModelPermissions]
    queryset = WingetMachineState.objects.all()

    def get(self, request):
        machines = WingetMachineState.objects.all()
        missing = [m for m in machines if m.winget_available and m.pending_upgrade_count > 0]
        up_to_date = [m for m in machines if m.winget_available and m.pending_upgrade_count == 0]
        unavailable = [m for m in machines if not m.winget_available]

        top = (
            WingetInstalled.objects.filter(is_upgradable=True)
            .values("package_identifier", "name")
            .annotate(count=Count("asset"))
            .order_by("-count")[:10]
        )

        # automation status for the dashboard card (plan §6)
        from .automation_task import TASK_NAME
        from .models import WingetJob

        winget_settings = WingetSettings.load()
        scheduler = None
        try:
            from automation.scheduler.models import Scheduler

            scheduler = Scheduler.objects.filter(name=TASK_NAME).first()
        except Exception:
            logger.debug("winget: scheduler row unavailable", exc_info=True)
        last_job = (
            WingetJob.objects.filter(automated=True).order_by("-created_at").first()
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
                "machines": {
                    "missing_updates": len(missing),
                    "up_to_date": len(up_to_date),
                    "unavailable": len(unavailable),
                },
                "top_packages": list(top),
                "automation": automation,
                "missing_detail": [
                    {
                        "asset": m.asset_id,
                        "asset_name": m.asset.name,
                        "pending_upgrade_count": m.pending_upgrade_count,
                        "last_scan": m.last_scan,
                    }
                    for m in sorted(
                        missing, key=lambda m: -m.pending_upgrade_count
                    )
                ],
            }
        )


def winget_index_path():
    """Location of the package search index (writable, media-based).

    Falls back to the legacy scripts/ location for installs provisioned
    before the media path existed.
    """
    media = Path(django_settings.MEDIA_ROOT) / "winget" / "winget-index.json"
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


class WingetSearchView(APIView):
    """Search the local winget source index (refreshed by management command)."""

    permission_classes = [DefaultModelPermissions]
    queryset = WingetPackage.objects.all()

    def get(self, request):
        query = (request.query_params.get("q") or "").strip().lower()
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


class WingetIngestView(APIView):
    """Force ingestion of an asset's winget section (admin/debug helper)."""

    permission_classes = [DefaultModelPermissions]
    queryset = WingetJob.objects.all()

    def post(self, request):
        asset_id = request.data.get("asset")
        asset = InventoryBase.objects.filter(id=asset_id).first()
        if not asset:
            return Response({"asset": ["not found"]}, 404)
        state = ingest_asset(asset)
        return Response(WingetMachineStateSerializer(state).data)


class WingetAutomationRunView(APIView):
    """Run the auto-upgrade task immediately (Schedule tab 'Run now')."""

    permission_classes = [DefaultModelPermissions]
    queryset = WingetJob.objects.all()  # POST -> add_wingetjob

    def post(self, request):
        from .automation_task import run_auto_upgrade

        try:
            result = run_auto_upgrade()
        except Exception:
            logger.exception("winget: manual automation run failed")
            return Response({"detail": "run failed; see server logs"}, 500)
        return Response(result)


class WingetPruneView(APIView):
    permission_classes = [DefaultModelPermissions]
    queryset = WingetJob.objects.all()

    def post(self, request):
        deleted = prune_stale()
        return Response({"deleted": deleted})
