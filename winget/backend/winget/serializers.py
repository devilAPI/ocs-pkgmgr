import re

from django.contrib.auth.models import User
from rest_framework import serializers

from asset.inventory_base.models import InventoryBase
from deployment.result.models import Result

from .models import (
    WingetInstalled,
    WingetJob,
    WingetMachineState,
    WingetPackage,
    WingetSettings,
)

# package ids / process names end up in an agent-executed command line:
# only plain tokens are accepted (no whitespace, quotes or metacharacters)
SAFE_TOKEN_RE = re.compile(r"^[A-Za-z0-9._\-]+$")


class WingetInstalledSerializer(serializers.ModelSerializer):
    asset_name = serializers.CharField(source="asset.name", read_only=True)
    # the model field is package_identifier (the 'package' FK owns package_id);
    # keep the API field name stable for the frontend
    package_id = serializers.CharField(source="package_identifier")
    close_before_install = serializers.SerializerMethodField()
    process_list = serializers.SerializerMethodField()

    class Meta:
        model = WingetInstalled
        fields = [
            "id",
            "asset",
            "asset_name",
            "package",
            "package_id",
            "name",
            "installed_version",
            "available_version",
            "scope",
            "is_upgradable",
            "user_scope_only",
            "close_before_install",
            "process_list",
            "last_seen",
        ]

    def get_close_before_install(self, obj):
        return bool(obj.package and obj.package.close_before_install)

    def get_process_list(self, obj):
        return obj.package.process_list if obj.package else ""


class WingetPackageSerializer(serializers.ModelSerializer):
    def validate_package_id(self, value):
        if not SAFE_TOKEN_RE.match(value or ""):
            raise serializers.ValidationError(
                "only letters, digits and . _ - are allowed in a package id"
            )
        return value

    def validate_process_list(self, value):
        for name in (value or "").split(","):
            name = name.strip()
            if name and not SAFE_TOKEN_RE.match(name):
                raise serializers.ValidationError(
                    f"unsafe process name: {name!r} "
                    "(only letters, digits and . _ - are allowed)"
                )
        return value

    class Meta:
        model = WingetPackage
        fields = [
            "id",
            "package_id",
            "name",
            "publisher",
            "close_before_install",
            "process_list",
            "notes",
            "created_at",
            "updated_at",
        ]


class WingetMachineStateSerializer(serializers.ModelSerializer):
    asset_name = serializers.CharField(source="asset.name", read_only=True)

    class Meta:
        model = WingetMachineState
        fields = [
            "id",
            "asset",
            "asset_name",
            "winget_available",
            "winget_version",
            "last_scan",
            "pending_upgrade_count",
            "last_error",
        ]


class WingetJobSerializer(serializers.ModelSerializer):
    created_by_name = serializers.CharField(
        source="created_by.username", read_only=True, default=""
    )
    deployment_package_name = serializers.CharField(
        source="deployment_package.name", read_only=True, default=""
    )
    targets = serializers.SerializerMethodField()

    class Meta:
        model = WingetJob
        fields = [
            "id",
            "type",
            "package_id",
            "target_type",
            "target_ids",
            "asset_ids",
            "targets",
            "created_by",
            "created_by_name",
            "automated",
            "status",
            "deployment_package",
            "deployment_package_name",
            "close_processes",
            "result_summary",
            "created_at",
            "updated_at",
        ]
        read_only_fields = [
            "status",
            "deployment_package",
            "result_summary",
            "asset_ids",
        ]

    def get_targets(self, obj):
        return len(obj.asset_ids or [])


class WingetSettingsSerializer(serializers.ModelSerializer):
    def validate_log_retention_days(self, value):
        if value is None or value < 1:
            raise serializers.ValidationError("log retention must be at least 1 day")
        return value

    def validate_close_grace_period(self, value):
        if value is None or value < 0:
            raise serializers.ValidationError("close grace period cannot be negative")
        return value

    def validate_index_refresh_interval_hours(self, value):
        if value is None or value < 1:
            raise serializers.ValidationError("index refresh interval must be at least 1 hour")
        return value

    def validate_package_retention_days(self, value):
        if value is None or value < 1:
            raise serializers.ValidationError("package retention must be at least 1 day")
        return value

    def validate_auto_upgrade_recurrence(self, value):
        if value not in ("hourly", "daily", "weekly", "monthly"):
            raise serializers.ValidationError(
                "recurrence must be hourly, daily, weekly or monthly"
            )
        return value

    def validate_auto_upgrade_day_of_week(self, value):
        if value is not None and not (0 <= value <= 6):
            raise serializers.ValidationError("day of week must be between 0 (Monday) and 6 (Sunday)")
        return value

    def validate_auto_upgrade_day_of_month(self, value):
        if value is not None and not (1 <= value <= 31):
            raise serializers.ValidationError("day of month must be between 1 and 31")
        return value

    class Meta:
        model = WingetSettings
        fields = [
            "auto_upgrade_enabled",
            "auto_upgrade_scope_type",
            "auto_upgrade_scope_ids",
            "auto_upgrade_hour",
            "auto_upgrade_recurrence",
            "auto_upgrade_day_of_week",
            "auto_upgrade_day_of_month",
            "auto_upgrade_notify_enabled",
            "auto_upgrade_notify_email",
            "close_before_install_default",
            "close_grace_period",
            "log_retention_days",
            "winget_source",
            "index_refresh_interval_hours",
            "package_retention_days",
            "last_index_refresh",
        ]


class DeploymentResultSerializer(serializers.ModelSerializer):
    asset_name = serializers.CharField(source="asset.name", read_only=True)

    class Meta:
        model = Result
        fields = ["id", "asset", "asset_name", "status", "comment", "date_created"]
