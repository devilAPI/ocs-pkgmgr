export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")
	const Datatable = api.getComponent("Datatable")
	const { formatApiError, formatHour } = await api.importModule(
		"/extensions/pkgmgr/lib/format.js"
	)
	// best-effort self-update notice (compares against the latest GitHub
	// release); every failure inside the module resolves to null
	const updateCheckMod = await api.importModule(
		"/extensions/pkgmgr/lib/updateCheck.js"
	)

	// shared job-launch modal
	const JobModalMod = await api.importModule("/extensions/pkgmgr/components/PkgJobModal.js")
	const PkgJobModal = await JobModalMod.createComponent(api)

	// machines-by-update-status buckets; index = pie slice index. The
	// backend counts the same buckets (no_updates, lt_5, ... gte_50).
	const BUCKETS = [
		{ key: "no_updates", min: 0, max: 0 },
		{ key: "lt_5", min: 1, max: 4 },
		{ key: "lt_10", min: 5, max: 9 },
		{ key: "lt_20", min: 10, max: 19 },
		{ key: "lt_50", min: 20, max: 49 },
		{ key: "gte_50", min: 50, max: Infinity },
	]

	function bucketForTotal(value) {
		const pending = Math.max(0, Number(value) || 0)
		return BUCKETS.find((bucket) => pending >= bucket.min && pending <= bucket.max) || BUCKETS[BUCKETS.length - 1]
	}

	// Compatibility fallback for row-shaped/legacy responses. The current
	// backend returns the existing {no_updates, ...} aggregate object with
	// one total per asset; if rows are supplied instead, sum each asset's
	// available enabled providers before assigning its single bucket.
	function bucketSeriesFromRows(rows, managers) {
		const enabled = Array.isArray(managers) ? managers : null
		const assets = new Map()
		for (const row of rows || []) {
			if (!row || row.pm_available === false) continue
			const manager = row.manager || ""
			if (enabled && enabled.length === 0) continue
			if (enabled && manager && !enabled.includes(manager)) continue
			const asset = row.asset ?? row.asset_id
			if (asset === null || asset === undefined) continue
			const key = String(asset)
			if (!assets.has(key)) assets.set(key, new Map())
			const byManager = assets.get(key)
			const pending = Math.max(0, Number(row.pending_upgrade_count) || 0)
			// A state is unique per asset/provider. Max also prevents a
			// duplicated row from counting that provider twice.
			byManager.set(manager, Math.max(byManager.get(manager) ?? 0, pending))
		}
		const counts = Object.fromEntries(BUCKETS.map((bucket) => [bucket.key, 0]))
		for (const byManager of assets.values()) {
			const total = [...byManager.values()].reduce((sum, value) => sum + value, 0)
			counts[bucketForTotal(total).key]++
		}
		return BUCKETS.map((bucket) => counts[bucket.key])
	}

	// safety cap for the drilldown pagination loop; beyond this a visible
	// warning is shown instead of silently dropping machines
	const MAX_DRILLDOWN_ROWS = 2000

	return {
		name: "PkgDashboard",

		components: { Alert, Loader, Datatable, PkgJobModal },

		data() {
			return {
				loading: false,
				loadGen: 0,
				errored: false,
				errormsg: null,
				stats: null,
				// self-update notice: installed version + newer GitHub release.
				// Deliberately not dismissible: it disappears only when the newer
				// release is actually installed.
				installedVersion: "",
				updateAvailable: null,
				// automation is a separate lightweight endpoint on the new
				// backend; null falls back to legacy stats.automation
				automationStatus: null,
				automationWarning: null,
				showDetail: false,
				// Active provider filter for the detail table and its job
				// modal; empty means the global per-asset drill-down.
				drilldownManager: "",
				drilldown: [],
				drilldownLoading: false,
				drilldownGen: 0,
				drilldownError: null,
				drilldownTruncated: false,
				drilldownHeader: [
					"asset_name",
					"pending_upgrade_count",
					"last_scan",
					"actions",
				],
				jobModalKey: 0,
				upgradeAllAssetId: null,
				// pie chart options (apexcharts is registered globally by core)
				pieOptions: {
					chart: { type: "pie", height: 340 },
					labels: [],
					legend: { position: "bottom" },
				},
			}
		},

		computed: {
			// apexcharts reads labels from the options object (the :labels
			// prop is ignored by vue3-apexcharts), so each pie gets its own
			// computed options carrying the label array
			machinesPieOptions() {
				// semantic colors, one distinct color per bucket: green (no
				// updates) over yellow to red (50+) - the default palette
				// repeats and made "No updates needed" and "50+ updates"
				// the same color
				const bucketColors = [
					"#28a745", // no_updates - green
					"#17a2b8", // < 5      - teal
					"#ffc107", // < 10     - yellow
					"#fd7e14", // < 20     - orange
					"#e8590c", // < 50     - deep orange
					"#dc3545", // 50+      - red
				]
				return {
					...this.pieOptions,
					labels: this.machinesLabels,
					colors: bucketColors,
				}
			},
			// Headline numbers (same card style as the winupdate dashboard):
			// the backend reports them as one aggregate object, and an older
			// backend without it degrades to zeros instead of breaking the
			// page.
			coverage() {
				const raw = this.stats?.coverage
				const cov = raw && typeof raw === "object" ? raw : {}
				return {
					machines_reporting: Number(cov.machines_reporting) || 0,
					machines_with_manager: Number(cov.machines_with_manager) || 0,
					machines_without_manager: Number(cov.machines_without_manager) || 0,
					manager_coverage_percent: Number(cov.manager_coverage_percent) || 0,
					machines_with_updates: Number(cov.machines_with_updates) || 0,
					pending_upgrades: Number(cov.pending_upgrades) || 0,
				}
			},
			// "42.9 %" - one decimal, locale aware separator
			coveragePercentText() {
				const value = this.coverage.manager_coverage_percent
				let text = String(value)
				try {
					text = new Intl.NumberFormat(this.$i18n.locale, {
						maximumFractionDigits: 1,
					}).format(value)
				} catch (e) {
					text = String(value)
				}
				return `${text}%`
			},
			// green once every reporting machine has a provider, amber
			// otherwise (a fleet without coverage cannot be patched at all)
			coverageVariant() {
				if (!this.coverage.machines_reporting) return "text-muted"
				return this.coverage.machines_without_manager ? "text-warning" : "text-success"
			},
			managerPieOptions() {
				return { ...this.pieOptions, labels: this.managerLabels }
			},
			managerSeries() {
				const bm = this.stats?.by_manager || {}
				return Object.values(bm)
			},
			managerKeys() {
				return Object.keys(this.stats?.by_manager || {})
			},
			managerLabels() {
				return this.managerKeys.map((m) => this.$t(`pkgmgr.manager_${m}`))
			},
			drilldownJobManager() {
				// none/unknown are drill-down filters, not valid provider
				// hints for the jobs API; those launches stay auto-detected.
				return ["", "none", "unknown"].includes(this.drilldownManager)
					? ""
					: this.drilldownManager
			},
			automation() {
				return this.automationStatus ?? this.stats?.automation ?? {}
			},
			automationStatusMessage() {
				const a = this.automation
				if (!a.enabled && !a.last_execution && !a.last_job) return ""
				let msg = `${this.$t("pkgmgr.automation_status")}: ${this.automationText}`
				msg += ` — ${this.automationLastRun}`
				if (a.enabled && a.last_job) {
					msg += ` · ${this.$t("pkgmgr.jobs_status")}: ${a.last_job.status} (${a.last_job.targets} ${this.$t("pkgmgr.targets")})`
				}
				return msg
			},
			automationText() {
				const a = this.automation
				if (!a.enabled) return this.$t("pkgmgr.automation_disabled")
				const scope =
					a.scope_type === "machine"
						? `${this.$t("pkgmgr.schedule_scope_machine")}: ${(a.scope_ids || []).join(", ") || "-"}`
						: `${this.$t("pkgmgr.automation_scope_tags")}: ${(a.scope_ids || []).join(", ") || "-"}`
				return `${this.$t("pkgmgr.automation_enabled_daily", { hour: formatHour(a.hour) })} · ${scope}`
			},
			automationLastRun() {
				const a = this.automation
				if (a.last_execution) {
					return `${this.$t("pkgmgr.automation_last_run")}: ${new Date(a.last_execution).toLocaleString(this.$i18n.locale)}`
				}
				if (a.last_job && a.last_job.created_at) {
					return `${this.$t("pkgmgr.automation_last_run")}: ${new Date(a.last_job.created_at).toLocaleString(this.$i18n.locale)}`
				}
				return this.$t("pkgmgr.automation_never_run")
			},
			automationVariant() {
				const status = this.automation.last_job?.status
				if (!this.automation.enabled) return "secondary"
				if (status === "failed") return "danger"
				if (status === "partial") return "warning"
				return "success"
			},
			machinesSeries() {
				const machines = this.stats?.machines
				// Prefer the existing aggregate object: on the current
				// contract every value is already a per-asset total, so an
				// asset with several providers appears in exactly one bucket.
				if (Array.isArray(machines)) {
					return bucketSeriesFromRows(machines, this.stats?.managers)
				}
				if (machines && Array.isArray(machines.results)) {
					return bucketSeriesFromRows(machines.results, this.stats?.managers)
				}
				const hasBucketCounts =
					machines &&
					BUCKETS.some((bucket) => {
						const value = machines[bucket.key]
						return value !== null && value !== undefined && Number.isFinite(Number(value))
					})
				// Legacy row-shaped responses did not have reliable global
				// totals; aggregate them per asset rather than per provider.
				if (!hasBucketCounts && Array.isArray(this.stats?.machines_detail)) {
					return bucketSeriesFromRows(this.stats.machines_detail, this.stats?.managers)
				}
				const counts = machines || {}
				return BUCKETS.map((bucket) => Number(counts[bucket.key]) || 0)
			},
			machinesLabels() {
				return BUCKETS.map((b) => this.$t(`pkgmgr.stat_${b.key}`))
			},
			// The backend may cap this global list below twenty entries. Use one
			// shared, defensively capped list for both categories and values
			// so short/empty lists cannot make the chart axes diverge. The
			// list is sorted here as well (biggest first) so the chart reads
			// top-down even if a response arrives ordered differently.
			topPackages() {
				const raw = this.stats?.top_packages
				const rows = Array.isArray(raw)
					? raw
					: Array.isArray(raw?.results)
						? raw.results
						: []
				return rows
					.filter((row) => row && typeof row === "object")
					.sort((a, b) => (Number(b.count) || 0) - (Number(a.count) || 0))
					.slice(0, 20)
			},
			topCategories() {
				// apexcharts draws the first horizontal-bar category at the
				// TOP, so the backend's biggest-first order is used as is:
				// the longest bar stays at the top of the chart.
				return this.topPackages.map(
					(p) => p.name || p.package_identifier || ""
				)
			},
			topSeries() {
				return [
					{
						name: this.$t("pkgmgr.pending_upgrades"),
						data: this.topPackages.map((p) => Number(p.count) || 0),
					},
				]
			},
			topBarOptions() {
				return {
					chart: {
						type: "bar",
						height: 340,
						// the export menu floats over the plot area and made
						// the card look unevenly padded
						toolbar: { show: false },
					},
					plotOptions: {
						bar: {
							horizontal: true,
							borderRadius: 2,
							// twenty bars share the same card height, so the
							// rows get thinner instead of the card growing
							barHeight: "55%",
						},
					},
					dataLabels: {
						enabled: true,
						style: { fontSize: "10px" },
						offsetX: 0,
					},
					xaxis: {
						categories: this.topCategories,
						labels: {
							trim: false,
							hideOverlappingLabels: false,
							style: { fontSize: "10px" },
						},
					},
					grid: { padding: { left: 8, right: 24 } },
					tooltip: { enabled: true },
				}
			},
		},

		methods: {
			resetDrilldown() {
				// Invalidate an in-flight detail request as well as clearing
				// the provider context used by the job modal.
				this.drilldownGen++
				this.showDetail = false
				this.drilldownManager = ""
				this.drilldown = []
				this.drilldownLoading = false
				this.drilldownError = null
				this.drilldownTruncated = false
				this.upgradeAllAssetId = null
			},

			closeDetail() {
				this.resetDrilldown()
			},

			async load() {
				// A new dashboard load starts a new detail context.
				this.resetDrilldown()
				const gen = ++this.loadGen
				this.loading = true
				this.errored = false
				this.automationWarning = null
				try {
					const stats = await this.$api.generic.get("/pkgmgr/dashboard/")
					if (gen !== this.loadGen) return
					this.stats = stats
					this.installedVersion = String(stats?.installed_version || "")
					// best-effort update check; never blocks or breaks the page
					updateCheckMod
						.checkForUpdate(this.installedVersion)
						.then((info) => {
							if (info) this.updateAvailable = info
						})
						.catch(() => {})
					// Older aggregates embedded automation; newer ones omit
					// it and expose the lightweight endpoint instead. Avoid a
					// second request when the embedded value is available.
					if (stats?.automation) {
						this.automationStatus = stats.automation
					} else {
						// A status failure is handled inside loadAutomation and
						// cannot blank the charts.
						await this.loadAutomation(gen)
					}
				} catch (e) {
					if (gen !== this.loadGen) return
					this.errormsg = formatApiError(e)
					this.errored = true
				} finally {
					if (gen === this.loadGen) this.loading = false
				}
			},

			async loadAutomation(gen = this.loadGen) {
				try {
					const automation = await this.$api.generic.get("/pkgmgr/automation/")
					if (gen !== this.loadGen) return
					this.automationStatus = automation || {}
					this.automationWarning = null
				} catch (e) {
					if (gen !== this.loadGen) return
					// Older backends embedded automation in dashboard/; keep
					// that fallback and only warn when no status is available.
					this.automationStatus = this.stats?.automation || {}
					if (!this.stats?.automation) {
						this.automationWarning = this.$t("pkgmgr.automation_load_failed", {
							error: formatApiError(e),
						})
					}
				}
			},

			// Clicking a global bucket slice deliberately sends no manager
			// filter: the backend returns one row per asset with its total
			// across available enabled providers, matching the pie bucket.
			onPieSliceSelected(event, chartContext, config) {
				const bucket = BUCKETS[config.dataPointIndex]
				if (!bucket) return
				return this.loadDrilldown({ bucket: bucket.key })
			},

			// clicking a manager slice drills down filtered by provider
			onManagerSliceSelected(event, chartContext, config) {
				const manager = this.managerKeys[config.dataPointIndex]
				if (!manager) return
				return this.loadDrilldown({ manager })
			},

			async loadDrilldown(filters = {}) {
				// Store the provider before the request starts. A global
				// bucket call has no manager and therefore clears any prior
				// manager-slice context.
				this.drilldownManager = filters.manager || ""
				this.upgradeAllAssetId = null
				this.drilldown = []
				const gen = ++this.drilldownGen
				this.drilldownLoading = true
				this.drilldownError = null
				this.drilldownTruncated = false
				this.showDetail = true
				try {
					let offset = 0
					let rows = []
					let truncated = false
					for (;;) {
						const res = await this.$api.generic.get("/pkgmgr/dashboard/machines/", {
							...filters,
							limit: 500,
							offset,
						})
						if (gen !== this.drilldownGen) return
						const results = res?.results ?? res ?? []
						rows = rows.concat(results)
						// Check the cap even when this is the last page: a
						// server that ignores the requested limit must not
						// bypass the visible truncation warning.
						if (
							rows.length > MAX_DRILLDOWN_ROWS ||
							(res?.next &&
								(rows.length >= MAX_DRILLDOWN_ROWS || !results.length))
						) {
							truncated = true
							break
						}
						if (!res?.next || !results.length) break
						offset += results.length
					}
					if (gen !== this.drilldownGen) return
					this.drilldownTruncated = truncated
					this.drilldown = (truncated ? rows.slice(0, MAX_DRILLDOWN_ROWS) : rows).map(
						(m) => ({
							...m,
							asset_name: m.asset_name || `#${m.asset}`,
							last_scan: m.last_scan
								? new Date(m.last_scan).toLocaleString(this.$i18n.locale)
								: "",
							actions: "",
						})
					)
				} catch (e) {
					if (gen !== this.drilldownGen) return
					this.drilldownError = formatApiError(e)
				} finally {
					if (gen === this.drilldownGen) this.drilldownLoading = false
				}
			},

			upgradeAll(assetId) {
				this.upgradeAllAssetId = assetId
				this.jobModalKey++
				this.$nextTick(() => this.$refs.jobModal.open())
			},
		},

		mounted() {
			this.load()
		},

		template: `
			<div>
				<Alert v-if="errored" variant="danger" :message="errormsg" />
				<Loader v-else-if="loading" />
				<template v-else>
					<div
						v-if="updateAvailable"
						class="alert alert-info d-flex align-items-center gap-2"
						role="alert"
					>
						<span>
							{{ $t('pkgmgr.update_available', { version: updateAvailable.version, installed: installedVersion }) }}
						</span>
						<a
							:href="updateAvailable.url"
							target="_blank"
							rel="noopener"
							class="alert-link"
						>{{ $t('pkgmgr.view_on_github') }}</a>
					</div>
					<div v-if="automationWarning" class="alert alert-warning alert-dismissible fade show" role="alert">
						{{ automationWarning }}
						<button type="button" class="btn-close" :aria-label="$t('pkgmgr.dismiss')" @click="automationWarning = null"></button>
					</div>
					<Alert
						v-if="automationStatusMessage"
						:variant="automationVariant"
						:message="automationStatusMessage"
						class="mb-3"
					/>
					<div class="row g-3 mb-3">
						<div class="col-12">
							<div class="card h-100">
								<div class="card-header">{{ $t('pkgmgr.dashboard_overview') }}</div>
								<div class="card-body d-flex flex-wrap align-items-center justify-content-center text-center gap-4">
									<div>
										<h2 class="mb-1 fw-bold">{{ coverage.machines_reporting }}</h2>
										<span class="text-muted small">{{ $t('pkgmgr.stat_machines_reporting') }}</span>
									</div>
									<div class="vr"></div>
									<div>
										<h2 class="mb-1 fw-bold text-success">{{ coverage.machines_with_manager }}</h2>
										<span class="text-muted small">{{ $t('pkgmgr.stat_machines_with_manager') }}</span>
									</div>
									<div class="vr"></div>
									<div>
										<h2 class="mb-1 fw-bold" :class="coverage.machines_without_manager ? 'text-warning' : ''">
											{{ coverage.machines_without_manager }}
										</h2>
										<span class="text-muted small">{{ $t('pkgmgr.stat_machines_without_manager') }}</span>
									</div>
									<div class="vr"></div>
									<div>
										<h2 class="mb-1 fw-bold" :class="coverageVariant">{{ coveragePercentText }}</h2>
										<span class="text-muted small">{{ $t('pkgmgr.stat_manager_coverage') }}</span>
									</div>
									<div class="vr"></div>
									<div>
										<h2 class="mb-1 fw-bold" :class="coverage.pending_upgrades ? 'text-danger' : ''">
											{{ coverage.pending_upgrades }}
										</h2>
										<span class="text-muted small">{{ $t('pkgmgr.pending_upgrades') }}</span>
									</div>
								</div>
								<div class="card-footer text-muted small">
									{{ $t('pkgmgr.dashboard_overview_hint') }}
								</div>
							</div>
						</div>
					</div>
					<div class="row g-3">
						<div class="col-md-6">
							<div class="card h-100">
								<div class="card-header">{{ $t('pkgmgr.dashboard_machines') }}</div>
								<div class="card-body">
									<apexchart
										type="pie"
										:options="machinesPieOptions"
										:series="machinesSeries"
										@dataPointSelection="onPieSliceSelected"
									/>
									<p class="text-muted small">{{ $t('pkgmgr.dashboard_pie_hint') }}</p>
								</div>
							</div>
						</div>
						<div class="col-md-6">
							<div class="card h-100">
								<div class="card-header">{{ $t('pkgmgr.dashboard_by_manager') }}</div>
								<div class="card-body">
									<apexchart
										type="pie"
										:options="managerPieOptions"
										:series="managerSeries"
										@dataPointSelection="onManagerSliceSelected"
									/>
								</div>
							</div>
						</div>
						<div class="col-12">
							<div class="card h-100">
								<div class="card-header">{{ $t('pkgmgr.dashboard_top_packages') }}</div>
								<div class="card-body">
									<apexchart
										type="bar"
										:options="topBarOptions"
										:series="topSeries"
									/>
								</div>
							</div>
						</div>
					</div>

					<div v-if="showDetail" class="card mt-3">
						<div class="card-header d-flex justify-content-between align-items-center">
							<span>{{ $t('pkgmgr.dashboard_drilldown') }}</span>
							<button class="btn-close" @click="closeDetail"></button>
						</div>
						<div class="card-body">
							<div v-if="drilldownError" class="alert alert-danger alert-dismissible fade show" role="alert">
								{{ drilldownError }}
								<button type="button" class="btn-close" :aria-label="$t('pkgmgr.dismiss')" @click="drilldownError = null"></button>
							</div>
							<div v-if="drilldownTruncated" class="alert alert-warning alert-dismissible fade show" role="alert">
								{{ $t('pkgmgr.list_truncated', { count: drilldown.length }) }}
								<button type="button" class="btn-close" :aria-label="$t('pkgmgr.dismiss')" @click="drilldownTruncated = false"></button>
							</div>
							<Loader v-if="drilldownLoading" />
							<Datatable
								v-else
								:rowdata="drilldown"
								:rowheader="drilldownHeader"
								translationkey="pkgmgr."
								:canrefresh="false"
								:cansearch="false"
								:canexport="false"
								:candelete="false"
								:hascustomactions="true"
								title="pkgmgr/dashboard_drilldown"
							>
								<template v-slot:cell(firstActions)="slotProps">
									<button
										class="btn btn-sm btn-primary"
										@click="upgradeAll(slotProps.row.item.asset)"
									>
										{{ $t('pkgmgr.upgrade_all') }}
									</button>
								</template>
							</Datatable>
						</div>
					</div>
				</template>
				<PkgJobModal
					ref="jobModal"
					:key="jobModalKey"
					:type="'upgrade_all'"
					:package-id="''"
					:manager="drilldownJobManager"
					:fixed-target="{ type: 'machine', ids: [upgradeAllAssetId] }"
				/>
			</div>
		`,
	}
}
