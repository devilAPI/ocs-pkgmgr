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

    a1 = InventoryBase.objects.create(
        name="PC-001", uuid="uuid-pc-001", osname="Debian GNU/Linux"
    )
    a2 = InventoryBase.objects.create(
        name="PC-002", uuid="uuid-pc-002", osname="Debian GNU/Linux"
    )
    a3 = InventoryBase.objects.create(
        name="PC-003", uuid="uuid-pc-003", osname="Debian GNU/Linux"
    )
    return [a1, a2, a3]


@pytest.fixture
def groups(assets, user):
    from asset.asset_group.models import AssetGroup

    g1 = AssetGroup.objects.create(name="laptops", user=user)
    g1.assets.set([assets[0], assets[1]])
    g2 = AssetGroup.objects.create(name="sales", user=user)
    g2.assets.set([assets[1], assets[2]])
    return [g1, g2]


def tag_config_content_type():
    """Content type the core accountinfo rows use for assets."""

    from django.contrib.contenttypes.models import ContentType

    from asset.inventory_base.models import InventoryBase

    return ContentType.objects.get_for_model(InventoryBase)


@pytest.fixture
def tag_config(db, django_db_setup):
    """The administrative-data field the v2 server called TAG."""

    from accountinfo.models import AccountinfoConfig

    return AccountinfoConfig.objects.create(
        name="TAG",
        description="Machine tag",
        datatype="TEXTAREA",
        datatarget="ASSET",
    )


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

    def test_asset_group(self, assets, groups):
        job = create_job("upgrade_all", "", "asset_group", [groups[0].id])
        assert sorted(job.asset_ids) == sorted([assets[0].id, assets[1].id])

    def test_multi_group_union_dedup(self, assets, groups):
        job = create_job(
            "upgrade_all", "", "multi_group", [groups[0].id, groups[1].id]
        )
        assert sorted(job.asset_ids) == sorted(
            [a.id for a in assets]
        )
        # deduplicated: PC-002 is in both groups
        assert len(job.asset_ids) == 3

    def test_tag_resolves_administrative_data_not_asset_groups(
        self, assets, groups, tag_config
    ):
        """A tag is the administrative-data TAG value, not an asset group.

        ``groups`` exists on purpose: before this split a "tag" target resolved
        through AssetGroup and silently deployed to group members.
        """
        from accountinfo.models import AccountinfoData

        AccountinfoData.objects.create(
            object_slug="inventory_base.inventorybase",
            object_id=assets[2].id,
            content_type=tag_config_content_type(),
            accountdata={str(tag_config.id): "prod"},
        )
        job = create_job("upgrade_all", "", "tag", ["prod"])
        # only the machine carrying the tag value - never the group members
        assert job.asset_ids == [assets[2].id]

    def test_multi_tag_union_dedup(self, assets, groups, tag_config):
        from accountinfo.models import AccountinfoData

        content_type = tag_config_content_type()
        AccountinfoData.objects.create(
            object_slug="inventory_base.inventorybase",
            object_id=assets[0].id,
            content_type=content_type,
            accountdata={str(tag_config.id): "prod"},
        )
        AccountinfoData.objects.create(
            object_slug="inventory_base.inventorybase",
            object_id=assets[1].id,
            content_type=content_type,
            # a checkbox field joins several tags with &&&
            accountdata={str(tag_config.id): "prod&&&lab"},
        )
        job = create_job("upgrade_all", "", "multi_tag", ["Lab", "prod"])
        # both tags, case-insensitively, deduplicated across the two values
        assert sorted(job.asset_ids) == sorted([assets[0].id, assets[1].id])

    def test_unknown_tag_is_an_error_not_a_silent_skip(self, assets, tag_config):
        from accountinfo.models import AccountinfoData

        AccountinfoData.objects.create(
            object_slug="inventory_base.inventorybase",
            object_id=assets[0].id,
            content_type=tag_config_content_type(),
            accountdata={str(tag_config.id): "prod"},
        )
        from extensions.pkgmgr.services import TargetResolutionError

        with pytest.raises(TargetResolutionError):
            create_job("upgrade_all", "", "tag", ["nope"])

    def test_tag_targets_are_values_not_ids(self, assets, groups):
        """A numeric tag target is rejected: ids are a different namespace."""
        from extensions.pkgmgr.services import TargetResolutionError

        with pytest.raises(TargetResolutionError):
            create_job("upgrade_all", "", "tag", [groups[0].id])


class TestRunnerCommand:
    def test_upgrade_all_command_fits_limit(self, assets):
        job = create_job("upgrade_all", "", "machine", [assets[0].id])
        cmd = runner_command(job, "WIN")
        assert "UpgradeAll" in cmd
        assert "pkgmgr-runner.ps1" in cmd
        assert len(cmd) <= 200
        lin_cmd = runner_command(job, "LIN")
        assert "runner.sh -Mode UpgradeAll" in lin_cmd
        assert len(lin_cmd) <= 200
        mac_cmd = runner_command(job, "MAC")
        assert "brew-runner.sh" in mac_cmd
        assert len(mac_cmd) <= 200

    def test_close_processes_included(self, assets, db):
        assets[0].osname = "Microsoft Windows 11 Pro"
        assets[0].save()
        PkgPackage.objects.create(
            package_id="PDF24.PDF24Creator",
            manager="winget",
            close_before_install=True,
            process_list="PDF24, pdf24-Printer",
        )
        job = create_job(
            "upgrade",
            "PDF24.PDF24Creator",
            "machine",
            [assets[0].id],
            manager="winget",
        )
        cmd = runner_command(job, "WIN")
        assert "-CloseProcesses" in cmd
        assert "PDF24,pdf24-Printer" in cmd
        assert len(cmd) <= 200

    def test_store_package_actions_name_the_store_source(self, assets, db):
        # A Store package is only addressable through the msstore source; the
        # runner defaults to the winget repo, so the job command must switch
        # the shop when the package row says msstore.
        assets[0].osname = "Microsoft Windows 11 Pro"
        assets[0].save()
        job = create_job(
            "upgrade", "9NBLGGH4NNS1", "machine", [assets[0].id], manager="winget"
        )
        assert "-Source" not in runner_command(job, "WIN")

        package = PkgPackage.objects.create(
            package_id="9NBLGGH4NNS1", manager="winget", name="Store App"
        )
        PkgInstalled.objects.create(
            asset=assets[0],
            package=package,
            package_identifier="9NBLGGH4NNS1",
            manager="winget",
            source="msstore",
            name="Store App",
            installed_version="1.2.3",
        )
        cmd = runner_command(job, "WIN")
        assert "-Source msstore" in cmd
        assert len(cmd) <= 200

    def test_mixed_targets_keep_the_winget_repo_source(self, assets, db):
        for asset in assets[:2]:
            asset.osname = "Microsoft Windows 11 Pro"
            asset.save()
        job = create_job(
            "upgrade", "9NBLGGH4NNS1", "machine", [assets[0].id, assets[1].id],
            manager="winget",
        )
        package = PkgPackage.objects.create(
            package_id="9NBLGGH4NNS1", manager="winget", name="Store App"
        )
        PkgInstalled.objects.create(
            asset=assets[0], package=package, package_identifier="9NBLGGH4NNS1",
            manager="winget", source="msstore", name="Store App",
        )
        PkgInstalled.objects.create(
            asset=assets[1], package=package, package_identifier="9NBLGGH4NNS1",
            manager="winget", source="winget", name="Store App",
        )
        assert "-Source" not in runner_command(job, "WIN")


class TestJobPackages:
    def test_job_creates_package_actions_and_results(self, assets, user):
        from deployment.action.models import DeploymentAction
        from deployment.result.models import Result
        from extensions.pkgmgr.services import build_deployment_packages

        PkgPackage.objects.create(manager="apt", package_id="7zip.7zip")
        job = create_job(
            "install",
            "7zip.7zip",
            "machine",
            [assets[0].id, assets[1].id],
            user=user,
            manager="apt",
        )
        # The fixture assets have an explicit Linux osname.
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
        assert "pkgmgr-runner.ps1" in cmds["WIN"]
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
        PkgPackage.objects.create(manager="apt", package_id="vim")
        job = create_job(
            "install", "vim", "machine", [assets[0].id], manager="apt"
        )
        lin_cmd = runner_command(job, "LIN")
        assert "-Manager apt" in lin_cmd
        assert len(lin_cmd) <= 200
        # apt on Windows is rejected rather than routed to the winget runner.
        with pytest.raises(ValueError):
            runner_command(job, "WIN")
        # no hint -> the runner probes the managers on the machine; the one
        # explicit apt catalog match still supplies unambiguous metadata.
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


class TestUpgradeBlacklist:
    """The UpgradeAll blacklist travels as a staged policy file, not a CLI arg."""

    def test_serializer_normalizes_and_rejects(self, db):
        from extensions.pkgmgr.serializers import PkgSettingsSerializer

        serializer = PkgSettingsSerializer(
            PkgSettings.load(),
            data={"upgrade_blacklist": [" Microsoft.Edge ", "vim", "VIM"]},
            partial=True,
        )
        assert serializer.is_valid(), serializer.errors
        assert serializer.validated_data["upgrade_blacklist"] == ["Microsoft.Edge", "vim"]

        for bad in ("Microsoft.Edge", [1], [""], ["a b"], ["../escape"]):
            serializer = PkgSettingsSerializer(
                PkgSettings.load(), data={"upgrade_blacklist": bad}, partial=True
            )
            assert not serializer.is_valid(), f"{bad!r} was accepted"
            assert "upgrade_blacklist" in serializer.errors

    def test_upgrade_all_job_stages_policy_and_passes_its_path(self, assets, user):
        from deployment.action.models import DeploymentAction
        from extensions.pkgmgr.services import (
            UPGRADE_POLICY_FILE_NAME,
            build_deployment_packages,
            upgrade_policy_path,
        )
        from extensions.pkgmgr.views import RUNNER_FILES, _store_script

        settings = PkgSettings.load()
        settings.upgrade_blacklist = ["Microsoft.Edge", "vim"]
        settings.save()

        job = create_job(
            "upgrade_all", "", "machine", [assets[0].id], user=user, manager="apt"
        )
        packages = build_deployment_packages(
            job, {"LIN": _store_script(RUNNER_FILES["LIN"])}
        )
        package = packages[0]
        actions = list(
            DeploymentAction.objects.filter(package=package).order_by("priority")
        )
        assert [a.action_type for a in actions] == ["STORE", "STORE", "EXEC"]
        assert actions[1].original_file_name == UPGRADE_POLICY_FILE_NAME
        body = actions[1].file.file.read().decode("utf-8")
        assert body == "Microsoft.Edge\nvim\n"
        assert f"-UpgradePolicyFile {upgrade_policy_path('LIN')}" in actions[2].command
        assert len(actions[2].command) <= 200

    def test_empty_blacklist_keeps_the_two_action_layout(self, assets, user):
        from deployment.action.models import DeploymentAction
        from extensions.pkgmgr.services import build_deployment_packages
        from extensions.pkgmgr.views import RUNNER_FILES, _store_script

        settings = PkgSettings.load()
        settings.upgrade_blacklist = []
        settings.save()
        job = create_job(
            "upgrade_all", "", "machine", [assets[0].id], user=user, manager="apt"
        )
        package = build_deployment_packages(
            job, {"LIN": _store_script(RUNNER_FILES["LIN"])}
        )[0]
        actions = list(
            DeploymentAction.objects.filter(package=package).order_by("priority")
        )
        assert [a.action_type for a in actions] == ["STORE", "EXEC"]
        assert "-UpgradePolicyFile" not in actions[1].command

    def test_non_upgrade_all_jobs_never_carry_the_policy(self, assets, user):
        from deployment.action.models import DeploymentAction
        from extensions.pkgmgr.services import build_deployment_packages
        from extensions.pkgmgr.views import RUNNER_FILES, _store_script

        settings = PkgSettings.load()
        settings.upgrade_blacklist = ["vim"]
        settings.save()
        PkgPackage.objects.create(manager="apt", package_id="vim")
        job = create_job(
            "upgrade", "vim", "machine", [assets[0].id], user=user, manager="apt"
        )
        package = build_deployment_packages(
            job, {"LIN": _store_script(RUNNER_FILES["LIN"])}
        )[0]
        actions = list(
            DeploymentAction.objects.filter(package=package).order_by("priority")
        )
        assert [a.action_type for a in actions] == ["STORE", "EXEC"]
        assert "-UpgradePolicyFile" not in actions[1].command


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
            if status == "done":
                # Retention-eligible jobs must have terminal Results; a
                # manually relabelled job with pending Results is protected.
                from deployment.result.models import Result

                Result.objects.filter(
                    package__in=job.deployment_packages.all()
                ).update(status=0)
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

    def test_repo_serializer_required_messages_name_the_field(self, db):
        """A validation message is the whole UI text - it has to say what.

        The frontend renders the first error string verbatim, so
        "required for apt" reached the operator without ever naming the
        missing field.
        """

        from extensions.pkgmgr.serializers import PkgRepositorySerializer

        missing_suite = PkgRepositorySerializer(
            data={
                "name": "debian",
                "manager": "apt",
                "url": "https://x.example/deb",
                "suite": "",
            }
        )
        assert not missing_suite.is_valid()
        message = str(missing_suite.errors["suite"][0])
        assert message.startswith("a suite is required for apt repositories")
        assert "bookworm" in message

        missing_url = PkgRepositorySerializer(
            data={"name": "debian", "manager": "apt", "url": "", "suite": "stable"}
        )
        assert not missing_url.is_valid()
        assert str(missing_url.errors["url"][0]).startswith("a repository URL is required")

        # other managers do not need a suite
        no_suite = PkgRepositorySerializer(
            data={"name": "fedora", "manager": "dnf", "url": "https://x.example/rpm"}
        )
        assert no_suite.is_valid(), no_suite.errors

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


class TestReviewedFixes:
    """Regression tests for the reviewed fix set."""

    def test_retry_propagates_manager(self, db, user, assets, rf, monkeypatch):
        """B1: a retried job keeps the original job's provider."""
        from extensions.pkgmgr import views as pkg_views
        from extensions.pkgmgr.models import PkgJob

        old = PkgJob.objects.create(
            type="install",
            package_id="vim",
            manager="apt",
            target_type="machine",
            target_ids=[assets[0].id],
            asset_ids=[assets[0].id],
            status="failed",
            automated=True,
            close_processes=["stale-process"],
        )
        # This unit test isolates provider propagation.  Real Result/retry
        # behavior is covered by test_backend_regressions.py.
        monkeypatch.setattr(
            pkg_views, "failed_asset_ids_for_retry", lambda job: [assets[0].id]
        )
        monkeypatch.setattr(
            pkg_views,
            "preview_for_job",
            lambda job: {
                "asset_ids": [assets[0].id],
                "target_count": 1,
                "close_processes": ["reviewed-process"],
                "close_processes_by_os": {
                    "WIN": [],
                    "LIN": ["reviewed-process"],
                    "MAC": [],
                },
            },
        )
        monkeypatch.setattr(pkg_views, "prepare_job_build", lambda *args, **kwargs: {})
        monkeypatch.setattr(
            pkg_views, "_build_and_assign", lambda job, request, context=None: None
        )

        request = rf.post("/jobs/{}/retry/".format(old.id))
        request.user = user
        request.data = {
            "confirmed_asset_ids": [assets[0].id],
            "confirmed_close_processes": ["reviewed-process"],
            "confirmed_close_processes_by_os": {
                "WIN": [],
                "LIN": ["reviewed-process"],
                "MAC": [],
            },
        }
        view = pkg_views.PkgJobViewSet()
        monkeypatch.setattr(view, "get_object", lambda: old)
        response = view.retry(request)
        assert response.status_code == 201, response.data
        new_job = PkgJob.objects.exclude(id=old.id).get()
        assert new_job.manager == "apt"
        assert new_job.type == "install"
        assert new_job.package_id == "vim"
        assert new_job.close_processes == ["reviewed-process"]
        assert new_job.close_processes != old.close_processes
        assert new_job.automated is False
        assert new_job.asset_ids == [assets[0].id]

    def test_settings_scope_ids_validator(self, db):
        """S2: auto_upgrade_scope_ids must be a list of ints (empty ok)."""
        from extensions.pkgmgr.serializers import PkgSettingsSerializer

        ser = PkgSettingsSerializer(data={"auto_upgrade_scope_ids": "not-a-list"})
        assert not ser.is_valid()
        assert "auto_upgrade_scope_ids" in ser.errors

        ser = PkgSettingsSerializer(data={"auto_upgrade_scope_ids": [1, "two"]})
        assert not ser.is_valid()
        assert "auto_upgrade_scope_ids" in ser.errors

        ser = PkgSettingsSerializer(data={"auto_upgrade_scope_ids": [1, True]})
        assert not ser.is_valid()

        for scope_type, valid in (
            # a single-select scope takes exactly one id / one tag value
            ("asset_group", []),
            ("asset_group", [1]),
            ("multi_group", [1, 2, 3]),
            ("tag", []),
            ("tag", ["prod"]),
            ("multi_tag", ["prod", "lab"]),
        ):
            ser = PkgSettingsSerializer(
                data={
                    "auto_upgrade_scope_type": scope_type,
                    "auto_upgrade_scope_ids": valid,
                }
            )
            assert ser.is_valid(), ser.errors
            assert ser.validated_data["auto_upgrade_scope_ids"] == valid

    def test_ingestion_long_manager_truncated_consistently(self, assets):
        """S4: the prune exclusion must use the same truncated manager
        value as the stored row, so a rescan never deletes it."""
        long_manager = "a" * 30  # model column truncates at 16
        rows = [
            {
                "id": "vim",
                "name": "vim",
                "version": "1.0",
                "is_upgradable": False,
                "source": "repo",
                "manager": long_manager,
                "scope": "machine",
                "pm_available": "True",
                "pm_version": "3.0",
                "error": "",
            }
        ]
        ingest_asset(assets[0], rows=rows)
        assert (
            PkgInstalled.objects.filter(
                asset=assets[0], manager="a" * 16, package_identifier="vim"
            ).count()
            == 1
        )
        # second scan: the freshly-stored row must survive the prune
        ingest_asset(assets[0], rows=rows)
        assert (
            PkgInstalled.objects.filter(
                asset=assets[0], manager="a" * 16, package_identifier="vim"
            ).count()
            == 1
        )

    def test_ingestion_caps_last_payload(self, assets):
        """S4: a huge agent payload is stored truncated, bounded in size."""
        import json as json_mod

        big_rows = [
            {
                "id": f"pkg-{i}",
                "name": "x" * 500,
                "version": "1.0",
                "manager": "apt",
                "pm_available": "True",
                "pm_version": "3.0",
            }
            for i in range(500)
        ]
        state = ingest_asset(assets[0], rows=big_rows)
        assert state.last_payload.get("truncated") is True
        assert 0 < len(state.last_payload["rows"]) < len(big_rows)
        assert (
            len(json_mod.dumps(state.last_payload).encode("utf-8")) <= 64 * 1024
        )

    def test_upgrade_all_close_list_overlong_fails(self, assets, db):
        """S5: close names are never silently truncated to fit a command."""
        from extensions.pkgmgr.models import PkgInstalled, PkgPackage

        for i in range(15):
            package = PkgPackage.objects.create(
                package_id=f"pkg-{i}",
                manager="apt",
                close_before_install=True,
                process_list=f"some-service-name-{i}",
            )
            PkgInstalled.objects.create(
                asset=assets[0],
                package=package,
                package_identifier=package.package_id,
                manager="apt",
                is_upgradable=True,
            )
        job = create_job(
            "upgrade_all", "", "machine", [assets[0].id], manager="apt"
        )
        with pytest.raises(ValueError, match="200"):
            runner_command(job, "LIN")

    def test_close_processes_respects_job_manager(self, assets, db):
        """S5: the catalog lookup for the close list is filtered by the
        job's provider - another provider's entry must not win."""
        from extensions.pkgmgr.models import PkgPackage
        from extensions.pkgmgr.services import _close_processes_for

        PkgPackage.objects.create(
            package_id="firefox",
            manager="flatpak",
            close_before_install=True,
            process_list="firefox",
        )
        PkgPackage.objects.create(
            package_id="firefox",
            manager="apt",
            close_before_install=False,
            process_list="firefox-bin",
        )
        job = create_job("install", "firefox", "machine", [assets[0].id])
        job.manager = "apt"
        job.save()
        # apt's catalog entry says no close -> empty list, even though the
        # flatpak entry is flagged
        assert _close_processes_for(job) == []
        job.manager = "flatpak"
        job.save()
        assert _close_processes_for(job) == ["firefox"]

    def test_cleanup_keeps_bootstrap_packages(self, db):
        """S3: the persistent collector bootstrap packages are never
        removed by the retention cleanup."""
        from datetime import timedelta

        from django.utils import timezone

        from deployment.package.models import Package
        from extensions.pkgmgr.cleanup import cleanup_packages

        for name, os_key in (
            ("PkgMgr collector bootstrap [WIN]", "WIN"),
            ("PkgMgr collector bootstrap [LIN]", "LIN"),
            ("PkgMgr collector bootstrap [MAC]", "MAC"),
        ):
            package = Package.objects.create(name=name, target_os=os_key)
            # old + jobless: exactly what the retention pass deletes
            Package.objects.filter(id=package.id).update(
                date_created=timezone.now() - timedelta(days=400)
            )
        cleanup_packages(retention_days=14)
        assert Package.objects.filter(
            name__startswith="PkgMgr collector bootstrap"
        ).count() == 3

