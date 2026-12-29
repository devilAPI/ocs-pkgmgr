export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")
	const { formatApiError, formatHour } = await api.importModule(
		"/extensions/pkgmgr/lib/format.js"
	)
	const ScopePickerMod = await api.importModule(
		"/extensions/pkgmgr/components/PkgScopePicker.js"
	)
	const PkgScopePicker = await ScopePickerMod.createComponent(api)

	const weekdays = [0, 1, 2, 3, 4, 5, 6]

	return {
		name: "PkgSchedule",

		components: { Alert, Loader, PkgScopePicker },

		data() {
			return {
				loading: false,
				loadGen: 0,
				automationGen: 0,
				saving: false,
				running: false,
				errored: false,
				errormsg: null,
				saved: false,
				// dismissible warning: a reload after a successful
				// save/run failed (the save/run itself succeeded)
				refreshWarning: null,
				// human-readable result of "Run now" (never raw JSON)
				runMsg: null,
				runOk: false,
				// inline validation error for the scope selection
				scopeError: null,
				// the scope is edited in a popup: the card shows a summary,
				// the popup edits a draft that only lands in `settings` on
				// Apply, so closing it never changes the saved schedule
				scopeModal: false,
				scopeDraftType: "asset_group",
				scopeDraftIds: [],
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
				// machine/tag names are loaded by the scope picker itself

				weekdays,
			}
		},

		computed: {
			// what the card shows instead of the editor: type plus the
			// number of selected machines/groups (the popup owns the names)
			scopeSummary() {
				const ids = (this.settings.auto_upgrade_scope_ids || []).filter(
					(id) => Number(id) > 0
				)
				const type = this.settings.auto_upgrade_scope_type
				const typeLabel = this.scopeTypeLabel(type)
				if (!ids.length) {
					return this.$t("pkgmgr.scope_summary_empty", { type: typeLabel })
				}
				return this.$t("pkgmgr.scope_summary", {
					type: typeLabel,
					count: ids.length,
				})
			},
			// one asset group or one tag: single-select; the rest may address
			// up to the manual-target ceiling
			scopeMaxSelected() {
				return this.isSingleType(this.scopeDraftType) ? 1 : 500
			},
			// the popup's hint follows the draft type; save() asks about the
			// type that is actually stored
			isSingleScopeType() {
				return this.isSingleType(this.scopeDraftType)
			},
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
					when += `, ${formatHour(a.hour)}`
				}
				const scope =
					a.scope_type === "machine"
						? `${this.$t("pkgmgr.schedule_scope_machine")}: ${(a.scope_ids || []).join(", ") || "-"}`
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
			// picking a different scope clears the validation error
			"settings.auto_upgrade_scope_type"() {
				this.scopeError = null
			},
		},

		methods: {
			async load() {
				const gen = ++this.loadGen
				// Invalidate any older standalone automation refresh.
				this.automationGen++
				this.loading = true
				this.errored = false
				try {
					// settings + the lightweight automation endpoint (NOT
					// the full dashboard aggregates); the picker loads the
					// machine/tag names itself
					const [settings, automation] = await Promise.all([
						this.$api.generic.get("/pkgmgr/settings/"),
						this.$api.generic.get("/pkgmgr/automation/"),
					])
					if (gen !== this.loadGen) return
					// merge over the defaults so missing keys never break
					// the form
					this.settings = { ...this.settings, ...settings }
					this.settings.auto_upgrade_scope_ids = (
						settings.auto_upgrade_scope_ids || []
					).map(Number)
					this.automation = automation || {}
				} catch (e) {
					if (gen !== this.loadGen) return
					this.errormsg = formatApiError(e)
					this.errored = true
				} finally {
					if (gen === this.loadGen) this.loading = false
				}
			},

			// soft reload of just the automation status after a successful
			// save/run; a failure here is a warning, never "save failed"
			async refreshAutomation() {
				const gen = ++this.automationGen
				try {
					const automation = await this.$api.generic.get("/pkgmgr/automation/")
					if (gen !== this.automationGen) return
					this.automation = automation || {}
					this.refreshWarning = null
				} catch (e) {
					if (gen !== this.automationGen) return
					this.refreshWarning = this.$t("pkgmgr.error_refresh_list", {
						error: formatApiError(e),
					})
				}
			},

			// one place names the scope types, so the summary and the modal agree
			// on what "tag" and "asset group" mean
			scopeTypeLabel(type) {
				const keys = {
					machine: "pkgmgr.target_machine",
					asset_group: "pkgmgr.target_asset_group",
					multi_group: "pkgmgr.target_multi_group",
					tag: "pkgmgr.target_tag",
					multi_tag: "pkgmgr.target_multi_tag",
				}
				return this.$t(keys[type] || "pkgmgr.target_machine")
			},
			// tag scopes hold tag values (strings), the rest hold ids
			// a single-select scope type holds exactly one asset group or one
			// TAG VALUE; everything else takes a list
			isSingleType(type) {
				return ["asset_group", "tag"].includes(type)
			},

			cleanScopeValues(type, values) {
				const list = Array.isArray(values) ? values : []
				if (["tag", "multi_tag"].includes(type)) {
					return list
						.filter((value) => typeof value === "string" && value.trim())
						.map((value) => value.trim())
				}
				return list
					.map(Number)
					.filter((id) => Number.isFinite(id) && id > 0)
			},

			// the popup always starts from the applied scope
			openScopeModal() {
				this.scopeDraftType = this.settings.auto_upgrade_scope_type || "machine"
				this.scopeDraftIds = this.cleanScopeValues(
					this.scopeDraftType,
					this.settings.auto_upgrade_scope_ids
				)
				this.scopeError = null
				this.scopeModal = true
			},
			// switching the namespace drops foreign ids: a machine id is
			// not a group id
			onScopeDraftTypeChange() {
				// a different namespace: machine ids cannot become tag values
				this.scopeDraftIds = []
			},
			applyScope() {
				const ids = this.cleanScopeValues(this.scopeDraftType, this.scopeDraftIds)
				if (this.isSingleType(this.scopeDraftType) && ids.length > 1) {
					this.scopeError = this.$t("pkgmgr.target_single_exactly_one")
					return
				}
				if (this.settings.auto_upgrade_enabled && !ids.length) {
					this.scopeError = this.$t("pkgmgr.schedule_scope_required")
					return
				}
				this.settings.auto_upgrade_scope_type = this.scopeDraftType
				this.settings.auto_upgrade_scope_ids = ids
				this.scopeError = null
				this.scopeModal = false
			},
			cancelScope() {
				this.scopeModal = false
				this.scopeError = null
			},

			async save() {
				// in-flight guard: a double-click used to save twice
				if (this.saving) return
				// the picker only emits positive numeric ids; what is still
				// validated here is the shape the API requires: an enabled
				// schedule needs a nonempty scope, and a tag scope addresses
				// exactly one group
				const scopeIds = this.cleanScopeValues(
					this.settings.auto_upgrade_scope_type,
					this.settings.auto_upgrade_scope_ids
				)
				if (
					this.isSingleType(this.settings.auto_upgrade_scope_type) &&
					scopeIds.length > 1
				) {
					this.scopeError = this.$t("pkgmgr.target_single_exactly_one")
					return
				}
				if (this.settings.auto_upgrade_enabled && !scopeIds.length) {
					// An enabled schedule always needs an explicit, nonempty
					// scope - including machine scope.
					this.scopeError = this.$t("pkgmgr.schedule_scope_required")
					return
				}
				this.scopeError = null
				this.saving = true
				this.errored = false
				this.saved = false
				this.refreshWarning = null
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
					const res = await this.$api.generic.patch("/pkgmgr/settings/", payload)
					// reflect server-normalized values when the PATCH
					// answers with the updated settings object
					if (res && typeof res === "object" && !Array.isArray(res)) {
						this.settings = { ...this.settings, ...res }
						if (Array.isArray(res.auto_upgrade_scope_ids)) {
							// ids or tag values: never coerce a tag value to a number
							this.settings.auto_upgrade_scope_ids = this.cleanScopeValues(
								this.settings.auto_upgrade_scope_type,
								res.auto_upgrade_scope_ids
							)
						}
					}
					this.saved = true
				} catch (e) {
					this.errormsg = formatApiError(e)
					this.errored = true
					this.saving = false
					return
				}
				this.saving = false
				// reload the automation status separately: a failure here
				// must not be presented as a failed save
				await this.refreshAutomation()
			},

			async runNow() {
				// in-flight guard: a double-click used to trigger two runs
				if (this.running) return
				this.running = true
				this.runMsg = null
				this.runOk = false
				this.errored = false
				this.refreshWarning = null
				try {
					const res = await this.$api.generic.post(
						"/pkgmgr/automation/run/",
						{}
					)
					this.runOk = true
					this.runMsg =
						(res && typeof res.detail === "string" && res.detail) ||
						this.$t("pkgmgr.schedule_run_done")
				} catch (e) {
					this.runOk = false
					this.runMsg = formatApiError(e)
					this.running = false
					return
				}
				this.running = false
				await this.refreshAutomation()
			},
		},

		mounted() {
			this.load()
		},

		template: `
			<div>
				<Alert v-if="errored" variant="danger" :message="errormsg" />
				<Alert v-if="saved" variant="success" :message="$t('pkgmgr.settings_saved')" />
				<Alert v-if="runMsg" :variant="runOk ? 'success' : 'danger'" :message="runMsg" />
				<div v-if="refreshWarning" class="alert alert-warning alert-dismissible fade show" role="alert">
					{{ refreshWarning }}
					<button type="button" class="btn-close" :aria-label="$t('pkgmgr.dismiss')" @click="refreshWarning = null"></button>
				</div>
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
										<div class="d-flex align-items-center gap-2">
											<span class="form-control form-control-sm text-truncate" aria-live="polite">
												{{ scopeSummary }}
											</span>
											<button
												type="button"
												class="btn btn-sm btn-outline-primary text-nowrap"
												:disabled="saving"
												@click="openScopeModal"
											>
												{{ $t('pkgmgr.scope_select') }}
											</button>
										</div>
										<div v-if="scopeError" class="text-danger small mt-1">{{ scopeError }}</div>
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

				<!-- scope popup: the card shows a one-line summary, the
				     machines/tags are picked here on a draft that only
				     replaces the applied scope when the operator applies it -->
				<div
					v-if="scopeModal"
					class="modal d-block"
					tabindex="-1"
					role="dialog"
					aria-modal="true"
					style="background: rgba(0,0,0,.5)"
				>
					<div class="modal-dialog modal-lg">
						<div class="modal-content">
							<div class="modal-header">
								<h5 class="modal-title">{{ $t('pkgmgr.scope_modal_title') }}</h5>
								<button
									type="button"
									class="btn-close"
									:aria-label="$t('generic.cancel')"
									@click="cancelScope"
								></button>
							</div>
							<div class="modal-body">
								<label class="form-label">{{ $t('pkgmgr.target_type') }}</label>
								<select
									v-model="scopeDraftType"
									class="form-select mb-2"
									@change="onScopeDraftTypeChange"
								>
									<option value="machine">{{ $t('pkgmgr.target_machine') }}</option>
									<option value="asset_group">{{ $t('pkgmgr.target_asset_group') }}</option>
									<option value="multi_group">{{ $t('pkgmgr.target_multi_group') }}</option>
									<option value="tag">{{ $t('pkgmgr.target_tag') }}</option>
									<option value="multi_tag">{{ $t('pkgmgr.target_multi_tag') }}</option>
								</select>
								<PkgScopePicker
									v-model="scopeDraftIds"
									:type="scopeDraftType"
									:max-selected="scopeMaxSelected"
								/>
								<div v-if="isSingleScopeType" class="form-text">
									{{ $t('pkgmgr.target_single_exactly_one') }}
								</div>
								<div v-if="scopeError" class="text-danger small mt-2">{{ scopeError }}</div>
							</div>
							<div class="modal-footer">
								<button class="btn btn-secondary" @click="cancelScope">
									{{ $t('generic.cancel') }}
								</button>
								<button class="btn btn-primary" @click="applyScope">
									{{ $t('pkgmgr.scope_apply') }}
								</button>
							</div>
						</div>
					</div>
				</div>
			</div>
		`,
	}
}
