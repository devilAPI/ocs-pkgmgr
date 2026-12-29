# Phase 0 Findings — platform recon (OCS Inventory 3.0)

Design-phase recon for what became the pkgmgr extension (it started
as a winget-only extension and grew into the multi-provider one).

> **Currency note:** this is a Phase-0 record — the winget-only names below
> are the originals, kept for history. The shipped extension uses
> `pkgmgr_setup` (not `winget_setup`), scheduler rows `pkgmgrAutoUpgrade` /
> `pkgmgrInventoryIngest` (not `wingetAutoUpgrade`), i18n keys under
> `pkgmgr.*` (not `winget.*`), API routes in the core-mounted `pkgmgr/`
> namespace (on the test rig `/pkgmgr/...`; an `/api` deployment prefix
> produces `/api/pkgmgr/...`), models `PkgInstalled` / `PkgMachineState`
> (not `WingetInstalled` /
> `WingetMachineState`), and the template sections `PkgMgr WIN` / `PkgMgr
> LIN` / `PkgMgr MAC` (not a single `Winget` section). Nothing below
> describes the current multi-provider state; see `pkgmgr/README.md`.

Written after reading the actual v3 sources (cloned shallow into `vendor/`):

- `OCSInventory-NG/OCSInventory-Server-Backend-Rework` (Django/DRF backend)
- `OCSInventory-NG/OCSInventory-Server-Frontend-Rework` (Vue 3 SPA)
- `OCSInventory-NG/OCSInventory-Agent-Rework` (Dart agent)
- `OCSInventory-NG/OCSInventory-rework-extensions` (reference: `sample-extension`, `active-directory`)

This note answers questions (a)–(f) of the plan. **Where the plan and the code disagree, the code wins.** Deviations are marked **DEVIATION**.

---

## (a) Extension folder / manifest / migration / enrollment mechanics

Confirmed, and fully documented in `sample-extension/README.md`:

- Extension = self-contained folder with `backend/<django_app>/` and optional `frontend/<name>/`.
- Backend app contains `extension.json` (`name`, `version`, `author`, `description`, `django_app`), optional `config.json` (static settings read from disk), `models.py`, `migrations/`, `urls.py`, `views.py`, `serializer.py`, `apps.py`, `management/commands/`.
- Install: copy the folder into the server's `EXTENSIONS_DIR` (`extensions/`), then `python manage.py extensions install <folder>` — this writes a `.installed` marker, registers the row, applies migrations, and self-restarts. Enable with `extensions enable <folder>`; app server restart required for routes to be mounted. `extensions list` verifies.
- **API URL mounting (DEVIATION from plan §2):** enabled extensions are mounted by `ocsinventory_backend/urls.py` at `path(f"{ext.django_app}/", include(f"extensions.{ext.django_app}.urls"))` — i.e. `/api/winget/...` (backend app name = route prefix), **not** `/api/extensions/winget/...`. The frontend `api.withBase` + `api.http` handles the base path.
- Extension models attach to core data with plain `ForeignKey("inventory_base.InventoryBase", on_delete=CASCADE, related_name=...)` (sample: `SampleComment`). Extensions must never add fields to core models. Machine deletion cascades automatically via `on_delete=CASCADE` — no custom purge hook needed (DEVIATION from plan §3 "confirm what v3 exposes": the FK cascade covers it).
- Automation-rule context: an extension `AppConfig.ready()` may wrap a trigger resolver (`automation.rule.context.RESOLVER_REGISTRY`), stacking on other extensions.
- Frontend: files copied into `public/extensions/<name>/`; entry point `plugin.js` sets `window.OCS_EXTENSIONS["<name>"] = { async register(api) {...} }`. The loader fetches enabled extensions from `/api/extensions/enabled/` then loads each `plugin.js`.

## (b) Dart agent custom data collection — **Template system is confirmed usable**

- The agent fetches server-side Templates over the API (`lib/core/inventory.dart`, `getRemoteTemplate`) and executes their **Sections** locally via `Commands.processTarget` (`lib/core/inventory/commands.dart`, default timeout 120s).
- `inventory.section.models.Section` supports `retrieval_method ∈ {FILE, BASH, PW, CMD, SNMP_WALK, SNMP_GET}` with `retrieval_output ∈ {PTXT, JSON, TBLE, REGX, GREP}`. A `PW` (PowerShell) section with `JSON` output can run our collector **without forking the agent**.
- Per-asset results are stored by the server in `asset.InventorySection` → `asset.InventoryField.value` (per template Section/Field).
- **Decision:** the extension's `install` management command creates/updates a Windows Template section `Winget` whose target is a PowerShell invocation, with one field carrying the collector's JSON payload. The collector ships as `Invoke-WingetInventory.ps1`, deployed to `%ProgramData%\OCSInventory\winget\` by a one-time deployment package created at extension install; the template command invokes that script. Fallback (if a deployment can't be pre-seeded): the section target embeds a minimal inline PowerShell that downloads/uses the script.

## (c) Deployment API surface — programmatic creation confirmed

- Models: `deployment.package.models.Package` (name, description, target_os WIN/LIN/MAC), `deployment.action.models.DeploymentAction` (package FK, name, priority, `action_type`, `command` (max 200 chars), `file` FK to `FileManager`, original_file_name), `deployment.result.models.Result` (package FK, `asset` FK or `group` FK, name, status 0=success/1=waiting notification/2=notified/3=error, comment, date_created).
- **Assignment = Result rows.** `PackageSerializer.create` supports nested `actions_list` and `result` creation in **one POST** to `/api/deployment/packages/` — creating a package with a nested `result` list of `{asset: id}` (status defaults to "waiting notification") is exactly how packages get assigned. Results per package per asset are then updated by the agent flow.
- Agent deployment flow (`lib/core/deployment.dart`): `checkDownload` → `getActions` → `executeActions` with `action_type` switch: **COMMAND** (execute command), **STORE** (store file), **LAUNCH** (launch a file). The agent posts back status per package/asset.
- Our generated packages: Action 1 `STORE` the runner `Invoke-WingetAction.ps1`, then **`EXEC`** `powershell -ExecutionPolicy Bypass -File ...Invoke-WingetAction.ps1 -Mode ...` — **live-test correction:** the agent accepts only EXEC / STORE / LAUNCH (not "COMMAND" as this plan assumed).
- Result retrieval: `/api/deployment/results/?package=<id>` (ResultViewSet, `AssetScopeMixin`, `DefaultModelPermissions`).
- **DEVIATION (documented):** `DeploymentAction.command` is `max_length=200` — long PowerShell invocations must stay under 200 chars; hence the file-based runner rather than inline script.

## (d) Automation / scheduling

- `automation.scheduler.models.Scheduler` (name, description, active, recurrence hourly/daily/weekly/monthly, hour, day_of_week/month, last_execution, is_protected) is executed by `python manage.py automation` (`mgmt/management/commands/automation.py`), which imports `automation.tasks.<Scheduler.name>` and calls `task_instance.execute()`.
- **DEVIATION/limitation found:** the task module path is hard-coded to the core `automation.tasks.` package. An extension cannot add a file there without touching core. Solution without core patches: in our `AppConfig.ready()` we register our task module into `sys.modules` under the name `automation.tasks.wingetAutoUpgrade` (a runtime registration, no core file modified), and a management command (`winget_setup`) creates the `Scheduler` row named `wingetAutoUpgrade` (inactive by default; Settings toggle flips `active`). `manage.py automation` then picks it up like any core task. This is documented as the integration seam; if the platform later adds an extension task registry, migrate to it.
- Rules engine actions are only `set` (field assignments) — not usable for creating deployment packages, so the scheduler path above is the right one.

## (e) Frontend conventions

- `pluginApi` (`src/extensions/pluginApi.js`) exposes: `addRoute`, `addMenuItem`, `addMenuChildItem(group, item)`, `registerSlot`, `mergeI18n`, `hasPermissions`, `http` (axios client), `getComponent(name)` (core: `Datatable`, `AppLayout`, `PageHeader`, `Alert`, `Loader`), `importModule`, `withBase`.
- Extension components are runtime-compiled Vue options objects with in-file `template` strings using core CSS classes (`container-xl`, `page-body`, bootstrap-style classes) — see `ADConfig.js`.
- **Charting (plan §5 said "verify, else vendor Chart.js"):** the core bundles **apexcharts + vue3-apexcharts** and registers it globally in `main.js` (`app.use(VueApexCharts)`), so `<apexchart>` is available in extension templates directly. No vendoring needed. Pie drill-down: `dataPointSelection` event → navigate to drill-down route.
- Machine detail injection: `registerSlot("inventory.asset.detail.afterAccountInfo", ...)` (used by the AD extension) gives a widget slot on the asset detail page.
- i18n: `mergeI18n(locale, json)` per locale; keys namespaced under `winget.*`.
- Routes must set `meta: { layout: AppLayout, requireAuth: true }`; gate rendering with `hasPermissions`.

## (f) Target platform

- Backend/Frontend/Agent-Rework are active, v3-only (agent incompatible with 2.x). `requirements_psql.txt` confirms PostgreSQL is a first-class target. The plan's "v3-only" premise is **confirmed**; building proceeds against these sources.
- Tags: `asset.asset_group.models.AssetGroup` (static or dynamic, M2M to `InventoryBase`) — these are the "tags" of the plan. Multi-tag targeting = union of `AssetGroup.assets` snapshotted into the job at trigger time.

---

## Decisions carried into implementation

1. Inventory: Template section `Winget` (PW/JSON) → collector script → `InventoryField` JSON → ingestion in extension (signal on `InventorySection` post_save / periodic sweep) → `WingetInstalled` / `WingetMachineState`.
2. Deployment: one POST to `/api/deployment/packages/` with nested `actions_list` (STORE runner + COMMAND invoke) and nested `result` (one per target asset, snapshotted). Job model tracks this.
3. Automation: `sys.modules` task registration + `Scheduler` row `wingetAutoUpgrade`, toggled from Settings; visible in automation History.
4. Frontend: single `Winget` menu entry with tabs (Dashboard, Installed, Search & deploy, Jobs, Settings) + asset-detail slot; apexcharts for pies.
5. No core file modified anywhere.

---

## Asset detail page: own top-level tab (added later)

The core Detail page (`src/pages/Detail/Detail.vue`) builds its vertical
b-tabs from the `categories/` API — one `b-tab` per inventory category — and
offers extensions exactly **one** slot, `inventory.asset.detail.afterAccountInfo`,
which renders *inside* category 1's pane (i.e. at the bottom of the
"Administrative data" tab). There is no slot, hook, or component mechanism for
adding a whole tab; the generic per-section renderer (`Inventory.vue`) only
knows how to draw core datagrid sections, and `unplugin-vue-components`
resolves it at build time, so runtime wrapping is not possible either.

**Chosen mechanism (no core patch, extension-contained):**

- `lib/detailTab.js` installs a **request/response interceptor pair** on the
  shared axios client (it never replaces or wraps `api.http.get`, so it
  composes with the other suite extensions) and appends a synthetic,
  client-side category `{ id: 9000, name: "Package managers",
  is_protected: true, inventory_sections: [] }` to the `categories/` response
  — only when the request comes from the Detail route
  (`/inventory/<type>/<id>`, param `expand=inventory_sections`), only after
  the `asset/bases/<id>/` response for the same asset was recorded, and only
  while the route still shows that asset. Every other consumer (category
  config page, Section/Category modals, template editor) keeps seeing the real
  list.
- The response is **cloned** before the category is added: a new response
  object, a new `data` object and a new `results` array are returned, so
  cached or shared payloads are never mutated.
- Injection fails closed: users without both `pkgmgr_*` view permissions get
  no tab (`hasPermissions` fast path + authoritative `myaccount/` recheck),
  and a `categories/` response that arrives before the base response waits for
  it at most `BASE_WAIT_MS` (5 s) instead of losing the tab.
- `is_protected: true` makes the Detail page's category filter keep the tab
  visible for every asset; empty `inventory_sections` make core render its
  "no inventory" fallback inside the pane, which an injected CSS rule keyed on
  the `data-pkgmgr-pane` attribute hides (`lib/detailTab.js`).
- `PkgAssetSlot` (still mounted through the afterAccountInfo slot) identifies
  the generated tab **fail-closed** (`lib/assetTab.js`: the exact category
  name must appear exactly once in `#detail .nav-pills .nav-link` and its pane
  must exist) and `Teleport`s its UI into that pane. There is no DOM polling:
  the interceptor notifies through `onDetailTabEvent`, and a MutationObserver
  covers the remaining DOM updates. Without a uniquely identified pane nothing
  is marked, hidden, loaded or rendered.
- Tab title is localizable through the same key core uses,
  `category.Package managers` (en/fr/de merged by the extension).

Verified in-browser: tab renders as its own pill on every asset, content
teleports and survives tab switches and machine-to-machine navigation, the
job modal opens from inside the tab, machines without pkgmgr data show an
info message, and the synthetic category does not leak to the category
configuration page or any other consumer.

The interceptor + fail-closed identification pattern is shared with the
winupdate extension (`lib/detailTab.js`, `lib/assetTab.js`), and the request
layer (`lib/request.js`) is kept identical across the suite extensions.

---

## Final integration verification addendum

The integrated `review/integration` state at `b7bdd05` passed **1,978
checks**: 148 PostgreSQL backend, 43 frontend, 464 Linux, 312 macOS, 268
Windows winget, 216 fake-WSL Brew, 239 repository, 167 rollout, 91
installer, 10 Windows bootstrap/ACL, 15 encoding and 5 scope checks. The
three locale files also have identical 222-key sets.

Live rig verification on Windows asset 3 found 28 unique winget packages
and 3 pending upgrades after agent inventory plus forced ingestion. The
standalone and combined collectors emitted valid JSON with no NUL bytes or
`\u0000` escapes, both with `-NoCache` and from cache. Brew correctly
reported that WSL is not installed; this is not a real WSL/Brew test. Job
preview returned HTTP 200 without creating a job, retry-preview returned
HTTP 409 for a pending Result, and a real APT binary search returned HTTP
200 with 22 results.

Windows bootstrap now uses validated, explicit .NET ACLs rather than the
unsafe recursive inheritance reset. WSL output decoding handles UTF-8 and
UTF-16LE/BE, and ambiguous winget scope degrades to `unknown` metadata.
Real WSL/Brew, macOS and FreeBSD remain untested; no production WSGI or
concurrency benchmark has been run. See `PERFORMANCE.md` for measured
versus hypothesised performance statements.

---

## Production-review fix addendum

A five-area pre-production review (backend, Windows scripts, Unix
scripts, frontend, installer/tests) of the full unpushed diff produced
three blockers and a set of should-fix findings, all fixed in this pass:

- **winget runner pre-check**: the `winget list --exact` not-found exit
  family (`0x8A15002B` / `-1978335189`) and an unrecognizable table are
  now treated as "absent, continue" instead of failing the action, so
  Install/Uninstall/Reinstall of a not-installed package works again;
  every other nonzero code still fails closed.
- **Locale independence**: `LC_ALL=C LANG=C` is exported by every Linux
  and macOS collector/runner/repo-add script; apt/dnf label parsing no
  longer breaks on non-English locales.
- **brew WSL installed-state probe**: exit codes 0/1 from
  `brew list --versions` are authoritative answers (found / not found);
  only codes > 1 (crash, missing brew, watchdog timeout) are "unproven"
  and fail closed. The found-package path also reports a proven state,
  fixing a regression that broke every Install of an already-installed
  package.
- **Job creation atomicity**: job row creation and deployment-package
  build run in one transaction; a mid-build crash rolls both back, and
  the failure is recorded as a terminal (retention-cleanable) `failed`
  job instead of an orphan `pending` row.
- **Ingest hot path**: per-row `update_or_create` replaced by a single
  `bulk_create(update_conflicts=...)` upsert per asset plus a bulk stale
  delete; catalog `get_or_create` races retry instead of failing the
  asset's ingest.
- **install.sh live-system safety**: restart verification only accepts
  backend-specific interpreters (a system `python3` can no longer match
  unrelated Python services); backups default to a sibling of the
  extensions dir instead of `/tmp`; signal traps roll back on Ctrl-C;
  backend/frontend copies are staged and swapped atomically; a crash
  mid-upgrade rerun takes the correct path; non-systemd hosts get an
  explicit "restart manually" warning.
- **Misc**: transactional retry jobs, early manual-target-limit checks,
  `Exists()`-batched retention queries, 409 for concurrent index
  refreshes, flatpak check invocations are non-interactive, pacman AUR
  probing uses the exact `yay -Si` query, Arch kernel-variant upgrades
  set REBOOT-REQUIRED, repo registration matches full URL tokens
  (prefix URLs no longer count as registered), brew WSL process close
  verifies the kill, frontend stale-results/generation-guard fixes, and
  bounded/decoded output reads on Windows.

The integrated state now passes **1,997 checks** (the installer suite
grew from 91 to 96 checks covering the new safety behavior). Live rig
re-verification: 148 backend PostgreSQL tests plus API smoke on the
deployed code.
