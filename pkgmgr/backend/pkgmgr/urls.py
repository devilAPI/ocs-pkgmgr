from django.urls import include, path
from rest_framework.routers import DefaultRouter

from .views import (
    PkgmgrAutomationRunView,
    PkgmgrDashboardView,
    PkgmgrIngestView,
    PkgmgrRepoRolloutView,
    PkgInstalledViewSet,
    PkgJobViewSet,
    PkgMachineStateViewSet,
    PkgPackageViewSet,
    PkgmgrPruneView,
    PkgmgrRefreshIndexView,
    PkgRepositoryViewSet,
    PkgmgrSearchView,
    PkgSettingsView,
)

router = DefaultRouter()
router.register(r"packages", PkgPackageViewSet, basename="pkgpackage")
router.register(r"machines", PkgMachineStateViewSet, basename="pkgmachine")
router.register(r"installed", PkgInstalledViewSet, basename="pkginstalled")
router.register(r"jobs", PkgJobViewSet, basename="pkgjob")
router.register(r"repositories", PkgRepositoryViewSet, basename="pkgrepository")

urlpatterns = [
    path("repositories/rollout/", PkgmgrRepoRolloutView.as_view(), name="winget-repo-rollout"),
    path("", include(router.urls)),
    path("settings/", PkgSettingsView.as_view(), name="winget-settings"),
    path("automation/run/", PkgmgrAutomationRunView.as_view(), name="winget-automation-run"),
    path("dashboard/", PkgmgrDashboardView.as_view(), name="winget-dashboard"),
    path("refresh_index/", PkgmgrRefreshIndexView.as_view(), name="winget-refresh-index"),
    path("search/", PkgmgrSearchView.as_view(), name="winget-search"),
    path("ingest/", PkgmgrIngestView.as_view(), name="winget-ingest"),
    path("prune/", PkgmgrPruneView.as_view(), name="winget-prune"),
]
