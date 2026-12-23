export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")

	const weekdays = [0, 1, 2, 3, 4, 5, 6]

	return {
		name: "WingetSchedule",

		components: { Alert, Loader },

		data() {
			return {
				loading: false,
				saving: false,
				running: false,
				errored: false,
				errormsg: null,
				saved: false,
				runResult: null,
				settings: {
					auto_upgrade_enabled: false,
					auto_upgrade_scope_type: "tag",
					auto_upgrade_scope_ids: [],
					auto_upgrade_hour: "02:00",
					auto_upgrade_recurrence: "daily",
					auto_upgrade_day_of_week: null,
					auto_upgrade_day_of_month: null,
					auto_upgrade_notify_enabled: false,
					auto_upgrade_notify_email: "",
				},
				automation: {},
				groups: [],
				scopeIdsText: "",
				weekdays,
			}
		},

		computed: {
			enabledVariant() {
				if (!this.automation.enabled) return "secondary"
				const status = this.automation.last_job?.status
				if (status === "failed") return "danger"
				if (status === "partial") return "warning"
				return "success"
			},
			recurrenceText() {
				const a = this.automation
				if (!a.enabled) return this.$t("winget.automation_disabled")
				let when = this.$t(`winget.recurrence_${a.recurrence || "daily"}`)
				if (a.recurrence === "weekly" && a.day_of_week !== null) {
					when += ` (${this.$t(`winget.weekday_${a.day_of_week}`)})`
				}
				if (a.recurrence === "monthly" && a.day_of_month) {
					when += ` (day ${a.day_of_month})`
				}
				if (a.recurrence !== "hourly" && a.hour) {
					when += `, ${String(a.hour).slice(0, 5)}`
				}
				const scope =
					a.scope_type === "machine"
						? this.$t("winget.automation_scope_machines")
						: `${this.$t("winget.automation_scope_tags")}: ${(a.scope_ids || []).join(", ") || "-"}`
				return `${when} · ${scope}`
			},
			lastRunText() {
				const a = this.automation
				const when = a.last_execution || a.last_job?.created_at
				if (!when) return this.$t("winget.automation_never_run")
				return `${this.$t("winget.automation_last_run")}: ${new Date(when).toLocaleString(this.$i18n.locale)}`
			},
			statusMessage() {
				const a = this.automation
				if (!a.enabled && !a.last_execution && !a.last_job) return ""
				let msg = `${this.$t("winget.schedule_status")}: ${this.recurrenceText}`
				msg += ` — ${this.lastRunText}`
				if (a.last_job) msg += ` · ${this.lastJobText}`
				return msg
			},
			lastJobText() {
				const job = this.automation.last_job
				if (!job) return ""
				return `${this.$t("winget.jobs_status")}: ${job.status} (${job.targets} ${this.$t("winget.targets")})`
			},
		},

		methods: {
			async load() {
				this.loading = true
				this.errored = false
				try {
					this.settings = await this.$api.generic.get("/winget/settings/")
					this.scopeIdsText = (this.settings.auto_upgrade_scope_ids || []).join(", ")
					const stats = await this.$api.generic.get("/winget/dashboard/")
					this.automation = stats?.automation || {}
					const res = await this.$api.generic.get("/asset/groups/", {
						limit: 500,
					})
					this.groups = res?.results ?? res ?? []
				} catch (e) {
					this.errormsg = e.message
					this.errored = true
				} finally {
					this.loading = false
				}
			},

			async save() {
				this.saving = true
				this.errored = false
				this.saved = false
				try {
					const payload = {
						...this.settings,
						auto_upgrade_scope_ids: this.scopeIdsText
							.split(",")
							.map((s) => parseInt(s.trim(), 10))
							.filter((n) => !isNaN(n)),
					}
					this.settings = await this.$api.generic.put("/winget/settings/", payload)
					this.saved = true
					await this.load()
				} catch (e) {
					this.errormsg = e.response?.data
						? JSON.stringify(e.response.data)
						: e.message
					this.errored = true
				} finally {
					this.saving = false
				}
			},

			async runNow() {
				this.running = true
				this.runResult = null
				this.errored = false
				try {
					this.runResult = await this.$api.generic.post(
						"/winget/automation/run/",
						{}
					)
					await this.load()
				} catch (e) {
					this.errormsg = e.response?.data
						? JSON.stringify(e.response.data)
						: e.message
					this.errored = true
				} finally {
					this.running = false
				}
			},
		},

		mounted() {
			this.load()
		},

		template: `
			<div>
				<Alert v-if="errored" variant="danger" :message="errormsg" />
				<Alert v-if="saved" variant="success" :message="$t('winget.settings_saved')" />
				<Alert
					v-if="runResult"
					variant="info"
					:message="$t('winget.schedule_run_result') + ': ' + JSON.stringify(runResult)"
				/>
				<Loader v-if="loading" />
				<template v-else>
					<Alert
						v-if="statusMessage"
						:variant="enabledVariant"
						:message="statusMessage"
						class="mb-3"
					/>

					<div class="card">
						<div class="card-header">{{ $t('winget.schedule_title') }}</div>
						<div class="card-body">
							<div class="row">
								<div class="col-md-6">
									<div class="form-check mb-3">
										<input
											id="auto-upgrade"
											v-model="settings.auto_upgrade_enabled"
											type="checkbox"
											class="form-check-input"
										/>
										<label class="form-check-label" for="auto-upgrade">
											{{ $t('winget.settings_auto_upgrade') }}
										</label>
									</div>

									<div class="mb-2">
										<label class="form-label">{{ $t('winget.schedule_recurrence') }}</label>
										<select v-model="settings.auto_upgrade_recurrence" class="form-select">
											<option value="hourly">{{ $t('winget.recurrence_hourly') }}</option>
											<option value="daily">{{ $t('winget.recurrence_daily') }}</option>
											<option value="weekly">{{ $t('winget.recurrence_weekly') }}</option>
											<option value="monthly">{{ $t('winget.recurrence_monthly') }}</option>
										</select>
									</div>

									<div class="mb-2" v-if="settings.auto_upgrade_recurrence !== 'hourly'">
										<label class="form-label">{{ $t('winget.settings_auto_hour') }}</label>
										<input v-model="settings.auto_upgrade_hour" type="time" class="form-control" />
									</div>

									<div class="mb-2" v-if="settings.auto_upgrade_recurrence === 'weekly'">
										<label class="form-label">{{ $t('winget.schedule_day_of_week') }}</label>
										<select
											v-model.number="settings.auto_upgrade_day_of_week"
											class="form-select"
										>
											<option v-for="d in weekdays" :key="d" :value="d">
												{{ $t('winget.weekday_' + d) }}
											</option>
										</select>
									</div>

									<div class="mb-2" v-if="settings.auto_upgrade_recurrence === 'monthly'">
										<label class="form-label">{{ $t('winget.schedule_day_of_month') }}</label>
										<input
											v-model.number="settings.auto_upgrade_day_of_month"
											type="number"
											min="1"
											max="31"
											class="form-control"
										/>
									</div>
								</div>

								<div class="col-md-6">
									<h6>{{ $t('winget.schedule_scope') }}</h6>
									<p class="text-muted small">{{ $t('winget.settings_automation_hint') }}</p>
									<div class="mb-2">
										<label class="form-label">{{ $t('winget.settings_auto_scope') }}</label>
										<select v-model="settings.auto_upgrade_scope_type" class="form-select">
											<option value="tag">{{ $t('winget.target_tag') }}</option>
											<option value="multi_tag">{{ $t('winget.target_multi_tag') }}</option>
										</select>
										<div v-if="groups.length" class="text-muted small">
											{{ $t('winget.settings_available_groups') }}:
											{{ groups.map(g => g.id + ' (' + g.name + ')').join(', ') }}
										</div>
									</div>
									<div class="mb-2">
										<label class="form-label">{{ $t('winget.settings_auto_scope_ids') }}</label>
										<input v-model="scopeIdsText" type="text" class="form-control" placeholder="1, 2" />
									</div>

									<h6 class="mt-3">{{ $t('winget.schedule_notifications') }}</h6>
									<div class="form-check mb-2">
										<input
											id="auto-notify"
											v-model="settings.auto_upgrade_notify_enabled"
											type="checkbox"
											class="form-check-input"
										/>
										<label class="form-check-label" for="auto-notify">
											{{ $t('winget.settings_auto_notify') }}
										</label>
									</div>
									<div class="mb-2" v-if="settings.auto_upgrade_notify_enabled">
										<label class="form-label">{{ $t('winget.settings_notify_email') }}</label>
										<input
											v-model="settings.auto_upgrade_notify_email"
											type="email"
											class="form-control"
											placeholder="ops@example.com"
										/>
										<div class="text-muted small">{{ $t('winget.settings_notify_hint') }}</div>
									</div>
								</div>
							</div>
						</div>
						<div class="card-footer d-flex gap-2">
							<button class="btn btn-primary" :disabled="saving" @click="save">
								{{ $t('generic.save') }}
							</button>
							<button
								class="btn btn-outline-secondary"
								:disabled="running"
								@click="runNow"
							>
								{{ $t('winget.schedule_run_now') }}
							</button>
						</div>
					</div>
				</template>
			</div>
		`,
	}
}
