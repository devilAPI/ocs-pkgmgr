from django.urls import include, path
from rest_framework.routers import DefaultRouter

from .views import (
    WingetAutomationRunView,
    WingetDashboardView,
    WingetIngestView,
    WingetInstalledViewSet,
    WingetJobViewSet,
    WingetMachineStateViewSet,
    WingetPackageViewSet,
    WingetPruneView,
    WingetSearchView,
    WingetSettingsView,
)

router = DefaultRouter()
router.register(r"packages", WingetPackageViewSet, basename="wingetpackage")
router.register(r"machines", WingetMachineStateViewSet, basename="wingetmachine")
router.register(r"installed", WingetInstalledViewSet, basename="wingetinstalled")
router.register(r"jobs", WingetJobViewSet, basename="wingetjob")

urlpatterns = [
    path("", include(router.urls)),
    path("settings/", WingetSettingsView.as_view(), name="winget-settings"),
    path("automation/run/", WingetAutomationRunView.as_view(), name="winget-automation-run"),
    path("dashboard/", WingetDashboardView.as_view(), name="winget-dashboard"),
    path("search/", WingetSearchView.as_view(), name="winget-search"),
    path("ingest/", WingetIngestView.as_view(), name="winget-ingest"),
    path("prune/", WingetPruneView.as_view(), name="winget-prune"),
]
