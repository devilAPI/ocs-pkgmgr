import re

from django.contrib.auth.models import User
from rest_framework import serializers

from asset.inventory_base.models import InventoryBase
from deployment.result.models import Result

from .models import (
    MANAGER_ORDER,
    PkgInstalled,
    PkgJob,
    PkgMachineState,
    PkgPackage,
    PkgRepository,
    PkgSettings,
)

# package ids / process names end up in an agent-executed command line:
# only plain tokens are accepted (no whitespace, quotes or metacharacters)
SAFE_TOKEN_RE = re.compile(r"^[A-Za-z0-9._\-]+$")


class PkgInstalledSerializer(serializers.ModelSerializer):
    asset_name = serializers.CharField(source="asset.name", read_only=True)
    # the model field is package_identifier (the 'package' FK owns package_id);
    # keep the API field name stable for the frontend
    package_id = serializers.CharField(source="package_identifier")
    manager = serializers.CharField(read_only=True)
    source = serializers.CharField(read_only=True)
    close_before_install = serializers.SerializerMethodField()
    process_list = serializers.SerializerMethodField()

    class Meta:
        model = PkgInstalled
        fields = [
            "id",
            "asset",
            "asset_name",
            "package",
            "package_id",
            "manager",
            "source",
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


class PkgPackageSerializer(serializers.ModelSerializer):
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
        model = PkgPackage
        fields = [
            "id",
            "package_id",
            "manager",
            "source",
            "name",
            "publisher",
            "close_before_install",
            "process_list",
            "notes",
            "created_at",
            "updated_at",
        ]


class PkgMachineStateSerializer(serializers.ModelSerializer):
    asset_name = serializers.CharField(source="asset.name", read_only=True)

    class Meta:
        model = PkgMachineState
        fields = [
            "id",
            "asset",
            "asset_name",
            "pm_available",
            "manager",
            "pm_version",
            "last_scan",
            "pending_upgrade_count",
            "last_error",
        ]


class PkgJobSerializer(serializers.ModelSerializer):
    created_by_name = serializers.CharField(
        source="created_by.username", read_only=True, default=""
    )
    deployment_packages = serializers.SerializerMethodField()

    def get_deployment_packages(self, obj):
        return list(obj.deployment_packages.values_list("id", flat=True))
    targets = serializers.SerializerMethodField()

    class Meta:
        model = PkgJob
        fields = [
            "id",
            "type",
            "package_id",
            "manager",
            "target_type",
            "target_ids",
            "asset_ids",
            "targets",
            "created_by",
            "created_by_name",
            "automated",
            "status",
            "deployment_packages",
            "close_processes",
            "result_summary",
            "created_at",
            "updated_at",
        ]
        read_only_fields = [
            "status",
            "deployment_packages",
            "result_summary",
            "asset_ids",
        ]

    def get_targets(self, obj):
        return len(obj.asset_ids or [])


class PkgSettingsSerializer(serializers.ModelSerializer):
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

    def validate_auto_upgrade_scope_ids(self, value):
        if value is None:
            return []
        if not isinstance(value, list) or not all(
            isinstance(i, int) and not isinstance(i, bool) for i in value
        ):
            raise serializers.ValidationError(
                "auto_upgrade_scope_ids must be a list of integers (empty allowed)"
            )
        return value

    def validate_disabled_managers(self, value):
        if value is None:
            return []
        if not isinstance(value, list):
            raise serializers.ValidationError("disabled_managers must be a list")
        valid = list(MANAGER_ORDER)
        unknown = [m for m in value if m not in valid]
        if unknown:
            raise serializers.ValidationError(
                f"unknown providers: {', '.join(map(str, unknown))}"
            )
        # deduplicated, stable
        return list(dict.fromkeys(str(m) for m in value))

    class Meta:
        model = PkgSettings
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
            "index_refresh_interval_hours",
            "package_retention_days",
            "disabled_managers",
            "last_index_refresh",
        ]


class DeploymentResultSerializer(serializers.ModelSerializer):
    asset_name = serializers.CharField(source="asset.name", read_only=True)

    class Meta:
        model = Result
        fields = ["id", "asset", "asset_name", "status", "comment", "date_created"]


class PkgRepositorySerializer(serializers.ModelSerializer):
    # definition fields reach clients verbatim (apt sources lines, winget
    # --arg, flatpak args). The register scripts reject control characters,
    # but the server must be the authoritative layer: no control characters
    # anywhere, and the urls must be plain http(s).
    DEF_FIELD_RE = re.compile(r"^[^\x00-\x20\x7f]+$")  # no ws/ctrl chars

    class Meta:
        model = PkgRepository
        fields = [
            "id",
            "name",
            "manager",
            "url",
            "key_url",
            "suite",
            "components",
            "extra_args",
            "enabled",
            "notes",
            "last_rollout",
            "created_at",
            "updated_at",
        ]

    def validate_name(self, value):
        if not re.fullmatch(r"[A-Za-z0-9._-]+", value or ""):
            raise serializers.ValidationError(
                "name may only contain letters, digits, dots, dashes, underscores"
            )
        return value

    def _validate_url(self, value, field):
        if not value:
            return value
        if not self.DEF_FIELD_RE.match(value):
            raise serializers.ValidationError(
                f"{field}: whitespace or control characters are not allowed"
            )
        from django.core.validators import URLValidator

        validator = URLValidator(schemes=["http", "https"])
        try:
            validator(value)
        except Exception:
            raise serializers.ValidationError(
                f"{field}: must be a valid http(s) URL"
            )
        return value

    def validate_url(self, value):
        return self._validate_url(value, "url")

    def validate_key_url(self, value):
        return self._validate_url(value, "key_url")

    def validate_suite(self, value):
        if value and not self.DEF_FIELD_RE.match(value):
            raise serializers.ValidationError(
                "suite: whitespace or control characters are not allowed"
            )
        return value

    # components / extra_args are space-separated by contract; spaces are
    # fine, other whitespace and control characters are not
    def _validate_space_list(self, value, field):
        if value and re.search(r"[\x00-\x08\x09\x0a-\x1f\x7f]", value):
            raise serializers.ValidationError(
                f"{field}: control characters are not allowed"
            )
        return value

    def validate_components(self, value):
        return self._validate_space_list(value, "components")

    def validate_extra_args(self, value):
        return self._validate_space_list(value, "extra_args")

    def validate(self, attrs):
        manager = attrs.get("manager", getattr(self.instance, "manager", None))
        url = attrs.get("url") or getattr(self.instance, "url", "")
        if not url:
            raise serializers.ValidationError({"url": ["required"]})
        if manager == "apt":
            suite = attrs.get("suite", getattr(self.instance, "suite", ""))
            if not suite:
                raise serializers.ValidationError({"suite": ["required for apt"]})
        return attrs
