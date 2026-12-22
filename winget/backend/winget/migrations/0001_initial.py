import django.db.models.deletion
from django.conf import settings
from django.db import migrations, models


class Migration(migrations.Migration):

    initial = True

    dependencies = [
        ("inventory_base", "0001_initial"),
        ("package", "0001_initial"),
        migrations.swappable_dependency(settings.AUTH_USER_MODEL),
    ]

    operations = [
        migrations.CreateModel(
            name="WingetPackage",
            fields=[
                (
                    "id",
                    models.BigAutoField(
                        auto_created=True, primary_key=True, serialize=False
                    ),
                ),
                ("package_id", models.CharField(max_length=255, unique=True)),
                ("name", models.CharField(blank=True, default="", max_length=255)),
                ("publisher", models.CharField(blank=True, default="", max_length=255)),
                ("close_before_install", models.BooleanField(default=False)),
                (
                    "process_list",
                    models.CharField(blank=True, default="", max_length=1024),
                ),
                ("notes", models.TextField(blank=True, default="")),
                ("created_at", models.DateTimeField(auto_now_add=True)),
                ("updated_at", models.DateTimeField(auto_now=True)),
            ],
            options={"ordering": ["package_id"]},
        ),
        migrations.CreateModel(
            name="WingetMachineState",
            fields=[
                (
                    "id",
                    models.BigAutoField(
                        auto_created=True, primary_key=True, serialize=False
                    ),
                ),
                ("winget_available", models.BooleanField(default=False)),
                (
                    "winget_version",
                    models.CharField(blank=True, default="", max_length=64),
                ),
                ("last_scan", models.DateTimeField(blank=True, null=True)),
                ("pending_upgrade_count", models.IntegerField(default=0)),
                ("last_payload", models.JSONField(blank=True, null=True)),
                ("last_error", models.TextField(blank=True, default="")),
                (
                    "asset",
                    models.OneToOneField(
                        on_delete=django.db.models.deletion.CASCADE,
                        related_name="winget_state",
                        to="inventory_base.inventorybase",
                    ),
                ),
            ],
            options={"ordering": ["-last_scan"]},
        ),
        migrations.CreateModel(
            name="WingetInstalled",
            fields=[
                (
                    "id",
                    models.BigAutoField(
                        auto_created=True, primary_key=True, serialize=False
                    ),
                ),
                ("package_identifier", models.CharField(max_length=255)),
                ("name", models.CharField(blank=True, default="", max_length=255)),
                (
                    "installed_version",
                    models.CharField(blank=True, default="", max_length=128),
                ),
                (
                    "available_version",
                    models.CharField(blank=True, default="", max_length=128),
                ),
                ("scope", models.CharField(blank=True, default="", max_length=16)),
                ("is_upgradable", models.BooleanField(default=False)),
                ("user_scope_only", models.BooleanField(default=False)),
                ("last_seen", models.DateTimeField(auto_now=True)),
                ("first_seen", models.DateTimeField(auto_now_add=True)),
                (
                    "asset",
                    models.ForeignKey(
                        on_delete=django.db.models.deletion.CASCADE,
                        related_name="winget_installed",
                        to="inventory_base.inventorybase",
                    ),
                ),
                (
                    "package",
                    models.ForeignKey(
                        on_delete=django.db.models.deletion.CASCADE,
                        related_name="installations",
                        to="winget.wingetpackage",
                    ),
                ),
            ],
            options={"ordering": ["package_identifier"]},
        ),
        migrations.CreateModel(
            name="WingetJob",
            fields=[
                (
                    "id",
                    models.BigAutoField(
                        auto_created=True, primary_key=True, serialize=False
                    ),
                ),
                (
                    "type",
                    models.CharField(
                        choices=[
                            ("upgrade_all", "Upgrade all pending packages"),
                            ("install", "Install a package"),
                            ("upgrade", "Upgrade one package"),
                        ],
                        max_length=32,
                    ),
                ),
                ("package_id", models.CharField(blank=True, default="", max_length=255)),
                (
                    "target_type",
                    models.CharField(
                        choices=[
                            ("machine", "Single machine"),
                            ("tag", "One asset group (tag)"),
                            ("multi_tag", "Union of several tags"),
                        ],
                        max_length=16,
                    ),
                ),
                ("target_ids", models.JSONField(blank=True, default=list)),
                ("asset_ids", models.JSONField(blank=True, default=list)),
                ("automated", models.BooleanField(default=False)),
                (
                    "status",
                    models.CharField(
                        choices=[
                            ("pending", "Pending"),
                            ("packaged", "Package created"),
                            ("assigned", "Assigned to targets"),
                            ("done", "Done"),
                            ("partial", "Partially successful"),
                            ("failed", "Failed"),
                        ],
                        default="pending",
                        max_length=16,
                    ),
                ),
                ("close_processes", models.JSONField(blank=True, default=list)),
                ("result_summary", models.JSONField(blank=True, null=True)),
                ("created_at", models.DateTimeField(auto_now_add=True)),
                ("updated_at", models.DateTimeField(auto_now=True)),
                (
                    "created_by",
                    models.ForeignKey(
                        blank=True,
                        null=True,
                        on_delete=django.db.models.deletion.SET_NULL,
                        related_name="winget_jobs",
                        to=settings.AUTH_USER_MODEL,
                    ),
                ),
                (
                    "deployment_package",
                    models.ForeignKey(
                        blank=True,
                        null=True,
                        on_delete=django.db.models.deletion.SET_NULL,
                        related_name="winget_jobs",
                        to="package.package",
                    ),
                ),
            ],
            options={"ordering": ["-created_at"]},
        ),
        migrations.CreateModel(
            name="WingetSettings",
            fields=[
                (
                    "id",
                    models.BigAutoField(
                        auto_created=True, primary_key=True, serialize=False
                    ),
                ),
                ("auto_upgrade_enabled", models.BooleanField(default=False)),
                (
                    "auto_upgrade_scope_type",
                    models.CharField(
                        choices=[
                            ("machine", "Single machine"),
                            ("tag", "One asset group (tag)"),
                            ("multi_tag", "Union of several tags"),
                        ],
                        default="tag",
                        max_length=16,
                    ),
                ),
                ("auto_upgrade_scope_ids", models.JSONField(blank=True, default=list)),
                ("auto_upgrade_hour", models.TimeField(default="02:00")),
                ("close_before_install_default", models.BooleanField(default=True)),
                ("close_grace_period", models.IntegerField(default=30)),
                ("log_retention_days", models.IntegerField(default=30)),
                ("winget_source", models.CharField(default="winget", max_length=128)),
                (
                    "index_refresh_interval_hours",
                    models.IntegerField(default=24),
                ),
                ("last_index_refresh", models.DateTimeField(blank=True, null=True)),
            ],
        ),
        migrations.AddConstraint(
            model_name="wingetinstalled",
            constraint=models.UniqueConstraint(
                fields=("asset", "package_identifier"), name="unique_asset_winget_package"
            ),
        ),
    ]
