export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")
	const Datatable = api.getComponent("Datatable")

	// shared job-launch modal
	const JobModalMod = await api.importModule("/extensions/pkgmgr/components/PkgJobModal.js")
	const PkgJobModal = await JobModalMod.createComponent(api)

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
				topBarOptions: {
					chart: { type: "bar" },
					xaxis: { categories: [] },
					plotOptions: { bar: { horizontal: true } },
				},
			}
		},

		computed: {
			// apexcharts reads labels from the options object (the :labels
			// prop is ignored by vue3-apexcharts), so each pie gets its own
			// computed options carrying the label array
			machinesPieOptions() {
				return { ...this.pieOptions, labels: this.machinesLabels }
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
				return [s.missing_updates || 0, s.up_to_date || 0, s.unavailable || 0]
			},
			machinesLabels() {
				return [
					this.$t("pkgmgr.stat_missing_updates"),
					this.$t("pkgmgr.stat_up_to_date"),
					this.$t("pkgmgr.stat_unavailable"),
				]
			},
			topCategories() {
				return (this.stats?.top_packages || []).map((p) => p.name || p.package_id)
			},
			topSeries() {
				return [
					{
						name: this.$t("pkgmgr.pending_upgrades"),
						data: (this.stats?.top_packages || []).map((p) => p.count),
					},
				]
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

			// hard requirement: clicking the missing-updates slice drills down
			onPieSliceSelected(event, chartContext, config) {
				if (config.dataPointIndex === 0) {
					this.drilldown = (this.stats?.missing_detail || []).map((m) => ({
						...m,
						asset_name: m.asset_name || `#${m.asset}`,
						last_scan: m.last_scan
							? new Date(m.last_scan).toLocaleString(this.$i18n.locale)
							: "",
						actions: "",
					}))
					this.showDetail = true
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
									<div v-if="topCategories.length" class="text-muted small">
										{{ topCategories.join(' · ') }}
									</div>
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
