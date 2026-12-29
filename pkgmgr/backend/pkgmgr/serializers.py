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
from .repoindex import repository_index_status
from .tags import normalise_tag_values
from .validation import (
    SAFE_TOKEN_RE,
    is_safe_process_name,
    is_safe_token,
    normalize_upgrade_blacklist,
)

# Backwards-compatible import for callers which used the old module constant.
# The shared expression also allows the shell-safe @, +, : and ~ characters.


class StrictPackageIDSerializerMixin:
    """Reject non-string JSON ids before DRF's CharField coerces them."""

    def to_internal_value(self, data):
        if isinstance(data, dict) and "package_id" in data:
            value = data.get("package_id")
            if value is not None and not isinstance(value, str):
                raise serializers.ValidationError(
                    {"package_id": ["must be a string"]}
                )
        return super().to_internal_value(data)

    def validate_package_id(self, value):
        # Job upgrade_all legitimately has an empty package id.  Other
        # serializers override this method when empty is not allowed.
        if value and not is_safe_token(value):
            raise serializers.ValidationError(
                "must be an ordinary safe token or exactly one @scope/package "
                "form (255 chars max); paths and leading -, ~, / or @ "
                "are rejected for ordinary IDs"
            )
        return value


class PkgInstalledSerializer(StrictPackageIDSerializerMixin, serializers.ModelSerializer):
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


class PkgPackageSerializer(StrictPackageIDSerializerMixin, serializers.ModelSerializer):
    def validate_package_id(self, value):
        if not is_safe_token(value):
            raise serializers.ValidationError(
                "must be a non-empty ordinary safe token or exactly one "
                "@scope/package form (255 chars max); paths and leading "
                "-, ~, / or @ are rejected for ordinary IDs"
            )
        return value

    def validate_process_list(self, value):
        if value is not None and not isinstance(value, str):
            raise serializers.ValidationError("must be a comma-separated string")
        for name in (value or "").split(","):
            name = name.strip()
            if name and not is_safe_process_name(name):
                raise serializers.ValidationError(
                    f"unsafe process name: {name!r} "
                    "(only letters, digits and . _ - are allowed, with no "
                    "leading -, ~ or .; package-id characters @ + : ~ / are "
                    "not process-name characters)"
                )
        return value

    def create(self, validated_data):
        if "close_before_install" not in validated_data:
            validated_data["close_before_install"] = bool(
                PkgSettings.load().close_before_install_default
            )
        return super().create(validated_data)

    class Meta:
        model = PkgPackage
        fields = [
            "id",
            "package_id",
            # manager is a real catalog field and must remain writable/readable;
            # only the nonexistent source field was removed.
            "manager",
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
            "last_inventory_id",
        ]


class PkgJobSerializer(StrictPackageIDSerializerMixin, serializers.ModelSerializer):
    created_by_name = serializers.CharField(
        source="created_by.username", read_only=True, default=""
    )
    deployment_packages = serializers.SerializerMethodField()

    def get_deployment_packages(self, obj):
        # Iterate the related manager, not values_list(): the latter issues a
        # fresh query per job even when the view prefetched deployment_packages.
        return [package.id for package in obj.deployment_packages.all()]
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
        if value is None or not 1 <= value <= 3650:
            raise serializers.ValidationError(
                "log retention must be between 1 and 3650 days"
            )
        return value

    def validate_close_grace_period(self, value):
        if value is None or not 0 <= value <= 3600:
            raise serializers.ValidationError(
                "close grace period must be between 0 and 3600 seconds"
            )
        return value

    def validate_index_refresh_interval_hours(self, value):
        if value is None or value < 1:
            raise serializers.ValidationError("index refresh interval must be at least 1 hour")
        return value

    def validate_quick_scan_max_age_hours(self, value):
        # Fractional hours are allowed (0.5 = 30 minutes); the stored value is
        # a comparison threshold, not a timer, so decimals are meaningful.
        if value is None:
            raise serializers.ValidationError(
                "quick scan age must be between 0.1 and 168 hours"
            )
        try:
            hours = float(value)
        except (TypeError, ValueError):
            raise serializers.ValidationError(
                "quick scan age must be a number of hours"
            )
        if hours != hours or hours < 0.1 or hours > 168:
            raise serializers.ValidationError(
                "quick scan age must be between 0.1 and 168 hours"
            )
        return hours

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
        # The shape depends on the scope type: machines and asset groups are
        # addressed by id, administrative-data tags by their value (a string).
        # The cross-field check happens in validate().
        if value is None:
            return []
        if not isinstance(value, list):
            raise serializers.ValidationError(
                "auto_upgrade_scope_ids must be a list (empty allowed)"
            )
        scope_type = (
            self.initial_data.get("auto_upgrade_scope_type")
            if hasattr(self, "initial_data")
            else None
        ) or getattr(self.instance, "auto_upgrade_scope_type", "asset_group")
        if scope_type in ("tag", "multi_tag"):
            try:
                return normalise_tag_values(value)
            except ValueError as exc:
                raise serializers.ValidationError(str(exc))
        if not all(isinstance(i, int) and not isinstance(i, bool) for i in value):
            raise serializers.ValidationError(
                "auto_upgrade_scope_ids must be a list of integers for this scope type"
            )
        return list(dict.fromkeys(value))

    def validate_upgrade_blacklist(self, value):
        try:
            return normalize_upgrade_blacklist(value)
        except ValueError as exc:
            raise serializers.ValidationError(str(exc))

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

    def validate(self, attrs):
        instance = self.instance
        enabled = attrs.get(
            "auto_upgrade_enabled",
            getattr(instance, "auto_upgrade_enabled", False),
        )
        scope_type = attrs.get(
            "auto_upgrade_scope_type",
            getattr(instance, "auto_upgrade_scope_type", "asset_group"),
        )
        scope_ids = attrs.get(
            "auto_upgrade_scope_ids",
            getattr(instance, "auto_upgrade_scope_ids", []),
        )
        if scope_type not in ("machine", "asset_group", "multi_group", "tag", "multi_tag"):
            raise serializers.ValidationError(
                {"auto_upgrade_scope_type": "invalid automation scope type"}
            )
        if enabled and not scope_ids:
            raise serializers.ValidationError(
                {"auto_upgrade_scope_ids": "enabled automation requires a non-empty scope"}
            )
        # A disabled default may have an empty scope. Once values are supplied,
        # or automation is enabled, a single-select scope (one asset group, one
        # tag) must name exactly one object; machine, multi_group and multi_tag
        # scopes may contain several.
        if (
            scope_type in ("asset_group", "tag")
            and (enabled or scope_ids)
            and len(scope_ids) != 1
        ):
            raise serializers.ValidationError(
                {
                    "auto_upgrade_scope_ids": (
                        "a single asset-group or tag scope requires exactly one "
                        "asset group id or one tag value"
                    )
                }
            )
        return attrs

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
            "upgrade_blacklist",
            "last_index_refresh",
            "quick_scan_enabled",
            "quick_scan_max_age_hours",
        ]


class DeploymentResultSerializer(serializers.ModelSerializer):
    asset_name = serializers.CharField(source="asset.name", read_only=True)
    reboot_required = serializers.SerializerMethodField()
    outcome = serializers.SerializerMethodField()
    # core's date_created is the deploy time for every target of a job; this is
    # when the extension observed the result change to a terminal status
    status_changed_at = serializers.SerializerMethodField()

    def get_status_changed_at(self, obj):
        finished = self.context.get("status_changed_at") or {}
        value = finished.get(obj.asset_id)
        return value.isoformat() if value else None

    def get_reboot_required(self, obj):
        from .services import is_reboot_required_result

        return is_reboot_required_result(obj)

    def get_outcome(self, obj):
        from .services import result_outcome

        return result_outcome(obj)

    class Meta:
        model = Result
        fields = [
            "id",
            "asset",
            "asset_name",
            "status",
            "comment",
            "date_created",
            "status_changed_at",
            "reboot_required",
            "outcome",
        ]


class PkgRepositorySerializer(serializers.ModelSerializer):
    # read-only view of the repository's searchable index (Search & deploy):
    # searchable/reason/indexed/entry_count/stale, computed from the cached
    # index metadata so the Repositories tab never shows a silent hole.
    repository_index = serializers.SerializerMethodField()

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
            "repository_index",
        ]

    def get_repository_index(self, obj):
        try:
            return repository_index_status(obj)
        except Exception:  # pragma: no cover - never break the repository list
            return {
                "id": getattr(obj, "id", None),
                "name": getattr(obj, "name", ""),
                "manager": getattr(obj, "manager", ""),
                "enabled": bool(getattr(obj, "enabled", False)),
                "searchable": False,
                "reason": "repository index status unavailable",
                "indexed": False,
                "entry_count": 0,
                "generated_at": None,
                "stale": False,
                "truncated": False,
                "source": None,
                "last_error": "",
                "last_attempt": None,
            }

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
            # the frontend shows the first message verbatim, so it has to name
            # the field itself ("required" alone told nobody anything)
            raise serializers.ValidationError(
                {"url": ["a repository URL is required"]}
            )
        if manager == "apt":
            suite = attrs.get("suite", getattr(self.instance, "suite", ""))
            if not suite:
                raise serializers.ValidationError(
                    {
                        "suite": [
                            "a suite is required for apt repositories "
                            "(for example bookworm)"
                        ]
                    }
                )
        return attrs
