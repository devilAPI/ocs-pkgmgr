"""One-time setup: create the PkgMgr template sections + automation row.

- Windows Template section "PkgMgr WIN": runs the combined winget + WSL2
  brew collector (PowerShell) from its staged path.
- Linux Template section "PkgMgr LIN": runs the multi-manager collector
  (bash) from its staged path.
- Reconciled bootstrap packages per OS store collectors + runners into their
  staged directories (assign with --assign-to-group). Changed content re-arms
  affected Results; unchanged successful Results are never reset.
- --bootstrap-only stages scripts without changing templates/schedulers so a
  rollout can verify deployment Results before switching the template.
- Syncs the automation Scheduler rows for inventory ingestion/auto-upgrade.

Row schema (both collectors, identical keys):
  id, name, version, available_version, is_upgradable, source, manager,
  scope, pm_available, pm_version, error
Optional rolling-upgrade keys: manager_available, manager_version, manager_error.
"""

import json
import logging
from pathlib import Path

from django.core.management.base import BaseCommand
from inventory.field.models import Field
from inventory.section.models import Section
from inventory.template.models import Template

logger = logging.getLogger("extensions.pkgmgr")

def load_config():
    """Read config.json lazily (never at module import time).

    Django imports every command module at startup; a corrupt or missing
    config.json must not brick every manage.py invocation - only this
    command's execution may fail on it.
    """
    return json.loads(
        (Path(__file__).resolve().parents[2] / "config.json").read_text(encoding="utf-8")
    )

WIN_SECTION_NAME = "PkgMgr WIN"
LIN_SECTION_NAME = "PkgMgr LIN"
MAC_SECTION_NAME = "PkgMgr MAC"

# template field name -> (json row key, order)
FIELD_SPECS = [
    ("PACKAGE_ID", "id", 1),
    ("NAME", "name", 2),
    ("VERSION", "version", 3),
    ("AVAILABLE_VERSION", "available_version", 4),
    ("IS_UPGRADABLE", "is_upgradable", 5),
    ("SOURCE", "source", 6),
    ("MANAGER", "manager", 7),
    ("SCOPE", "scope", 8),
    ("PM_AVAILABLE", "pm_available", 9),
    ("PM_VERSION", "pm_version", 10),
    ("ERROR", "error", 11),
    # Optional rolling-upgrade fields.  They must exist as core template
    # fields or InventoryField rows can never deliver them to ingestion.
    ("MANAGER_AVAILABLE", "manager_available", 12),
    ("MANAGER_VERSION", "manager_version", 13),
    ("MANAGER_ERROR", "manager_error", 14),
]


class Command(BaseCommand):
    help = (
        "Provision the pkgmgr extension: WIN + LIN template sections, "
        "collector bootstrap packages and the automation scheduler row."
    )

    def add_arguments(self, parser):
        parser.add_argument(
            "--assign-to-group",
            type=int,
            default=None,
            help="AssetGroup id to assign the collector bootstrap packages to",
        )
        parser.add_argument(
            "--bootstrap-only",
            action="store_true",
            help="Reconcile/assign bootstrap scripts without changing templates or schedulers",
        )
        parser.add_argument(
            "--assign-to-all",
            action="store_true",
            help=(
                "Assign the collector bootstrap packages to EVERY matching "
                "asset (OS-matched), not just one group. Deliberately "
                "explicit: this pushes executable scripts to the whole "
                "fleet through the deployment engine."
            ),
        )

    def handle(self, *args, **options):
        config = load_config()
        # Stage updated scripts before pointing templates at them.  With
        # --bootstrap-only, wait for successful deployment Results before a
        # second normal setup run changes the template command.
        self._assign_bootstrap_packages(
            options.get("assign_to_group"), assign_all=options.get("assign_to_all")
        )
        if options.get("bootstrap_only"):
            self.stdout.write(self.style.SUCCESS("pkgmgr bootstrap reconciliation done."))
            return
        self._heal_orphan_templates()
        self._ensure_section(
            WIN_SECTION_NAME,
            os_keys=["WIN"],
            command=(
                "powershell -NoProfile -ExecutionPolicy Bypass -File "
                f"{config['win_collector_local_path']}"
            ),
        )
        self._ensure_section(
            LIN_SECTION_NAME,
            os_keys=["DEB", "RHEL"],
            command=f"/bin/bash {config['linux_collector_local_path']}",
        )
        self._ensure_section(
            MAC_SECTION_NAME,
            os_keys=["MAC"],
            command=f"/bin/bash {config['mac_collector_local_path']}",
        )
        self._ensure_scheduler_row()
        self.stdout.write(self.style.SUCCESS("pkgmgr setup done."))

    def _heal_orphan_templates(self):
        """Remove templates created by older pkgmgr_setup versions.

        Early versions attached the section to a freshly created template
        with the invalid os code "LIN" (the template system uses DEB/RHEL
        for Linux, not LIN), which no agent ever fetches. Sections attached
        to those templates are cascade-deleted; _ensure_section recreates
        them on the real core templates.
        """
        orphans = Template.objects.filter(
            name__startswith="PkgMgr extension template"
        ).exclude(os__in=["WIN", "DEB", "RHEL", "MAC", "LEG", "SNMP"])
        for tpl in orphans:
            self.stdout.write(
                f"deleting orphan template '{tpl.name}' (os={tpl.os}, {tpl.id})"
            )
            tpl.delete()

    def _ensure_section(self, section_name, os_keys, command):
        """Attach (or update) the section on every template of the given OS family.

        We never create templates: the core ships protected templates for
        every supported OS, and agents only fetch those (matched by the
        template system's os codes: WIN, DEB, RHEL, MAC, LEG, SNMP).
        """
        method = "PW" if os_keys == ["WIN"] else "BASH"
        templates = list(Template.objects.filter(os__in=os_keys))
        if not templates:
            self.stdout.write(
                self.style.WARNING(
                    f"no template with os in {os_keys} found - skip section "
                    f"'{section_name}'. Install the core default templates first."
                )
            )
            return
        for template in templates:
            # drop same-named sections wrongly attached to templates outside
            # this OS family (heals installs from earlier versions)
            stale_qs = Section.objects.filter(name=section_name).exclude(
                template__os__in=os_keys
            )
            for stale in stale_qs:
                self.stdout.write(
                    f"removing misplaced section '{stale.name}' from template "
                    f"'{stale.template.name}' (os={stale.template.os})"
                )
                stale.delete()
            section = Section.objects.filter(name=section_name, template=template).first()
            created = section is None
            if section is None:
                section = Section.objects.create(
                    name=section_name,
                    template=template,
                    retrieval_method=method,
                    retrieval_output="JSON",
                    target=command,
                    is_active=True,
                )
            else:
                section.retrieval_method = method
                section.retrieval_output = "JSON"
                section.target = command
                section.template = template
                section.is_active = True
                section.save()
            self.stdout.write(
                f"{'created' if created else 'updated'} template section "
                f"'{section_name}' on '{template.name}' (os={template.os})"
            )
            self._ensure_fields(section)

    def _ensure_fields(self, section):
        for name, retrieval_value, order in FIELD_SPECS:
            _, created = Field.objects.update_or_create(
                section=section,
                name=name,
                defaults={
                    "retrieval_value": retrieval_value,
                    "retrieval_method": None,
                    "retrieval_output": None,
                    "order": order,
                },
            )
            self.stdout.write(
                f"{'created' if created else 'updated'} section field '{name}'"
            )
        valid_names = {name for name, _, _ in FIELD_SPECS}
        for stale in Field.objects.filter(section=section).exclude(name__in=valid_names):
            stale.delete()
            self.stdout.write(f"removed stale section field '{stale.name}'")

    def _ensure_scheduler_row(self):
        from extensions.pkgmgr.automation_task import sync_scheduler_row
        from extensions.pkgmgr.models import PkgSettings

        settings = PkgSettings.load()
        sync_scheduler_row(settings)
        self.stdout.write("inventory + automation scheduler rows synced")

    def _assign_bootstrap_packages(self, group_id, assign_all=False):
        """Reconcile bootstrap actions/files and assign them when requested.

        Existing successful Results are left untouched when script content is
        unchanged.  A real action/file change re-arms only this package's
        Results, so agents receive the new scripts without resetting every
        successful deployment on each setup run.
        """
        import hashlib

        from asset.asset_group.models import AssetGroup
        from deployment.action.models import DeploymentAction
        from deployment.package.models import Package
        from deployment.result.models import Result
        from extensions.pkgmgr.storage import package_dir, store_script

        config = load_config()
        group = None
        if group_id is not None:
            group = AssetGroup.objects.filter(id=group_id).first()
            if not group:
                self.stdout.write(self.style.ERROR(f"asset group {group_id} not found"))
                return

        mkdir_commands = {
            "WIN": (
                "powershell -NoProfile -Command "
                "New-Item -ItemType Directory -Force "
                "-Path C:\\ProgramData\\OCSInventory\\pkgmgr"
            ),
            "LIN": "/bin/mkdir -p /usr/local/lib/ocs-pkgmgr",
            "MAC": "/bin/mkdir -p /usr/local/lib/ocs-pkgmgr",
        }

        def _matches(asset, os_key):
            osname = (asset.osname or "").lower()
            if os_key == "WIN":
                return "windows" in osname
            if os_key == "MAC":
                return "mac" in osname or "darwin" in osname
            return (
                "windows" not in osname
                and "mac" not in osname
                and "darwin" not in osname
            )

        def _shipped_digest(script_name):
            return hashlib.sha256(
                (package_dir() / "scripts" / script_name).read_bytes()
            ).hexdigest()

        def _stored_digest(file_entry):
            if not file_entry or not getattr(file_entry, "file", None):
                return None
            try:
                digest = hashlib.sha256()
                with file_entry.file.open("rb") as handle:
                    for chunk in iter(lambda: handle.read(65536), b""):
                        digest.update(chunk)
                return digest.hexdigest()
            except (OSError, ValueError):
                return None

        # Dependencies are stored before the combined Windows wrapper.  The
        # wrapper needs every provider collector (winget, choco, brew) in the
        # same directory; a collector that is missing there is skipped, so a
        # rolling upgrade never reports the provider as broken.
        bootstrap_specs = [
            (
                "PkgMgr collector bootstrap [WIN]",
                "WIN",
                [
                    "win/winget-collector.ps1",
                    "win/choco-collector.ps1",
                    "win/brew-collector.ps1",
                    "win/winget-runner.ps1",
                    "win/brew-runner.ps1",
                    "win/pkgmgr-collector.ps1",
                    "win/bootstrap.ps1",
                ],
                config["win_stage_dir"],
            ),
            (
                "PkgMgr collector bootstrap [LIN]",
                "LIN",
                ["linux/collector.sh", "linux/runner.sh"],
                config["linux_stage_dir"],
            ),
            (
                "PkgMgr collector bootstrap [MAC]",
                "MAC",
                ["macos/brew-collector.sh", "macos/brew-runner.sh"],
                config["mac_stage_dir"],
            ),
        ]
        description = (
            "Stages the pkgmgr collectors + runners so template sections can "
            "invoke them. Generated by pkgmgr_setup; unchanged Results are "
            "not reset and changed content is re-armed."
        )

        for name, os_key, scripts, dest_dir in bootstrap_specs:
            package = Package.objects.filter(name=name).first()
            if package is None and group is None and not assign_all:
                # A no-target setup reconciles existing bootstraps only; it
                # must not create unassigned packages as a side effect.
                continue
            changed = package is None
            if package is None:
                package = Package.objects.create(
                    name=name, description=description, target_os=os_key
                )
                self.stdout.write(f"bootstrap package {package.id} created")
            else:
                updates = {}
                if package.description != description:
                    package.description = description
                    updates["description"] = description
                if package.target_os != os_key:
                    package.target_os = os_key
                    updates["target_os"] = os_key
                    changed = True
                if updates:
                    package.save(update_fields=list(updates))

            desired = [
                {
                    "name": f"Create stage dir {os_key}",
                    "priority": 1,
                    "action_type": "EXEC",
                    "command": mkdir_commands[os_key],
                    "file": None,
                    "original_file_name": None,
                    "script": None,
                }
            ]
            for index, script_name in enumerate(scripts, start=2):
                desired.append(
                    {
                        "name": f"Store {script_name}",
                        "priority": index,
                        "action_type": "STORE",
                        "command": dest_dir,
                        "file": None,
                        "original_file_name": Path(script_name).name,
                        "script": script_name,
                    }
                )

            if os_key == "WIN":
                secure_command = (
                    "powershell -NoProfile -ExecutionPolicy Bypass -File "
                    + config["win_stage_dir"]
                    + "\\bootstrap.ps1"
                )
                if len(secure_command) > 200:
                    raise ValueError("Windows bootstrap EXEC exceeds the core 200-char limit")
                desired.append(
                    {
                        "name": "Secure stage dirs WIN",
                        "priority": len(scripts) + 2,
                        "action_type": "EXEC",
                        "command": secure_command,
                        "file": None,
                        "original_file_name": None,
                        "script": None,
                    }
                )

            used_action_ids = set()
            for spec in desired:
                action = (
                    DeploymentAction.objects.filter(
                        package=package, name=spec["name"]
                    )
                    .order_by("id")
                    .first()
                )
                script_name = spec["script"]
                file_entry = None
                if script_name:
                    if action is not None:
                        file_entry = action.file
                        if _stored_digest(file_entry) != _shipped_digest(script_name):
                            file_entry = store_script(script_name)
                            changed = True
                    else:
                        file_entry = store_script(script_name)
                if action is None:
                    created_action = DeploymentAction.objects.create(
                        package=package,
                        name=spec["name"],
                        priority=spec["priority"],
                        action_type=spec["action_type"],
                        command=spec["command"],
                        file=file_entry,
                        original_file_name=spec["original_file_name"],
                    )
                    used_action_ids.add(created_action.id)
                    changed = True
                    continue
                used_action_ids.add(action.id)
                updates = {}
                for field in (
                    "priority",
                    "action_type",
                    "command",
                    "original_file_name",
                ):
                    value = spec[field]
                    if getattr(action, field) != value:
                        setattr(action, field, value)
                        updates[field] = value
                        changed = True
                if action.file_id != (file_entry.id if file_entry else None):
                    action.file = file_entry
                    updates["file"] = file_entry
                    changed = True
                if updates:
                    action.save(update_fields=list(updates))

            stale_actions = DeploymentAction.objects.filter(package=package).exclude(
                id__in=used_action_ids
            )
            stale_count = stale_actions.count()
            if stale_count:
                stale_actions.delete()
                changed = True

            keep_ids = None
            if group is not None or assign_all:
                if group is not None:
                    assets_qs = group.assets.all()
                else:
                    from asset.inventory_base.models import InventoryBase

                    assets_qs = InventoryBase.objects.all()
                keep_ids = [
                    asset.id for asset in assets_qs if _matches(asset, os_key)
                ]
                for asset in assets_qs.filter(id__in=keep_ids):
                    row, created = Result.objects.get_or_create(
                        package=package,
                        asset=asset,
                        defaults={"group": group, "name": name, "status": 1},
                    )
                    if created:
                        self.stdout.write(
                            f"assigned {package.name} to asset {asset.name}"
                        )
                    else:
                        metadata = {}
                        if group is not None and row.group_id != group.id:
                            row.group = group
                            metadata["group"] = group
                        if row.name != name:
                            row.name = name
                            metadata["name"] = name
                        if metadata:
                            # Deliberately preserve row.status here.
                            row.save(update_fields=list(metadata))
                stale_results = Result.objects.filter(package=package).exclude(
                    asset_id__in=keep_ids
                )
                stale_results.delete()

            if changed:
                # Only a real package/action/file change re-arms deployments.
                # New Result rows are already pending; existing successful or
                # failed rows for unchanged packages were never touched above.
                results = Result.objects.filter(package=package)
                if keep_ids is not None:
                    results = results.filter(asset_id__in=keep_ids)
                results.update(status=1, comment="")
                self.stdout.write(
                    f"bootstrap package {package.id} changed; affected Results re-armed"
                )
            else:
                self.stdout.write(f"bootstrap package {package.id} unchanged")
