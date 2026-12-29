from django.urls import include, path
from rest_framework.routers import DefaultRouter

from .views import (
    PkgInstalledExportView,
    PkgInstalledViewSet,
    PkgJobViewSet,
    PkgMachineStateViewSet,
    PkgMachinesExportView,
    PkgPackageViewSet,
    PkgRepositoryViewSet,
    PkgSettingsView,
    PkgmgrAutomationRunView,
    PkgmgrAutomationView,
    PkgmgrDashboardMachinesView,
    PkgmgrDashboardView,
    PkgmgrIngestView,
    PkgmgrPruneView,
    PkgmgrProvidersView,
    PkgmgrRefreshIndexView,
    PkgmgrRepoIndexRefreshView,
    PkgmgrRepoRolloutView,
    PkgmgrScanRunView,
    PkgmgrScanView,
    PkgmgrSearchView,
    PkgmgrTagsView,
)

router = DefaultRouter()
router.register(r"packages", PkgPackageViewSet, basename="pkgpackage")
router.register(r"machines", PkgMachineStateViewSet, basename="pkgmachine")
router.register(r"installed", PkgInstalledViewSet, basename="pkginstalled")
router.register(r"jobs", PkgJobViewSet, basename="pkgjob")
router.register(r"repositories", PkgRepositoryViewSet, basename="pkgrepository")

# Custom paths precede the router include so detail routes cannot swallow
# dashboard/automation/action endpoints.
urlpatterns = [
    # streaming CSV exports: the router detail route (machines/<pk> and
    # installed/<pk>) would swallow machines/export/ and installed/export/,
    # so both explicit paths must precede the include below.
    path(
        "machines/export/",
        PkgMachinesExportView.as_view(),
        name="pkgmgr-machines-export",
    ),
    path(
        "installed/export/",
        PkgInstalledExportView.as_view(),
        name="pkgmgr-installed-export",
    ),
    path("repositories/rollout/", PkgmgrRepoRolloutView.as_view(), name="pkgmgr-repo-rollout"),
    # rebuild the searchable indexes of custom repositories (Search & deploy)
    path(
        "repositories/refresh/",
        PkgmgrRepoIndexRefreshView.as_view(),
        name="pkgmgr-repo-index-refresh",
    ),
    path("settings/", PkgSettingsView.as_view(), name="pkgmgr-settings"),
    path("automation/run/", PkgmgrAutomationRunView.as_view(), name="pkgmgr-automation-run"),
    path("automation/", PkgmgrAutomationView.as_view(), name="pkgmgr-automation"),
    path("dashboard/machines/", PkgmgrDashboardMachinesView.as_view(), name="pkgmgr-dashboard-machines"),
    path("dashboard/", PkgmgrDashboardView.as_view(), name="pkgmgr-dashboard"),
    path("providers/", PkgmgrProvidersView.as_view(), name="pkgmgr-providers"),
    # administrative-data tag values (not asset groups), for the target picker
    path("tags/", PkgmgrTagsView.as_view(), name="pkgmgr-tags"),
    path("refresh_index/", PkgmgrRefreshIndexView.as_view(), name="pkgmgr-refresh-index"),
    path("search/", PkgmgrSearchView.as_view(), name="pkgmgr-search"),
    path("scan/run/", PkgmgrScanRunView.as_view(), name="pkgmgr-scan-run"),
    path("scan/", PkgmgrScanView.as_view(), name="pkgmgr-scan"),
    path("ingest/", PkgmgrIngestView.as_view(), name="pkgmgr-ingest"),
    path("prune/", PkgmgrPruneView.as_view(), name="pkgmgr-prune"),
    path("", include(router.urls)),
]
