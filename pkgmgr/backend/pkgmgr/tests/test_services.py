"""Unit tests for the pkgmgr extension backend.

Run inside the OCS v3 backend test environment (pytest, see vendor repo
conftest.py): copy the extension into EXTENSIONS_DIR, install+enable it,
then:  pytest extensions/pkgmgr
"""

import json

import pytest
from django.contrib.auth.models import User

from extensions.pkgmgr.ingestion import ingest_asset
from extensions.pkgmgr.models import (
    PkgInstalled,
    PkgMachineState,
    PkgPackage,
    PkgSettings,
)
from extensions.pkgmgr.services import (
    create_job,
    refresh_job_status,
    resolve_target_assets,
    runner_command,
)


@pytest.fixture
def user(db):
    return User.objects.create_user("wingettester")


@pytest.fixture
def assets(db, django_db_setup):
    from asset.inventory_base.models import InventoryBase

    a1 = InventoryBase.objects.create(name="PC-001", uuid="uuid-pc-001")
    a2 = InventoryBase.objects.create(name="PC-002", uuid="uuid-pc-002")
    a3 = InventoryBase.objects.create(name="PC-003", uuid="uuid-pc-003")
    return [a1, a2, a3]


@pytest.fixture
def groups(assets, user):
    from asset.asset_group.models import AssetGroup

    g1 = AssetGroup.objects.create(name="laptops", user=user)
    g1.assets.set([assets[0], assets[1]])
    g2 = AssetGroup.objects.create(name="sales", user=user)
    g2.assets.set([assets[1], assets[2]])
    return [g1, g2]


# row list format produced by the collector / template section
ROWS = [
    {
        "id": "7zip.7zip",
        "name": "7-Zip",
        "version": "24.08",
        "available_version": "",
        "is_upgradable": False,
        "source": "winget",
        "manager": "winget",
        "scope": "machine",
        "pm_available": "True",
        "pm_version": "1.7.0",
        "error": "",
    },
    {
        "id": "PDF24.PDF24Creator",
        "name": "PDF24 Creator",
        "version": "11.15.1",
        "available_version": "11.20.0",
        "is_upgradable": True,
        "source": "winget",
        "manager": "winget",
        "scope": "user",
        "pm_available": "True",
        "pm_version": "1.7.0",
        "error": "",
    },
]


class TestIngestion:
    def test_ingest_populates_state_and_rows(self, assets):
        state = ingest_asset(assets[0], rows=ROWS)
        assert state.pm_available is True
        assert state.pm_version == "1.7.0"
        assert state.manager == "winget"
        assert state.pending_upgrade_count == 1
        assert PkgInstalled.objects.filter(asset=assets[0]).count() == 2
        pdf = PkgInstalled.objects.get(
            asset=assets[0], manager="winget", package_identifier="PDF24.PDF24Creator"
        )
        assert pdf.is_upgradable is True
        assert pdf.available_version == "11.20.0"
        assert pdf.user_scope_only is True

    def test_ingest_linux_manager_rows(self, assets):
        rows = [
            {
                "id": "vim",
                "name": "vim",
                "version": "2:9.1.1230-2",
                "available_version": "2:9.1.1300-1",
                "is_upgradable": True,
                "source": "repo",
                "manager": "apt",
                "scope": "machine",
                "pm_available": "True",
                "pm_version": "3.0.4",
                "error": "",
            }
        ]
        state = ingest_asset(assets[1], rows=rows)
        assert state.manager == "apt"
        assert state.pm_version == "3.0.4"
        assert state.pending_upgrade_count == 1
        assert PkgInstalled.objects.filter(
            asset=assets[1], manager="apt", package_identifier="vim"
        ).exists()

    def test_catalog_autodiscovery(self, assets):
        ingest_asset(assets[0], rows=ROWS)
        assert PkgPackage.objects.filter(manager="winget", package_id="7zip.7zip").exists()
        assert PkgPackage.objects.filter(
            manager="winget", package_id="PDF24.PDF24Creator"
        ).exists()

    def test_prune_on_rescan(self, assets):
        ingest_asset(assets[0], rows=ROWS)
        smaller = [ROWS[0]]
        ingest_asset(assets[0], rows=smaller)
        assert PkgInstalled.objects.filter(asset=assets[0]).count() == 1

    def test_unavailable_machine(self, assets):
        state = ingest_asset(
            assets[0],
            rows=[
                {
                    "id": "",
                    "pm_available": "False",
                    "pm_version": "",
                    "manager": "apt",
                    "error": "no supported package manager available",
                }
            ],
        )
        assert state.pm_available is False
        assert state.pending_upgrade_count == 0


class TestTargetResolution:
    def test_machine(self, assets):
        job = create_job("upgrade_all", "", "machine", [assets[0].id, assets[0].id])
        assert job.asset_ids == [assets[0].id]

    def test_tag(self, assets, groups):
        job = create_job("upgrade_all", "", "tag", [groups[0].id])
        assert sorted(job.asset_ids) == sorted([assets[0].id, assets[1].id])

    def test_multi_tag_union_dedup(self, assets, groups):
        job = create_job(
            "upgrade_all", "", "multi_tag", [groups[0].id, groups[1].id]
        )
        assert sorted(job.asset_ids) == sorted(
            [a.id for a in assets]
        )
        # deduplicated: PC-002 is in both groups
        assert len(job.asset_ids) == 3


class TestRunnerCommand:
    def test_upgrade_all_command_fits_limit(self, assets):
        job = create_job("upgrade_all", "", "machine", [assets[0].id])
        cmd = runner_command(job, "WIN")
        assert "UpgradeAll" in cmd
        assert "winget-runner.ps1" in cmd
        assert len(cmd) <= 200
        lin_cmd = runner_command(job, "LIN")
        assert "runner.sh -Mode UpgradeAll" in lin_cmd
        assert len(lin_cmd) <= 200
        mac_cmd = runner_command(job, "MAC")
        assert "brew-runner.sh" in mac_cmd
        assert len(mac_cmd) <= 200

    def test_close_processes_included(self, assets, db):
        PkgPackage.objects.create(
            package_id="PDF24.PDF24Creator",
            close_before_install=True,
            process_list="PDF24, pdf24-Printer",
        )
        job = create_job("upgrade", "PDF24.PDF24Creator", "machine", [assets[0].id])
        cmd = runner_command(job, "WIN")
        assert "-CloseProcesses" in cmd
        assert "PDF24,pdf24-Printer" in cmd
        assert len(cmd) <= 200


class TestJobPackages:
    def test_job_creates_package_actions_and_results(self, assets, user):
        from deployment.action.models import DeploymentAction
        from deployment.result.models import Result
        from extensions.pkgmgr.services import build_deployment_packages

        job = create_job(
            "install", "7zip.7zip", "machine", [assets[0].id, assets[1].id], user=user
        )
        # assets carry no osname -> grouped as LIN (documented fallback)
        packages = build_deployment_packages(job, {"LIN": None})
        assert len(packages) == 1
        package = packages[0]
        assert package.target_os == "LIN"
        actions = DeploymentAction.objects.filter(package=package).order_by("priority")
        assert [a.action_type for a in actions] == ["STORE", "EXEC"]
        # STORE points at the runner destination dir, EXEC at the absolute path
        assert actions[0].command.endswith("ocs-pkgmgr")
        assert "runner.sh" in actions[1].command
        assert "7zip.7zip" in actions[1].command
        results = Result.objects.filter(package=package)
        assert results.count() == 2
        assert all(r.status == 1 for r in results)
        assert job.status == "assigned"
        assert package in job.deployment_packages.all()

    def test_multi_os_job_builds_package_per_os(self, assets, user):
        from asset.inventory_base.models import InventoryBase
        from deployment.action.models import DeploymentAction
        from extensions.pkgmgr.services import build_deployment_packages, group_assets_by_os

        # a Windows machine and a Linux machine
        win = InventoryBase.objects.create(
            name="PC-WIN", uuid="uuid-pc-win", osname="Microsoft Windows 11 Pro"
        )
        lin = InventoryBase.objects.create(
            name="PC-LIN", uuid="uuid-pc-lin", osname="Debian GNU/Linux"
        )
        groups = group_assets_by_os([win.id, lin.id])
        assert groups["WIN"] == [win.id]
        assert groups["LIN"] == [lin.id]

        job = create_job(
            "upgrade_all", "", "machine", [win.id, lin.id], user=user
        )
        packages = build_deployment_packages(job, {"WIN": None, "LIN": None})
        assert sorted(p.target_os for p in packages) == ["LIN", "WIN"]
        assert job.deployment_packages.count() == 2
        # each package runs its own OS runner
        cmds = {
            p.target_os: DeploymentAction.objects.filter(
                package=p, action_type="EXEC"
            ).first().command
            for p in packages
        }
        assert "winget-runner.ps1" in cmds["WIN"]
        assert "runner.sh" in cmds["LIN"]

    def test_brew_grouping_linuxbrew_vs_macos(self, db):
        from asset.inventory_base.models import InventoryBase
        from extensions.pkgmgr.models import PkgMachineState
        from extensions.pkgmgr.services import group_assets_by_os

        lin = InventoryBase.objects.create(
            name="PC-BREW-LIN", uuid="uuid-pc-brew-lin", osname="Linux (Homebrew only)"
        )
        mac = InventoryBase.objects.create(
            name="MAC-BREW", uuid="uuid-mac-brew", osname="macOS"
        )
        PkgMachineState.objects.create(asset=lin, manager="brew", pm_available=True)
        PkgMachineState.objects.create(asset=mac, manager="brew", pm_available=True)
        groups = group_assets_by_os([lin.id, mac.id])
        # Linuxbrew machine -> LIN runner (which also handles brew)
        assert groups["LIN"] == [lin.id]
        # macOS machine -> MAC runner (brew-runner.sh)
        assert groups["MAC"] == [mac.id]

    def test_manager_hint_on_linux_runner(self, assets):
        job = create_job("install", "vim", "machine", [assets[0].id])
        job.manager = "apt"
        job.save()
        lin_cmd = runner_command(job, "LIN")
        assert "-Manager apt" in lin_cmd
        assert len(lin_cmd) <= 200
        # the Windows runner has only one manager (winget): no hint there
        win_cmd = runner_command(job, "WIN")
        assert "-Manager" not in win_cmd
        # no hint -> the runner probes the managers on the machine
        job.manager = ""
        job.save()
        assert "-Manager" not in runner_command(job, "LIN")

    def test_status_aggregation(self, assets, db):
        job = create_job("upgrade_all", "", "machine", [assets[0].id, assets[1].id])
        from deployment.result.models import Result
        from extensions.pkgmgr.services import build_deployment_packages

        packages = build_deployment_packages(job, {"LIN": None})
        package = packages[0]
        results = list(Result.objects.filter(package=package))
        results[0].status = 0  # success
        results[0].save()
        assert refresh_job_status(job) == "assigned"  # one still pending
        results[1].status = 3  # error
        results[1].save()
        assert refresh_job_status(job) == "partial"


class TestSettings:
    def test_singleton(self, db):
        s1 = PkgSettings.load()
        s2 = PkgSettings.load()
        assert s1.pk == s2.pk == 1

    def test_scheduler_sync(self, db):
        from automation.scheduler.models import Scheduler
        from extensions.pkgmgr.automation_task import TASK_NAME, sync_scheduler_row

        settings = PkgSettings.load()
        settings.auto_upgrade_enabled = True
        settings.save()
        sync_scheduler_row(settings)
        row = Scheduler.objects.get(name=TASK_NAME)
        assert row.active is True
        assert row.is_protected is True

        settings.auto_upgrade_enabled = False
        settings.save()
        sync_scheduler_row(settings)
        row.refresh_from_db()
        assert row.active is False


class TestCleanup:
    def test_cleanup_removes_stale_terminal_jobs_keeps_fresh(self, db, user, assets):
        from datetime import timedelta

        from django.utils import timezone

        from deployment.package.models import Package
        from extensions.pkgmgr.cleanup import cleanup_packages
        from extensions.pkgmgr.models import PkgJob
        from extensions.pkgmgr.services import build_deployment_packages
        from extensions.pkgmgr.views import RUNNER_FILES, _store_script

        def _mk_job(status, age):
            # build the package first (that sets status="assigned"), then
            # age the job and put it into the requested terminal state
            job = PkgJob.objects.create(
                type="upgrade_all",
                target_type="machine",
                target_ids=[assets[0].id],
                created_by=user,
                status="pending",
            )
            build_deployment_packages(
                job, {"LIN": _store_script(RUNNER_FILES["LIN"])}
            )
            PkgJob.objects.filter(id=job.id).update(
                status=status,
                created_at=timezone.now() - timedelta(days=age),
            )
            job.refresh_from_db()
            return job

        # stale done job with package -> cleaned
        stale = _mk_job("done", 30)
        stale_pkg_ids = list(
            stale.deployment_packages.values_list("id", flat=True)
        )
        # fresh pending job with package -> kept
        fresh = _mk_job("assigned", 0)
        fresh_pkg_ids = list(
            fresh.deployment_packages.values_list("id", flat=True)
        )
        # stale non-terminal job -> kept (still running)
        running = _mk_job("assigned", 30)

        stats = cleanup_packages(retention_days=14)

        assert not PkgJob.objects.filter(id=stale.id).exists()
        assert not Package.objects.filter(id__in=stale_pkg_ids).exists()
        assert PkgJob.objects.filter(id=fresh.id).exists()
        assert Package.objects.filter(id__in=fresh_pkg_ids).exists()
        assert PkgJob.objects.filter(id=running.id).exists()
        assert stats["jobs_deleted"] == 1

    def test_cleanup_never_touches_foreign_packages(self, db, user):
        from datetime import timedelta

        from django.utils import timezone

        from deployment.package.models import Package
        from extensions.pkgmgr.cleanup import cleanup_packages
        from extensions.pkgmgr.models import PkgJob

        foreign = Package.objects.create(
            name="Not winget", description="manual", target_os="WIN"
        )
        Package.objects.filter(id=foreign.id).update(
            date_created=timezone.now() - timedelta(days=400)
        )
        cleanup_packages(retention_days=14)
        assert Package.objects.filter(id=foreign.id).exists()


class TestUpstreamSearch:
    """upstream_search mapping for every provider (HTTP mocked)."""

    def test_flatpak_maps_flathub_hits(self, monkeypatch):
        from extensions.pkgmgr import services

        monkeypatch.setattr(
            services, "_http_post_json",
            lambda url, body: {
                "hits": [
                    {"app_id": "org.videolan.VLC", "name": "VLC",
                     "summary": "player"},
                    {"app_id": "", "name": "broken"},
                ]
            },
        )
        res = services.upstream_search("flatpak", "vlc")
        assert res == [{
            "PackageIdentifier": "org.videolan.VLC",
            "Name": "VLC",
            "Version": "",
            "Publisher": "Flathub",
        }]

    def test_snap_maps_store_results(self, monkeypatch):
        from extensions.pkgmgr import services

        monkeypatch.setattr(
            services, "_http_get_json",
            lambda url, headers=None: {
                "results": [
                    {"name": "vlc",
                     "snap": {"title": "VLC", "summary": "player",
                              "publisher": {"display-name": "VideoLAN"}},
                     "revision": {"version": "3.0.24"}},
                    {"name": "empty", "snap": {}, "revision": {}},
                ]
            },
        )
        res = services.upstream_search("snap", "vlc")
        assert res[0] == {
            "PackageIdentifier": "vlc",
            "Name": "VLC",
            "Version": "3.0.24",
            "Publisher": "Snap Store",
        }
        assert len(res) == 2  # missing title falls back to the name
        assert res[1]["Name"] == "empty"

    def test_dnf_pagure_search_dedupes(self, monkeypatch):
        from extensions.pkgmgr import services

        monkeypatch.setattr(
            services, "_http_get_json",
            lambda url, headers=None: {
                "projects": [
                    {"name": "vlc", "description": "x"},
                    {"name": "vlc", "description": "dup"},
                    {"name": "vlc-plugin-bittorrent"},
                    {"name": ""},
                ]
            },
        )
        res = services.upstream_search("dnf", "vlc")
        assert [r["PackageIdentifier"] for r in res] == [
            "vlc", "vlc-plugin-bittorrent"
        ]
        assert all(r["Publisher"] == "Fedora" for r in res)

    def test_pkg_parses_freebsd_ports_rows(self, monkeypatch):
        from extensions.pkgmgr import services

        monkeypatch.setattr(
            services, "_http_get_text",
            lambda url, headers=None: (
                '<dt><b><a href="https://cgit.FreeBSD.org/ports/'
                'tree/multimedia/vlc">vlc-3.0.24_4,4</a></b></dt>\n'
                '<dd>Qt based multimedia player<br>\n'
                '<dt><b><a href="https://cgit.FreeBSD.org/ports/'
                'tree/multimedia/phonon-vlc">phonon-vlc-qt6-0.12.0_5</a>'
                '</b></dt>\n<dd>VLC backend for Phonon\n'
            ),
        )
        res = services.upstream_search("pkg", "vlc")
        assert [r["PackageIdentifier"] for r in res] == [
            "vlc", "phonon-vlc-qt6"
        ]
        assert res[0]["Comment"].startswith("Qt based")
        assert res[0]["Publisher"] == "FreeBSD"

    def test_brew_is_index_based_no_live_search(self, monkeypatch):
        from extensions.pkgmgr import services

        def boom(url, headers=None):
            raise AssertionError("brew must not search live")

        monkeypatch.setattr(services, "_http_get_json", boom)
        monkeypatch.setattr(services, "_http_post_json", boom)
        assert services.upstream_search("brew", "vlc") == []

    def test_short_query_returns_nothing(self, monkeypatch):
        from extensions.pkgmgr import services

        def boom(*a, **k):
            raise AssertionError("short query must not hit the network")

        monkeypatch.setattr(services, "_http_get_json", boom)
        monkeypatch.setattr(services, "_http_post_json", boom)
        monkeypatch.setattr(services, "_http_get_text", boom)
        for manager in ("apt", "pacman", "flatpak", "snap", "dnf", "pkg"):
            assert services.upstream_search(manager, "v") == []

    def test_http_failure_returns_empty(self, monkeypatch):
        from extensions.pkgmgr import services

        monkeypatch.setattr(
            services, "_http_get_json",
            lambda url, headers=None: None,
        )
        assert services.upstream_search("dnf", "vlc") == []


class TestSecurityHardening:
    """Server-side validation layers added in the security review."""

    def test_repo_serializer_rejects_unsafe_name(self, db):
        from extensions.pkgmgr.serializers import PkgRepositorySerializer

        ser = PkgRepositorySerializer(
            data={
                "name": "evil; rm -rf /",
                "manager": "apt",
                "url": "https://x.example/deb",
                "suite": "stable",
            }
        )
        assert not ser.is_valid()
        assert "name" in ser.errors

    def test_repo_serializer_rejects_non_http_url(self, db):
        from extensions.pkgmgr.serializers import PkgRepositorySerializer

        ser = PkgRepositorySerializer(
            data={
                "name": "evil",
                "manager": "apt",
                "url": "file:///etc/shadow",
                "suite": "stable",
            }
        )
        assert not ser.is_valid()
        assert "url" in ser.errors

    def test_repo_serializer_rejects_whitespace_url(self, db):
        from extensions.pkgmgr.serializers import PkgRepositorySerializer

        ser = PkgRepositorySerializer(
            data={
                "name": "evil",
                "manager": "apt",
                "url": "https://x.example/deb extra",
                "suite": "stable",
            }
        )
        assert not ser.is_valid()

    def test_repo_serializer_rejects_control_chars_in_fields(self, db):
        from extensions.pkgmgr.serializers import PkgRepositorySerializer

        ser = PkgRepositorySerializer(
            data={
                "name": "evil",
                "manager": "apt",
                "url": "https://x.example/deb",
                "suite": "stable\n/root/.ssh",
                "components": "main",
            }
        )
        assert not ser.is_valid()
        assert "suite" in ser.errors

    def test_repo_serializer_accepts_valid_definition(self, db):
        from extensions.pkgmgr.serializers import PkgRepositorySerializer

        ser = PkgRepositorySerializer(
            data={
                "name": "vscode-deb",
                "manager": "apt",
                "url": "https://packages.microsoft.com/repos/code",
                "key_url": "https://packages.microsoft.com/keys/microsoft.asc",
                "suite": "stable",
                "components": "main contrib",
            }
        )
        assert ser.is_valid(), ser.errors

    def test_ingestion_skips_unsafe_agent_package_ids(self, assets):
        from asset.inventory_base.models import InventoryBase
        from extensions.pkgmgr.ingestion import ingest_asset
        from extensions.pkgmgr.models import PkgInstalled, PkgPackage

        asset = InventoryBase.objects.first()
        rows = [
            {
                "id": "good-pkg",
                "manager": "apt",
                "name": "Good",
                "version": "1.0",
                "is_upgradable": False,
                "pm_available": True,
                "pm_version": "3.0",
            },
            {
                # a compromised agent must not pollute the catalog
                "id": "evil; rm -rf /",
                "manager": "apt",
                "name": "Evil",
                "version": "1.0",
                "is_upgradable": False,
            },
        ]
        state = ingest_asset(asset, rows)
        assert state.pm_available is True
        assert not PkgPackage.objects.filter(
            package_id__contains="evil"
        ).exists()
        assert PkgInstalled.objects.filter(
            asset=asset, package_identifier="good-pkg"
        ).exists()
        assert not PkgInstalled.objects.filter(
            asset=asset, package_identifier__contains="evil"
        ).exists()
