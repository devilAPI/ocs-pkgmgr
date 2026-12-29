"""Tests for the lightweight package scan (no full inventory).

The scan endpoint is the only authenticated-by-shared-token write path in the
extension, so these tests pin its refuses (disabled, bad token, unknown machine,
oversized payload) as well as the ingest and the scheduler assignment.
"""

import pytest
from django.utils import timezone
from rest_framework.test import APIRequestFactory

from extensions.pkgmgr.models import PkgInstalled, PkgMachineState, PkgSettings
from extensions.pkgmgr.quickscan import (
    SCAN_PACKAGES,
    assign_scan,
    ensure_scan_packages,
    ensure_token,
    run_quick_scan,
    stale_asset_ids,
)

TOKEN = "a" * 48


@pytest.fixture(autouse=True)
def _clear_cache():
    """The scan endpoint rate-limits per asset through the Django cache."""

    from django.core.cache import cache

    cache.clear()
    yield
    cache.clear()


@pytest.fixture
def assets(db, django_db_setup):
    from asset.inventory_base.models import InventoryBase

    windows = InventoryBase.objects.create(
        name="SCAN-WIN",
        uuid="uuid-scan-win",
        osname="Microsoft Windows 11 Pro",
        serial="SCAN-SERIAL-WIN",
        agent="3.1.0",
    )
    linux = InventoryBase.objects.create(
        name="SCAN-LIN",
        uuid="uuid-scan-lin",
        osname="Debian GNU/Linux",
        serial="SCAN-SERIAL-LIN",
        agent="3.1.0",
    )
    placeholder = InventoryBase.objects.create(
        name="SCAN-PLACEHOLDER", uuid="uuid-scan-ph", osname="Microsoft Windows 11 Pro"
    )
    return {"windows": windows, "linux": linux, "placeholder": placeholder}


@pytest.fixture
def scan_settings(db):
    settings = PkgSettings.load()
    settings.quick_scan_enabled = True
    settings.quick_scan_token = TOKEN
    settings.quick_scan_max_age_hours = 1
    settings.save()
    return settings


def _rows(manager="apt"):
    return [
        {
            "id": "curl",
            "name": "curl",
            "version": "8.5.0",
            "available_version": "8.6.0",
            "is_upgradable": True,
            "source": "repo",
            "manager": manager,
            "scope": "machine",
            "pm_available": True,
            "pm_version": "2.7.14",
            "error": "",
        },
        {
            "id": "vim",
            "name": "vim",
            "version": "9.0",
            "available_version": "",
            "is_upgradable": False,
            "source": "repo",
            "manager": manager,
            "scope": "machine",
            "pm_available": True,
            "pm_version": "2.7.14",
            "error": "",
        },
    ]


def _post(payload, token=TOKEN):
    """Call the scan view directly: extension URLs are not in ROOT_URLCONF
    under test, the same pattern the rest of this suite uses."""

    from extensions.pkgmgr.views import PkgmgrScanView

    factory = APIRequestFactory()
    request = factory.post(
        "/pkgmgr/scan/",
        data=payload,
        format="json",
        HTTP_X_PKGMGR_SCAN_TOKEN=token,
    )
    return PkgmgrScanView.as_view()(request)


def test_endpoint_refuses_when_disabled(db, assets):
    settings = PkgSettings.load()
    settings.quick_scan_enabled = False
    settings.quick_scan_token = TOKEN
    settings.save()
    response = _post({"name": "SCAN-LIN", "rows": _rows()})
    assert response.status_code == 403
    assert PkgInstalled.objects.count() == 0


def test_endpoint_refuses_bad_token(scan_settings, assets):
    response = _post({"name": "SCAN-LIN", "rows": _rows()}, token="b" * 48)
    assert response.status_code == 403
    response = _post({"name": "SCAN-LIN", "rows": _rows()}, token="")
    assert response.status_code == 403
    assert PkgInstalled.objects.count() == 0


def test_endpoint_ingests_rows_by_serial(scan_settings, assets):
    response = _post(
        {"name": "whatever", "serial": "SCAN-SERIAL-LIN", "rows": _rows()}
    )
    assert response.status_code == 200, response.data
    body = response.data
    assert body["status"] == "ok"
    assert body["asset"] == assets["linux"].pk
    assert body["rows"] == 2
    assert body["managers"] == ["apt"]
    assert body["pending_upgrades"] == 1

    state = PkgMachineState.objects.get(asset=assets["linux"], manager="apt")
    assert state.pm_available is True
    assert state.pending_upgrade_count == 1
    assert state.last_scan is not None
    assert PkgInstalled.objects.filter(
        asset=assets["linux"], manager="apt"
    ).count() == 2
    installed = PkgInstalled.objects.get(
        asset=assets["linux"], package_identifier="curl"
    )
    assert installed.installed_version == "8.5.0"
    assert installed.available_version == "8.6.0"
    assert installed.is_upgradable is True


def test_endpoint_unknown_machine(scan_settings, assets):
    response = _post({"name": "NOT-A-MACHINE", "serial": "nope", "rows": _rows()})
    assert response.status_code == 404


def test_endpoint_rejects_oversized_and_malformed(scan_settings, assets):
    too_many = [{"id": f"p{i}", "manager": "apt"} for i in range(5001)]
    assert _post({"name": "SCAN-LIN", "rows": too_many}).status_code == 413
    assert _post({"name": "SCAN-LIN", "rows": ["not-a-dict"]}).status_code == 400
    assert _post({"name": "SCAN-LIN", "rows": "nope"}).status_code == 400
    assert _post({"rows": _rows()}).status_code == 400


def test_empty_scan_is_not_evidence(scan_settings, assets):
    response = _post({"name": "SCAN-LIN", "rows": []})
    assert response.status_code == 200
    assert response.data["rows"] == 0
    assert PkgMachineState.objects.count() == 0


def test_scan_rate_limit(scan_settings, assets):
    first = _post({"name": "SCAN-LIN", "rows": _rows()})
    assert first.status_code == 200
    second = _post({"name": "SCAN-LIN", "rows": _rows()})
    assert second.status_code == 429


def test_token_is_generated_once(db):
    settings = PkgSettings.load()
    settings.quick_scan_token = ""
    settings.save()
    first = ensure_token(settings)
    assert len(first) == 48
    assert ensure_token(PkgSettings.load()) == first


def test_stale_assets_honour_a_fractional_age(scan_settings, assets):
    """0.5 hours means "older than 30 minutes", not "older than one hour".

    The age is a comparison threshold, so the hourly schedule granularity
    must not round it up.
    """

    scan_settings.quick_scan_max_age_hours = 0.5
    scan_settings.save(update_fields=["quick_scan_max_age_hours"])
    state = PkgMachineState.objects.create(
        asset=assets["linux"],
        manager="apt",
        pm_available=True,
        last_scan=timezone.now() - timezone.timedelta(minutes=10),
    )
    # 10 minutes old: fresh for a 30 minute threshold
    assert state.asset_id not in stale_asset_ids(scan_settings)

    state.last_scan = timezone.now() - timezone.timedelta(minutes=45)
    state.save(update_fields=["last_scan"])
    # 45 minutes old: stale for the same threshold (the old int() cast made
    # this a 1 hour cutoff, so this machine was skipped)
    assert state.asset_id in stale_asset_ids(scan_settings)


def test_stale_assets_ignore_placeholders_and_fresh_scans(scan_settings, assets):
    assert set(stale_asset_ids(scan_settings)) == {
        assets["windows"].pk,
        assets["linux"].pk,
    }
    # a fresh scan removes the machine from the target list
    state = PkgMachineState.objects.create(
        asset=assets["linux"],
        manager="apt",
        pm_available=True,
        last_scan=timezone.now(),
    )
    assert stale_asset_ids(scan_settings) == [assets["windows"].pk]
    # an old scan is stale again
    state.last_scan = timezone.now() - timezone.timedelta(hours=48)
    state.save(update_fields=["last_scan"])
    assert set(stale_asset_ids(scan_settings)) == {
        assets["windows"].pk,
        assets["linux"].pk,
    }


def test_assign_scan_builds_packages_and_pending_results(scan_settings, assets):
    from deployment.result.models import Result

    summary = assign_scan(scan_settings)
    assert summary["assigned"] == 2
    packages = {
        package.name: package for package in ensure_scan_packages(scan_settings).values()
    }
    assert set(packages) == {spec["name"] for spec in SCAN_PACKAGES.values()}
    from deployment.action.models import DeploymentAction

    for package in packages.values():
        assert package.name.startswith("PkgMgr ")
        actions = list(
            DeploymentAction.objects.filter(package=package).order_by("priority")
        )
        # the agent's STORE action cannot create its destination, so the
        # package provisions the directory first, then every script the scan
        # needs (the wrapper plus its collectors), then runs the wrapper
        assert actions[0].action_type == "EXEC"
        assert actions[0].file is None
        assert "pkgmgr" in actions[0].command.lower()
        stores = actions[1:-1]
        assert stores
        assert all(action.action_type == "STORE" for action in stores)
        assert all(action.file is not None for action in stores)
        assert all(action.command for action in stores)
        execute = actions[-1]
        assert execute.action_type == "EXEC"
        assert len(execute.command) <= 200
        assert TOKEN in execute.command
        # the wrapper is staged after the collectors it calls
        stored = [action.original_file_name for action in stores]
        assert stored[-1].startswith("pkgmgr-scan.")
        assert len(stored) == len(set(stored))
    pending = Result.objects.filter(package__name__startswith="PkgMgr quick scan")
    assert pending.count() == 2
    assert set(pending.values_list("status", flat=True)) == {1}
    # a finished Result is re-armed on the next run, never duplicated
    pending.update(status=0, comment="done")
    assign_scan(scan_settings)
    assert Result.objects.filter(package__name__startswith="PkgMgr quick scan").count() == 2
    assert set(
        Result.objects.filter(
            package__name__startswith="PkgMgr quick scan"
        ).values_list("status", flat=True)
    ) == {1}


def test_run_quick_scan_respects_the_switch(scan_settings, assets):
    assert run_quick_scan(scan_settings)["assigned"] == 2
    scan_settings.quick_scan_enabled = False
    scan_settings.save()
    assert run_quick_scan(PkgSettings.load())["assigned"] == 0


def test_scan_run_endpoint_requires_settings_permission(db, assets, scan_settings):
    from extensions.pkgmgr.views import PkgmgrScanRunView

    factory = APIRequestFactory()
    request = factory.post("/pkgmgr/scan/run/", data={}, format="json")
    response = PkgmgrScanRunView.as_view()(request)
    assert response.status_code in (401, 403)
