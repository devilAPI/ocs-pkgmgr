from django.urls import include, path
from rest_framework.routers import DefaultRouter

from .views import (
    PkgInstalledViewSet,
    PkgJobViewSet,
    PkgMachineStateViewSet,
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
    path("repositories/rollout/", PkgmgrRepoRolloutView.as_view(), name="winget-repo-rollout"),
    # rebuild the searchable indexes of custom repositories (Search & deploy)
    path(
        "repositories/refresh/",
        PkgmgrRepoIndexRefreshView.as_view(),
        name="pkgmgr-repo-index-refresh",
    ),
    path("settings/", PkgSettingsView.as_view(), name="winget-settings"),
    path("automation/run/", PkgmgrAutomationRunView.as_view(), name="winget-automation-run"),
    path("automation/", PkgmgrAutomationView.as_view(), name="pkgmgr-automation"),
    path("dashboard/machines/", PkgmgrDashboardMachinesView.as_view(), name="pkgmgr-dashboard-machines"),
    path("dashboard/", PkgmgrDashboardView.as_view(), name="winget-dashboard"),
    path("providers/", PkgmgrProvidersView.as_view(), name="pkgmgr-providers"),
    path("refresh_index/", PkgmgrRefreshIndexView.as_view(), name="winget-refresh-index"),
    path("search/", PkgmgrSearchView.as_view(), name="winget-search"),
    path("scan/run/", PkgmgrScanRunView.as_view(), name="pkgmgr-scan-run"),
    path("scan/", PkgmgrScanView.as_view(), name="pkgmgr-scan"),
    path("ingest/", PkgmgrIngestView.as_view(), name="winget-ingest"),
    path("prune/", PkgmgrPruneView.as_view(), name="winget-prune"),
    path("", include(router.urls)),
]
