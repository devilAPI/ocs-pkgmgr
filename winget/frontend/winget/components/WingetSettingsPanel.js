export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")

	return {
		name: "WingetSettingsPanel",

		components: { Alert, Loader },

		data() {
			return {
				loading: false,
				saving: false,
				errored: false,
				errormsg: null,
				saved: false,
				settings: {
					auto_upgrade_enabled: false,
					auto_upgrade_scope_type: "tag",
					auto_upgrade_scope_ids: [],
					auto_upgrade_hour: "02:00",
					close_before_install_default: true,
					close_grace_period: 30,
					log_retention_days: 30,
					winget_source: "winget",
					index_refresh_interval_hours: 24,
				},
				groups: [],
				scopeIdsText: "",
			}
		},

		methods: {
			async load() {
				this.loading = true
				this.errored = false
				try {
					this.settings = await this.$api.generic.get("/winget/settings/")
					this.scopeIdsText = (this.settings.auto_upgrade_scope_ids || []).join(", ")
					const res = await this.$api.generic.get("/group/assetgroups/", {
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
				} catch (e) {
					this.errormsg = e.response?.data
						? JSON.stringify(e.response.data)
						: e.message
					this.errored = true
				} finally {
					this.saving = false
				}
			},
		},

		mounted() {
			this.load()
		},

		template: `
			<div>
				<Alert v-if="errored" variant="danger">{{ errormsg }}</Alert>
				<Alert v-if="saved" variant="success">{{ $t('winget.settings_saved') }}</Alert>
				<Loader v-if="loading" />
				<div v-else class="card">
					<div class="card-header">{{ $t('winget.settings_title') }}</div>
					<div class="card-body">
						<div class="row">
							<div class="col-md-6">
								<h6>{{ $t('winget.settings_defaults') }}</h6>
								<div class="form-check mb-2">
									<input
										id="close-default"
										v-model="settings.close_before_install_default"
										type="checkbox"
										class="form-check-input"
									/>
									<label class="form-check-label" for="close-default">
										{{ $t('winget.settings_close_default') }}
									</label>
								</div>
								<div class="mb-2">
									<label class="form-label">{{ $t('winget.settings_grace_period') }}</label>
									<input v-model.number="settings.close_grace_period" type="number" class="form-control" />
								</div>
								<div class="mb-2">
									<label class="form-label">{{ $t('winget.settings_log_retention') }}</label>
									<input v-model.number="settings.log_retention_days" type="number" class="form-control" />
								</div>
								<div class="mb-2">
									<label class="form-label">{{ $t('winget.settings_source') }}</label>
									<input v-model="settings.winget_source" type="text" class="form-control" />
								</div>
								<div class="mb-2">
									<label class="form-label">{{ $t('winget.settings_index_interval') }}</label>
									<input
										v-model.number="settings.index_refresh_interval_hours"
										type="number"
										class="form-control"
									/>
								</div>
							</div>
							<div class="col-md-6">
								<h6>{{ $t('winget.settings_automation') }}</h6>
								<p class="text-muted small">{{ $t('winget.settings_automation_hint') }}</p>
								<div class="form-check mb-2">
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
								<div class="mb-2">
									<label class="form-label">{{ $t('winget.settings_auto_hour') }}</label>
									<input v-model="settings.auto_upgrade_hour" type="time" class="form-control" />
								</div>
							</div>
						</div>
					</div>
					<div class="card-footer">
						<button class="btn btn-primary" :disabled="saving" @click="save">
							{{ $t('generic.save') }}
						</button>
					</div>
				</div>
			</div>
		`,
	}
}
