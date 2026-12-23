export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")
	const { formatApiError } = await api.importModule("/extensions/pkgmgr/lib/format.js")

	const weekdays = [0, 1, 2, 3, 4, 5, 6]

	return {
		name: "PkgSchedule",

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
				// inline validation error for the scope-ids text field
				scopeError: null,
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
				if (!a.enabled) return this.$t("pkgmgr.automation_disabled")
				let when = this.$t(`pkgmgr.recurrence_${a.recurrence || "daily"}`)
				if (a.recurrence === "weekly" && a.day_of_week !== null) {
					when += ` (${this.$t(`pkgmgr.weekday_${a.day_of_week}`)})`
				}
				if (a.recurrence === "monthly" && a.day_of_month) {
					when += " " + this.$t("pkgmgr.recurrence_day_of_month", {
						day: a.day_of_month,
					})
				}
				if (a.recurrence !== "hourly" && a.hour) {
					when += `, ${String(a.hour).slice(0, 5)}`
				}
				const scope =
					a.scope_type === "machine"
						? this.$t("pkgmgr.automation_scope_machines")
						: `${this.$t("pkgmgr.automation_scope_tags")}: ${(a.scope_ids || []).join(", ") || "-"}`
				return `${when} · ${scope}`
			},
			lastRunText() {
				const a = this.automation
				const when = a.last_execution || a.last_job?.created_at
				if (!when) return this.$t("pkgmgr.automation_never_run")
				return `${this.$t("pkgmgr.automation_last_run")}: ${new Date(when).toLocaleString(this.$i18n.locale)}`
			},
			statusMessage() {
				const a = this.automation
				if (!a.enabled && !a.last_execution && !a.last_job) return ""
				let msg = `${this.$t("pkgmgr.schedule_status")}: ${this.recurrenceText}`
				msg += ` — ${this.lastRunText}`
				if (a.last_job) msg += ` · ${this.lastJobText}`
				return msg
			},
			lastJobText() {
				const job = this.automation.last_job
				if (!job) return ""
				return `${this.$t("pkgmgr.jobs_status")}: ${job.status} (${job.targets} ${this.$t("pkgmgr.targets")})`
			},
		},

		watch: {
			// editing the field clears its validation error
			scopeIdsText() {
				this.scopeError = null
			},
		},

		methods: {
			async load() {
				this.loading = true
				this.errored = false
				try {
					// the three requests are independent: run them in
					// parallel, keep the assignments as before
					const [settings, stats, groupsRes] = await Promise.all([
						this.$api.generic.get("/pkgmgr/settings/"),
						this.$api.generic.get("/pkgmgr/dashboard/"),
						this.$api.generic.get("/asset/groups/", {
							limit: 500,
						}),
					])
					this.settings = settings
					this.scopeIdsText = (settings.auto_upgrade_scope_ids || []).join(", ")
					this.automation = stats?.automation || {}
					this.groups = groupsRes?.results ?? groupsRes ?? []
				} catch (e) {
					this.errormsg = e.message
					this.errored = true
				} finally {
					this.loading = false
				}
			},

			async save() {
				// validate before saving: tag NAMES typed here used to
				// parse into an empty id list, making the nightly
				// automation a silent no-op that still showed "enabled"
				const text = this.scopeIdsText.trim()
				let scopeIds = []
				if (text) {
					scopeIds = text
						.split(",")
						.map((s) => parseInt(s.trim(), 10))
						.filter((n) => !isNaN(n))
					if (!scopeIds.length) {
						this.scopeError = this.$t("pkgmgr.schedule_scope_ids_invalid")
						return
					}
				}
				this.scopeError = null
				this.saving = true
				this.errored = false
				this.saved = false
				try {
					// send only the schedule fields owned by this tab;
					// spreading the whole settings object would clobber
					// changes saved from the Settings tab with stale
					// values
					const payload = {
						auto_upgrade_enabled: this.settings.auto_upgrade_enabled,
						auto_upgrade_hour: this.settings.auto_upgrade_hour,
						auto_upgrade_recurrence: this.settings.auto_upgrade_recurrence,
						auto_upgrade_day_of_week: this.settings.auto_upgrade_day_of_week,
						auto_upgrade_day_of_month: this.settings.auto_upgrade_day_of_month,
						auto_upgrade_notify_enabled: this.settings.auto_upgrade_notify_enabled,
						auto_upgrade_notify_email: this.settings.auto_upgrade_notify_email,
						auto_upgrade_scope_type: this.settings.auto_upgrade_scope_type,
						auto_upgrade_scope_ids: scopeIds,
					}
					this.settings = await this.$api.generic.patch("/pkgmgr/settings/", payload)
					this.saved = true
					await this.load()
				} catch (e) {
					this.errormsg = formatApiError(e)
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
						"/pkgmgr/automation/run/",
						{}
					)
					await this.load()
				} catch (e) {
					this.errormsg = formatApiError(e)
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
				<Alert v-if="saved" variant="success" :message="$t('pkgmgr.settings_saved')" />
				<Alert
					v-if="runResult"
					variant="info"
					:message="$t('pkgmgr.schedule_run_result') + ': ' + JSON.stringify(runResult)"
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
						<div class="card-header">{{ $t('pkgmgr.schedule_title') }}</div>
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
											{{ $t('pkgmgr.settings_auto_upgrade') }}
										</label>
									</div>

									<div class="mb-2">
										<label class="form-label">{{ $t('pkgmgr.schedule_recurrence') }}</label>
										<select v-model="settings.auto_upgrade_recurrence" class="form-select">
											<option value="hourly">{{ $t('pkgmgr.recurrence_hourly') }}</option>
											<option value="daily">{{ $t('pkgmgr.recurrence_daily') }}</option>
											<option value="weekly">{{ $t('pkgmgr.recurrence_weekly') }}</option>
											<option value="monthly">{{ $t('pkgmgr.recurrence_monthly') }}</option>
										</select>
									</div>

									<div class="mb-2" v-if="settings.auto_upgrade_recurrence !== 'hourly'">
										<label class="form-label">{{ $t('pkgmgr.settings_auto_hour') }}</label>
										<input v-model="settings.auto_upgrade_hour" type="time" class="form-control" />
									</div>

									<div class="mb-2" v-if="settings.auto_upgrade_recurrence === 'weekly'">
										<label class="form-label">{{ $t('pkgmgr.schedule_day_of_week') }}</label>
										<select
											v-model.number="settings.auto_upgrade_day_of_week"
											class="form-select"
										>
											<option v-for="d in weekdays" :key="d" :value="d">
												{{ $t('pkgmgr.weekday_' + d) }}
											</option>
										</select>
									</div>

									<div class="mb-2" v-if="settings.auto_upgrade_recurrence === 'monthly'">
										<label class="form-label">{{ $t('pkgmgr.schedule_day_of_month') }}</label>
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
									<h6>{{ $t('pkgmgr.schedule_scope') }}</h6>
									<p class="text-muted small">{{ $t('pkgmgr.settings_automation_hint') }}</p>
									<div class="mb-2">
										<label class="form-label">{{ $t('pkgmgr.settings_auto_scope') }}</label>
										<select v-model="settings.auto_upgrade_scope_type" class="form-select">
											<option value="tag">{{ $t('pkgmgr.target_tag') }}</option>
											<option value="multi_tag">{{ $t('pkgmgr.target_multi_tag') }}</option>
										</select>
										<div v-if="groups.length" class="text-muted small">
											{{ $t('pkgmgr.settings_available_groups') }}:
											{{ groups.map(g => g.id + ' (' + g.name + ')').join(', ') }}
										</div>
									</div>
									<div class="mb-2">
										<label class="form-label">{{ $t('pkgmgr.settings_auto_scope_ids') }}</label>
										<input v-model="scopeIdsText" type="text" class="form-control" :class="{ 'is-invalid': scopeError }" placeholder="1, 2" />
										<div v-if="scopeError" class="invalid-feedback">{{ scopeError }}</div>
									</div>

									<h6 class="mt-3">{{ $t('pkgmgr.schedule_notifications') }}</h6>
									<div class="form-check mb-2">
										<input
											id="auto-notify"
											v-model="settings.auto_upgrade_notify_enabled"
											type="checkbox"
											class="form-check-input"
										/>
										<label class="form-check-label" for="auto-notify">
											{{ $t('pkgmgr.settings_auto_notify') }}
										</label>
									</div>
									<div class="mb-2" v-if="settings.auto_upgrade_notify_enabled">
										<label class="form-label">{{ $t('pkgmgr.settings_notify_email') }}</label>
										<input
											v-model="settings.auto_upgrade_notify_email"
											type="email"
											class="form-control"
											placeholder="ops@example.com"
										/>
										<div class="text-muted small">{{ $t('pkgmgr.settings_notify_hint') }}</div>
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
								{{ $t('pkgmgr.schedule_run_now') }}
							</button>
						</div>
					</div>
				</template>
			</div>
		`,
	}
}
