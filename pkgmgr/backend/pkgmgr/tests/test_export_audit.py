"""Regressions for the streaming CSV exports and the operator audit log.

Covers: formula-injection mitigation (=, +, @, tab, CR, LF prefixes), the
streaming/no-materialisation contract of the export endpoints, the shared
list filters, export permission denial and asset scoping, and one audit log
record per operator action (rollout, automation run, quick scan, prune,
repository create/index refresh) naming the acting user.
"""

import csv
import io
import logging

import pytest
from django.contrib.auth.models import Group, Permission, User
from django.db.models.query import QuerySet
from django.http import StreamingHttpResponse
from rest_framework.test import APIRequestFactory, force_authenticate

from asset.inventory_base.models import InventoryBase
from extensions.pkgmgr import views
from extensions.pkgmgr.models import (
    PkgInstalled,
    PkgMachineState,
    PkgPackage,
    PkgRepository,
    PkgSettings,
)
from extensions.pkgmgr.views import (
    CSV_DANGEROUS_PREFIXES,
    CSV_STREAM_CHUNK,
    PkgInstalledExportView,
    PkgInstalledViewSet,
    PkgMachinesExportView,
    PkgmgrExportThrottle,
    _csv_cell,
)

EXPORT_URLS = (
    (PkgMachinesExportView, "/pkgmgr/machines/export/"),
    (PkgInstalledExportView, "/pkgmgr/installed/export/"),
)


# --- fixtures ---------------------------------------------------------------


@pytest.fixture
def api_rf():
    return APIRequestFactory()


@pytest.fixture
def admin(db):
    return User.objects.create_superuser("export-admin", "export@example.com", "pw")


@pytest.fixture
def assets(db):
    return [
        InventoryBase.objects.create(
            name=f"EXP-{index}",
            uuid=f"uuid-exp-{index}",
            osname="Debian GNU/Linux",
        )
        for index in range(2)
    ]


@pytest.fixture
def states(assets):
    return [
        PkgMachineState.objects.create(
            asset=asset,
            manager=manager,
            pm_available=True,
            pending_upgrade_count=count,
            pm_version="1.0",
        )
        for asset, manager, count in (
            (assets[0], "apt", 2),
            (assets[0], "flatpak", 0),
            (assets[1], "apt", 5),
        )
    ]


def _installed(asset, package_id, **extra):
    manager = extra.pop("manager", "apt")
    catalog_name = extra.pop("catalog_name", package_id)
    package = PkgPackage.objects.create(
        manager=manager, package_id=package_id, name=catalog_name
    )
    return PkgInstalled.objects.create(
        asset=asset,
        package=package,
        package_identifier=package_id,
        manager=manager,
        **extra,
    )


@pytest.fixture
def installed(assets):
    return [
        _installed(
            assets[0],
            "htop",
            name="htop",
            installed_version="3.2",
            available_version="3.3",
            is_upgradable=True,
        ),
        _installed(assets[1], "curl", name="curl", installed_version="8.0"),
        _installed(assets[1], "git", name="git", manager="flatpak"),
    ]


def _get(view_class, user, url, params=None):
    request = APIRequestFactory().get(url, params or {})
    if user is not None:
        force_authenticate(request, user=user)
    return view_class.as_view()(request)


def _csv_text(response):
    assert isinstance(response, StreamingHttpResponse)
    return b"".join(response.streaming_content).decode("utf-8")


def _csv_rows(response):
    return list(csv.reader(io.StringIO(_csv_text(response))))


# --- CSV formula injection --------------------------------------------------


def test_csv_cell_prefixes_every_dangerous_leading_character():
    assert CSV_DANGEROUS_PREFIXES == ("=", "+", "@", "\t", "\r", "\n")
    assert _csv_cell("=1+1") == "'=1+1"
    assert _csv_cell("+cmd") == "'+cmd"
    assert _csv_cell("@sum") == "'@sum"
    assert _csv_cell("\t=1+1") == "'\t=1+1"
    assert _csv_cell("\rcmd") == "'\rcmd"
    assert _csv_cell("\ncmd") == "'\ncmd"
    # a bare leading '-' is legitimate data, not a formula trigger
    assert _csv_cell("-2") == "-2"
    assert _csv_cell("-build01") == "-build01"
    # untouched values stay untouched
    assert _csv_cell("plain") == "plain"
    assert _csv_cell("") == ""
    assert _csv_cell(None) == ""
    assert _csv_cell(42) == "42"
    assert _csv_cell(True) == "true"
    assert _csv_cell(False) == "false"


def test_installed_export_escapes_formula_injection(admin, api_rf, assets):
    _installed(assets[0], "=HYPERLINK(...)", name="=1+1")
    _installed(assets[0], "plus-cmd", name="+cmd", source="@sum")
    _installed(assets[0], "tabs", name="\t=1+1")
    _installed(assets[0], "carriage", name="\r@sum")
    _installed(assets[0], "newline", name="\n-cmd")
    _installed(assets[0], "plain", name="normal name")

    response = _get(PkgInstalledExportView, admin, "/pkgmgr/installed/export/")
    assert response.status_code == 200
    parsed = _csv_rows(response)
    header = parsed[0]
    by_id = {row[header.index("package_id")]: row for row in parsed[1:]}
    name = header.index("name")
    source = header.index("source")

    assert by_id["'=HYPERLINK(...)"][name] == "'=1+1"
    assert by_id["plus-cmd"][name] == "'+cmd"
    assert by_id["plus-cmd"][source] == "'@sum"
    assert by_id["tabs"][name] == "'\t=1+1"
    assert by_id["carriage"][name] == "'\r@sum"
    assert by_id["newline"][name] == "'\n-cmd"
    # untouched rows are not modified
    assert by_id["plain"][name] == "normal name"


# --- streaming contract -----------------------------------------------------


def test_exports_stream_and_do_not_materialise_the_result_set(
    admin, api_rf, states, monkeypatch
):
    """The response streams: rows are read through one chunked iterator.

    Nothing is evaluated while the view builds the response - a broken
    iterator only fails when the client starts consuming the stream.
    """

    iterator_calls = []
    original_iterator = QuerySet.iterator

    def recording_iterator(self, chunk_size=None, **kwargs):
        iterator_calls.append(chunk_size)
        return original_iterator(self, chunk_size=chunk_size, **kwargs)

    monkeypatch.setattr(QuerySet, "iterator", recording_iterator)
    response = _get(PkgMachinesExportView, admin, "/pkgmgr/machines/export/")
    assert response.status_code == 200
    assert isinstance(response, StreamingHttpResponse)
    assert response["Content-Type"] == "text/csv; charset=utf-8"
    assert "pkgmgr-machines-export.csv" in response["Content-Disposition"]
    # building the response must not touch the database: the queryset is only
    # read while the client consumes the stream
    assert iterator_calls == [], "the export materialised the queryset early"

    body = b"".join(response.streaming_content)
    assert body.count(b"\n") == 1 + len(states)
    assert iterator_calls, "the export must use a chunked queryset iterator"
    # every read goes through one chunked iterator, never a full fetch
    assert all(size == CSV_STREAM_CHUNK for size in iterator_calls)


def test_machines_export_fails_only_when_the_stream_is_consumed(
    admin, api_rf, states, monkeypatch
):
    def exploding_iterator(self, chunk_size=None, **kwargs):
        raise AssertionError("rows must not be read before the client consumes")

    monkeypatch.setattr(QuerySet, "iterator", exploding_iterator)
    response = _get(PkgMachinesExportView, admin, "/pkgmgr/machines/export/")
    assert response.status_code == 200
    with pytest.raises(AssertionError):
        b"".join(response.streaming_content)


def test_machines_export_is_complete_and_unpaginated(admin, api_rf, db):
    bulk = [
        InventoryBase(name=f"EXP-B{index:04d}", uuid=f"uuid-exp-b{index:04d}")
        for index in range(150)
    ]
    InventoryBase.objects.bulk_create(bulk)
    PkgMachineState.objects.bulk_create(
        [
            PkgMachineState(asset=asset, manager="apt", pm_available=True)
            for asset in InventoryBase.objects.filter(name__startswith="EXP-B")
        ]
    )
    rows = _csv_rows(_get(PkgMachinesExportView, admin, "/pkgmgr/machines/export/"))
    assert rows[0][:4] == ["id", "asset", "asset_name", "manager"]
    # 150 rows is more than the 100-row list page: the export is not paginated
    assert len(rows) == 1 + 150


# --- filters are the list filters ------------------------------------------


def test_installed_export_matches_the_list_filters(admin, api_rf, installed):
    param_sets = [
        {},
        {"search": "htop"},
        {"search": "apt"},
        {"manager": "flatpak"},
        {"upgradable": "true"},
        {"upgradable": "false"},
        {"asset": str(installed[0].asset_id)},
        {"asset": installed[1].asset.name},
        {"ordering": "name"},
        {"ordering": "-name", "manager": "apt"},
    ]
    for params in param_sets:
        response = _get(
            PkgInstalledExportView, admin, "/pkgmgr/installed/export/", params
        )
        assert response.status_code == 200, params
        parsed = _csv_rows(response)
        header = parsed[0]
        columns = [header.index(name) for name in ("asset", "asset_name", "package_id")]
        exported = [[row[index] for index in columns] for row in parsed[1:]]

        request = APIRequestFactory().get("/pkgmgr/installed/", params)
        force_authenticate(request, admin)
        listing = PkgInstalledViewSet.as_view({"get": "list"})(request)
        assert listing.status_code == 200, params
        listed = [
            [str(row["asset"]), row["asset_name"], row["package_id"]]
            for row in listing.data["results"]
        ]
        assert exported == listed, params


def test_machines_export_matches_the_list_filters(admin, api_rf, states, assets):
    param_sets = [
        {},
        {"search": "EXP-0"},
        {"search": "flatpak"},
        {"manager": "apt"},
        {"asset": str(assets[1].id)},
        {"ordering": "-pending_upgrade_count"},
    ]
    for params in param_sets:
        response = _get(PkgMachinesExportView, admin, "/pkgmgr/machines/export/", params)
        assert response.status_code == 200, params
        parsed = _csv_rows(response)
        header = parsed[0]
        columns = [header.index(name) for name in ("asset", "asset_name", "manager")]
        exported = [[row[index] for index in columns] for row in parsed[1:]]

        request = APIRequestFactory().get("/pkgmgr/machines/", params)
        force_authenticate(request, admin)
        listing = views.PkgMachineStateViewSet.as_view({"get": "list"})(request)
        assert listing.status_code == 200, params
        rows = (
            listing.data["results"]
            if isinstance(listing.data, dict)
            else listing.data
        )
        listed = [
            [str(row["asset"]), row["asset_name"], row["manager"]] for row in rows
        ]
        assert exported == listed, params


def test_export_is_deterministic(admin, api_rf, installed):
    first = _csv_text(_get(PkgInstalledExportView, admin, "/pkgmgr/installed/export/"))
    second = _csv_text(_get(PkgInstalledExportView, admin, "/pkgmgr/installed/export/"))
    assert first == second


def test_malformed_filters_are_rejected(admin, api_rf, installed):
    assert (
        _get(
            PkgMachinesExportView, admin, "/pkgmgr/machines/export/", {"asset": "abc"}
        ).status_code
        == 400
    )
    assert (
        _get(
            PkgInstalledExportView,
            admin,
            "/pkgmgr/installed/export/",
            {"upgradable": "maybe"},
        ).status_code
        == 400
    )


# --- permissions and scoping ------------------------------------------------


def test_export_requires_the_view_permission(api_rf, db, installed):
    user = User.objects.create_user("export-nobody", password="pw")
    for view, url in EXPORT_URLS:
        assert _get(view, user, url).status_code == 403
    # an unauthenticated request never reaches the rows either
    for view, url in EXPORT_URLS:
        assert _get(view, None, url).status_code in (401, 403)


def test_each_export_requires_its_own_model_permission(api_rf, db, installed, states):
    user = User.objects.create_user("export-half", password="pw")
    user.user_permissions.add(Permission.objects.get(codename="view_pkginstalled"))
    assert (
        _get(
            PkgInstalledExportView, user, "/pkgmgr/installed/export/"
        ).status_code
        == 200
    )
    assert (
        _get(PkgMachinesExportView, user, "/pkgmgr/machines/export/").status_code == 403
    )


@pytest.fixture
def scoped_user(db, installed, states):
    """A non-superuser who may only see installed[0]'s machine."""

    from asset.asset_group.models import AssetGroup
    from group.models import GroupAssetScope

    visible_asset = InventoryBase.objects.get(id=installed[0].asset_id)
    user = User.objects.create_user("export-scoped", password="pw")
    group = Group.objects.create(name="pkgmgr-export-scope")
    user.groups.add(group)
    visible_group = AssetGroup.objects.create(name="pkgmgr-exp-visible", user=user)
    visible_group.assets.set([visible_asset])
    GroupAssetScope.objects.create(group=group).asset_groups.set([visible_group])
    for codename in ("view_pkginstalled", "view_pkgmachinestate"):
        user.user_permissions.add(Permission.objects.get(codename=codename))
    return user


def test_exports_only_contain_scoped_assets(scoped_user, installed, states):
    rows = _csv_rows(
        _get(PkgInstalledExportView, scoped_user, "/pkgmgr/installed/export/")
    )
    assert rows[1:], "the scoped machine must still be exported"
    assert {row[rows[0].index("asset_name")] for row in rows[1:]} == {"EXP-0"}

    machine_rows = _csv_rows(
        _get(PkgMachinesExportView, scoped_user, "/pkgmgr/machines/export/")
    )
    assert {row[machine_rows[0].index("asset_name")] for row in machine_rows[1:]} == {
        "EXP-0"
    }


def test_export_cannot_read_a_hidden_asset_by_filter(scoped_user, installed):
    hidden = InventoryBase.objects.exclude(id=installed[0].asset_id).first()
    rows = _csv_rows(
        _get(
            PkgInstalledExportView,
            scoped_user,
            "/pkgmgr/installed/export/",
            {"asset": str(hidden.id)},
        )
    )
    assert len(rows) == 1  # header only: the hidden machine has no row


# --- routing ----------------------------------------------------------------


def test_export_routes_are_registered_before_the_router_include():
    from django.urls import URLResolver

    from extensions.pkgmgr import urls

    patterns = urls.urlpatterns
    names = [getattr(pattern, "name", None) for pattern in patterns]
    assert "pkgmgr-machines-export" in names
    assert "pkgmgr-installed-export" in names
    include_index = next(
        index
        for index, pattern in enumerate(patterns)
        if isinstance(pattern, URLResolver)
    )
    assert names.index("pkgmgr-machines-export") < include_index
    assert names.index("pkgmgr-installed-export") < include_index
    assert include_index == len(patterns) - 1


def test_export_throttle_bounds_repeated_exports(admin, api_rf, installed, monkeypatch):
    from django.core.cache import cache

    cache.clear()
    monkeypatch.setattr(PkgmgrExportThrottle, "rate", "2/min")
    statuses = [
        _get(PkgInstalledExportView, admin, "/pkgmgr/installed/export/").status_code
        for _ in range(3)
    ]
    cache.clear()
    assert statuses[:2] == [200, 200]
    assert statuses[2] == 429


# --- operator audit log -----------------------------------------------------


class _Capture(logging.Handler):
    """Collects the extension logger's records regardless of propagation."""

    def __init__(self):
        super().__init__()
        self.records = []

    def emit(self, record):
        self.records.append(record)

    def messages(self):
        return [record.getMessage() for record in self.records]


@pytest.fixture
def audit_log():
    handler = _Capture()
    extension_logger = logging.getLogger("extensions.pkgmgr")
    previous_level = extension_logger.level
    extension_logger.addHandler(handler)
    extension_logger.setLevel(logging.INFO)
    try:
        yield handler
    finally:
        extension_logger.removeHandler(handler)
        extension_logger.setLevel(previous_level)


def _post(view_class, user, url, payload):
    request = APIRequestFactory().post(url, payload, format="json")
    force_authenticate(request, user=user)
    return view_class.as_view()(request)


def test_repository_rollout_logs_the_operator(admin, api_rf, assets, audit_log, monkeypatch):
    repo = PkgRepository.objects.create(
        name="internal-dnf", manager="dnf", url="https://repo.example/dnf"
    )
    monkeypatch.setattr(views, "build_repository_rollout", lambda *a, **kw: ([], []))
    response = _post(
        views.PkgmgrRepoRolloutView,
        admin,
        "/pkgmgr/repositories/rollout/",
        {"repo_ids": [repo.id], "target_type": "machine", "target_ids": [assets[0].id]},
    )
    assert response.status_code == 201, response.data
    messages = [message for message in audit_log.messages() if "rollout" in message]
    assert messages, audit_log.messages()
    assert any(admin.username in message for message in messages)
    assert any(str(repo.id) in message for message in messages)
    assert any("targets=1" in message for message in messages)
    # the repository URL is never logged (it can carry credentials)
    assert not any("repo.example" in message for message in messages)


def test_automation_manual_run_logs_the_operator(admin, api_rf, audit_log, monkeypatch):
    from extensions.pkgmgr import automation_task

    monkeypatch.setattr(
        automation_task,
        "run_auto_upgrade",
        lambda asset_ids=None: {"created": 1, "targets": 3, "pruned": 0},
    )
    settings_obj = PkgSettings.load()
    settings_obj.auto_upgrade_enabled = False
    settings_obj.save()
    response = _post(
        views.PkgmgrAutomationRunView, admin, "/pkgmgr/automation/run/", {}
    )
    assert response.status_code == 200, response.data
    messages = [
        message for message in audit_log.messages() if "automation run" in message
    ]
    assert messages, audit_log.messages()
    assert any(admin.username in message for message in messages)
    assert any("created=1" in message for message in messages)


def test_quick_scan_request_logs_the_operator(admin, api_rf, assets, audit_log, monkeypatch):
    from extensions.pkgmgr import quickscan

    monkeypatch.setattr(
        quickscan,
        "assign_scan",
        lambda settings=None, asset_ids=None: {
            "assigned": len(asset_ids or []),
            "targets": len(asset_ids or []),
        },
    )
    response = _post(
        views.PkgmgrScanRunView,
        admin,
        "/pkgmgr/scan/run/",
        {"asset_ids": [assets[0].id]},
    )
    assert response.status_code == 200, response.data
    messages = [
        message for message in audit_log.messages() if "quick scan" in message
    ]
    assert messages, audit_log.messages()
    assert any(admin.username in message for message in messages)


def test_prune_logs_the_operator(admin, api_rf, assets, audit_log, monkeypatch):
    monkeypatch.setattr(views, "prune_stale", lambda asset_ids=None: 7)
    response = _post(
        views.PkgmgrPruneView, admin, "/pkgmgr/prune/", {"asset_ids": [assets[0].id]}
    )
    assert response.status_code == 200, response.data
    assert response.data["deleted"] == 7
    messages = [message for message in audit_log.messages() if "prune" in message]
    assert messages, audit_log.messages()
    assert any(admin.username in message for message in messages)
    assert any("deleted=7" in message for message in messages)


def test_repository_create_logs_the_operator(admin, api_rf, audit_log):
    request = APIRequestFactory().post(
        "/pkgmgr/repositories/",
        {"name": "internal-dnf", "manager": "dnf", "url": "https://repo.example/dnf"},
        format="json",
    )
    force_authenticate(request, user=admin)
    response = views.PkgRepositoryViewSet.as_view({"post": "create"})(request)
    assert response.status_code == 201, response.data
    messages = [
        message for message in audit_log.messages() if "registered by" in message
    ]
    assert messages, audit_log.messages()
    assert any(admin.username in message for message in messages)
    # the repository URL is never logged (it can carry credentials)
    assert not any("repo.example" in message for message in messages)


def test_repository_index_refresh_logs_the_operator(admin, api_rf, audit_log, monkeypatch):
    from extensions.pkgmgr import repoindex

    repo = PkgRepository.objects.create(
        name="internal-dnf", manager="dnf", url="https://repo.example/dnf"
    )
    monkeypatch.setattr(
        repoindex,
        "refresh_repository_indices",
        lambda repo_ids=None, force=False: [
            {"id": repo.id, "name": repo.name, "status": "refreshed", "message": "ok"}
        ],
    )
    response = _post(
        views.PkgmgrRepoIndexRefreshView,
        admin,
        "/pkgmgr/repositories/refresh/",
        {"repo_ids": [repo.id], "force": True},
    )
    assert response.status_code == 200, response.data
    messages = [
        message for message in audit_log.messages() if "index refresh" in message
    ]
    assert messages, audit_log.messages()
    assert any(admin.username in message for message in messages)


def test_audit_records_name_the_operator_not_an_anonymous_label(
    api_rf, assets, audit_log, monkeypatch
):
    """A non-superuser operator is named by username in every audit record."""

    operator = User.objects.create_user("audit-operator", password="pw")
    operator.user_permissions.add(Permission.objects.get(codename="change_pkgsettings"))
    monkeypatch.setattr(views, "prune_stale", lambda asset_ids=None: 0)
    response = _post(
        views.PkgmgrPruneView, operator, "/pkgmgr/prune/", {"asset_ids": [assets[0].id]}
    )
    assert response.status_code == 200, response.data
    assert any(
        "audit-operator" in message for message in audit_log.messages()
    ), audit_log.messages()
