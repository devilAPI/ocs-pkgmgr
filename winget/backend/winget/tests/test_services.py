"""Unit tests for the winget extension backend.

Run inside the OCS v3 backend test environment (pytest, see vendor repo
conftest.py): copy the extension into EXTENSIONS_DIR, install+enable it,
then:  pytest extensions/winget
"""

import json

import pytest
from django.contrib.auth.models import User

from extensions.winget.ingestion import ingest_asset
from extensions.winget.models import (
    WingetInstalled,
    WingetMachineState,
    WingetPackage,
    WingetSettings,
)
from extensions.winget.services import (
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
        "scope": "machine",
        "winget_available": "True",
        "winget_version": "1.7.0",
        "error": "",
    },
    {
        "id": "PDF24.PDF24Creator",
        "name": "PDF24 Creator",
        "version": "11.15.1",
        "available_version": "11.20.0",
        "is_upgradable": True,
        "scope": "user",
        "winget_available": "True",
        "winget_version": "1.7.0",
        "error": "",
    },
]


class TestIngestion:
    def test_ingest_populates_state_and_rows(self, assets):
        state = ingest_asset(assets[0], rows=ROWS)
        assert state.winget_available is True
        assert state.winget_version == "1.7.0"
        assert state.pending_upgrade_count == 1
        assert WingetInstalled.objects.filter(asset=assets[0]).count() == 2
        pdf = WingetInstalled.objects.get(asset=assets[0], package_identifier="PDF24.PDF24Creator")
        assert pdf.is_upgradable is True
        assert pdf.available_version == "11.20.0"
        assert pdf.user_scope_only is True

    def test_catalog_autodiscovery(self, assets):
        ingest_asset(assets[0], rows=ROWS)
        assert WingetPackage.objects.filter(package_id="7zip.7zip").exists()
        assert WingetPackage.objects.filter(package_id="PDF24.PDF24Creator").exists()

    def test_prune_on_rescan(self, assets):
        ingest_asset(assets[0], rows=ROWS)
        smaller = [ROWS[0]]
        ingest_asset(assets[0], rows=smaller)
        assert WingetInstalled.objects.filter(asset=assets[0]).count() == 1

    def test_unavailable_machine(self, assets):
        state = ingest_asset(
            assets[0],
            rows=[
                {
                    "id": "",
                    "winget_available": "False",
                    "winget_version": "",
                    "error": "winget (App Installer) not available",
                }
            ],
        )
        assert state.winget_available is False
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
        cmd = runner_command(job)
        assert "UpgradeAll" in cmd
        assert len(cmd) <= 200

    def test_close_processes_included(self, assets, db):
        WingetPackage.objects.create(
            package_id="PDF24.PDF24Creator",
            close_before_install=True,
            process_list="PDF24, pdf24-Printer",
        )
        job = create_job("upgrade", "PDF24.PDF24Creator", "machine", [assets[0].id])
        cmd = runner_command(job)
        assert "-CloseProcesses" in cmd
        assert "PDF24,pdf24-Printer" in cmd
        assert len(cmd) <= 200


class TestJobPackages:
    def test_job_creates_package_actions_and_results(self, assets, user):
        from deployment.action.models import DeploymentAction
        from deployment.result.models import Result

        job = create_job(
            "install", "7zip.7zip", "machine", [assets[0].id, assets[1].id], user=user
        )
        # build with a fake file entry: use None file for both actions
        from extensions.winget.services import build_deployment_package

        package = build_deployment_package(job, file_entry=None)
        assert package.target_os == "WIN"
        actions = DeploymentAction.objects.filter(package=package).order_by("priority")
        assert [a.action_type for a in actions] == ["STORE", "EXEC"]
        # STORE points at the runner destination dir, EXEC at the absolute path
        assert actions[0].command.endswith("winget")
        assert "Invoke-WingetAction.ps1" in actions[1].command
        results = Result.objects.filter(package=package)
        assert results.count() == 2
        assert all(r.status == 1 for r in results)
        assert job.status == "assigned"
        assert job.deployment_package == package

    def test_status_aggregation(self, assets, db):
        job = create_job("upgrade_all", "", "machine", [assets[0].id, assets[1].id])
        from deployment.result.models import Result
        from extensions.winget.services import build_deployment_package

        package = build_deployment_package(job, file_entry=None)
        results = list(Result.objects.filter(package=package))
        results[0].status = 0  # success
        results[0].save()
        assert refresh_job_status(job) == "assigned"  # one still pending
        results[1].status = 3  # error
        results[1].save()
        assert refresh_job_status(job) == "partial"


class TestSettings:
    def test_singleton(self, db):
        s1 = WingetSettings.load()
        s2 = WingetSettings.load()
        assert s1.pk == s2.pk == 1

    def test_scheduler_sync(self, db):
        from automation.scheduler.models import Scheduler
        from extensions.winget.automation_task import TASK_NAME, sync_scheduler_row

        settings = WingetSettings.load()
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
    def test_cleanup_removes_stale_terminal_jobs_keeps_fresh(self, db, user):
        from datetime import timedelta

        from django.utils import timezone

        from deployment.package.models import Package
        from extensions.winget.cleanup import cleanup_packages
        from extensions.winget.models import WingetJob
        from extensions.winget.services import build_deployment_package
        from extensions.winget.views import RUNNER_FILE, _store_script

        def _mk_job(status, age):
            # build the package first (that sets status="assigned"), then
            # age the job and put it into the requested terminal state
            job = WingetJob.objects.create(
                type="upgrade_all",
                target_type="machine",
                target_ids=[],
                created_by=user,
                status="pending",
            )
            build_deployment_package(
                job, _store_script(RUNNER_FILE), RUNNER_FILE
            )
            WingetJob.objects.filter(id=job.id).update(
                status=status,
                created_at=timezone.now() - timedelta(days=age),
            )
            job.refresh_from_db()
            return job

        # stale done job with package -> cleaned
        stale = _mk_job("done", 30)
        # fresh pending job with package -> kept
        fresh = _mk_job("assigned", 0)
        # stale non-terminal job -> kept (still running)
        running = _mk_job("assigned", 30)

        stats = cleanup_packages(retention_days=14)

        assert not WingetJob.objects.filter(id=stale.id).exists()
        assert not Package.objects.filter(id=stale.deployment_package_id).exists()
        assert WingetJob.objects.filter(id=fresh.id).exists()
        assert Package.objects.filter(id=fresh.deployment_package_id).exists()
        assert WingetJob.objects.filter(id=running.id).exists()
        assert stats["jobs_deleted"] == 1

    def test_cleanup_never_touches_foreign_packages(self, db, user):
        from datetime import timedelta

        from django.utils import timezone

        from deployment.package.models import Package
        from extensions.winget.cleanup import cleanup_packages
        from extensions.winget.models import WingetJob

        foreign = Package.objects.create(
            name="Not winget", description="manual", target_os="WIN"
        )
        Package.objects.filter(id=foreign.id).update(
            date_created=timezone.now() - timedelta(days=400)
        )
        cleanup_packages(retention_days=14)
        assert Package.objects.filter(id=foreign.id).exists()
