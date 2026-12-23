"""One-time setup: create the PkgMgr template sections + automation row.

- Windows Template section "PkgMgr WIN": runs the winget collector
  (PowerShell) from its staged path.
- Linux Template section "PkgMgr LIN": runs the multi-manager collector
  (bash) from its staged path.
- Optional bootstrap packages per OS storing the collector + runner into
  their staged directories (assign to a group with --assign-to-group).
- Syncs the automation Scheduler row for the auto-upgrade task.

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

    def handle(self, *args, **options):
        config = load_config()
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
        if options.get("assign_to_group"):
            self._assign_bootstrap_packages(options["assign_to_group"])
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

    def _assign_bootstrap_packages(self, group_id):
        """Create one-time packages staging the collectors + runners per OS."""
        from asset.asset_group.models import AssetGroup
        from deployment.action.models import DeploymentAction
        from deployment.package.models import Package
        from deployment.result.models import Result
        from extensions.pkgmgr.storage import store_script as _store_script

        config = load_config()
        group = AssetGroup.objects.filter(id=group_id).first()
        if not group:
            self.stdout.write(self.style.ERROR(f"asset group {group_id} not found"))
            return

        # EXEC that creates the stage dir before the STORE actions run:
        # the agent's STORE requires an existing target directory
        MKDIR_COMMANDS = {
            "WIN": (
                "powershell -NoProfile -Command "
                "New-Item -ItemType Directory -Force "
                "-Path C:\\ProgramData\\OCSInventory\\pkgmgr"
            ),
            "LIN": "/bin/mkdir -p /usr/local/lib/ocs-pkgmgr",
            "MAC": "/bin/mkdir -p /usr/local/lib/ocs-pkgmgr",
        }
        # which assets a bootstrap may target (osname fallback; machines
        # without a scan yet report no manager)
        def _matches(asset, os_key):
            osname = (asset.osname or "").lower()
            if os_key == "WIN":
                return "windows" in osname
            if os_key == "MAC":
                return "mac" in osname or "darwin" in osname
            return "windows" not in osname and "mac" not in osname \
                and "darwin" not in osname

        bootstrap_specs = [
            ("PkgMgr collector bootstrap [WIN]", "WIN", "win/winget-collector.ps1",
             config["win_stage_dir"]),
            ("PkgMgr collector bootstrap [LIN]", "LIN", "linux/collector.sh",
             config["linux_stage_dir"]),
            ("PkgMgr collector bootstrap [MAC]", "MAC", "macos/brew-collector.sh",
             config["mac_stage_dir"]),
        ]
        for name, os_key, script, dest_dir in bootstrap_specs:
            # two STORE actions: collector + runner for this OS
            package = Package.objects.filter(name=name).first()
            if not package:
                package = Package.objects.create(
                    name=name,
                    description=(
                        "Stages the pkgmgr collector + runner so the template "
                        "section can invoke them. Generated by the pkgmgr "
                        "extension (pkgmgr_setup)."
                    ),
                    target_os=os_key,
                )
                runner = {
                    "WIN": "win/winget-runner.ps1",
                    "LIN": "linux/runner.sh",
                    "MAC": "macos/brew-runner.sh",
                }[os_key]
                DeploymentAction.objects.create(
                    package=package,
                    name=f"Create stage dir {os_key}",
                    priority=1,
                    action_type="EXEC",
                    command=MKDIR_COMMANDS[os_key],
                    file=None,
                    original_file_name=None,
                )
                for script_name in ([script, runner]):
                    file_entry = _store_script(script_name)
                    DeploymentAction.objects.create(
                        package=package,
                        name=f"Store {script_name}",
                        priority=2 if script_name == script else 3,
                        action_type="STORE",
                        command=dest_dir,
                        file=file_entry,
                        original_file_name=Path(script_name).name,
                    )
                self.stdout.write(f"bootstrap package {package.id} created")
            # one Result per matching target asset: the agent only sees
            # Results matching its own asset id (group-only rows are never
            # fetched), and an asset never gets another OS's bootstrap
            for asset in group.assets.all():
                if not _matches(asset, os_key):
                    continue
                _, created = Result.objects.update_or_create(
                    package=package,
                    asset=asset,
                    defaults={"group": group, "name": name, "status": 1},
                )
                if created:
                    self.stdout.write(
                        f"assigned {package.name} to asset {asset.name}"
                    )
            # drop assignments the OS filter no longer covers (and the
            # group-only rows from older versions, which were never fetched)
            keep_ids = [
                a.id for a in group.assets.all() if _matches(a, os_key)
            ]
            stale = Result.objects.filter(package=package).exclude(
                asset_id__in=keep_ids
            )
            for row in stale:
                row.delete()
                self.stdout.write(
                    f"removed stale result row (asset {row.asset_id})"
                )
