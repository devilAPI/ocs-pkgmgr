export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")
	const Datatable = api.getComponent("Datatable")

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

	return {
		name: "PkgDashboard",

		components: { Alert, Loader, Datatable, PkgJobModal },

		data() {
			return {
				loading: false,
				errored: false,
				errormsg: null,
				stats: null,
				showDetail: false,
				drilldown: [],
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
					chart: { type: "pie" },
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
			managerPieOptions() {
				return { ...this.pieOptions, labels: this.managerLabels }
			},
			managerSeries() {
				const bm = this.stats?.by_manager || {}
				return Object.values(bm)
			},
			managerLabels() {
				const bm = this.stats?.by_manager || {}
				return Object.keys(bm).map((m) => this.$t(`pkgmgr.manager_${m}`))
			},
			automation() {
				return this.stats?.automation || {}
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
						? this.$t("pkgmgr.automation_scope_machines")
						: `${this.$t("pkgmgr.automation_scope_tags")}: ${(a.scope_ids || []).join(", ") || "-"}`
				return `${this.$t("pkgmgr.automation_enabled_daily", { hour: a.hour || "-" })} · ${scope}`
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
				const s = this.stats?.machines || {}
				return BUCKETS.map((b) => s[b.key] || 0)
			},
			machinesLabels() {
				return BUCKETS.map((b) => this.$t(`pkgmgr.stat_${b.key}`))
			},
			topCategories() {
				// apexcharts draws the first horizontal-bar category at the
				// bottom; reverse so the biggest count is on top
				return (this.stats?.top_packages || [])
					.map((p) => p.name || p.package_identifier)
					.reverse()
			},
			topSeries() {
				return [
					{
						name: this.$t("pkgmgr.pending_upgrades"),
						data: (this.stats?.top_packages || [])
							.map((p) => p.count)
							.reverse(),
					},
				]
			},
			topBarOptions() {
				return {
					chart: {
						type: "bar",
						height: 380,
					},
					plotOptions: {
						bar: { horizontal: true, borderRadius: 2 },
					},
					dataLabels: {
						enabled: true,
						style: { fontSize: "12px" },
					},
					xaxis: {
						categories: this.topCategories,
						labels: {
							trim: false,
							hideOverlappingLabels: false,
						},
					},
					grid: { padding: { left: 8, right: 24 } },
					tooltip: { enabled: true },
				}
			},
		},

		methods: {
			async load() {
				this.loading = true
				this.errored = false
				try {
					this.stats = await this.$api.generic.get("/pkgmgr/dashboard/")
					this.showDetail = false
				} catch (e) {
					this.errormsg = e.message
					this.errored = true
				} finally {
					this.loading = false
				}
			},

			// clicking a bucket slice drills down to the machines in that
			// bucket (machines_detail carries every machine + its pending
			// count; the range filter comes from BUCKETS)
			onPieSliceSelected(event, chartContext, config) {
				const bucket = BUCKETS[config.dataPointIndex]
				if (!bucket) return
				this.drilldown = (this.stats?.machines_detail || [])
					.filter(
						(m) =>
							m.pm_available &&
							m.pending_upgrade_count >= bucket.min &&
							m.pending_upgrade_count <= bucket.max
					)
					.map((m) => ({
						...m,
						asset_name: m.asset_name || `#${m.asset}`,
						last_scan: m.last_scan
							? new Date(m.last_scan).toLocaleString(this.$i18n.locale)
							: "",
						actions: "",
					}))
				this.showDetail = true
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
					<Alert
						v-if="automationStatusMessage"
						:variant="automationVariant"
						:message="automationStatusMessage"
						class="mb-3"
					/>
					<div class="row">
						<div class="col-md-6">
							<div class="card">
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
							<div class="card">
								<div class="card-header">{{ $t('pkgmgr.dashboard_by_manager') }}</div>
								<div class="card-body">
									<apexchart
										type="pie"
									:options="managerPieOptions"
									:series="managerSeries"
									/>
								</div>
							</div>
						</div>
						<div class="col-md-6">
							<div class="card">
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
						<div class="card-header">{{ $t('pkgmgr.dashboard_drilldown') }}</div>
						<div class="card-body">
							<Datatable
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
					:fixed-target="{ type: 'machine', ids: [upgradeAllAssetId] }"
				/>
			</div>
		`,
	}
}
