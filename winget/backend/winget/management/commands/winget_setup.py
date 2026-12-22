"""One-time setup: create the Winget template section + auto-upgrade task row.

- Creates (or updates) a Windows Template section named "Winget" whose target
  is the PowerShell collector invocation, with one JSON field for the payload.
- Creates a deployment package that installs the collector script into
  %ProgramData%\\OCSInventory\\winget\\ on all Windows machines (one-time
  provisioning; the template then re-invokes it at every inventory).
- Syncs the automation Scheduler row for the auto-upgrade task.
"""

import json
import logging
from pathlib import Path

from django.core.management.base import BaseCommand
from django.utils import timezone
from inventory.field.models import Field
from inventory.section.models import Section
from inventory.template.models import Template

logger = logging.getLogger("extensions.winget")

CONFIG = json.loads(
    (Path(__file__).resolve().parents[2] / "config.json").read_text(encoding="utf-8")
)

SECTION_NAME = CONFIG["template_section_name"]
COLLECTOR_LOCAL_PATH = CONFIG["collector_local_path"]
WINGET_TEMPLATE_NAME = "Winget extension template"


class Command(BaseCommand):
    help = (
        "Provision the winget extension: template section, collector bootstrap "
        "deployment package and automation scheduler row."
    )

    def add_arguments(self, parser):
        parser.add_argument(
            "--assign-to-group",
            type=int,
            default=None,
            help="AssetGroup id to assign the collector bootstrap package to",
        )

    def handle(self, *args, **options):
        self._ensure_template_section()
        self._ensure_scheduler_row()
        if options.get("assign_to_group"):
            self._assign_bootstrap_package(options["assign_to_group"])
        self.stdout.write(self.style.SUCCESS("winget setup done."))

    def _ensure_template_section(self):
        # pick (or create) a Windows template to attach our section to
        template = Template.objects.filter(
            os="WIN", name=WINGET_TEMPLATE_NAME
        ).first()
        if not template:
            template = Template.objects.filter(os="WIN").first()
        if not template:
            template = Template.objects.create(
                name=WINGET_TEMPLATE_NAME, os="WIN", is_protected=True
            )
            self.stdout.write(f"created template {template.name} ({template.id})")

        # the agent executes the target without shell expansion: use a
        # fixed absolute path (no env vars, no quoting, no & operator)
        command = (
            "powershell -NoProfile -ExecutionPolicy Bypass -File "
            f"{COLLECTOR_LOCAL_PATH}"
        )
        section, created = Section.objects.update_or_create(
            name=SECTION_NAME,
            defaults={
                "retrieval_method": "PW",
                "retrieval_output": "JSON",
                "target": command,
                "template": template,
                "is_active": True,
            },
        )
        verb = "created" if created else "updated"
        self.stdout.write(f"{verb} template section '{SECTION_NAME}'")

        # one field per JSON key of the collector's row objects; the agent
        # iterates the JSON array rows and extracts each key per row, and the
        # server stores one InventorySection per row with these fields.
        field_specs = [
            ("PACKAGE_ID", "id", 1),
            ("NAME", "name", 2),
            ("VERSION", "version", 3),
            ("AVAILABLE_VERSION", "available_version", 4),
            ("IS_UPGRADABLE", "is_upgradable", 5),
            ("SCOPE", "scope", 6),
            ("WINGET_AVAILABLE", "winget_available", 7),
            ("WINGET_VERSION", "winget_version", 8),
            ("ERROR", "error", 9),
        ]
        for name, retrieval_value, order in field_specs:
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
        # drop any stale fields from earlier setup versions
        valid_names = {name for name, _, _ in field_specs}
        for stale in Field.objects.filter(section=section).exclude(name__in=valid_names):
            stale.delete()
            self.stdout.write(f"removed stale section field '{stale.name}'")

    def _ensure_scheduler_row(self):
        from extensions.winget.automation_task import sync_scheduler_row
        from extensions.winget.models import WingetSettings

        settings = WingetSettings.load()
        sync_scheduler_row(settings)
        self.stdout.write("automation scheduler row synced")

    def _assign_bootstrap_package(self, group_id):
        """Create a one-time package storing the collector script locally."""
        from asset.asset_group.models import AssetGroup
        from deployment.action.models import DeploymentAction
        from deployment.package.models import Package
        from deployment.result.models import Result
        from extensions.winget.views import COLLECTOR_FILE, _store_script

        group = AssetGroup.objects.filter(id=group_id).first()
        if not group:
            self.stdout.write(self.style.ERROR(f"asset group {group_id} not found"))
            return

        existing = Package.objects.filter(
            name="Winget collector bootstrap"
        ).first()
        if existing:
            self.stdout.write("bootstrap package already exists, skipping")
            return

        file_entry = _store_script(COLLECTOR_FILE)
        package = Package.objects.create(
            name="Winget collector bootstrap",
            description=(
                "Installs Invoke-WingetInventory.ps1 into "
                f"{COLLECTOR_LOCAL_PATH} so the winget template section can "
                "invoke it at every inventory. Generated by the winget "
                "extension (winget_setup)."
            ),
            target_os="WIN",
        )
        DeploymentAction.objects.create(
            package=package,
            name="Store winget collector",
            priority=1,
            action_type="STORE",
            file=file_entry,
            original_file_name=COLLECTOR_FILE,
        )
        Result.objects.create(
            package=package,
            group=group,
            name="Winget collector bootstrap",
            status=1,
        )
        self.stdout.write(
            f"bootstrap package {package.id} assigned to group {group.name}"
        )
