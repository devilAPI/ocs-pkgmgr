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
				auto_upgrade_notify_enabled: false,
				auto_upgrade_notify_email: "",
					close_before_install_default: true,
					close_grace_period: 30,
					log_retention_days: 30,
					winget_source: "winget",
					index_refresh_interval_hours: 24,
					package_retention_days: 14,
				},
			}
		},

		methods: {
			async load() {
				this.loading = true
				this.errored = false
				try {
					this.settings = await this.$api.generic.get("/winget/settings/")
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
					// send only the fields owned by this tab; schedule fields
					// are managed by the Schedule tab
					const payload = {
						close_before_install_default: this.settings.close_before_install_default,
						close_grace_period: this.settings.close_grace_period,
						log_retention_days: this.settings.log_retention_days,
						winget_source: this.settings.winget_source,
						index_refresh_interval_hours: this.settings.index_refresh_interval_hours,
						package_retention_days: this.settings.package_retention_days,
					}
					await this.$api.generic.put("/winget/settings/", payload)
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
				<Alert v-if="errored" variant="danger" :message="errormsg" />
				<Alert v-if="saved" variant="success" :message="$t('winget.settings_saved')" />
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
								<div class="mb-2">
									<label class="form-label">{{ $t('winget.settings_package_retention') }}</label>
									<input
										v-model.number="settings.package_retention_days"
										type="number"
										min="1"
										class="form-control"
									/>
									<div class="text-muted small">{{ $t('winget.settings_package_retention_hint') }}</div>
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
