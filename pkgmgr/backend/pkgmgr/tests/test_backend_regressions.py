"""Regression coverage for the confirmed backend fix contracts.

These tests run in the OCS backend pytest environment.  They intentionally use
real extension/core models rather than mocks for the ingestion, retry, cleanup,
and preview invariants.
"""

from datetime import timedelta
import json

import pytest
from django.contrib.auth.models import User
from django.db import connection
from django.test import override_settings
from django.test.utils import CaptureQueriesContext
from django.utils import timezone
from rest_framework import viewsets
from rest_framework.test import APIRequestFactory, force_authenticate

from asset.asset_group.models import AssetGroup
from asset.inventory_base.models import InventoryBase
from deployment.package.models import Package
from deployment.result.models import Result
from extensions.pkgmgr import services, views
from extensions.pkgmgr.ingestion import ingest_asset
from extensions.pkgmgr.models import (
    PkgInstalled,
    PkgJob,
    PkgMachineState,
    PkgPackage,
    PkgRepository,
    PkgSettings,
)
from extensions.pkgmgr.serializers import (
    DeploymentResultSerializer,
    PkgInstalledSerializer,
    PkgJobSerializer,
    PkgMachineStateSerializer,
    PkgPackageSerializer,
    PkgRepositorySerializer,
    PkgSettingsSerializer,
)
from extensions.pkgmgr.services import (
    PendingResultsError,
    TargetResolutionError,
    build_deployment_packages,
    failed_asset_ids_for_retry,
    refresh_job_status,
    resolve_target_assets,
)


@pytest.fixture
def api_rf():
    return APIRequestFactory()


@pytest.fixture
def user(db):
    return User.objects.create_user("backend-regression-user")


@pytest.fixture
def search_user(db):
    """A fresh user per test keeps the fixed-window search throttle clean."""

    return User.objects.create_user("backend-regression-search", password="x")


def _search_request(api_rf, user, query, manager):
    view = views.PkgmgrSearchView()
    request = view.initialize_request(
        api_rf.get("/pkgmgr/search/", {"q": query, "manager": manager})
    )
    request.user = user
    return view.get(request)


@pytest.fixture
def assets(db):
    return [
        InventoryBase.objects.create(
            name=f"PC-{index}",
            uuid=f"backend-regression-{index}",
            osname="Debian GNU/Linux",
        )
        for index in range(3)
    ]


def _row(manager="apt", pid="vim", **overrides):
    row = {
        "id": pid,
        "name": pid,
        "version": "1.0",
        "available_version": "2.0" if overrides.get("is_upgradable") else "",
        "is_upgradable": False,
        "source": "repo",
        "manager": manager,
        "scope": "machine",
        "pm_available": "True",
        "pm_version": "1",
        "error": "",
    }
    row.update(overrides)
    return row


def _request(api_rf, payload, user, method="post"):
    wsgi_request = getattr(api_rf, method)("/pkgmgr/jobs/", payload, format="json")
    view = views.PkgJobViewSet()
    view.action_map = {}
    request = view.initialize_request(wsgi_request)
    request.user = user
    return request


def _get_request(view, api_rf, path, user):
    if isinstance(view, viewsets.ViewSetMixin):
        view.action_map = {}
    request = view.initialize_request(api_rf.get(path))
    request.user = user
    return request


def _confirmation(preview):
    return {
        "confirmed_asset_ids": preview["asset_ids"],
        "confirmed_close_processes": preview["close_processes"],
        "confirmed_close_processes_by_os": preview["close_processes_by_os"],
    }


def test_every_serializer_instantiates_and_catalog_manager_is_present(db):
    classes = (
        PkgInstalledSerializer,
        PkgPackageSerializer,
        PkgMachineStateSerializer,
        PkgJobSerializer,
        PkgSettingsSerializer,
        DeploymentResultSerializer,
        PkgRepositorySerializer,
    )
    for serializer_class in classes:
        serializer = serializer_class()
        assert serializer.fields is not None
    assert "manager" in PkgPackageSerializer().fields
    assert "source" not in PkgPackageSerializer().fields


@pytest.mark.parametrize("bad_id", [1, True, [], {}, None])
def test_package_id_rejects_malformed_json_types(db, bad_id):
    serializer = PkgPackageSerializer(
        data={"package_id": bad_id, "manager": "apt", "name": "bad"}
    )
    assert not serializer.is_valid()
    assert "package_id" in serializer.errors


def test_package_id_allows_shell_safe_but_process_names_do_not(db):
    serializer = PkgPackageSerializer(
        data={
            "package_id": "org.example@package+one:~",
            "manager": "apt",
            "process_list": "good-process",
        }
    )
    assert serializer.is_valid(), serializer.errors
    for process in ("bad@process", "bad+process", "bad:process", "bad~process"):
        serializer = PkgPackageSerializer(
            data={
                "package_id": "valid-package",
                "manager": "apt",
                "process_list": process,
            }
        )
        assert not serializer.is_valid()
        assert "process_list" in serializer.errors


@pytest.mark.parametrize(
    "bad_id",
    [
        "-y",
        "--purge",
        "~root",
        "/absolute/path",
        "../../tmp/x",
        "foo/bar",
        "@../..",
        "@scope/../x",
        "@scope/.",
        "@scope/..",
        "@scope//pkg",
        "@/pkg",
        "@scope/",
        "@scope/pkg/extra",
        r"..\tmp\x",
        r"@scope\pkg",
        ".",
        "..",
        "@@scope/pkg",
    ],
)
def test_package_id_rejects_option_and_expansion_prefixes(db, bad_id):
    from extensions.pkgmgr.validation import validate_package_id

    with pytest.raises(ValueError):
        validate_package_id(bad_id)
    serializer = PkgPackageSerializer(
        data={"package_id": bad_id, "manager": "apt"}
    )
    assert not serializer.is_valid()


@pytest.mark.parametrize("valid_id", ["@scope/pkg", "name+test", "name:test", "name~test"])
def test_package_id_accepts_scoped_and_nonleading_shell_safe_ids(db, valid_id):
    from extensions.pkgmgr.validation import validate_package_id

    assert validate_package_id(valid_id) == valid_id
    serializer = PkgPackageSerializer(
        data={"package_id": valid_id, "manager": "apt"}
    )
    assert serializer.is_valid(), serializer.errors


@pytest.mark.parametrize("bad_process", ["-y", "--purge", "~root"])
def test_process_name_rejects_option_and_expansion_prefixes(db, bad_process):
    from extensions.pkgmgr.validation import validate_process_name

    with pytest.raises(ValueError):
        validate_process_name(bad_process)


def test_multi_provider_ingestion_has_independent_state_and_catalog_keys(assets):
    rows = [
        _row("apt", "shared-id", is_upgradable=True),
        _row("flatpak", "shared-id", name="Flatpak shared"),
        _row("apt", "vim", is_upgradable=False),
    ]
    result = ingest_asset(assets[0], rows=rows)
    assert len(result) == 2
    assert result.by_manager["apt"].pending_upgrade_count == 1
    assert result.by_manager["flatpak"].pending_upgrade_count == 0
    assert assets[0].pkg_states.count() == 2
    assert PkgPackage.objects.filter(package_id="shared-id").count() == 2
    apt_row = PkgInstalled.objects.get(asset=assets[0], manager="apt", package_identifier="shared-id")
    flatpak_row = PkgInstalled.objects.get(
        asset=assets[0], manager="flatpak", package_identifier="shared-id"
    )
    assert apt_row.package.manager == "apt"
    assert flatpak_row.package.manager == "flatpak"


def test_transient_manager_error_preserves_last_good_rows(assets):
    ingest_asset(assets[0], rows=[_row("apt", "vim"), _row("apt", "emacs")])
    result = ingest_asset(
        assets[0],
        rows=[
            {
                "id": "",
                "manager": "apt",
                "manager_available": False,
                "manager_version": "",
                "manager_error": "temporary repository timeout",
            }
        ],
    )
    assert result.by_manager["apt"].pm_available is False
    assert PkgInstalled.objects.filter(asset=assets[0], manager="apt").count() == 2

    # A later explicit complete scan is allowed to prune that manager only.
    ingest_asset(
        assets[0],
        rows=[_row("apt", "vim", manager_available=True, manager_error="")],
    )
    assert list(
        PkgInstalled.objects.filter(asset=assets[0], manager="apt").values_list(
            "package_identifier", flat=True
        )
    ) == ["vim"]


def test_ambiguous_legacy_global_error_and_empty_payload_do_not_prune(assets):
    ingest_asset(assets[0], rows=[_row("apt", "vim"), _row("flatpak", "vlc")])
    before = list(
        PkgInstalled.objects.filter(asset=assets[0]).values_list(
            "manager", "package_identifier"
        )
    )
    ingest_asset(
        assets[0],
        rows=[_row("apt", "new-package"), {"id": "", "manager": "", "error": "collector failed"}],
    )
    assert list(
        PkgInstalled.objects.filter(asset=assets[0]).values_list(
            "manager", "package_identifier"
        )
    ) == before
    states_before = list(assets[0].pkg_states.values_list("manager", "last_scan"))
    ingest_asset(assets[0], rows=[])
    assert list(assets[0].pkg_states.values_list("manager", "last_scan")) == states_before
    assert list(
        PkgInstalled.objects.filter(asset=assets[0]).values_list(
            "manager", "package_identifier"
        )
    ) == before


def test_out_of_scope_target_and_installed_read_are_denied(assets, user, api_rf, monkeypatch):
    package = PkgPackage.objects.create(manager="apt", package_id="scoped-package")
    for asset in assets[:2]:
        PkgInstalled.objects.create(
            asset=asset,
            package=package,
            package_identifier=package.package_id,
            manager="apt",
        )
    monkeypatch.setattr(
        "asset.inventory_base.scope.visible_asset_ids_for",
        lambda request: {assets[0].id},
    )
    candidate = PkgJob(target_type="machine", target_ids=[assets[1].id])
    with pytest.raises(TargetResolutionError) as error:
        resolve_target_assets(candidate, request=object(), strict=True)
    assert error.value.out_of_scope_ids == [assets[1].id]

    view = views.PkgInstalledViewSet()
    view.request = _get_request(view, api_rf, "/pkgmgr/installed/", user)
    assert set(view.get_queryset().values_list("asset_id", flat=True)) == {assets[0].id}


def _asset_content_type():
    from django.contrib.contenttypes.models import ContentType

    return ContentType.objects.get_for_model(InventoryBase)


def test_tags_endpoint_reports_an_installation_without_tags(db, user, api_rf):
    """No TAG field is a normal state: an empty list plus configured=False."""

    view = views.PkgmgrTagsView()
    response = view.get(_get_request(view, api_rf, "/pkgmgr/tags/", user))
    assert response.status_code == 200
    assert response.data == {"tags": [], "configured": False}


def test_tags_endpoint_lists_administrative_data_values_with_counts(
    assets, user, api_rf
):
    """A tag is the TAG value, and the count is machines, not rows."""

    from accountinfo.models import AccountinfoConfig, AccountinfoData

    config = AccountinfoConfig.objects.create(
        name="TAG",
        description="Machine tag",
        datatype="TEXTAREA",
        datatarget="ASSET",
    )
    content_type = _asset_content_type()
    AccountinfoData.objects.create(
        object_slug="inventory_base.inventorybase",
        object_id=assets[0].id,
        content_type=content_type,
        accountdata={str(config.id): "prod"},
    )
    AccountinfoData.objects.create(
        object_slug="inventory_base.inventorybase",
        object_id=assets[1].id,
        content_type=content_type,
        accountdata={str(config.id): "Prod&&&lab"},
    )

    view = views.PkgmgrTagsView()
    response = view.get(_get_request(view, api_rf, "/pkgmgr/tags/", user))
    assert response.data["configured"] is True
    # one entry per value, case-insensitively, with machine counts
    assert response.data["tags"] == [
        {"value": "lab", "machines": 1},
        {"value": "prod", "machines": 2},
    ]


def test_tag_and_asset_group_are_separate_target_namespaces(
    assets, user, api_rf
):
    """The deploy preview resolves a tag through accountinfo, a group through
    AssetGroup - never one through the other."""

    from accountinfo.models import AccountinfoConfig, AccountinfoData

    group = AssetGroup.objects.create(name="tagged-group", user=user)
    group.assets.set([assets[0], assets[1]])
    config = AccountinfoConfig.objects.create(
        name="TAG",
        description="Machine tag",
        datatype="TEXTAREA",
        datatarget="ASSET",
    )
    AccountinfoData.objects.create(
        object_slug="inventory_base.inventorybase",
        object_id=assets[2].id,
        content_type=_asset_content_type(),
        accountdata={str(config.id): "lab-only"},
    )

    view = views.PkgJobViewSet()
    view.action_map = {}
    group_preview = view.preview(
        _request(
            api_rf,
            {
                "type": "upgrade_all",
                "package_id": "",
                "manager": "apt",
                "target_type": "asset_group",
                "target_ids": [group.id],
            },
            user,
        )
    )
    assert group_preview.status_code == 200
    assert sorted(group_preview.data["asset_ids"]) == sorted(
        [assets[0].id, assets[1].id]
    )

    tag_preview = view.preview(
        _request(
            api_rf,
            {
                "type": "upgrade_all",
                "package_id": "",
                "manager": "apt",
                "target_type": "tag",
                "target_ids": ["lab-only"],
            },
            user,
        )
    )
    assert tag_preview.status_code == 200
    # the tag selects the machine carrying the value, not the group members
    assert tag_preview.data["asset_ids"] == [assets[2].id]


def test_migration_renames_legacy_tag_targets_to_asset_groups(assets, user):
    """0012 keeps the *meaning* of existing rows: they always meant groups."""

    import importlib

    from django.apps import apps as django_apps

    migration = importlib.import_module(
        "extensions.pkgmgr.migrations.0012_split_tag_and_asset_group_targets"
    )
    legacy_group_job = PkgJob.objects.create(
        type="upgrade_all", package_id="vim", target_type="tag", target_ids=[1]
    )
    legacy_multi_job = PkgJob.objects.create(
        type="upgrade_all", package_id="vim", target_type="multi_tag", target_ids=[1, 2]
    )
    tag_value_job = PkgJob.objects.create(
        type="upgrade_all", package_id="vim", target_type="tag", target_ids=["prod"]
    )
    settings = PkgSettings.load()
    settings.auto_upgrade_scope_type = "tag"
    settings.auto_upgrade_scope_ids = [3]
    settings.save()

    migration.tags_to_groups(django_apps, None)

    legacy_group_job.refresh_from_db()
    legacy_multi_job.refresh_from_db()
    tag_value_job.refresh_from_db()
    settings.refresh_from_db()
    assert legacy_group_job.target_type == "asset_group"
    assert legacy_multi_job.target_type == "multi_group"
    # a row that already addresses a tag value keeps the new meaning
    assert tag_value_job.target_type == "tag"
    assert settings.auto_upgrade_scope_type == "asset_group"
    assert settings.auto_upgrade_scope_ids == [3]


def test_every_target_shares_the_deploy_time_so_the_extension_records_the_rest(
    assets, user, api_rf, monkeypatch
):
    """Core's Result.date_created is auto_now_add: identical for every target.

    That is why the results table used to show one date for the whole fleet.
    The extension records the status transitions it observes instead, and the
    endpoint exposes that as status_changed_at.
    """

    from extensions.pkgmgr.models import PkgResultObservation
    from extensions.pkgmgr.services import (
        observe_result_statuses,
        result_finished_at,
        refresh_job_status,
    )

    job = PkgJob.objects.create(
        type="install",
        package_id="firefox",
        manager="apt",
        target_type="machine",
        target_ids=[asset.id for asset in assets],
        asset_ids=[asset.id for asset in assets],
        status="assigned",
    )
    package = Package.objects.create(name=f"Job {job.id}", description="", target_os="LIN")
    job.deployment_packages.add(package)
    results = {
        asset.id: Result.objects.create(
            package=package, asset=asset, name="r", status=1, comment=""
        )
        for asset in assets
    }

    # the core timestamp is the deploy time for the whole job: identical to the
    # second, which is exactly what the console renders
    stamps = [result.date_created for result in results.values()]
    assert len({stamp.replace(microsecond=0) for stamp in stamps}) == 1
    deploy_time = stamps[0]

    # first observation: everyone is pending, nothing has a finish time
    refresh_job_status(job)
    observations = {
        row.asset_id: row for row in PkgResultObservation.objects.filter(job=job)
    }
    assert set(observations) == {asset.id for asset in assets}
    assert {row.status for row in observations.values()} == {1}
    assert result_finished_at(job) == {}

    # an unchanged status never moves the timestamp
    before = observations[assets[0].id].observed_at
    refresh_job_status(job)
    observations[assets[0].id].refresh_from_db()
    assert observations[assets[0].id].observed_at == before

    # a transition does, and only terminal statuses get a finish time
    results[assets[0].id].status = 0
    results[assets[0].id].comment = "Success"
    results[assets[0].id].save(update_fields=["status", "comment"])
    results[assets[1].id].status = 3
    results[assets[1].id].comment = "FAILURE exit=1"
    results[assets[1].id].save(update_fields=["status", "comment"])
    refresh_job_status(job)

    finished = result_finished_at(job)
    assert set(finished) == {assets[0].id, assets[1].id}
    observations[assets[0].id].refresh_from_db()
    assert observations[assets[0].id].status == 0
    assert observations[assets[0].id].observed_at > before
    # the still pending machine keeps no finish time
    assert assets[2].id not in finished

    # the deploy time never moves, no matter what the agents report
    results[assets[0].id].refresh_from_db()
    assert results[assets[0].id].date_created == deploy_time

    # the results endpoint reports both, and never invents a finish time.
    # result.view_result is required, so ask as an administrator.
    admin = User.objects.create_superuser("results-admin", "r@example.com", "pw")
    view = views.PkgJobViewSet()
    monkeypatch.setattr(view, "get_object", lambda: job)
    request = _get_request(view, api_rf, f"/pkgmgr/jobs/{job.id}/results/", admin)
    view.request = request
    response = view.results(request, pk=job.id)
    assert response.status_code == 200, response.data
    payload = response.data["results"] if isinstance(response.data, dict) else response.data
    rows = {row["asset"]: row for row in payload}
    assert rows[assets[0].id]["status_changed_at"] is not None
    assert rows[assets[1].id]["status_changed_at"] is not None
    assert rows[assets[2].id]["status_changed_at"] is None
    assert len({row["date_created"][:19] for row in payload}) == 1


def test_result_observation_is_scoped_to_its_own_job(assets):
    """One job's observation never leaks into another job's finish times."""

    from extensions.pkgmgr.models import PkgResultObservation
    from extensions.pkgmgr.services import observe_result_statuses, result_finished_at

    first = PkgJob.objects.create(
        type="install",
        package_id="firefox",
        manager="apt",
        target_type="machine",
        target_ids=[assets[0].id],
        asset_ids=[assets[0].id],
    )
    second = PkgJob.objects.create(
        type="install",
        package_id="firefox",
        manager="apt",
        target_type="machine",
        target_ids=[assets[0].id],
        asset_ids=[assets[0].id],
    )
    package = Package.objects.create(name="shared", description="", target_os="LIN")
    first.deployment_packages.add(package)
    second.deployment_packages.add(package)
    Result.objects.create(
        package=package, asset=assets[0], name="r", status=0, comment="Success"
    )

    observe_result_statuses(first)
    observe_result_statuses(second)
    assert PkgResultObservation.objects.filter(job=first).count() == 1
    assert set(result_finished_at(first)) == {assets[0].id}
    assert set(result_finished_at(second)) == {assets[0].id}


def test_preview_reports_targets_that_already_have_the_package(assets, user, api_rf):
    """An install that is a no-op on most targets must be visible up front.

    The runner exits 0 immediately on a machine that already carries the package
    ("ALREADY-INSTALLED"), and the console can only show a plain "Success" for
    that, so the preview counts the targets that already report it.
    """

    package = PkgPackage.objects.create(manager="apt", package_id="firefox")
    for asset in assets[:2]:
        PkgInstalled.objects.create(
            asset=asset,
            package=package,
            package_identifier=package.package_id,
            manager="apt",
            installed_version="120.0",
        )

    view = views.PkgJobViewSet()
    response = view.preview(
        _request(
            api_rf,
            {
                "type": "install",
                "package_id": "firefox",
                "manager": "apt",
                "target_type": "machine",
                "target_ids": [asset.id for asset in assets],
            },
            user,
        )
    )
    assert response.status_code == 200, response.data
    assert response.data["already_installed"] == {"count": 2, "targets": 3}

    # a different provider never counts: the same id under another manager is a
    # different package
    response = view.preview(
        _request(
            api_rf,
            {
                "type": "install",
                "package_id": "firefox",
                "manager": "flatpak",
                "target_type": "machine",
                "target_ids": [asset.id for asset in assets],
            },
            user,
        )
    )
    assert response.data["already_installed"] == {"count": 0, "targets": 3}


def test_winget_id_is_checked_against_the_console_index(assets, user, api_rf, tmp_path):
    """A typo'd winget id used to surface only as a wall of fleet failures.

    The console's own search index answers "does this id exist at all?" - the
    exact case that sent 26 machines into `winget: No package found`.
    """

    import json as json_module

    from django.test import override_settings

    from extensions.pkgmgr.services import package_id_known

    media = tmp_path / "media"
    (media / "pkgmgr").mkdir(parents=True)
    (media / "pkgmgr" / "winget-index.json").write_text(
        json_module.dumps(
            [
                {"PackageIdentifier": "Mozilla.Firefox", "Name": "Firefox"},
                {"PackageIdentifier": "Mozilla.Firefox.de", "Name": "Firefox"},
            ]
        ),
        encoding="utf-8",
    )

    with override_settings(MEDIA_ROOT=str(media)):
        assert package_id_known("Mozilla.Firefox") is True
        # ids are case-insensitive
        assert package_id_known("mozilla.firefox.de") is True
        # the id that broke a real fleet is not in the index
        assert package_id_known("Firefox.Firefox.de") is False
        # nothing to judge without an id
        assert package_id_known("") is None

    # no index yet: "cannot tell", never "not found"
    with override_settings(MEDIA_ROOT=str(tmp_path / "empty")):
        assert package_id_known("Firefox.Firefox.de") is None
    # a corrupt index is treated the same way, not as a verdict
    (tmp_path / "empty" / "pkgmgr").mkdir(parents=True)
    (tmp_path / "empty" / "pkgmgr" / "winget-index.json").write_text(
        "{not json", encoding="utf-8"
    )
    with override_settings(MEDIA_ROOT=str(tmp_path / "empty")):
        assert package_id_known("Firefox.Firefox.de") is None

    # the preview carries the verdict for winget jobs and stays quiet otherwise
    view = views.PkgJobViewSet()
    response = view.preview(
        _request(
            api_rf,
            {
                "type": "install",
                "package_id": "firefox",
                "manager": "apt",
                "target_type": "machine",
                "target_ids": [assets[0].id],
            },
            user,
        )
    )
    assert response.status_code == 200, response.data
    assert response.data["package_id_known"] is None


def test_preview_already_installed_is_empty_without_a_package_id(assets, user, api_rf):
    """upgrade_all has no single package, so there is nothing to count."""

    view = views.PkgJobViewSet()
    response = view.preview(
        _request(
            api_rf,
            {
                "type": "upgrade_all",
                "package_id": "",
                "target_type": "machine",
                "target_ids": [assets[0].id],
            },
            user,
        )
    )
    assert response.status_code == 200, response.data
    assert response.data["already_installed"] == {"count": 0, "targets": 1}


def test_installed_search_matches_package_version_provider_and_machine(
    assets, user, api_rf, monkeypatch
):
    """The installed list is searchable by everything a human types.

    Filtering by machine id alone was useless: users arrive with a package
    name, a version fragment or a machine name. Every word of the query has
    to match (somewhere), so "winget edge" finds the winget row of Edge only.
    """

    edge = PkgPackage.objects.create(
        manager="winget", package_id="Microsoft.Edge", name="Microsoft Edge"
    )
    git = PkgPackage.objects.create(
        manager="winget", package_id="Git.Git", name="Git"
    )
    libc = PkgPackage.objects.create(manager="apt", package_id="libc6", name="libc6")
    rows = [
        (assets[0], edge, "Microsoft.Edge", "Microsoft Edge", "159.0.4402.78", "winget"),
        (assets[1], git, "Git.Git", "Git", "2.44.0", "winget"),
        (assets[2], libc, "libc6", "libc6", "2.36-9", "apt"),
    ]
    for asset, package, identifier, name, version, manager in rows:
        PkgInstalled.objects.create(
            asset=asset,
            package=package,
            package_identifier=identifier,
            name=name,
            manager=manager,
            installed_version=version,
            available_version="",
            is_upgradable=False,
        )

    monkeypatch.setattr(views, "visible_asset_ids_for", lambda request: None)
    view = views.PkgInstalledViewSet()

    def search(value):
        view.request = _get_request(
            view, api_rf, f"/pkgmgr/installed/?search={value}", user
        )
        return set(view.get_queryset().values_list("package_identifier", flat=True))

    # provider id, catalog display name, version fragment, machine name
    assert search("Microsoft.Edge") == {"Microsoft.Edge"}
    assert search("microsoft edge") == {"Microsoft.Edge"}
    assert search("4402") == {"Microsoft.Edge"}
    assert search(assets[1].name) == {"Git.Git"}
    # every word must match: this is not a plain OR of the whole string
    assert search("winget edge") == {"Microsoft.Edge"}
    assert search("winget libc6") == set()
    # a term that matches nothing is empty, not an error
    assert search("definitely-not-installed") == set()

    # the machine filter accepts a name, not only a numeric id
    view.request = _get_request(
        view, api_rf, f"/pkgmgr/installed/?asset={assets[2].name[:5]}", user
    )
    assert set(view.get_queryset().values_list("package_identifier", flat=True)) == {
        "libc6"
    }
    view.request = _get_request(
        view, api_rf, f"/pkgmgr/installed/?asset={assets[1].pk}", user
    )
    assert set(view.get_queryset().values_list("package_identifier", flat=True)) == {
        "Git.Git"
    }

    # a pathological query stays bounded instead of building a huge OR tree
    many = " ".join(f"term{index}" for index in range(40))
    assert search(many) == set()


def test_pending_result_blocks_retry_and_only_failed_assets_are_selected(assets):
    job = PkgJob.objects.create(
        type="upgrade_all",
        manager="apt",
        target_type="machine",
        target_ids=[assets[0].id, assets[1].id],
        asset_ids=[assets[0].id, assets[1].id],
        status="pending",
    )
    build_deployment_packages(job, {"LIN": None})
    results = list(Result.objects.filter(package__in=job.deployment_packages.all()))
    by_asset = {result.asset_id: result for result in results}
    by_asset[assets[0].id].status = 3
    by_asset[assets[0].id].save()
    by_asset[assets[1].id].status = 0
    by_asset[assets[1].id].save()
    assert refresh_job_status(job) == "partial"
    assert failed_asset_ids_for_retry(job) == [assets[0].id]

    by_asset[assets[1].id].status = 1
    by_asset[assets[1].id].save()
    assert refresh_job_status(job) == "assigned"
    with pytest.raises(PendingResultsError):
        failed_asset_ids_for_retry(job)


def test_cleanup_preserves_jobless_repository_package_with_pending_result(assets, db):
    from extensions.pkgmgr.cleanup import cleanup_packages

    package = Package.objects.create(
        name="PkgMgr repo 99 LIN",
        description="repository rollout",
        target_os="LIN",
    )
    Package.objects.filter(pk=package.pk).update(
        date_created=timezone.now() - timedelta(days=90)
    )
    result = Result.objects.create(
        package=package, asset=assets[0], name="PkgMgr repo 99 LIN", status=1
    )
    dry = cleanup_packages(retention_days=14, dry_run=True)
    assert dry["packages_deleted"] == 0
    assert dry["packages_skipped_pending"] == 1
    wet = cleanup_packages(retention_days=14)
    assert wet["packages_deleted"] == 0
    assert Package.objects.filter(pk=package.pk).exists()

    result.status = 0
    result.save()
    cleaned = cleanup_packages(retention_days=14)
    assert cleaned["packages_deleted"] == 1
    assert not Package.objects.filter(pk=package.pk).exists()


def test_cleanup_dry_run_counts_eligible_job_and_does_not_delete(assets, db):
    from extensions.pkgmgr.cleanup import cleanup_packages

    job = PkgJob.objects.create(
        type="upgrade_all",
        manager="apt",
        target_type="machine",
        target_ids=[assets[0].id],
        asset_ids=[assets[0].id],
        status="pending",
    )
    build_deployment_packages(job, {"LIN": None})
    Result.objects.filter(package__in=job.deployment_packages.all()).update(status=0)
    PkgJob.objects.filter(pk=job.pk).update(
        status="done", created_at=timezone.now() - timedelta(days=90)
    )
    stats = cleanup_packages(retention_days=14, dry_run=True)
    assert stats["packages_deleted"] == 1
    assert stats["jobs_deleted"] == 1
    assert PkgJob.objects.filter(pk=job.pk).exists()


def test_preview_rejects_group_membership_change_before_creating_anything(assets, user, api_rf):
    group = AssetGroup.objects.create(name="preview-group", user=user)
    group.assets.set([assets[0]])
    payload = {
        "type": "upgrade_all",
        "package_id": "",
        "manager": "apt",
        "target_type": "asset_group",
        "target_ids": [group.id],
    }
    view = views.PkgJobViewSet()
    preview_response = view.preview(_request(api_rf, payload, user))
    assert preview_response.status_code == 200
    preview = preview_response.data
    group.assets.add(assets[1])
    response = view.create(
        _request(api_rf, {**payload, **_confirmation(preview)}, user)
    )
    assert response.status_code == 409
    assert PkgJob.objects.count() == 0
    assert Package.objects.count() == 0


def test_preview_rejects_same_union_with_different_per_os_map(assets, user, api_rf):
    package = PkgPackage.objects.create(
        manager="brew",
        package_id="brew-pkg",
        close_before_install=True,
        process_list="brew-service",
    )
    PkgInstalled.objects.create(
        asset=assets[0],
        package=package,
        package_identifier=package.package_id,
        manager="brew",
        is_upgradable=True,
    )
    payload = {
        "type": "upgrade_all",
        "package_id": "",
        "manager": "brew",
        "target_type": "machine",
        "target_ids": [assets[0].id],
    }
    view = views.PkgJobViewSet()
    preview = view.preview(_request(api_rf, payload, user)).data
    assert preview["close_processes"] == ["brew-service"]
    assert preview["close_processes_by_os"]["LIN"] == ["brew-service"]
    assets[0].osname = "macOS"
    assets[0].save()
    response = view.create(_request(api_rf, {**payload, **_confirmation(preview)}, user))
    assert response.status_code == 409
    assert PkgJob.objects.count() == 0


def test_search_deploy_new_install_uses_exact_catalog_close_metadata(assets, user, api_rf, monkeypatch):
    PkgPackage.objects.create(
        manager="apt",
        package_id="new-package",
        close_before_install=True,
        process_list="new-process",
    )
    payload = {
        "type": "install",
        "package_id": "new-package",
        "manager": "apt",
        "target_type": "machine",
        "target_ids": [assets[0].id],
    }
    view = views.PkgJobViewSet()
    preview = view.preview(_request(api_rf, payload, user)).data
    assert preview["close_processes_by_os"]["LIN"] == ["new-process"]
    assert not PkgInstalled.objects.filter(package__package_id="new-package").exists()
    monkeypatch.setattr(
        views, "_build_and_assign", lambda job, request, context=None: None
    )
    response = view.create(_request(api_rf, {**payload, **_confirmation(preview)}, user))
    assert response.status_code == 201, response.data
    assert PkgJob.objects.get().close_processes == ["new-process"]


def test_machine_scope_automation_creates_only_scoped_per_manager_job(assets, monkeypatch):
    from extensions.pkgmgr import automation_task, cleanup, ingestion

    settings = PkgSettings.load()
    settings.auto_upgrade_enabled = True
    settings.auto_upgrade_scope_type = "machine"
    settings.auto_upgrade_scope_ids = [assets[0].id]
    settings.save()
    for asset in assets[:2]:
        PkgMachineState.objects.create(
            asset=asset,
            manager="apt",
            pm_available=True,
            pending_upgrade_count=1,
            last_error="",
        )
    monkeypatch.setattr(ingestion, "ingest_all_stale", lambda *args, **kwargs: 0)
    monkeypatch.setattr(ingestion, "prune_stale", lambda *args, **kwargs: 0)
    monkeypatch.setattr(services, "runner_entries_for", lambda ids, manager="", groups=None: {"LIN": None})
    monkeypatch.setattr(
        cleanup,
        "cleanup_packages",
        lambda *args, **kwargs: {"packages_deleted": 0},
    )
    result = automation_task.run_auto_upgrade()
    assert result["created"] == 1
    job = PkgJob.objects.get(automated=True)
    assert job.asset_ids == [assets[0].id]
    assert job.manager == "apt"


def test_inventory_scheduler_is_always_active_and_separate(db):
    from automation.scheduler.models import Scheduler
    from extensions.pkgmgr.automation_task import (
        INVENTORY_TASK_NAME,
        TASK_NAME,
        sync_scheduler_row,
    )

    settings = PkgSettings.load()
    settings.auto_upgrade_enabled = False
    settings.save()
    sync_scheduler_row(settings)
    inventory = Scheduler.objects.get(name=INVENTORY_TASK_NAME)
    automatic = Scheduler.objects.get(name=TASK_NAME)
    assert inventory.active is True
    assert inventory.recurrence == "hourly"
    assert automatic.active is False
    assert inventory.name != automatic.name


def test_job_serializer_uses_prefetch_cache_without_per_job_queries(db):
    for index in range(7):
        job = PkgJob.objects.create(
            type="upgrade_all",
            target_type="machine",
            target_ids=[index + 1],
            asset_ids=[index + 1],
        )
        package = Package.objects.create(
            name=f"PkgMgr job {job.id} LIN",
            description="query regression",
            target_os="LIN",
        )
        job.deployment_packages.add(package)
    jobs = list(PkgJob.objects.prefetch_related("deployment_packages").order_by("id"))
    with CaptureQueriesContext(connection) as queries:
        data = PkgJobSerializer(jobs, many=True).data
    assert len(data) == 7
    assert len(queries.captured_queries) == 0


def test_dashboard_is_aggregate_only_and_avoids_payload_and_distinct_ordering(
    assets, user, api_rf, monkeypatch
):
    PkgSettings.load()
    monkeypatch.setattr(views, "visible_asset_ids_for", lambda request: None)
    original_load = PkgSettings.load
    calls = []

    def counted_load():
        calls.append(1)
        return original_load()

    monkeypatch.setattr(PkgSettings, "load", classmethod(lambda cls: counted_load()))
    view = views.PkgmgrDashboardView()
    request = _get_request(view, api_rf, "/pkgmgr/dashboard/", user)
    with CaptureQueriesContext(connection) as queries:
        response = view.get(request)
    assert response.status_code == 200
    assert "machines_detail" not in response.data
    assert len(calls) == 1
    sql = "\n".join(query["sql"] for query in queries.captured_queries)
    assert "last_payload" not in sql
    for query in queries.captured_queries:
        if "SELECT DISTINCT" in query["sql"].upper():
            assert "ORDER BY" not in query["sql"].upper()


def test_foreign_file_manager_row_is_never_collected_by_pkgmgr(assets, db, tmp_path):
    from filemanager.models import FileManager
    from extensions.pkgmgr.cleanup import cleanup_packages
    from extensions.pkgmgr.storage import store_script

    foreign = FileManager.objects.create(
        name="linux/runner.sh",
        filesize=1,
        mimetype="text/plain",
        linked_model="DeploymentAction",
    )
    FileManager.objects.filter(pk=foreign.pk).update(
        created_at=timezone.now() - timedelta(hours=3)
    )
    with override_settings(MEDIA_ROOT=str(tmp_path)):
        store_script("linux/runner.sh")
        cleanup_packages(retention_days=14, dry_run=True)
    assert FileManager.objects.filter(pk=foreign.pk).exists()


def test_brew_partial_failure_preserves_previous_index(db, tmp_path, monkeypatch):
    from extensions.pkgmgr import services as index_services

    media = tmp_path / "media"
    index = media / "pkgmgr" / "brew-index.json"
    index.parent.mkdir(parents=True)
    index.write_bytes(b"old-index")

    def fake_download(url, dest, max_bytes=None):
        if "cask" in url:
            raise OSError("cask unavailable")
        dest.write_text(json.dumps([{"name": "formula", "versions": {"stable": "1"}}]))

    monkeypatch.setattr(index_services, "_download_file", fake_download)
    with override_settings(MEDIA_ROOT=str(media)):
        ok, message = index_services.refresh_brew_index()
    assert not ok
    assert "partial" in message.lower()
    assert index.read_bytes() == b"old-index"


def test_http_dispatch_preview_is_side_effect_free(assets, api_rf):
    admin = User.objects.create_superuser("preview-admin", "admin@example.com", "pw")
    payload = {
        "type": "upgrade_all",
        "package_id": "",
        "manager": "apt",
        "target_type": "machine",
        "target_ids": [assets[0].id],
    }
    request = api_rf.post("/pkgmgr/jobs/preview/", payload, format="json")
    force_authenticate(request, admin)
    response = views.PkgJobViewSet.as_view({"post": "preview"})(request)
    assert response.status_code == 200, response.data
    assert set(response.data) == {
        "asset_ids",
        "target_count",
        "close_processes",
        "close_processes_by_os",
        "already_installed",
        "package_id_known",
    }
    assert PkgJob.objects.count() == 0
    assert Package.objects.count() == 0


def test_http_machine_asset_filter_returns_all_manager_states(assets, api_rf):
    admin = User.objects.create_superuser("machine-admin", "machine@example.com", "pw")
    for manager in ("apt", "flatpak"):
        PkgMachineState.objects.create(asset=assets[0], manager=manager, pm_available=True)
    request = api_rf.get("/pkgmgr/machines/", {"asset": assets[0].id})
    force_authenticate(request, admin)
    response = views.PkgMachineStateViewSet.as_view({"get": "list"})(request)
    assert response.status_code == 200, response.data
    assert isinstance(response.data, list)
    assert {row["manager"] for row in response.data} == {"apt", "flatpak"}


def test_job_results_requires_core_result_permission(assets, user, api_rf):
    from django.contrib.auth.models import Permission

    job = PkgJob.objects.create(
        type="upgrade_all",
        target_type="machine",
        target_ids=[assets[0].id],
        asset_ids=[assets[0].id],
        created_by=user,
    )
    user.user_permissions.add(Permission.objects.get(codename="view_pkgjob"))
    request = api_rf.get(f"/pkgmgr/jobs/{job.id}/results/")
    force_authenticate(request, user)
    response = views.PkgJobViewSet.as_view({"get": "results"})(request, pk=job.id)
    assert response.status_code == 403


def test_dashboard_top_packages_are_per_manager_distinct_and_disabled(
    assets, user, api_rf, monkeypatch
):
    apt = PkgPackage.objects.create(manager="apt", package_id="shared", name="APT shared")
    flatpak = PkgPackage.objects.create(
        manager="flatpak", package_id="shared", name="Flatpak shared"
    )
    for asset, package, manager in (
        (assets[0], apt, "apt"),
        (assets[1], apt, "apt"),
        (assets[0], flatpak, "flatpak"),
    ):
        PkgInstalled.objects.create(
            asset=asset,
            package=package,
            package_identifier="shared",
            manager=manager,
            is_upgradable=True,
        )
        PkgMachineState.objects.get_or_create(
            asset=asset,
            manager=manager,
            defaults={"pm_available": True, "pending_upgrade_count": 1},
        )
    monkeypatch.setattr(views, "visible_asset_ids_for", lambda request: None)
    view = views.PkgmgrDashboardView()
    request = _get_request(view, api_rf, "/pkgmgr/dashboard/", user)
    response = view.get(request)
    assert response.data["top_packages_by_manager"]["apt"][0]["count"] == 2
    assert response.data["top_packages_by_manager"]["flatpak"][0]["count"] == 1

    settings = PkgSettings.load()
    settings.disabled_managers = ["flatpak"]
    settings.save()
    response = view.get(request)
    assert "flatpak" not in response.data["managers"]
    assert "flatpak" not in response.data["top_packages_by_manager"]
    assert "flatpak" not in response.data["managers_with_data"]


def test_long_ids_have_short_core_names_and_overlong_commands_fail_first(assets):
    package_id = "a" * 110
    PkgPackage.objects.create(manager="apt", package_id=package_id)
    job = PkgJob.objects.create(
        type="install",
        package_id=package_id,
        manager="apt",
        target_type="machine",
        target_ids=[assets[0].id],
        asset_ids=[assets[0].id],
    )
    packages = build_deployment_packages(job, {"LIN": None})
    package = packages[0]
    result = Result.objects.get(package=package)
    assert len(package.name) <= 128
    assert len(result.name) <= 128
    assert package_id in package.description
    assert job.package_id == package_id
    assert job.result_summary["package_id"] == package_id

    too_long = "b" * 255
    PkgPackage.objects.create(manager="apt", package_id=too_long)
    blocked = PkgJob.objects.create(
        type="install",
        package_id=too_long,
        manager="apt",
        target_type="machine",
        target_ids=[assets[1].id],
        asset_ids=[assets[1].id],
    )
    before = Package.objects.count()
    with pytest.raises(ValueError, match="200"):
        build_deployment_packages(blocked, {"LIN": None})
    assert Package.objects.count() == before


def test_close_defaults_and_grace_period_are_wired(assets):
    settings = PkgSettings.load()
    settings.close_before_install_default = True
    settings.close_grace_period = 45
    settings.save()
    ingest_asset(assets[0], rows=[_row("apt", "new-package")])
    package = PkgPackage.objects.get(manager="apt", package_id="new-package")
    assert package.close_before_install is True
    package.process_list = "new-process"
    package.save()
    job = PkgJob.objects.create(
        type="install",
        package_id=package.package_id,
        manager="apt",
        target_type="machine",
        target_ids=[assets[0].id],
        asset_ids=[assets[0].id],
    )
    command = services.runner_command(job, "LIN", settings_obj=settings)
    assert "-CloseGracePeriodSeconds 45" in command
    assert len(command) <= 200

    serializer = PkgPackageSerializer(
        data={"package_id": "serial-package", "manager": "apt"}
    )
    assert serializer.is_valid(), serializer.errors
    assert serializer.save().close_before_install is True


def test_arch_rollout_description_and_response_require_full_syu(assets, user, api_rf, tmp_path):
    from extensions.pkgmgr.models import PkgRepository

    repo = PkgRepository.objects.create(
        name="arch-repo",
        manager="pacman",
        url="https://example.invalid/arch",
        suite="custom",
        components="main",
    )
    payload = {
        "repo_ids": [repo.id],
        "target_type": "machine",
        "target_ids": [assets[0].id],
        "override": False,
    }
    with override_settings(MEDIA_ROOT=str(tmp_path)):
        response = views.PkgmgrRepoRolloutView().post(_request(api_rf, payload, user))
    assert response.status_code == 201, response.data
    assert "pacman -Syu" in response.data["notices"][0]
    package = Package.objects.get(id=response.data["packages"][0])
    assert "pacman -Syu" in package.description
    assert "partial upgrade" in package.description


def test_brew_windows_uses_only_the_explicit_wsl_runner(db):
    from extensions.pkgmgr.services import (
        OS_WIN,
        group_assets_by_os,
        runner_command,
        runner_file_for_manager,
    )

    asset = InventoryBase.objects.create(
        name="windows-brew", uuid="windows-brew", osname="Microsoft Windows 11"
    )
    PkgMachineState.objects.create(asset=asset, manager="brew", pm_available=True)
    assert group_assets_by_os([asset.id])[OS_WIN] == [asset.id]
    assert runner_file_for_manager("brew", OS_WIN) == "win/brew-runner.ps1"

    settings = PkgSettings.load()
    brew_job = PkgJob(
        type="install",
        package_id="vim",
        manager="brew",
        target_type="machine",
        target_ids=[asset.id],
        asset_ids=[asset.id],
    )
    assert "brew-runner.ps1" in runner_command(
        brew_job, OS_WIN, close_processes=[], settings_obj=settings
    )
    winget_job = PkgJob(
        type="upgrade_all",
        package_id="",
        manager="",
        target_type="machine",
        target_ids=[asset.id],
        asset_ids=[asset.id],
    )
    command = runner_command(
        winget_job, OS_WIN, close_processes=[], settings_obj=settings
    )
    assert "pkgmgr-runner.ps1" in command
    assert "brew-runner.ps1" not in command


def test_upstream_cache_and_concrete_user_throttle(monkeypatch, api_rf, user):
    from django.core.cache import cache
    from extensions.pkgmgr.models import PkgSearchCacheEntry

    calls = []
    payload = [{"PackageIdentifier": "vim", "Name": "Vim"}]
    monkeypatch.setattr(
        services,
        "upstream_search",
        lambda manager, query: calls.append((manager, query)) or payload,
    )
    cache.clear()
    assert services.cached_upstream_search("apt", "cache-test") == payload
    # Clearing process-local LocMem cannot evict the shared DB entry.
    cache.clear()
    assert services.cached_upstream_search("apt", "cache-test") == payload
    assert len(calls) == 1
    assert PkgSearchCacheEntry.objects.count() == 1

    throttle = views.PkgmgrSearchThrottle()
    assert throttle.num_requests == 10
    other = User.objects.create_user("other-throttle-user")
    first = api_rf.get("/pkgmgr/search/")
    first.user = user
    second = api_rf.get("/pkgmgr/search/")
    second.user = other
    for _ in range(10):
        assert throttle.allow_request(first, None)
    assert not throttle.allow_request(first, None)
    assert 1 <= throttle.wait() <= 60
    assert throttle.allow_request(second, None)


def test_http_body_cap_is_enforced():
    import io
    from extensions.pkgmgr.storage import DownloadTooLarge, read_bounded

    with pytest.raises(DownloadTooLarge):
        read_bounded(io.BytesIO(b"x" * 11), max_bytes=10)
    assert read_bounded(io.BytesIO(b"x" * 10), max_bytes=10) == b"x" * 10


def test_hourly_poll_reads_core_fields_and_skips_unchanged_prefetch(assets, monkeypatch):
    from asset.inventory_field.models import InventoryField
    from asset.inventory_section.models import InventorySection
    from inventory.field.models import Field
    from inventory.section.models import Section
    from inventory.template.models import Template
    from extensions.pkgmgr import ingestion

    template = Template.objects.create(name="pkgmgr-test-template", os="DEB")
    section = Section.objects.create(
        name="PkgMgr LIN", target="collector", template=template
    )
    fields = {}
    for template_name, key in ingestion.FIELD_KEYS.items():
        fields[key] = Field.objects.create(
            section=section, name=template_name, retrieval_value=key
        )

    def add_inventory(row):
        inventory = InventorySection.objects.create(
            base=assets[0], template_section=section
        )
        for key, value in row.items():
            InventoryField.objects.create(
                inventory_section=inventory,
                template_field=fields[key],
                value=str(value),
            )
        return inventory

    inventory = add_inventory(
        {
            "id": "vim",
            "manager": "apt",
            "manager_available": "True",
            "manager_version": "3.1",
            "manager_error": "",
            "is_upgradable": "True",
        }
    )
    assert ingestion.ingest_all_stale() == 1
    state = PkgMachineState.objects.get(asset=assets[0], manager="apt")
    assert state.last_inventory_id == inventory.id
    assert state.pm_version == "3.1"
    assert state.pm_available is True
    assert PkgInstalled.objects.filter(asset=assets[0], package_identifier="vim").exists()

    def unexpected_prefetch(asset):
        raise AssertionError("unchanged asset reached field prefetch")

    monkeypatch.setattr(ingestion, "get_package_row_entries", unexpected_prefetch)
    assert ingestion.ingest_all_stale() == 0


def _forbid_queryset_streaming(monkeypatch):
    """Fail tests which reintroduce unbounded QuerySet.iterator() scans."""

    from django.db.models.query import QuerySet

    def unexpected_iterator(*args, **kwargs):
        raise AssertionError("dashboard must use bounded SQL queries, not iterator()")

    monkeypatch.setattr(QuerySet, "iterator", unexpected_iterator)


def _response_rows(response):
    if isinstance(response.data, dict):
        return response.data.get("results", [])
    return response.data


def test_public_package_id_regex_aliases_share_the_combined_expression():
    from extensions.pkgmgr import ingestion, validation

    assert validation.SAFE_TOKEN_RE is validation.SAFE_ID_RE
    assert ingestion.SAFE_ID_RE is validation.SAFE_ID_RE
    assert ingestion.SAFE_TOKEN_RE is validation.SAFE_ID_RE
    for expression in (validation.SAFE_TOKEN_RE, validation.SAFE_ID_RE, ingestion.SAFE_ID_RE):
        assert expression.fullmatch("@scope/pkg")
        assert expression.fullmatch("name+test")
        assert not expression.fullmatch("../../tmp/x")
        assert not expression.fullmatch("@scope/../x")


def test_dashboard_bucket_counts_are_one_sql_aggregate_and_match_drilldown(
    db, user, api_rf, monkeypatch
):
    PkgSettings.load()
    monkeypatch.setattr(views, "visible_asset_ids_for", lambda request: None)
    now = timezone.now()
    assets = [
        InventoryBase.objects.create(
            name=f"bucket-{index}",
            uuid=f"bucket-{index}",
            osname="Debian GNU/Linux",
        )
        for index in range(7)
    ]
    states = []
    # Six available assets put exactly one asset in each global bucket.  The
    # lt_10 asset deliberately has apt=0 and flatpak=5; per-provider bucketing
    # would incorrectly count it in both no_updates and lt_5 as well.
    for index, pending in enumerate((0, 4, 5, 10, 20, 50)):
        if pending == 5:
            states.extend(
                [
                    PkgMachineState(
                        asset=assets[index], manager="apt", pm_available=True,
                        pending_upgrade_count=0, last_scan=now - timedelta(hours=3),
                    ),
                    PkgMachineState(
                        asset=assets[index], manager="flatpak", pm_available=True,
                        pending_upgrade_count=5, last_scan=now - timedelta(hours=2),
                    ),
                    PkgMachineState(
                        asset=assets[index], manager="snap", pm_available=False,
                        pending_upgrade_count=99, last_scan=now - timedelta(hours=1),
                    ),
                ]
            )
        else:
            states.append(
                PkgMachineState(
                    asset=assets[index], manager="apt", pm_available=True,
                    pending_upgrade_count=pending, last_scan=now,
                )
            )
    # An unavailable-only asset is not evidence of updates or availability and
    # must not leak into any of the six global update-status buckets.
    states.append(
        PkgMachineState(
            asset=assets[6], manager="apt", pm_available=False,
            pending_upgrade_count=100, last_scan=now,
        )
    )
    PkgMachineState.objects.bulk_create(states)
    mixed = assets[2]
    available_last_scan = now - timedelta(hours=2)

    _forbid_queryset_streaming(monkeypatch)
    view = views.PkgmgrDashboardView()
    request = _get_request(view, api_rf, "/pkgmgr/dashboard/", user)
    with CaptureQueriesContext(connection) as queries:
        response = view.get(request)
    assert response.status_code == 200
    assert response.data["machines"] == {
        "no_updates": 1,
        "lt_5": 1,
        "lt_10": 1,
        "lt_20": 1,
        "lt_50": 1,
        "gte_50": 1,
    }
    aggregate_sql = [
        query["sql"] for query in queries.captured_queries
        if "pkgmgr_dashboard_asset_totals" in query["sql"]
    ]
    assert len(aggregate_sql) == 1
    assert aggregate_sql[0].upper().count("SUM(CASE WHEN") == 6

    drilldown = views.PkgmgrDashboardMachinesView()
    path = f"/pkgmgr/dashboard/machines/?asset={mixed.id}&bucket=lt_10"
    response = drilldown.get(_get_request(drilldown, api_rf, path, user))
    rows = _response_rows(response)
    assert len(rows) == 1
    assert rows[0]["asset"] == mixed.id
    assert rows[0]["pending_upgrade_count"] == 5
    assert rows[0]["last_scan"] == available_last_scan

    # The same asset must not also appear in the global no_updates drill-down.
    path = f"/pkgmgr/dashboard/machines/?asset={mixed.id}&bucket=no_updates"
    response = drilldown.get(_get_request(drilldown, api_rf, path, user))
    assert _response_rows(response) == []


def test_dashboard_global_top_ten_is_independent_and_all_rankings_are_sql_bounded(
    db, user, api_rf, monkeypatch
):
    from extensions.pkgmgr.models import MANAGER_ORDER

    settings = PkgSettings.load()
    settings.disabled_managers = []
    settings.save()
    monkeypatch.setattr(views, "visible_asset_ids_for", lambda request: None)
    assets = [
        InventoryBase.objects.create(
            name=f"top-{index}", uuid=f"top-{index}", osname="Debian GNU/Linux"
        )
        for index in range(20)
    ]
    installed_rows = []
    for manager, provider_assets in (("apt", assets[:10]), ("flatpak", assets[10:])):
        # Ten packages per provider have count=10.  "combined" has count=9 in
        # each provider and is therefore #11 in both provider-specific lists.
        for package_index in range(10):
            package = PkgPackage.objects.create(
                manager=manager,
                package_id=f"{manager}-{package_index:02d}",
                name=f"{manager} package {package_index:02d}",
            )
            for asset in provider_assets:
                installed_rows.append(
                    PkgInstalled(
                        asset=asset, package=package, manager=manager,
                        package_identifier=package.package_id, name=package.name,
                        is_upgradable=True,
                    )
                )
        combined = PkgPackage.objects.create(
            manager=manager, package_id="combined", name="Combined package"
        )
        for asset in provider_assets[:9]:
            installed_rows.append(
                PkgInstalled(
                    asset=asset, package=combined, manager=manager,
                    package_identifier="combined", name="Combined package",
                    is_upgradable=True,
                )
            )
    PkgInstalled.objects.bulk_create(installed_rows)
    source_row_count = len(installed_rows)

    _forbid_queryset_streaming(monkeypatch)
    view = views.PkgmgrDashboardView()
    request = _get_request(view, api_rf, "/pkgmgr/dashboard/", user)
    with CaptureQueriesContext(connection) as queries:
        response = view.get(request)
    assert response.status_code == 200

    # Across disjoint asset sets, combined has 18 distinct assets: higher than
    # every provider-top package's global count of 10.  Flattening provider top
    # tens would omit it completely.
    top = response.data["top_packages"]
    assert len(top) == 20
    assert top[0]["package_identifier"] == "combined"
    # the chart label is the stable package identifier, not a display name
    assert top[0]["name"] == "combined"
    assert top[0]["count"] == 18
    assert top[0]["manager"] == ""
    assert len({row["package_identifier"] for row in top}) == 20
    ranking_keys = [(-row["count"], row["package_identifier"]) for row in top]
    assert ranking_keys == sorted(ranking_keys)
    for manager in ("apt", "flatpak"):
        provider_top = response.data["top_packages_by_manager"][manager]
        # ten provider packages plus "combined": the data set is the bound,
        # not the twenty-row cap
        assert len(provider_top) == 11
        # with the wider twenty-row list "combined" (rank 11 inside its
        # provider, count 9) is included again - the global ranking must still
        # show the union count 18, not a single provider's 9
        combined_rows = [
            row for row in provider_top if row["package_identifier"] == "combined"
        ]
        assert [row["count"] for row in combined_rows] == [9]

    normalized_queries = [
        "".join(query["sql"].lower().split()) for query in queries.captured_queries
    ]
    top_queries = [
        sql for sql in normalized_queries
        if "pkgmgr_pkginstalled" in sql
        and "groupby" in sql
        and "count(distinct" in sql
        and "limit20" in sql
    ]
    # One global query plus at most one per enabled provider, independent of
    # the 218 grouped source rows.  Every ranking is limited by SQL to ten.
    assert len(top_queries) == len(MANAGER_ORDER) + 1
    returned_top_rows = len(top) + sum(
        len(rows) for rows in response.data["top_packages_by_manager"].values()
    )
    assert source_row_count == 218
    assert returned_top_rows == 42
    assert len(top_queries) < returned_top_rows < source_row_count


def test_dashboard_top_ten_groups_one_package_per_identifier(
    db, user, api_rf, monkeypatch
):
    """A versioned display name must not split one package into two entries.

    winget reports "IrfanView 4.70 (64-bit)" and "IrfanView 4.72 (64-bit)" for
    the same IrfanView.IrfanView package, so grouping by name produced one bar
    per installed version and undercounted the fleet.
    """

    settings = PkgSettings.load()
    settings.disabled_managers = []
    settings.save()
    monkeypatch.setattr(views, "visible_asset_ids_for", lambda request: None)
    machines = [
        InventoryBase.objects.create(
            name=f"irfan-{index}", uuid=f"irfan-{index}", osname="Microsoft Windows 11 Pro"
        )
        for index in range(3)
    ]
    # one catalog row (manager + package_id is unique); the display *name* is
    # per installation and carries the build number, which is exactly why the
    # chart must not group by it
    package = PkgPackage.objects.create(
        manager="winget", package_id="IrfanView.IrfanView", name="IrfanView"
    )
    PkgInstalled.objects.bulk_create(
        [
            PkgInstalled(
                asset=machines[0], package=package, manager="winget",
                package_identifier="IrfanView.IrfanView",
                name="IrfanView 4.70 (64-bit)", installed_version="4.70",
                is_upgradable=True,
            ),
            PkgInstalled(
                asset=machines[1], package=package, manager="winget",
                package_identifier="IrfanView.IrfanView",
                name="IrfanView 4.72 (64-bit)", installed_version="4.72",
                is_upgradable=True,
            ),
            PkgInstalled(
                asset=machines[2], package=package, manager="winget",
                package_identifier="IrfanView.IrfanView",
                name="IrfanView 4.72 (64-bit)", installed_version="4.72",
                is_upgradable=True,
            ),
        ]
    )

    view = views.PkgmgrDashboardView()
    request = _get_request(view, api_rf, "/pkgmgr/dashboard/", user)
    response = view.get(request)
    assert response.status_code == 200
    top = response.data["top_packages"]
    assert len(top) == 1
    assert top[0]["package_identifier"] == "IrfanView.IrfanView"
    # the bar is labelled with the stable package name, not a build number
    assert top[0]["name"] == "IrfanView.IrfanView"
    assert top[0]["count"] == 3


def test_dashboard_exposes_the_installed_extension_version(
    api_rf, user, assets, monkeypatch
):
    """The console compares this value against the latest GitHub release."""

    view = views.PkgmgrDashboardView()
    request = _get_request(view, api_rf, "/pkgmgr/dashboard/", user)

    # The registry lookup is best-effort: an unknown or unreadable registry
    # must degrade to an empty string instead of breaking the dashboard.
    monkeypatch.setattr(views, "_installed_extension_version", lambda: "")
    response = view.get(request)
    assert response.status_code == 200
    assert response.data["installed_version"] == ""

    monkeypatch.setattr(views, "_installed_extension_version", lambda: "1.2.3")
    response = view.get(request)
    assert response.status_code == 200
    assert response.data["installed_version"] == "1.2.3"


def test_installed_extension_version_never_raises(db, monkeypatch):
    """The dashboard calls this on every request, so it must never raise."""

    from pathlib import Path

    from django.apps import apps as django_apps

    def boom(*args, **kwargs):
        raise LookupError("no registry")

    # Registry unusable: the manifest on disk still answers.
    monkeypatch.setattr(django_apps, "get_model", boom)
    assert views._installed_extension_version() != ""

    # Manifest unusable too: empty string, still no exception.
    def broken_read_text(self, *args, **kwargs):
        raise OSError("unreadable")

    monkeypatch.setattr(Path, "read_text", broken_read_text)
    assert views._installed_extension_version() == ""


def test_installed_version_prefers_the_manifest_over_a_stale_registry(
    db, monkeypatch
):
    """The registry row keeps the version recorded at install time.

    Deploying new files without reinstalling the extension leaves that row
    behind (observed: files at 1.1.0, registry at 0.1.0), which would make the
    dashboard notice fire forever. The manifest next to the app ships with the
    deployed code, so it wins; the registry is only a fallback.
    """

    import json as jsonlib
    from pathlib import Path

    manifest = Path(views.__file__).resolve().parent / "extension.json"
    expected = jsonlib.loads(manifest.read_text(encoding="utf-8"))["version"]
    assert views._installed_extension_version() == expected

    from django.apps import apps as django_apps

    real_get_model = django_apps.get_model

    class _Row:
        version = "0.0.1"

    class _Manager:
        def filter(self, **kwargs):
            return self

        def first(self):
            return _Row()

    class _FakeModel:
        objects = _Manager()

    def fake_get_model(app_label, model_name=None, *args, **kwargs):
        if app_label == "extension":
            return _FakeModel
        return real_get_model(app_label, model_name, *args, **kwargs)

    # Manifest wins even when the registry disagrees.
    monkeypatch.setattr(django_apps, "get_model", fake_get_model)
    assert views._installed_extension_version() == expected


def test_settings_payload_includes_the_installed_version(api_rf, user, db):
    view = views.PkgSettingsView()
    request = _get_request(view, api_rf, "/pkgmgr/settings/", user)
    response = view.get(request)
    assert response.status_code == 200
    assert response.data["installed_version"] == views._installed_extension_version()
    # read-only: the PATCH response carries it too, and saving must not choke
    # on the extra key (it is not a serializer field).
    patch_request = view.initialize_request(
        api_rf.patch("/pkgmgr/settings/", {}, format="json")
    )
    patch_request.user = user
    response = view.patch(patch_request)
    assert response.status_code == 200
    assert response.data["installed_version"] == views._installed_extension_version()


def test_by_manager_chart_counts_only_available_managers(assets, user, api_rf, monkeypatch):
    """A provider that is "not available" on a machine has no packages there.

    Counting those machines overstates coverage in the dashboard pie, so the
    aggregate only includes states whose manager is actually available. Assets
    without a manager keep their existing none/unknown buckets.
    """

    PkgMachineState.objects.create(
        asset=assets[0], manager="apt", pm_available=True, pending_upgrade_count=1
    )
    PkgMachineState.objects.create(
        asset=assets[1], manager="apt", pm_available=False, last_error="apt missing"
    )
    PkgMachineState.objects.create(
        asset=assets[2], manager="apt", pm_available=False, last_error="apt missing"
    )
    PkgMachineState.objects.create(
        asset=assets[0], manager="flatpak", pm_available=True
    )
    PkgMachineState.objects.create(
        asset=assets[1], manager="", pm_available=False
    )

    monkeypatch.setattr(views, "visible_asset_ids_for", lambda request: None)
    view = views.PkgmgrDashboardView()
    request = _get_request(view, api_rf, "/pkgmgr/dashboard/", user)
    response = view.get(request)

    by_manager = response.data["by_manager"]
    assert by_manager["apt"] == 1, "only the machine where apt is available counts"
    assert by_manager["flatpak"] == 1
    # An unknown manager keeps its legacy bucket instead of vanishing.
    assert by_manager["none"] == 1
    # The frontend plots exactly these keys.
    assert set(by_manager) == {"apt", "flatpak", "none"}


def test_dashboard_coverage_counts_machines_without_any_manager(
    assets, user, api_rf, monkeypatch
):
    """The overview numbers describe machines, not providers.

    A reporting machine whose providers are all unavailable (bare Windows
    without App Installer, or any host with no supported package manager) has
    to appear in "machines reporting" *and* in the "without a package
    manager" count, because that is the number an admin acts on. The
    percentage is the share of reporting machines with at least one usable
    provider, and the disabled-provider setting must not hide a machine that
    does have one.
    """

    # assets[0]: winget usable, one upgradable package
    PkgMachineState.objects.create(
        asset=assets[0], manager="winget", pm_available=True, pending_upgrade_count=1
    )
    winget_pkg = PkgPackage.objects.create(
        manager="winget", package_id="Test.Pkg", name="Test Pkg"
    )
    PkgInstalled.objects.create(
        asset=assets[0],
        package=winget_pkg,
        package_identifier="Test.Pkg",
        manager="winget",
        name="Test Pkg",
        installed_version="1.0",
        available_version="2.0",
        is_upgradable=True,
    )
    # assets[1]: reports, but no provider is usable
    PkgMachineState.objects.create(
        asset=assets[1], manager="winget", pm_available=False, last_error="no winget"
    )
    PkgMachineState.objects.create(
        asset=assets[1], manager="", pm_available=False
    )
    # assets[2]: apt usable, nothing upgradable
    PkgMachineState.objects.create(asset=assets[2], manager="apt", pm_available=True)
    # assets[3] never reported and must not be counted at all

    monkeypatch.setattr(views, "visible_asset_ids_for", lambda request: None)
    view = views.PkgmgrDashboardView()
    request = _get_request(view, api_rf, "/pkgmgr/dashboard/", user)
    response = view.get(request)

    coverage = response.data["coverage"]
    assert coverage["machines_reporting"] == 3
    assert coverage["machines_with_manager"] == 2
    assert coverage["machines_without_manager"] == 1
    assert coverage["manager_coverage_percent"] == 66.7
    assert coverage["machines_with_updates"] == 1
    assert coverage["pending_upgrades"] == 1

    # Disabling the provider does not turn assets[0] into a machine without a
    # package manager: coverage describes the machine, the pies describe what
    # the extension currently collects.
    settings_row = PkgSettings.load()
    settings_row.disabled_managers = ["winget"]
    settings_row.save()
    request = _get_request(view, api_rf, "/pkgmgr/dashboard/", user)
    response = view.get(request)
    coverage = response.data["coverage"]
    assert coverage["machines_with_manager"] == 2
    assert coverage["machines_without_manager"] == 1


def test_storage_failure_names_the_media_root():
    """An unwritable file store must not surface as an opaque failure.

    Package creation stores the runner script through the core FileManager; on
    an apt install MEDIA_ROOT is often root-owned while the API runs as a
    service user, so the write fails. The message has to say what to fix.
    """

    from extensions.pkgmgr import storage

    class _FailingFile:
        def save(self, name, content, save=True):
            raise PermissionError(13, "Permission denied")

    class _Handle:
        file = _FailingFile()

    with pytest.raises(storage.StorageWriteError) as excinfo:
        storage._save_stored_file(_Handle(), "pkgmgr-runner.ps1", b"x")
    message = str(excinfo.value)
    assert "pkgmgr-runner.ps1" in message
    assert "MEDIA_ROOT=" in message
    assert "must be writable by the API service user" in message


def test_job_build_error_report_includes_the_reason(assets, user, api_rf, monkeypatch):
    """The 500 detail carries the cause instead of "see server logs"."""

    from extensions.pkgmgr import storage

    def boom(*args, **kwargs):
        raise storage.StorageWriteError(
            "cannot store 'pkgmgr-runner.ps1' in the core file store: "
            "[Errno 13] Permission denied; MEDIA_ROOT=/srv/media must be writable"
        )

    monkeypatch.setattr(views, "_runner_entries_for", boom)
    assets[0].osname = "Microsoft Windows 11 Pro"
    assets[0].save()
    from django.contrib.auth.models import Permission

    for codename, app_label in (("add_pkgjob", "pkgmgr"), ("view_pkgjob", "pkgmgr")):
        user.user_permissions.add(
            Permission.objects.get(codename=codename, content_type__app_label=app_label)
        )
    view = views.PkgJobViewSet()
    view.action_map = {"post": "create"}
    view.action = "create"
    request = view.initialize_request(
        api_rf.post(
            "/pkgmgr/jobs/",
            {
                "type": "upgrade",
                "package_id": "angryziber.AngryIPScanner",
                "manager": "winget",
                "target_type": "machine",
                "target_ids": [assets[0].id],
                "confirmed_asset_ids": [assets[0].id],
                "confirmed_close_processes": [],
                "confirmed_close_processes_by_os": {"WIN": [], "LIN": [], "MAC": []},
            },
            format="json",
        )
    )
    request.user = user
    response = view.create(request)
    assert response.status_code == 500
    detail = str(response.data["detail"])
    assert "package creation failed:" in detail
    assert "MEDIA_ROOT=/srv/media" in detail
    assert "see server logs" not in detail


# --------------------------------------------------------------- nix provider
def test_provider_choices_are_ga_and_include_nix():
    """The provider vocabulary is the single source of truth.

    nix is a first-class provider (position: after snap, before the providers
    that used to be labelled beta), and no label advertises a beta status any
    more: dnf, pkg and brew are GA.  A label change is a schema-visible
    migration (0011), so the assertion also protects the migration's content.
    """

    from extensions.pkgmgr.models import MANAGER_ORDER

    assert MANAGER_ORDER == (
        "winget",
        "choco",
        "apt",
        "apk",
        "pacman",
        "flatpak",
        "snap",
        "nix",
        "dnf",
        "pkg",
        "brew",
    )
    labels = dict(PkgPackage.MANAGER_CHOICES)
    assert list(labels) == list(MANAGER_ORDER)
    assert labels["choco"] == "Chocolatey"
    assert labels["apk"] == "apk (Alpine)"
    assert labels["nix"] == "Nix"
    assert labels["dnf"] == "DNF (Fedora)"
    assert labels["pkg"] == "pkg (FreeBSD)"
    assert labels["brew"] == "Homebrew (macOS)"
    assert not any("beta" in str(label) for label in labels.values())

    repository_labels = dict(PkgRepository.MANAGER_CHOICES)
    # nix has no repository object to roll out; dnf keeps its entry and lost
    # the beta wording too.
    assert "nix" not in repository_labels
    assert repository_labels["dnf"] == "DNF (Fedora)"
    assert not any("beta" in str(label) for label in repository_labels.values())


def test_nix_is_an_accepted_manager_everywhere_it_is_enumerated(assets, api_rf, user):
    """Settings validation, job creation and the providers endpoint know nix."""

    settings_serializer = PkgSettingsSerializer(
        PkgSettings.load(), data={"disabled_managers": ["nix"]}, partial=True
    )
    assert settings_serializer.is_valid(), settings_serializer.errors
    settings_serializer.save()
    assert PkgSettings.load().disabled_managers == ["nix"]
    PkgSettings.objects.filter(pk=1).update(disabled_managers=[])

    bad = PkgSettingsSerializer(
        PkgSettings.load(), data={"disabled_managers": ["zypper"]}, partial=True
    )
    assert not bad.is_valid()

    PkgPackage.objects.create(manager="nix", package_id="firefox")
    job = services.create_job(
        "install", "firefox", "machine", [assets[0].id], manager="nix"
    )
    assert job.manager == "nix"
    with pytest.raises(ValueError):
        services.create_job(
            "install", "firefox", "machine", [assets[0].id], manager="zypper"
        )

    view = views.PkgmgrProvidersView()
    response = view.get(_get_request(view, api_rf, "/pkgmgr/providers/", user))
    assert response.status_code == 200
    assert "nix" in response.data["managers"]
    assert "nix" not in response.data["repository_managers"]
    # fixed provider order reaches the console unchanged
    assert response.data["managers"] == list(
        [m for m in response.data["managers"] if m]
    )


def test_nix_job_on_linux_runner_carries_the_manager_hint(assets):
    """A nix job stages the Linux runner with -Manager nix (no silent fallback)."""

    PkgPackage.objects.create(manager="nix", package_id="firefox")
    job = services.create_job(
        "install", "firefox", "machine", [assets[0].id], manager="nix"
    )
    command = services.runner_command(job, "LIN")
    assert "-Manager nix" in command
    assert len(command) <= 200
    # nix is Linux-only: the macOS runner is brew-only and Windows has no nix
    # runner at all, so the provider/OS pair is rejected instead of silently
    # producing a brew-runner or the Windows runner command.
    assert services._ensure_manager_os_compatible("nix", "LIN") is None
    with pytest.raises(ValueError):
        services._ensure_manager_os_compatible("nix", "MAC")
    with pytest.raises(ValueError):
        services._ensure_manager_os_compatible("nix", "WIN")


def test_ingested_nix_rows_feed_state_installed_rows_and_pending_counts(assets):
    """A nix collector payload behaves exactly like any other provider's."""

    rows = [
        _row(
            manager="nix",
            pid="hello",
            name="hello",
            version="2.12.1",
            available_version="2.12.2",
            is_upgradable=True,
            source="nixpkgs",
            manager_available="True",
            manager_version="2.18.1",
            manager_error="",
        ),
        _row(
            manager="nix",
            pid="ripgrep",
            name="ripgrep",
            version="14.1.0",
            source="flake",
            manager_available="True",
            manager_version="2.18.1",
            manager_error="",
        ),
    ]
    result = ingest_asset(assets[0], rows=rows)
    state = result.by_manager["nix"]
    assert state.pm_available is True
    assert state.pm_version == "2.18.1"
    assert state.pending_upgrade_count == 1

    installed = PkgInstalled.objects.filter(asset=assets[0], manager="nix")
    assert installed.count() == 2
    hello = installed.get(package_identifier="hello")
    assert hello.installed_version == "2.12.1"
    assert hello.available_version == "2.12.2"
    assert hello.is_upgradable is True
    assert hello.source == "nixpkgs"
    assert PkgPackage.objects.filter(manager="nix", package_id="hello").exists()


def test_dashboard_by_manager_and_coverage_include_a_nix_slice(
    assets, user, api_rf, monkeypatch
):
    PkgMachineState.objects.create(
        asset=assets[0], manager="nix", pm_available=True, pending_upgrade_count=2
    )
    PkgMachineState.objects.create(
        asset=assets[1], manager="apt", pm_available=True
    )
    PkgMachineState.objects.create(
        asset=assets[2], manager="nix", pm_available=False, last_error="nix missing"
    )
    package = PkgPackage.objects.create(manager="nix", package_id="hello")
    for pid in ("hello", "ripgrep"):
        PkgInstalled.objects.create(
            asset=assets[0],
            package=package,
            package_identifier=pid,
            manager="nix",
            installed_version="1.0",
            available_version="2.0",
            is_upgradable=True,
        )
    monkeypatch.setattr(views, "visible_asset_ids_for", lambda request: None)
    view = views.PkgmgrDashboardView()
    request = _get_request(view, api_rf, "/pkgmgr/dashboard/", user)
    response = view.get(request)

    by_manager = response.data["by_manager"]
    assert by_manager["nix"] == 1, "only the machine where nix is available counts"
    assert by_manager["apt"] == 1
    assert set(by_manager) == {"nix", "apt"}
    coverage = response.data["coverage"]
    assert coverage["machines_reporting"] == 3
    assert coverage["machines_with_manager"] == 2
    assert coverage["machines_with_updates"] == 1
    assert coverage["pending_upgrades"] == 2


def test_choco_and_apk_are_first_class_providers(assets, api_rf, user):
    """Chocolatey (Windows) and apk (Alpine) behave like every other provider."""

    # Both are accepted by settings validation and the providers endpoint.
    PkgSettings.objects.filter(pk=1).update(disabled_managers=[])
    view = views.PkgmgrProvidersView()
    response = view.get(_get_request(view, api_rf, "/pkgmgr/providers/", user))
    assert response.data["managers"][:4] == ["winget", "choco", "apt", "apk"]
    # neither has a repository object to roll out
    assert "choco" not in response.data["repository_managers"]
    assert "apk" not in response.data["repository_managers"]

    serializer = PkgSettingsSerializer(
        PkgSettings.load(), data={"disabled_managers": ["choco", "apk"]}, partial=True
    )
    assert serializer.is_valid(), serializer.errors
    serializer.save()
    assert sorted(PkgSettings.load().disabled_managers) == ["apk", "choco"]
    PkgSettings.objects.filter(pk=1).update(disabled_managers=[])


def test_choco_runs_through_the_windows_runner_with_a_manager_hint(assets):
    """A choco job names -Manager choco; it is Windows-only."""

    windows = InventoryBase.objects.create(
        name="WIN-CHOCO", uuid="uuid-win-choco", osname="Microsoft Windows 11 Pro"
    )
    PkgPackage.objects.create(manager="choco", package_id="7zip")
    job = services.create_job(
        "install", "7zip", "machine", [windows.id], manager="choco"
    )
    command = services.runner_command(job, "WIN")
    assert "pkgmgr-runner.ps1" in command
    assert "-Manager choco" in command
    assert len(command) <= 200
    # winget stays the blank-manager default: no extra flag
    job.manager = "winget"
    job.save()
    assert "-Manager" not in services.runner_command(job, "WIN")
    # Chocolatey is Windows-only
    with pytest.raises(ValueError):
        services._ensure_manager_os_compatible("choco", "LIN")
    with pytest.raises(ValueError):
        services._ensure_manager_os_compatible("choco", "MAC")
    assert services._ensure_manager_os_compatible("choco", "WIN") is None


def test_apk_job_uses_the_linux_runner(assets):
    PkgPackage.objects.create(manager="apk", package_id="musl")
    job = services.create_job(
        "install", "musl", "machine", [assets[0].id], manager="apk"
    )
    command = services.runner_command(job, "LIN")
    assert "-Manager apk" in command
    with pytest.raises(ValueError):
        services._ensure_manager_os_compatible("apk", "WIN")


def test_ingested_choco_and_apk_rows_feed_the_dashboard(assets, user, api_rf, monkeypatch):
    """Both new providers are visible in the by_manager pie and coverage."""

    choco_rows = [
        _row(
            manager="choco",
            pid="7zip",
            version="23.1.0",
            available_version="24.0.0",
            is_upgradable=True,
            source="chocolatey",
            manager_available="True",
            manager_version="2.2.2",
            manager_error="",
        )
    ]
    apk_rows = [
        _row(
            manager="apk",
            pid="musl",
            version="1.2.4-r0",
            source="apk",
            manager_available="True",
            manager_version="2.14.0",
            manager_error="",
        )
    ]
    ingest_asset(assets[0], rows=choco_rows)
    ingest_asset(assets[1], rows=apk_rows)

    monkeypatch.setattr(views, "visible_asset_ids_for", lambda request: None)
    view = views.PkgmgrDashboardView()
    response = view.get(_get_request(view, api_rf, "/pkgmgr/dashboard/", user))
    by_manager = response.data["by_manager"]
    assert by_manager["choco"] == 1
    assert by_manager["apk"] == 1
    assert response.data["coverage"]["pending_upgrades"] == 1
    assert PkgInstalled.objects.filter(manager="choco", is_upgradable=True).count() == 1


def test_choco_search_escapes_the_odata_literal(monkeypatch):
    """An apostrophe in the query must not end the OData literal early."""

    seen = {}

    def fake_get_json(url, headers=None):
        seen["url"] = url
        return {
            "d": {
                "results": [
                    {"Id": "7zip", "Title": "7-Zip", "Version": "24.09"},
                    {"Title": "no id - skipped"},
                ]
            }
        }

    monkeypatch.setattr(services, "_http_get_json", fake_get_json)
    results = services.upstream_search("choco", "handbrake's tool")

    from urllib.parse import unquote

    assert "IsLatestVersion" in unquote(seen["url"])
    # doubled apostrophe = the OData escape, not an early terminator
    assert "'handbrake''s tool'" in unquote(seen["url"])
    assert results == [
        {
            "PackageIdentifier": "7zip",
            "Name": "7-Zip",
            "Version": "24.09",
            "Publisher": "Chocolatey",
        }
    ]


def test_nix_search_maps_attribute_names(monkeypatch):
    """nix results are nixpkgs attribute names - what the runner acts on."""

    def fake_post(url, body, headers=None):
        assert "Authorization" in (headers or {}), "the backend needs the Basic auth header"
        assert body["query"]["bool"]["filter"] == [{"term": {"type": "package"}}]
        return {
            "hits": {
                "hits": [
                    {
                        "_source": {
                            "package_attr_name": "firefox",
                            "package_pname": "firefox",
                            "package_pversion": "162.0.2",
                        }
                    },
                    {
                        "_source": {
                            "package_attr_name": "python3Packages.requests",
                            "package_pname": "requests",
                            "package_pversion": "2.32.3",
                        }
                    },
                    {"_source": {"package_attr_name": ""}},
                    {"_source": {"package_attr_name": "firefox"}},
                    {"_source": {"package_attr_name": "bad; rm -rf /"}},
                ]
            }
        }

    monkeypatch.setattr(services, "_http_post_json", fake_post)
    results = services.upstream_search("nix", "firefox")
    assert [row["PackageIdentifier"] for row in results] == [
        "firefox",
        "python3Packages.requests",
    ]
    assert results[0]["Version"] == "162.0.2"
    assert results[0]["Publisher"] == "nixpkgs"


def test_nix_search_backend_failure_is_not_an_empty_catalog(monkeypatch):
    """A refused request must not read as "no such package"."""

    monkeypatch.setattr(services, "_http_post_json", lambda *a, **k: None)
    with pytest.raises(services.UpstreamSearchUnavailable) as excinfo:
        services.upstream_search("nix", "firefox")
    assert "attribute" in str(excinfo.value)


def test_apk_index_parses_apkindex_and_dedupes(
    db, tmp_path, monkeypatch, api_rf, search_user
):
    """apk search is served by an index built from the official APKINDEX."""

    import io
    import tarfile

    media = tmp_path / "media"
    index = media / "pkgmgr" / "apk-index.json"
    index.parent.mkdir(parents=True)
    index.write_text("[]", encoding="utf-8")

    main = (
        "C:abc\nP:musl\nV:1.2.5-r1\nT:the musl c library\n\n"
        "C:def\nP:curl\nV:8.11.0-r0\nT:url transfer\n\n"
        "C:ghi\nP:broken-without-version\nT:no version\n\n"
    )
    community = (
        "C:jkl\nP:musl\nV:1.2.4-r0\nT:older, must not win\n\n"
        "C:mno\nP:ripgrep\nV:14.1.1-r0\nT:search tool\n\n"
    )

    def fake_download(url, dest, max_bytes=None):
        body = community if "community" in url else main
        with tarfile.open(dest, "w:gz") as archive:
            data = body.encode("utf-8")
            info = tarfile.TarInfo("APKINDEX")
            info.size = len(data)
            archive.addfile(info, io.BytesIO(data))

    monkeypatch.setattr(services, "_download_file", fake_download)
    with override_settings(MEDIA_ROOT=str(media)):
        ok, message = services.refresh_apk_index()
        assert ok, message
        entries = json.loads(index.read_text(encoding="utf-8"))
        by_name = {entry["PackageIdentifier"]: entry for entry in entries}
        # edge is read first, so the newest version of a duplicate wins
        assert by_name["musl"]["Version"] == "1.2.5-r1"
        assert by_name["ripgrep"]["Version"] == "14.1.1-r0"
        assert "broken-without-version" not in by_name
        assert by_name["curl"]["Publisher"].startswith("Alpine edge")

        # the search view then serves apk hits from that index
        response = _search_request(api_rf, search_user, "ripgrep", "apk")
        assert response.status_code == 200, response.data
        assert response.data["apk_index_available"] is True
        assert [row["PackageIdentifier"] for row in response.data["results"]] == [
            "ripgrep"
        ]


def test_apk_search_without_index_says_so(
    db, tmp_path, api_rf, search_user, monkeypatch
):
    """An unbuilt index must be visible instead of looking like "no package"."""

    media = tmp_path / "media"
    (media / "pkgmgr").mkdir(parents=True)
    monkeypatch.setattr(views, "cached_upstream_search", lambda *a, **k: [])
    with override_settings(MEDIA_ROOT=str(media)):
        response = _search_request(api_rf, search_user, "ripgrep", "apk")
    assert response.status_code == 200, response.data
    assert response.data["apk_index_available"] is False
    assert response.data["partial"] is True
