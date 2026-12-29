"""Focused regressions for the latest main-review and integration contracts."""

from datetime import timedelta
import json
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

import pytest
from django.contrib.auth.models import User
from django.db import connection
from django.test import override_settings
from django.test.utils import CaptureQueriesContext
from django.utils import timezone
from rest_framework.test import APIRequestFactory

from asset.inventory_base.models import InventoryBase
from deployment.package.models import Package
from deployment.result.models import Result
from extensions.pkgmgr import ingestion, services, views
from extensions.pkgmgr.models import (
    PkgInstalled,
    PkgJob,
    PkgMachineState,
    PkgPackage,
    PkgRepository,
    PkgSettings,
)
from extensions.pkgmgr.serializers import DeploymentResultSerializer, PkgSettingsSerializer


@pytest.fixture
def api_rf():
    return APIRequestFactory()


@pytest.fixture
def user(db):
    return User.objects.create_user("main-review-user")


@pytest.fixture
def assets(db):
    return [
        InventoryBase.objects.create(
            name=f"review-{index}",
            uuid=f"review-{index}",
            osname="Debian GNU/Linux",
        )
        for index in range(3)
    ]


def _request(api_rf, path, user, payload=None):
    request = api_rf.post(path, payload or {}, format="json")
    request.user = user
    # These tests call the action methods directly, as the older suite does.
    # DRF normally supplies this attribute while initializing its Request.
    request.data = payload or {}
    return request


def _result_job(target_assets, outcomes, package_id="pkg"):
    """Create one original job/package and explicit core Results by asset."""

    asset_ids = [asset.id for asset in target_assets]
    job = PkgJob.objects.create(
        type="install" if package_id else "upgrade_all",
        package_id=package_id,
        manager="apt",
        target_type="machine",
        target_ids=asset_ids,
        asset_ids=asset_ids,
        status="assigned",
    )
    package = Package.objects.create(
        name=f"Original job {job.id}",
        description=f"Original pkgmgr job {job.id}; package_id={package_id or '*'}",
        target_os="LIN",
    )
    job.deployment_packages.add(package)
    results = {}
    for asset in target_assets:
        status, comment = outcomes[asset.id]
        results[asset.id] = Result.objects.create(
            package=package,
            asset=asset,
            name=f"Result job {job.id} asset {asset.id}",
            status=status,
            comment=comment,
        )
    return job, package, results


def _row_counts():
    return (
        PkgJob.objects.count(),
        Package.objects.count(),
        Result.objects.count(),
    )


def _make_assets(count, prefix):
    return list(
        InventoryBase.objects.bulk_create(
            [
                InventoryBase(
                    name=f"{prefix}-{index}",
                    uuid=f"{prefix}-{index}",
                    osname="Debian GNU/Linux",
                )
                for index in range(count)
            ]
        )
    )


def test_shared_validation_fixture_matches_backend_contract():
    from extensions.pkgmgr.validation import is_safe_process_name, is_safe_token

    fixture = json.loads(
        (Path(__file__).parent / "fixtures" / "validation-contract.json").read_text()
    )
    for value in fixture["package_valid"]:
        assert is_safe_token(value), value
    for value in fixture["package_invalid"]:
        assert not is_safe_token(value), value
    for value in fixture["process_valid"]:
        assert is_safe_process_name(value), value
    for value in fixture["process_invalid"]:
        assert not is_safe_process_name(value), value
    maximum = fixture["max_length"]
    assert is_safe_token("a" * maximum)
    assert not is_safe_token("a" * (maximum + 1))
    assert is_safe_process_name("a" * maximum)
    assert not is_safe_process_name("a" * (maximum + 1))


def test_reboot_only_result_is_classified_and_never_retried(assets):
    job, _, results = _result_job(
        assets[:1], {assets[0].id: (3, "REBOOT-REQUIRED: kernel update")}
    )
    assert services.refresh_job_status(job) == "partial"
    job.refresh_from_db()
    assert job.result_summary["outcome"] == "reboot_required"
    assert job.result_summary["reboot_required"] == 1
    assert job.result_summary["errors"] == 0
    assert job.result_summary["pending"] == 0
    assert job.result_summary["success"] == 0
    serialized = DeploymentResultSerializer(results[assets[0].id]).data
    assert serialized["reboot_required"] is True
    assert serialized["outcome"] == "reboot_required"
    assert serialized["status"] == 3  # no invented core status 4
    assert {choice[0] for choice in Result.STATUS_CHOICES} == {0, 1, 2, 3}
    with pytest.raises(ValueError, match="reboot-required"):
        services.failed_asset_ids_for_retry(job)


def test_reboot_plus_error_retries_only_the_ordinary_error(assets):
    job, _, _ = _result_job(
        assets[:2],
        {
            assets[0].id: (3, "REBOOT-REQUIRED: reboot to finish"),
            assets[1].id: (3, "FAILURE exit=1: ordinary error"),
        },
    )
    assert services.refresh_job_status(job) == "partial"
    job.refresh_from_db()
    assert job.result_summary["outcome"] == "partial"
    assert job.result_summary["reboot_required"] == 1
    assert job.result_summary["errors"] == 1
    assert services.failed_asset_ids_for_retry(job) == [assets[1].id]


def test_reboot_plus_pending_still_blocks_all_retry(assets):
    job, _, _ = _result_job(
        assets[:2],
        {
            assets[0].id: (3, "REBOOT-REQUIRED: reboot to finish"),
            assets[1].id: (2, "notified"),
        },
    )
    assert services.refresh_job_status(job) == "assigned"
    job.refresh_from_db()
    assert job.result_summary["outcome"] == "pending"
    assert job.result_summary["reboot_required"] == 1
    assert job.result_summary["pending"] == 1
    with pytest.raises(services.PendingResultsError):
        services.failed_asset_ids_for_retry(job)


@pytest.mark.parametrize(
    "comment",
    [
        " REBOOT-REQUIRED: leading space",
        "reboot-required: wrong case",
        "FAILURE: REBOOT-REQUIRED: later marker",
        "REBOOT-REQUIRED : wrong prefix",
        "REBOOT-REQUIRED",
        "x" * 100 + "REBOOT-REQUIRED: beyond prefix window",
    ],
)
def test_reboot_marker_is_exact_and_bounded(comment):
    result = Result(status=3, comment=comment)
    assert not services.is_reboot_required_result(result)
    assert services.result_outcome(result) == "error"


def test_apt_search_uses_binary_results_and_rejects_source_only_names(monkeypatch):
    captured = {}
    html = """
    <html><body>
      <div id="psearchres">
        <p>Source package <a href="/src:linux">linux</a> is not a binary.</p>
        <h3>Package linux-base</h3>
        <ul><li><a class="resultlink" href="/stable/linux-base">stable</a></li></ul>
        <h3>Package linux-image-amd64</h3>
        <ul><li><a class="resultlink" href="/stable/linux-image-amd64">stable</a></li></ul>
      </div>
      <h3>Package outside-results</h3>
    </body></html>
    """

    def fake_get_text(url, headers=None, max_bytes=None):
        captured.update(url=url, max_bytes=max_bytes)
        return html

    def unexpected_json(*args, **kwargs):
        raise AssertionError("APT must not use the source JSON API")

    monkeypatch.setattr(services, "_http_get_text", fake_get_text)
    monkeypatch.setattr(services, "_http_get_json", unexpected_json)
    results = services.upstream_search("apt", "linux")
    assert [row["PackageIdentifier"] for row in results] == [
        "linux-base",
        "linux-image-amd64",
    ]
    assert "linux" not in {row["PackageIdentifier"] for row in results}
    assert "outside-results" not in {row["PackageIdentifier"] for row in results}
    parsed = urlsplit(captured["url"])
    assert parsed.netloc == "packages.debian.org"
    assert parse_qs(parsed.query) == {
        "keywords": ["linux"],
        "searchon": ["names"],
        "suite": ["stable"],
        "section": ["all"],
    }
    assert captured["max_bytes"] == services.APT_SEARCH_MAX_HTML_BYTES


def test_apt_binary_html_result_count_is_bounded(monkeypatch):
    headings = "".join(
        f"<h3>Package package-{index:03d}</h3>" for index in range(60)
    )
    monkeypatch.setattr(
        services,
        "_http_get_text",
        lambda url, headers=None, max_bytes=None: (
            f'<div id="psearchres">{headings}</div>'
        ),
    )
    results = services.upstream_search("apt", "package")
    assert len(results) == services.UPSTREAM_SEARCH_RESULT_LIMIT == 50


def test_prune_uses_correlated_error_antijoin_and_preserves_pairs_and_scope(assets):
    package = PkgPackage.objects.create(manager="apt", package_id="pkg")
    rows = []
    for asset in assets:
        for manager in ("apt", "flatpak"):
            rows.append(
                PkgInstalled.objects.create(
                    asset=asset,
                    package=package,
                    manager=manager,
                    package_identifier=f"{manager}-pkg",
                    name=f"{manager}-pkg",
                )
            )
    old = timezone.now() - timedelta(days=ingestion.STALE_DAYS + 1)
    PkgInstalled.objects.update(last_seen=old)
    PkgMachineState.objects.create(
        asset=assets[0], manager="apt", last_error="transient apt error"
    )
    PkgMachineState.objects.create(
        asset=assets[1], manager="flatpak", last_error="transient flatpak error"
    )

    with CaptureQueriesContext(connection) as queries:
        deleted = ingestion.prune_stale(asset_ids=[assets[0].id])
    assert deleted == 1
    assert PkgInstalled.objects.filter(
        asset=assets[0], manager="apt"
    ).exists()  # errored pair protected
    assert not PkgInstalled.objects.filter(
        asset=assets[0], manager="flatpak"
    ).exists()  # healthy pair pruned
    assert PkgInstalled.objects.filter(asset=assets[1]).count() == 2  # scope
    sql = "\n".join(query["sql"] for query in queries.captured_queries).upper()
    assert "EXISTS" in sql
    assert "ASSET_ID" in sql and "MANAGER" in sql
    delete_sql = [
        query["sql"].upper() for query in queries.captured_queries
        if query["sql"].lstrip().upper().startswith("DELETE")
    ]
    assert delete_sql and all(" OR " not in statement for statement in delete_sql)

    assert ingestion.prune_stale(asset_ids=[assets[1].id]) == 1
    assert PkgInstalled.objects.filter(
        asset=assets[1], manager="apt"
    ).exists() is False
    assert PkgInstalled.objects.filter(
        asset=assets[1], manager="flatpak"
    ).exists()  # same manager error on this asset protects its row


def test_retry_preview_is_failed_only_scoped_and_side_effect_free(
    assets, user, api_rf, monkeypatch
):
    monkeypatch.setattr(services, "_visible_ids", lambda request: None)
    PkgPackage.objects.create(
        manager="apt",
        package_id="pkg",
        close_before_install=True,
        process_list="reviewed-process",
    )
    job, _, _ = _result_job(
        assets,
        {
            assets[0].id: (3, "FAILURE one"),
            assets[1].id: (0, "SUCCESS"),
            assets[2].id: (3, "FAILURE two"),
        },
    )
    before = _row_counts()
    view = views.PkgJobViewSet()
    monkeypatch.setattr(view, "get_object", lambda: job)
    request = _request(
        api_rf,
        f"/pkgmgr/jobs/{job.id}/retry-preview/",
        user,
        {"target_ids": [assets[1].id]},  # arbitrary input must be ignored
    )
    response = view.retry_preview(request, pk=job.id)
    assert response.status_code == 200, response.data
    assert set(response.data) == {
        "asset_ids",
        "target_count",
        "close_processes",
        "close_processes_by_os",
        "already_installed",
        "package_id_known",
    }
    assert response.data["asset_ids"] == sorted([assets[0].id, assets[2].id])
    assert response.data["target_count"] == 2
    assert response.data["close_processes"] == ["reviewed-process"]
    assert response.data["close_processes_by_os"]["LIN"] == ["reviewed-process"]
    assert _row_counts() == before


def test_retry_preview_denies_out_of_scope_failed_assets(
    assets, user, api_rf, monkeypatch
):
    job, _, _ = _result_job(
        assets[:1], {assets[0].id: (3, "FAILURE")}
    )
    monkeypatch.setattr(services, "_visible_ids", lambda request: {assets[1].id})
    before = _row_counts()
    view = views.PkgJobViewSet()
    monkeypatch.setattr(view, "get_object", lambda: job)
    response = view.retry_preview(
        _request(api_rf, f"/pkgmgr/jobs/{job.id}/retry-preview/", user),
        pk=job.id,
    )
    assert response.status_code == 403
    assert response.data["out_of_scope_ids"] == [assets[0].id]
    assert _row_counts() == before


def test_retry_preview_and_retry_reject_pending_results(assets, user, api_rf, monkeypatch):
    monkeypatch.setattr(services, "_visible_ids", lambda request: None)
    job, _, _ = _result_job(
        assets[:2],
        {assets[0].id: (3, "FAILURE"), assets[1].id: (1, "waiting")},
    )
    before = _row_counts()
    view = views.PkgJobViewSet()
    monkeypatch.setattr(view, "get_object", lambda: job)
    for action in (view.retry_preview, view.retry):
        response = action(
            _request(api_rf, f"/pkgmgr/jobs/{job.id}/retry/", user), pk=job.id
        )
        assert response.status_code == 409
        assert _row_counts() == before


def test_retry_confirmation_mismatch_creates_nothing_and_ignores_target_input(
    assets, user, api_rf, monkeypatch
):
    monkeypatch.setattr(services, "_visible_ids", lambda request: None)
    PkgPackage.objects.create(
        manager="apt",
        package_id="pkg",
        close_before_install=True,
        process_list="reviewed-process",
    )
    job, _, _ = _result_job(
        assets[:2],
        {assets[0].id: (3, "FAILURE"), assets[1].id: (0, "SUCCESS")},
    )
    view = views.PkgJobViewSet()
    monkeypatch.setattr(view, "get_object", lambda: job)
    preview = view.retry_preview(
        _request(api_rf, f"/pkgmgr/jobs/{job.id}/retry-preview/", user), pk=job.id
    ).data
    before = _row_counts()
    payload = {
        "target_ids": [assets[1].id],
        "confirmed_asset_ids": [assets[0].id, assets[1].id],
        "confirmed_close_processes": preview["close_processes"],
        "confirmed_close_processes_by_os": preview["close_processes_by_os"],
    }
    response = view.retry(
        _request(api_rf, f"/pkgmgr/jobs/{job.id}/retry/", user, payload), pk=job.id
    )
    assert response.status_code == 409
    assert _row_counts() == before


def test_retry_preview_route_name_and_permissions():
    from extensions.pkgmgr.urls import router

    routes = [str(url.pattern) for url in router.urls]
    assert any("retry-preview" in route for route in routes)
    view = views.PkgJobViewSet()
    view.action = "retry_preview"
    assert isinstance(view.get_permissions()[0], views.SettingsChangePermissions)


def test_database_search_cache_expires_and_survives_locmem_clear(db, monkeypatch):
    from django.core.cache import cache
    from extensions.pkgmgr import search

    now = timezone.now()
    calls = []

    def upstream(manager, query):
        calls.append((manager, query))
        return [{"PackageIdentifier": f"package-{len(calls)}"}]

    first = search.cached_upstream_search("apt", "Shared Query", upstream, now=now)
    cache.clear()
    second = search.cached_upstream_search(
        "apt", "shared query", upstream, now=now + timedelta(seconds=30)
    )
    assert first == second == [{"PackageIdentifier": "package-1"}]
    assert len(calls) == 1
    third = search.cached_upstream_search(
        "apt", "shared query", upstream, now=now + timedelta(seconds=61)
    )
    assert third == [{"PackageIdentifier": "package-2"}]
    assert len(calls) == 2


def test_database_throttle_is_fixed_window_and_per_user(user):
    from datetime import datetime, timezone as datetime_timezone
    from extensions.pkgmgr.search import consume_search_throttle

    other = User.objects.create_user("other-fixed-window-user")
    now = datetime(2025, 1, 1, 0, 0, 30, tzinfo=datetime_timezone.utc)
    for expected in range(1, 11):
        decision = consume_search_throttle(user, now=now)
        assert decision["allowed"] is True
        assert decision["count"] == expected
    denied = consume_search_throttle(user, now=now)
    assert denied["allowed"] is False
    assert denied["count"] == 10
    assert denied["retry_after"] == 30
    assert consume_search_throttle(other, now=now)["allowed"] is True

    next_window = consume_search_throttle(
        user, now=now + timedelta(seconds=31)
    )
    assert next_window["allowed"] is True
    assert next_window["count"] == 1
    assert next_window["window_start"] > denied["window_start"]


def test_search_state_cleanup_is_bounded_and_preserves_live_rows(user):
    from extensions.pkgmgr.models import PkgSearchCacheEntry, PkgSearchThrottleEntry
    from extensions.pkgmgr.search import cleanup_expired_search_state

    now = timezone.now()
    for index in range(3):
        PkgSearchCacheEntry.objects.create(
            key=f"expired-{index}",
            manager="apt",
            query="old",
            payload=[],
            expires_at=now - timedelta(seconds=index + 1),
        )
        PkgSearchThrottleEntry.objects.create(
            user=user,
            window_start=now - timedelta(hours=index + 2),
            request_count=10,
        )
    PkgSearchCacheEntry.objects.create(
        key="live",
        manager="apt",
        query="live",
        payload=[],
        expires_at=now + timedelta(minutes=1),
    )
    PkgSearchThrottleEntry.objects.create(
        user=user,
        window_start=now,
        request_count=1,
    )

    assert cleanup_expired_search_state(now=now, batch_size=2) == {
        "cache": 2,
        "throttle": 2,
    }
    assert PkgSearchCacheEntry.objects.filter(key__startswith="expired-").count() == 1
    assert PkgSearchThrottleEntry.objects.filter(request_count=10).count() == 1
    assert PkgSearchCacheEntry.objects.filter(key="live").exists()
    assert PkgSearchThrottleEntry.objects.filter(request_count=1).exists()
    assert cleanup_expired_search_state(now=now, batch_size=2) == {
        "cache": 1,
        "throttle": 1,
    }
    with pytest.raises(ValueError):
        cleanup_expired_search_state(now=now, batch_size=0)
    with pytest.raises(ValueError):
        cleanup_expired_search_state(now=now, batch_size=1001)


@pytest.mark.parametrize(
    "field,value,valid",
    [
        ("close_grace_period", -1, False),
        ("close_grace_period", 0, True),
        ("close_grace_period", 3600, True),
        ("close_grace_period", 3601, False),
        ("log_retention_days", 0, False),
        ("log_retention_days", 1, True),
        ("log_retention_days", 3650, True),
        ("log_retention_days", 3651, False),
        # the quick scan age accepts fractional hours (0.5 = 30 minutes)
        ("quick_scan_max_age_hours", 0.05, False),
        ("quick_scan_max_age_hours", 0.1, True),
        ("quick_scan_max_age_hours", 0.5, True),
        ("quick_scan_max_age_hours", 1.25, True),
        ("quick_scan_max_age_hours", 6, True),
        ("quick_scan_max_age_hours", 168, True),
        ("quick_scan_max_age_hours", 168.5, False),
        ("quick_scan_max_age_hours", -0.5, False),
    ],
)
def test_settings_bounds_match_runner_limits(field, value, valid):
    serializer = PkgSettingsSerializer(data={field: value})
    assert serializer.is_valid() is valid, serializer.errors


def test_quick_scan_age_rejects_garbage_and_stores_floats():
    """A sub-hour age is meaningful: it is a comparison, not a timer."""

    serializer = PkgSettingsSerializer(data={"quick_scan_max_age_hours": "0.5"})
    assert serializer.is_valid(), serializer.errors
    # a JSON string would otherwise be stored as text
    assert serializer.validated_data["quick_scan_max_age_hours"] == 0.5

    # (True is coerced to 1.0 by DRF's FloatField, like every other numeric
    # field of this serializer, so it is not asserted here.)
    for bad in ("soon", None, float("nan")):
        serializer = PkgSettingsSerializer(data={"quick_scan_max_age_hours": bad})
        assert not serializer.is_valid(), bad


@pytest.mark.parametrize(
    "payload,valid",
    [
        ({"auto_upgrade_enabled": True, "auto_upgrade_scope_ids": []}, False),
        # an asset group is single-select
        ({"auto_upgrade_enabled": True, "auto_upgrade_scope_type": "asset_group", "auto_upgrade_scope_ids": [1, 2]}, False),
        ({"auto_upgrade_enabled": True, "auto_upgrade_scope_type": "asset_group", "auto_upgrade_scope_ids": [1]}, True),
        ({"auto_upgrade_enabled": True, "auto_upgrade_scope_type": "machine", "auto_upgrade_scope_ids": [1, 2]}, True),
        ({"auto_upgrade_enabled": True, "auto_upgrade_scope_type": "multi_group", "auto_upgrade_scope_ids": [1, 2]}, True),
        # a tag scope holds TAG VALUES (strings), never ids
        ({"auto_upgrade_enabled": True, "auto_upgrade_scope_type": "tag", "auto_upgrade_scope_ids": ["prod"]}, True),
        ({"auto_upgrade_enabled": True, "auto_upgrade_scope_type": "tag", "auto_upgrade_scope_ids": ["prod", "lab"]}, False),
        ({"auto_upgrade_enabled": True, "auto_upgrade_scope_type": "tag", "auto_upgrade_scope_ids": [1]}, False),
        ({"auto_upgrade_enabled": True, "auto_upgrade_scope_type": "multi_tag", "auto_upgrade_scope_ids": ["prod", "lab"]}, True),
        ({"auto_upgrade_enabled": False, "auto_upgrade_scope_type": "asset_group", "auto_upgrade_scope_ids": []}, True),
        ({"auto_upgrade_enabled": False, "auto_upgrade_scope_type": "asset_group", "auto_upgrade_scope_ids": [1, 2]}, False),
    ],
)
def test_settings_validates_automation_scope_on_save(payload, valid):
    serializer = PkgSettingsSerializer(data=payload)
    assert serializer.is_valid() is valid, serializer.errors


def test_settings_partial_update_revalidates_existing_enabled_scope(db):
    settings = PkgSettings.load()
    settings.auto_upgrade_enabled = True
    settings.auto_upgrade_scope_type = "asset_group"
    settings.auto_upgrade_scope_ids = [1]
    settings.save()
    serializer = PkgSettingsSerializer(
        settings, data={"auto_upgrade_scope_ids": []}, partial=True
    )
    assert not serializer.is_valid()
    assert "auto_upgrade_scope_ids" in serializer.errors


def test_refresh_skips_historical_jobs_but_includes_active_and_pending_results(
    assets, monkeypatch
):
    active, _, _ = _result_job(assets[:1], {assets[0].id: (0, "SUCCESS")})
    PkgJob.objects.filter(pk=active.pk).update(status="assigned")
    historical, _, _ = _result_job(assets[1:2], {assets[1].id: (0, "SUCCESS")})
    PkgJob.objects.filter(pk=historical.pk).update(status="done")
    pending, _, _ = _result_job(assets[2:3], {assets[2].id: (1, "waiting")})
    PkgJob.objects.filter(pk=pending.pk).update(status="failed")

    original_refresh = services.refresh_job_status
    seen = []

    def tracking_refresh(job):
        seen.append(job.id)
        return original_refresh(job)

    monkeypatch.setattr(services, "refresh_job_status", tracking_refresh)
    assert services.refresh_nonterminal_jobs() == 2
    assert set(seen) == {active.id, pending.id}
    assert historical.id not in seen
    active.refresh_from_db()
    pending.refresh_from_db()
    historical.refresh_from_db()
    assert active.status == "done"
    assert pending.status == "assigned"
    assert historical.status == "done"
    assert historical.result_summary is None


def test_brand_new_install_preview_and_create_need_no_catalog_row(
    assets, user, api_rf, tmp_path, monkeypatch
):
    monkeypatch.setattr(services, "_visible_ids", lambda request: None)
    payload = {
        "type": "install",
        "package_id": "brand-new-package",
        "manager": "apt",
        "target_type": "machine",
        "target_ids": [assets[0].id],
    }
    view = views.PkgJobViewSet()
    with override_settings(MEDIA_ROOT=str(tmp_path)):
        preview_response = view.preview(_request(api_rf, "/pkgmgr/jobs/preview/", user, payload))
        assert preview_response.status_code == 200, preview_response.data
        preview = preview_response.data
        assert preview["close_processes"] == []
        assert preview["close_processes_by_os"] == {"WIN": [], "LIN": [], "MAC": []}
        assert _row_counts() == (0, 0, 0)
        assert not PkgPackage.objects.filter(package_id="brand-new-package").exists()

        confirmation = {
            "confirmed_asset_ids": preview["asset_ids"],
            "confirmed_close_processes": preview["close_processes"],
            "confirmed_close_processes_by_os": preview["close_processes_by_os"],
        }
        response = view.create(
            _request(api_rf, "/pkgmgr/jobs/", user, {**payload, **confirmation})
        )
    assert response.status_code == 201, response.data
    job = PkgJob.objects.get()
    assert job.close_processes == []
    assert job.automated is False
    assert Package.objects.count() == 1
    assert Result.objects.count() == 1
    assert not PkgPackage.objects.filter(package_id="brand-new-package").exists()

    before = _row_counts()
    blank_manager = {**payload, "package_id": "blank-manager-new", "manager": ""}
    response = view.preview(
        _request(api_rf, "/pkgmgr/jobs/preview/", user, blank_manager)
    )
    assert response.status_code == 400
    assert _row_counts() == before


def test_unavailable_provider_states_do_not_conflict_with_os_grouping(assets):
    windows = InventoryBase.objects.create(
        name="windows-unavailable-brew",
        uuid="windows-unavailable-brew",
        osname="Microsoft Windows 11",
    )
    PkgMachineState.objects.create(
        asset=windows, manager="brew", pm_available=False
    )
    PkgMachineState.objects.create(
        asset=windows, manager="winget", pm_available=True
    )
    PkgMachineState.objects.create(
        asset=assets[0], manager="winget", pm_available=False
    )
    PkgMachineState.objects.create(
        asset=assets[0], manager="apt", pm_available=True
    )
    mac = InventoryBase.objects.create(
        name="mac-unavailable-apt", uuid="mac-unavailable-apt", osname="macOS 15"
    )
    PkgMachineState.objects.create(asset=mac, manager="apt", pm_available=False)
    PkgMachineState.objects.create(asset=mac, manager="brew", pm_available=True)

    groups = services.group_assets_by_os([windows.id, assets[0].id, mac.id])
    assert groups["WIN"] == [windows.id]
    assert groups["LIN"] == [assets[0].id]
    assert groups["MAC"] == [mac.id]


def test_manual_preview_and_create_return_413_over_500_without_creating_rows(
    db, user, api_rf, monkeypatch
):
    targets = _make_assets(501, "manual-limit")
    monkeypatch.setattr(services, "_visible_ids", lambda request: None)
    payload = {
        "type": "upgrade_all",
        "package_id": "",
        "manager": "apt",
        "target_type": "machine",
        "target_ids": [asset.id for asset in targets],
    }
    view = views.PkgJobViewSet()
    before = _row_counts()
    for action in (view.preview, view.create):
        response = action(_request(api_rf, "/pkgmgr/jobs/", user, payload))
        assert response.status_code == 413, response.data
        assert response.data["limit"] == services.MAX_MANUAL_TARGETS == 500
        assert response.data["target_count"] == 501
        assert _row_counts() == before


def test_manual_retry_returns_413_over_500_without_creating_rows(
    db, user, api_rf, monkeypatch
):
    targets = _make_assets(501, "retry-limit")
    asset_ids = [asset.id for asset in targets]
    job = PkgJob.objects.create(
        type="upgrade_all",
        manager="apt",
        target_type="machine",
        target_ids=asset_ids,
        asset_ids=asset_ids,
        status="assigned",
    )
    package = Package.objects.create(
        name="Retry ceiling original", description="retry ceiling", target_os="LIN"
    )
    job.deployment_packages.add(package)
    Result.objects.bulk_create(
        [
            Result(
                package=package,
                asset_id=asset_id,
                name=f"Retry result {asset_id}",
                status=3,
                comment="FAILURE",
            )
            for asset_id in asset_ids
        ]
    )
    monkeypatch.setattr(services, "_visible_ids", lambda request: None)
    view = views.PkgJobViewSet()
    monkeypatch.setattr(view, "get_object", lambda: job)
    before = _row_counts()
    response = view.retry(
        _request(api_rf, f"/pkgmgr/jobs/{job.id}/retry/", user), pk=job.id
    )
    assert response.status_code == 413
    assert response.data["target_count"] == 501
    assert _row_counts() == before


def test_repository_rollout_returns_413_over_500_before_building(
    db, user, api_rf, monkeypatch
):
    _make_assets(501, "repo-limit")
    repo = PkgRepository.objects.create(
        name="limit-repo", manager="apt", url="https://example.invalid/debian"
    )
    monkeypatch.setattr(views, "visible_asset_ids_for", lambda request: None)
    payload = {
        "repo_ids": [repo.id],
        "target_type": "all",
        "target_ids": [],
        "override": False,
    }
    before = _row_counts()
    response = views.PkgmgrRepoRolloutView().post(
        _request(api_rf, "/pkgmgr/repositories/rollout/", user, payload)
    )
    assert response.status_code == 413, response.data
    assert response.data["target_count"] == 501
    assert _row_counts() == before
    repo.refresh_from_db()
    assert repo.last_rollout is None


def test_scheduled_automation_still_chunks_501_targets_and_batches_results(
    db, monkeypatch
):
    from extensions.pkgmgr import automation_task, cleanup, ingestion

    targets = _make_assets(501, "scheduled-chunks")
    asset_ids = [asset.id for asset in targets]
    settings = PkgSettings.load()
    settings.auto_upgrade_enabled = True
    settings.auto_upgrade_scope_type = "machine"
    settings.auto_upgrade_scope_ids = asset_ids
    settings.save()
    PkgMachineState.objects.bulk_create(
        [
            PkgMachineState(
                asset=asset,
                manager="apt",
                pm_available=True,
                pending_upgrade_count=1,
                last_error="",
            )
            for asset in targets
        ]
    )
    monkeypatch.setattr(ingestion, "ingest_all_stale", lambda *args, **kwargs: 0)
    monkeypatch.setattr(ingestion, "prune_stale", lambda *args, **kwargs: 0)
    monkeypatch.setattr(services, "runner_entries_for", lambda ids, manager="", groups=None: {"LIN": None})
    monkeypatch.setattr(
        cleanup, "cleanup_packages", lambda *args, **kwargs: {"packages_deleted": 0}
    )
    batches = []
    original_bulk_create = Result.objects.bulk_create

    def tracking_bulk_create(rows, *args, **kwargs):
        rows = list(rows)
        batches.append(len(rows))
        return original_bulk_create(rows, *args, **kwargs)

    monkeypatch.setattr(Result.objects, "bulk_create", tracking_bulk_create)
    result = automation_task.run_auto_upgrade()
    assert result["created"] == 2, result
    assert result["targets"] == 501
    jobs = list(PkgJob.objects.filter(automated=True).order_by("id"))
    assert sorted(len(job.asset_ids) for job in jobs) == [1, 500]
    assert sum(len(job.asset_ids) for job in jobs) == 501
    assert Package.objects.count() == 2
    assert Result.objects.count() == 501
    assert batches == [100, 100, 100, 100, 100, 1]
    assert max(batches) <= services.RESULT_BATCH_SIZE == 100
    assert automation_task.CHUNK_SIZE == services.MAX_MANUAL_TARGETS == 500
