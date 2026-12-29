"""WSL runner selection and bootstrap reconciliation regressions."""
from io import StringIO
import shutil

import pytest
from django.contrib.auth.models import User
from django.core.management import call_command
from asset.asset_group.models import AssetGroup
from asset.inventory_base.models import InventoryBase
from deployment.action.models import DeploymentAction
from deployment.package.models import Package
from deployment.result.models import Result
from filemanager.models import FileManager

from extensions.pkgmgr import storage
from extensions.pkgmgr.management.commands.pkgmgr_setup import Command

WIN_BOOTSTRAP = "PkgMgr collector bootstrap [WIN]"


@pytest.fixture
def bootstrap_env(db, tmp_path, monkeypatch):
    real_root = storage.package_dir()
    shutil.copytree(real_root / "scripts", tmp_path / "scripts")
    monkeypatch.setattr(storage, "package_dir", lambda: tmp_path)
    before_files = set(FileManager.objects.values_list("id", flat=True))
    user = User.objects.create_user("pkgmgr-bootstrap-owner")
    group = AssetGroup.objects.create(name="pkgmgr-bootstrap-test", user=user)
    asset = InventoryBase.objects.create(
        name="bootstrap-win",
        uuid="bootstrap-win",
        osname="Microsoft Windows 11",
    )
    group.assets.add(asset)
    command = Command()
    command.stdout = StringIO()
    yield command, group, asset, tmp_path
    Package.objects.filter(name__startswith="PkgMgr collector bootstrap").delete()
    FileManager.objects.exclude(id__in=before_files).delete()


def _action_files(package):
    return {
        action.original_file_name: action.file_id
        for action in DeploymentAction.objects.filter(package=package)
        if action.action_type == "STORE"
    }


def test_bootstrap_preserves_unchanged_results_and_rearms_real_changes(bootstrap_env):
    command, group, asset, tmp_path = bootstrap_env
    command._assign_bootstrap_packages(group.id)
    package = Package.objects.get(name=WIN_BOOTSTRAP)
    result = Result.objects.get(package=package, asset=asset)
    result.status = 0
    result.comment = "successful baseline"
    result.save(update_fields=["status", "comment"])
    original_files = _action_files(package)
    assert set(original_files) == {
        "winget-collector.ps1",
        "brew-collector.ps1",
        "pkgmgr-runner.ps1",
        "brew-runner.ps1",
        "pkgmgr-collector.ps1",
        "choco-collector.ps1",
        "bootstrap.ps1",
    }
    secure = DeploymentAction.objects.get(
        package=package, name="Secure stage dirs WIN"
    )
    assert secure.action_type == "EXEC"
    assert secure.command.endswith("bootstrap.ps1")
    assert len(secure.command) <= 200
    assert secure.priority > max(
        action.priority
        for action in DeploymentAction.objects.filter(
            package=package, action_type="STORE"
        )
    )

    command._assign_bootstrap_packages(group.id)
    result.refresh_from_db()
    assert result.status == 0
    assert result.comment == "successful baseline"
    assert _action_files(package) == original_files

    # Change one shipped script in the isolated fixture.  Only that file entry
    # is replaced and only this changed package's Results are re-armed.
    script = tmp_path / "scripts" / "win" / "winget-collector.ps1"
    script.write_text(script.read_text() + "\n# fixture content change\n")
    command._assign_bootstrap_packages(group.id)
    result.refresh_from_db()
    assert result.status == 1
    assert result.comment == ""
    changed_files = _action_files(package)
    assert changed_files["winget-collector.ps1"] != original_files["winget-collector.ps1"]
    assert changed_files["brew-collector.ps1"] == original_files["brew-collector.ps1"]
    assert changed_files["brew-runner.ps1"] == original_files["brew-runner.ps1"]


def test_bootstrap_only_does_not_touch_templates_or_schedulers(monkeypatch):
    calls = []

    def fake_assign(self, group_id, assign_all=False):
        calls.append(group_id)

    def forbidden(self, *args, **kwargs):
        raise AssertionError("bootstrap-only changed templates/schedulers")

    monkeypatch.setattr(Command, "_assign_bootstrap_packages", fake_assign)
    monkeypatch.setattr(Command, "_ensure_section", forbidden)
    monkeypatch.setattr(Command, "_ensure_scheduler_row", forbidden)
    monkeypatch.setattr(Command, "_heal_orphan_templates", forbidden)
    output = StringIO()
    call_command("pkgmgr_setup", "--bootstrap-only", stdout=output)
    assert calls == [None]
    assert "bootstrap reconciliation done" in output.getvalue()
