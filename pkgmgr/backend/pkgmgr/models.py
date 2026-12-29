from django.conf import settings
from django.db import IntegrityError, models

# fixed display/tab order of all supported providers
MANAGER_ORDER = (
    "winget",
    "choco",
    "apt",
    "apk",
    "pacman",
    "flatpak",
    "snap",
    "nix",
    "dnf",
    "pkg",
    "brew",
)


class PkgPackage(models.Model):
    """Managed catalog entry across all package managers."""

    MANAGER_CHOICES = (
        ("winget", "Windows Package Manager"),
        ("choco", "Chocolatey"),
        ("apt", "APT (Debian)"),
        ("apk", "apk (Alpine)"),
        ("pacman", "pacman / yay (Arch)"),
        ("flatpak", "Flatpak"),
        ("snap", "Snap"),
        ("nix", "Nix"),
        ("dnf", "DNF (Fedora)"),
        ("pkg", "pkg (FreeBSD)"),
        ("brew", "Homebrew (macOS)"),
    )
    manager = models.CharField(max_length=16, choices=MANAGER_CHOICES, blank=True, default="")
    package_id = models.CharField(max_length=255)
    name = models.CharField(max_length=255, blank=True, default="")
    publisher = models.CharField(max_length=255, blank=True, default="")
    close_before_install = models.BooleanField(default=False)
    process_list = models.CharField(max_length=1024, blank=True, default="")
    notes = models.TextField(blank=True, default="")
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        ordering = ["package_id"]
        constraints = [
            models.UniqueConstraint(
                fields=["manager", "package_id"], name="unique_pkgmgr_package"
            )
        ]

    def process_names(self):
        return [
            p.strip()
            for p in (self.process_list or "").split(",")
            if p.strip()
        ]

    def __str__(self):
        return self.package_id


class PkgMachineState(models.Model):
    """Inventory state for one package manager on one asset.

    A machine commonly runs several providers (apt + flatpak + snap, for
    example), so availability and pending counts cannot be represented by a
    single row per asset.  ``last_inventory_id`` is the newest core
    ``InventorySection`` id incorporated into this provider's state; the
    hourly ingest task uses it to avoid rewriting unchanged inventory.
    """

    asset = models.ForeignKey(
        "inventory_base.InventoryBase",
        on_delete=models.CASCADE,
        related_name="pkg_states",
    )
    manager = models.CharField(max_length=16, blank=True, default="")
    pm_available = models.BooleanField(default=False)
    pm_version = models.CharField(max_length=64, blank=True, default="")
    last_scan = models.DateTimeField(null=True, blank=True)
    pending_upgrade_count = models.IntegerField(default=0)
    last_payload = models.JSONField(null=True, blank=True)
    last_error = models.TextField(blank=True, default="")
    last_inventory_id = models.BigIntegerField(null=True, blank=True, db_index=True)

    class Meta:
        ordering = ["asset_id", "manager"]
        constraints = [
            models.UniqueConstraint(
                fields=["asset", "manager"],
                name="unique_pkgmgr_state_asset_manager",
            )
        ]

    def __str__(self):
        return f"{self.manager or 'unknown'} state of asset #{self.asset_id}"


class PkgInstalled(models.Model):
    """Per machine / package installed state with upgrade availability."""

    asset = models.ForeignKey(
        "inventory_base.InventoryBase",
        on_delete=models.CASCADE,
        related_name="pkg_installed",
    )
    package = models.ForeignKey(
        PkgPackage,
        on_delete=models.CASCADE,
        related_name="installations",
    )
    # winget PackageIdentifier (string); named package_identifier because the
    # 'package' FK already owns the implicit package_id attribute
    package_identifier = models.CharField(max_length=255)
    # hot filter columns (dashboard / upgradable / manager filters)
    manager = models.CharField(max_length=16, blank=True, default="", db_index=True)
    source = models.CharField(max_length=64, blank=True, default="")
    name = models.CharField(max_length=255, blank=True, default="")
    installed_version = models.CharField(max_length=128, blank=True, default="")
    available_version = models.CharField(max_length=128, blank=True, default="")
    scope = models.CharField(max_length=16, blank=True, default="")
    is_upgradable = models.BooleanField(default=False, db_index=True)
    user_scope_only = models.BooleanField(default=False)
    last_seen = models.DateTimeField(auto_now=True)
    first_seen = models.DateTimeField(auto_now_add=True)

    class Meta:
        ordering = ["package_identifier"]
        constraints = [
            models.UniqueConstraint(
                fields=["asset", "manager", "package_identifier"],
                name="unique_asset_pkgmgr_package",
            )
        ]

    def __str__(self):
        return f"{self.package_identifier}@{self.asset_id}"


class PkgJob(models.Model):
    """One GUI/automation-triggered deployment job."""

    TYPE_CHOICES = (
        ("upgrade_all", "Upgrade all pending packages"),
        ("install", "Install a package"),
        ("upgrade", "Upgrade one package"),
        ("uninstall", "Uninstall a package"),
        ("reinstall", "Reinstall a package"),
    )
    # A tag and an asset group are different objects in OCS: a tag is the value
    # of the administrative-data field TAG on a machine, an asset group is a
    # named (static or dynamic) collection of machines. They used to share the
    # "tag" types here, which silently sent every "tag" selection to
    # AssetGroup. Both are first-class target types now.
    TARGET_CHOICES = (
        ("machine", "Single machine"),
        ("asset_group", "One asset group"),
        ("multi_group", "Union of several asset groups"),
        ("tag", "One administrative-data tag"),
        ("multi_tag", "Union of several administrative-data tags"),
    )
    STATUS_CHOICES = (
        ("pending", "Pending"),
        ("packaged", "Package created"),
        ("assigned", "Assigned to targets"),
        ("done", "Done"),
        ("partial", "Partially successful"),
        ("failed", "Failed"),
    )

    type = models.CharField(max_length=32, choices=TYPE_CHOICES)
    package_id = models.CharField(max_length=255, blank=True, default="")
    # provider the package belongs to (guides the Linux runner's
    # -Manager resolution; empty = auto-detect)
    manager = models.CharField(max_length=16, blank=True, default="")
    target_type = models.CharField(max_length=32, choices=TARGET_CHOICES)
    target_ids = models.JSONField(default=list, blank=True)
    asset_ids = models.JSONField(default=list, blank=True)
    created_by = models.ForeignKey(
        settings.AUTH_USER_MODEL,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="pkg_jobs",
    )
    automated = models.BooleanField(default=False)
    status = models.CharField(max_length=16, choices=STATUS_CHOICES, default="pending")
    deployment_packages = models.ManyToManyField(
        "package.Package",
        blank=True,
        related_name="pkg_jobs",
    )
    close_processes = models.JSONField(default=list, blank=True)
    result_summary = models.JSONField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        ordering = ["-created_at"]

    def __str__(self):
        return f"{self.type}:{self.package_id or '*'} -> {self.target_type}"


class PkgRepository(models.Model):
    """A custom package repository that can be rolled out to clients.

    The registration is delivered as a deployment package: the definition
    JSON + the per-OS register script are STOREd, then the script runs
    (apt sources.list.d entry + keyring, pacman repo conf + pacman-key,
    dnf .repo file, flatpak remote-add, winget source add).
    """

    MANAGER_CHOICES = (
        ("apt", "APT (Debian)"),
        ("pacman", "pacman (Arch)"),
        # nix has no repository/registry concept to roll out (channels and
        # flakes are configured per machine), so it is deliberately absent
        ("dnf", "DNF (Fedora)"),
        ("flatpak", "Flatpak"),
        ("winget", "winget (Windows)"),
    )

    name = models.CharField(max_length=64, unique=True)
    manager = models.CharField(max_length=16, choices=MANAGER_CHOICES)
    # repo URL / remote URL / winget source argument
    url = models.CharField(max_length=512, blank=True, default="")
    # optional signing key URL (ASCII-armored key or https keyserver fetch)
    key_url = models.CharField(max_length=512, blank=True, default="")
    # apt only
    suite = models.CharField(max_length=64, blank=True, default="")
    components = models.CharField(max_length=128, blank=True, default="")
    # flatpak only: remote filter/type arguments appended verbatim
    extra_args = models.CharField(max_length=255, blank=True, default="")
    enabled = models.BooleanField(default=True)
    notes = models.TextField(blank=True, default="")
    last_rollout = models.DateTimeField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        ordering = ["name"]
        permissions = (("rollout_pkgrepository", "Can roll out repositories"),)

    def __str__(self):
        return f"{self.name} ({self.manager})"


class PkgSettings(models.Model):
    """Singleton extension settings."""

    auto_upgrade_enabled = models.BooleanField(default=False)
    # default is an asset group, not a tag: before the tag/group split the
    # "tag" scope meant "one asset group", so an existing row keeps its meaning
    # after the data migration renames the value
    auto_upgrade_scope_type = models.CharField(
        max_length=32, choices=PkgJob.TARGET_CHOICES, default="asset_group"
    )
    auto_upgrade_scope_ids = models.JSONField(default=list, blank=True)
    auto_upgrade_hour = models.TimeField(default="02:00")
    auto_upgrade_recurrence = models.CharField(max_length=7, default="daily")
    auto_upgrade_day_of_week = models.IntegerField(null=True, blank=True)
    auto_upgrade_day_of_month = models.IntegerField(null=True, blank=True)
    auto_upgrade_notify_enabled = models.BooleanField(default=False)
    auto_upgrade_notify_email = models.EmailField(blank=True, default="")
    close_before_install_default = models.BooleanField(default=True)
    close_grace_period = models.IntegerField(default=30)
    log_retention_days = models.IntegerField(default=30)
    index_refresh_interval_hours = models.IntegerField(default=24)
    # deployment packages generated by this extension older than this (in
    # terminal job state) are removed by pkgmgr_cleanup / each automation run
    package_retention_days = models.IntegerField(default=14)
    # providers whose tabs (and dashboard pie slices) are hidden in the
    # console; collection itself is unaffected
    disabled_managers = models.JSONField(default=list, blank=True)
    # package identifiers that UpgradeAll / auto-upgrade must never upgrade.
    # The runners enforce this with each provider's native exclusion
    # mechanism (winget pin --blocking, apt-mark hold, brew pin, flatpak
    # mask, snap hold, pacman --ignore) for the duration of the action.
    upgrade_blacklist = models.JSONField(default=list, blank=True)
    last_index_refresh = models.DateTimeField(null=True, blank=True)
    # --- quick package scan (no full inventory) ---------------------------
    # Normally package rows arrive with an agent inventory, so their age is
    # the age of the last inventory (boot plus the agent's own frequency).
    # With quick_scan_enabled the native core Scheduler row
    # "pkgmgrQuickScan" assigns a small package that runs only the collectors
    # and POSTs to /pkgmgr/scan/ - no reboot and no full inventory needed.
    # Off by default: it deploys a script and opens a token-authenticated
    # write endpoint.
    quick_scan_enabled = models.BooleanField(default=False)
    # shared client secret, generated on first enable, never in the script
    # file itself (it travels in the package's action command line)
    quick_scan_token = models.CharField(max_length=64, blank=True, default="")
    # assign a scan to machines whose newest last_scan is older than this
    # Fractional hours are allowed (0.5 = "older than 30 minutes"): the
    # schedule that uses it is hourly, but "stale" is a comparison, not a
    # timer, so a sub-hour value simply means "every machine older than that".
    quick_scan_max_age_hours = models.FloatField(default=6)

    def save(self, *args, **kwargs):
        self.pk = 1
        super().save(*args, **kwargs)

    @classmethod
    def load(cls):
        try:
            obj, _ = cls.objects.get_or_create(pk=1)
        except IntegrityError:
            # Two workers raced on the singleton row; the winner created it.
            obj = cls.objects.get(pk=1)
        return obj

    def __str__(self):
        return "Winget settings"


class PkgSearchCacheEntry(models.Model):
    """Short-lived upstream search result shared by all backend workers."""

    key = models.CharField(max_length=64, unique=True)
    manager = models.CharField(max_length=16)
    query = models.CharField(max_length=200, blank=True, default="")
    payload = models.JSONField(default=list)
    expires_at = models.DateTimeField(db_index=True)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        ordering = ["expires_at", "id"]

    def __str__(self):
        return f"{self.manager} search {self.query!r}"


class PkgSearchThrottleEntry(models.Model):
    """One user's request count in one fixed search-throttle window."""

    user = models.ForeignKey(
        settings.AUTH_USER_MODEL,
        on_delete=models.CASCADE,
        related_name="pkgmgr_search_throttle_windows",
    )
    window_start = models.DateTimeField(db_index=True)
    request_count = models.PositiveIntegerField(default=0)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        ordering = ["window_start", "id"]
        constraints = [
            models.UniqueConstraint(
                fields=["user", "window_start"],
                name="unique_pkgmgr_search_throttle_window",
            )
        ]

    def __str__(self):
        return f"pkgmgr search {self.user_id} at {self.window_start.isoformat()}"


class PkgResultObservation(models.Model):
    """When this extension last saw a machine's deployment result *change*.

    Core's ``deployment.Result`` only carries ``date_created`` (``auto_now_add``),
    i.e. the moment the deployment package was built: every target of a job
    shares that timestamp, forever. The agent later updates ``status`` and
    ``comment`` without touching it, and core has no "finished at" column, so
    the console cannot say when a machine actually finished.

    This table records what the extension observed: the core status last seen
    per (job, asset) and when it changed. Resolution is the observation
    interval (job status refresh / hourly ingestion), not the agent's clock -
    the UI says "observed" for exactly that reason.
    """

    job = models.ForeignKey(
        "pkgmgr.PkgJob", on_delete=models.CASCADE, related_name="result_observations"
    )
    asset = models.ForeignKey(
        "inventory_base.InventoryBase",
        on_delete=models.CASCADE,
        related_name="pkgmgr_result_observations",
    )
    # core Result.status as last observed (0 success, 1 waiting, 2 notified, 3 error)
    status = models.IntegerField(default=1)
    # when that status was first seen in its current value
    observed_at = models.DateTimeField(db_index=True)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        ordering = ["job_id", "asset_id"]
        constraints = [
            models.UniqueConstraint(
                fields=["job", "asset"], name="unique_pkgmgr_result_observation"
            )
        ]

    def __str__(self):
        return f"pkgmgr job {self.job_id} asset {self.asset_id} status {self.status}"
