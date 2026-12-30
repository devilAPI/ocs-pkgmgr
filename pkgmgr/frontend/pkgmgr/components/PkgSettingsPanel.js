export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")
	const { formatApiError } = await api.importModule("/extensions/pkgmgr/lib/format.js")
	// shared with the dashboard notice; the manual check bypasses the cache
	const updateCheckMod = await api.importModule(
		"/extensions/pkgmgr/lib/updateCheck.js"
	)
	const { CONSOLE_VERSION } = await api.importModule(
		"/extensions/pkgmgr/lib/version.js"
	)

	const ALL_MANAGERS = [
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
	]

	return {
		name: "PkgSettingsPanel",

		components: { Alert, Loader },

		data() {
			return {
				loading: false,
				loadGen: 0,
				saving: false,
				errored: false,
				errormsg: null,
				saved: false,
				refreshing: false,
				refreshMsg: null,
				refreshOk: false,
				ingesting: false,
				ingestMsg: null,
				ingestOk: false,
				runningAutomation: false,
				automationMsg: null,
				automationOk: false,
				// version + manual update check (diagnoses a silent notice)
				consoleVersion: CONSOLE_VERSION,
				checkingUpdate: false,
				latestRelease: null,
				updateChecked: false,
				allManagers: ALL_MANAGERS,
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
					index_refresh_interval_hours: 24,
					package_retention_days: 14,
					disabled_managers: [],
					upgrade_blacklist: [],
					quick_scan_enabled: false,
					quick_scan_max_age_hours: 6,
				},
				// quick scan: assign the lightweight scan now
				scanning: false,
				scanMsg: null,
				scanOk: false,
				// textarea buffer: one package id per line
				blacklistText: "",
			}
		},

		computed: {
			// Always show every supported provider, including disabled ones:
			// a provider missing from the fleet must still be re-enableable.
			managerList() {
				return this.allManagers
			},
			// Version card: spoken status for the manual update check. A failed
			// lookup says so instead of silently showing nothing, which is what
			// made a silent dashboard notice impossible to diagnose.
			backendVersion() {
				return String(this.settings.installed_version || "")
			},
			// A deployment that copied the files but never restarted the
			// application server still serves the previous Python code, so the
			// backend reports no version (or an older one) while the console
			// already runs the new build. Name that condition instead of
			// showing a bare "unknown".
			backendVersionMissing() {
				return !this.backendVersion
			},
			versionMismatch() {
				return Boolean(
					this.backendVersion && this.backendVersion !== String(this.consoleVersion || "")
				)
			},
			// one place decides whether a newer release exists (winupdate has the
			// same computed; the check used to be inlined twice)
			updateAvailable() {
				if (!this.latestRelease || !this.backendVersion) return null
				return updateCheckMod.isNewerVersion(
					this.latestRelease.version,
					this.backendVersion
				)
					? this.latestRelease
					: null
			},
			updateInfoMessage() {
				if (this.backendVersionMissing) {
					return this.$t("pkgmgr.version_backend_missing", {
						console: this.consoleVersion,
					})
				}
				if (this.versionMismatch) {
					return this.$t("pkgmgr.version_mismatch", {
						backend: this.backendVersion,
						console: this.consoleVersion,
					})
				}
				if (!this.updateChecked || this.checkingUpdate) return ""
				if (!this.latestRelease) return this.$t("pkgmgr.version_check_failed")
				return this.updateAvailable
					? this.$t("pkgmgr.update_available", {
							version: this.latestRelease.version,
							installed: this.backendVersion,
					  })
					: this.$t("pkgmgr.version_up_to_date")
			},
			updateInfoClass() {
				if (this.backendVersionMissing || this.versionMismatch) return "text-warning"
				// nothing checked yet (or a check is running): neither an error
				// nor a success colour
				if (!this.updateChecked || this.checkingUpdate) return "text-muted"
				if (!this.latestRelease) return "text-warning"
				return this.updateAvailable ? "text-warning" : "text-success"
			},
		},

		methods: {
			managerEnabled(manager) {
				return !(this.settings.disabled_managers || []).includes(manager)
			},

			toggleManager(manager, event) {
				const disabled = new Set(this.settings.disabled_managers || [])
				if (event.target.checked) {
					disabled.delete(manager)
				} else {
					disabled.add(manager)
				}
				this.settings.disabled_managers = [...disabled]
			},

			// The textarea holds one package id per line.  Blank lines and
			// surrounding spaces are dropped here; the backend validates the
			// identifiers again and rejects anything unsafe.
			blacklistEntries() {
				return [
					...new Set(
						String(this.blacklistText || "")
							.split(/\r?\n/)
							.map((line) => line.trim())
							.filter((line) => line.length > 0)
					),
				]
			},

			async load() {
				const gen = ++this.loadGen
				this.loading = true
				this.errored = false
				try {
					const settings = await this.$api.generic.get("/pkgmgr/settings/")
					if (gen !== this.loadGen) return
					this.settings = { ...this.settings, ...settings }
					this.blacklistText = (this.settings.upgrade_blacklist || []).join("\n")
					// does not block the panel and never throws
					this.refreshUpdateInfo(false)
				} catch (e) {
					if (gen !== this.loadGen) return
					this.errormsg = formatApiError(e)
					this.errored = true
				} finally {
					if (gen === this.loadGen) this.loading = false
				}
			},

			async refreshUpdateInfo(force = true) {
				if (this.checkingUpdate) return
				this.checkingUpdate = true
				try {
					const latest = await updateCheckMod.fetchLatestRelease({ force })
					this.latestRelease = latest || null
				} catch (e) {
					// offline or rate limited: keep what was shown before
					// instead of claiming "check failed" over a good value
				} finally {
					this.updateChecked = true
					this.checkingUpdate = false
				}
			},

			async save() {
				// explicit in-flight guard against duplicate PATCHes
				if (this.saving) return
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
						index_refresh_interval_hours: this.settings.index_refresh_interval_hours,
						package_retention_days: this.settings.package_retention_days,
						disabled_managers: this.settings.disabled_managers || [],
						upgrade_blacklist: this.blacklistEntries(),
						quick_scan_enabled: !!this.settings.quick_scan_enabled,
						quick_scan_max_age_hours: this.settings.quick_scan_max_age_hours,
					}
					const res = await this.$api.generic.patch("/pkgmgr/settings/", payload)
					// The settings PATCH returns the updated object on the
					// current backend; adopt server-normalized values when
					// present, while remaining compatible with an empty reply.
					if (res && typeof res === "object" && !Array.isArray(res)) {
						this.settings = { ...this.settings, ...res }
					}
					this.saved = true
				} catch (e) {
					this.errormsg = formatApiError(e)
					this.errored = true
				} finally {
					this.saving = false
				}
			},

			// assign the lightweight package scan now (no full inventory):
			// machines run only the collectors and post to /pkgmgr/scan/
			async runScanNow() {
				if (this.scanning) return
				this.scanning = true
				this.scanMsg = null
				this.scanOk = false
				try {
					const res = await this.$api.generic.post("/pkgmgr/scan/run/", {})
					this.scanOk = true
					this.scanMsg = this.$t("pkgmgr.settings_scan_now_result", {
						count: (res && res.assigned) || 0,
					})
				} catch (e) {
					this.scanMsg = formatApiError(e)
				} finally {
					this.scanning = false
				}
			},

			// update all package sources: rebuilds the console-side indexes
			// (winget, Homebrew, Alpine APKINDEX) used by Search & deploy (the
			// other providers resolve their sources on the machines during
			// each scan)
			async refreshSources() {
				if (this.refreshing) return
				this.refreshing = true
				this.refreshMsg = null
				this.refreshOk = false
				try {
					const res = await this.$api.generic.post("/pkgmgr/refresh_index/")
					this.refreshMsg = res?.detail || this.$t("pkgmgr.sources_refreshed")
					this.refreshOk = true
					if (res?.last_index_refresh) {
						this.settings.last_index_refresh = res.last_index_refresh
					}
				} catch (e) {
					this.refreshMsg = formatApiError(e)
					this.refreshOk = false
				} finally {
					this.refreshing = false
				}
			},

			// run the hourly inventory-ingest task (ingest changed
			// assets + reconcile collector bootstraps) right now
			async runIngest() {
				if (this.ingesting) return
				this.ingesting = true
				this.ingestMsg = null
				this.ingestOk = false
				try {
					const res = await this.$api.generic.post("/pkgmgr/ingest/")
					this.ingestMsg = this.$t("pkgmgr.maintenance_ingest_done", {
						count: res?.ingested ?? 0,
					})
					this.ingestOk = true
				} catch (e) {
					this.ingestMsg = formatApiError(e)
					this.ingestOk = false
				} finally {
					this.ingesting = false
				}
			},

			// run the scheduled auto-upgrade task right now (off-schedule)
			async runAutomation() {
				if (this.runningAutomation) return
				this.runningAutomation = true
				this.automationMsg = null
				this.automationOk = false
				try {
					const res = await this.$api.generic.post("/pkgmgr/automation/run/")
					this.automationMsg = this.$t("pkgmgr.maintenance_automation_done", {
						detail: res?.detail || res?.summary || "",
					})
					this.automationOk = true
				} catch (e) {
					this.automationMsg = formatApiError(e)
					this.automationOk = false
				} finally {
					this.runningAutomation = false
				}
			},

			formatDate(value) {
				if (!value) return "-"
				return new Date(value).toLocaleString(this.$i18n.locale)
			},
		},

		mounted() {
			this.load()
		},

		template: `
			<div>
				<Alert v-if="errored" variant="danger" :message="errormsg" />
				<Alert v-if="saved" variant="success" :message="$t('pkgmgr.settings_saved')" />
				<Alert v-if="refreshMsg" :variant="refreshOk ? 'success' : 'danger'" :message="refreshMsg" />
		<Alert v-if="ingestMsg" :variant="ingestOk ? 'success' : 'danger'" :message="ingestMsg" />
		<Alert v-if="automationMsg" :variant="automationOk ? 'success' : 'danger'" :message="automationMsg" />
				<Loader v-if="loading" />
				<div v-else>
					<div class="card mb-3">
						<div class="card-header">{{ $t('pkgmgr.settings_providers') }}</div>
						<div class="card-body">
							<p class="text-muted small">{{ $t('pkgmgr.settings_providers_hint') }}</p>
							<div class="row">
								<div v-for="m in managerList" :key="m" class="col-md-3">
									<div class="form-check mb-2">
										<input
											:id="'mgr-' + m"
											:checked="managerEnabled(m)"
											type="checkbox"
											class="form-check-input"
											@change="toggleManager(m, $event)"
										/>
										<label class="form-check-label" :for="'mgr-' + m">
											{{ $t('pkgmgr.manager_' + m) }}
										</label>
									</div>
								</div>
							</div>
						</div>
					</div>
					<div class="card mb-3">
						<div class="card-header">{{ $t('pkgmgr.settings_sources') }}</div>
						<div class="card-body">
							<button
								class="btn btn-primary"
								:disabled="refreshing"
								@click="refreshSources"
							>
								{{ $t('pkgmgr.settings_update_sources') }}
							</button>
							<div class="text-muted small mt-2">
								{{ $t('pkgmgr.settings_last_refresh') }}:
								{{ formatDate(settings.last_index_refresh) }}
							</div>
							<div class="text-muted small">{{ $t('pkgmgr.settings_sources_hint') }}</div>
						</div>
					</div>
					<div class="card mb-3">
						<div class="card-header">{{ $t('pkgmgr.version_title') }}</div>
						<div class="card-body">
							<dl class="row mb-2">
								<dt class="col-sm-4">{{ $t('pkgmgr.version_installed') }}</dt>
								<dd class="col-sm-8">
									{{ backendVersion || $t('pkgmgr.version_unknown') }}
									<span class="text-muted small d-block">{{ $t('pkgmgr.version_backend_hint') }}</span>
								</dd>
								<dt class="col-sm-4">{{ $t('pkgmgr.version_console') }}</dt>
								<dd class="col-sm-8">{{ consoleVersion || $t('pkgmgr.version_unknown') }}</dd>
								<dt class="col-sm-4">{{ $t('pkgmgr.version_latest') }}</dt>
								<dd class="col-sm-8">
									<span v-if="checkingUpdate" class="text-muted">{{ $t('pkgmgr.version_checking') }}</span>
									<span v-else-if="latestRelease">{{ latestRelease.version }}</span>
									<span v-else-if="updateChecked" class="text-warning">{{ $t('pkgmgr.version_check_failed') }}</span>
									<span v-else class="text-muted">{{ $t('pkgmgr.version_unknown') }}</span>
								</dd>
							</dl>
							<p v-if="updateInfoMessage" class="mb-2" :class="updateInfoClass">{{ updateInfoMessage }}</p>
							<div class="d-flex gap-2 flex-wrap align-items-center">
								<button
									class="btn btn-secondary btn-sm"
									:disabled="checkingUpdate"
									@click="refreshUpdateInfo(true)"
								>
									{{ $t('pkgmgr.version_check_now') }}
								</button>
								<a
									v-if="latestRelease"
									:href="latestRelease.url"
									target="_blank"
									rel="noopener"
								>{{ $t('pkgmgr.view_on_github') }}</a>
							</div>
						</div>
					</div>
					<div class="card mb-3">
						<div class="card-header">{{ $t('pkgmgr.maintenance_title') }}</div>
						<div class="card-body">
							<p class="text-muted small">{{ $t('pkgmgr.maintenance_hint') }}</p>
							<div class="d-flex gap-2 flex-wrap">
								<button
									class="btn btn-primary"
									:disabled="ingesting"
									@click="runIngest"
								>
									{{ $t('pkgmgr.maintenance_ingest_now') }}
								</button>
								<button
									class="btn btn-secondary"
									:disabled="runningAutomation"
									@click="runAutomation"
								>
									{{ $t('pkgmgr.maintenance_automation_now') }}
								</button>
							</div>
						</div>
					</div>
					<div class="card">
						<div class="card-header">{{ $t('pkgmgr.settings_title') }}</div>
						<div class="card-body">
							<div class="row">
								<div class="col-md-6">
									<h6>{{ $t('pkgmgr.settings_defaults') }}</h6>
									<div class="form-check mb-2">
										<input
											id="close-default"
											v-model="settings.close_before_install_default"
											type="checkbox"
											class="form-check-input"
										/>
										<label class="form-check-label" for="close-default">
											{{ $t('pkgmgr.settings_close_default') }}
										</label>
									</div>
									<div class="mb-2">
										<label class="form-label">{{ $t('pkgmgr.settings_grace_period') }}</label>
										<input v-model.number="settings.close_grace_period" type="number" class="form-control" />
									</div>
									<div class="mb-2">
										<label class="form-label">{{ $t('pkgmgr.settings_log_retention') }}</label>
										<input v-model.number="settings.log_retention_days" type="number" class="form-control" />
									</div>
									<div class="mb-2">
										<label class="form-label">{{ $t('pkgmgr.settings_index_interval') }}</label>
										<input
											v-model.number="settings.index_refresh_interval_hours"
											type="number"
											class="form-control"
										/>
									</div>
									<div class="mb-2">
										<label class="form-label">{{ $t('pkgmgr.settings_package_retention') }}</label>
										<input
											v-model.number="settings.package_retention_days"
											type="number"
											class="form-control"
											min="1"
										/>
										<div class="text-muted small">{{ $t('pkgmgr.settings_package_retention_hint') }}</div>
									</div>
								</div>
								<div class="col-md-6">
									<h6>{{ $t('pkgmgr.settings_quick_scan') }}</h6>
									<div class="mb-2 form-check">
										<input
											id="quick-scan-enabled"
											v-model="settings.quick_scan_enabled"
											type="checkbox"
											class="form-check-input"
										/>
										<label class="form-check-label" for="quick-scan-enabled">
											{{ $t('pkgmgr.settings_quick_scan_enable') }}
										</label>
									</div>
									<div class="mb-2">
										<label class="form-label">{{ $t('pkgmgr.settings_quick_scan_age') }}</label>
										<input
											v-model.number="settings.quick_scan_max_age_hours"
											type="number"
											class="form-control"
											step="any"
											min="0.1"
											max="168"
										/>
										<div class="text-muted small">{{ $t('pkgmgr.settings_quick_scan_hint') }}</div>
									</div>
									<div class="mb-3">
										<button
											class="btn btn-outline-secondary btn-sm"
											:disabled="scanning"
											@click="runScanNow"
										>
											{{ $t('pkgmgr.settings_scan_now') }}
										</button>
										<div
											v-if="scanMsg"
											class="small mt-1"
											:class="scanOk ? 'text-success' : 'text-danger'"
										>
											{{ scanMsg }}
										</div>
									</div>
									<h6>{{ $t('pkgmgr.settings_blacklist') }}</h6>
									<div class="mb-2">
										<textarea
											v-model="blacklistText"
											class="form-control"
											rows="6"
											spellcheck="false"
											:placeholder="$t('pkgmgr.settings_blacklist_placeholder')"
										></textarea>
										<div class="text-muted small mt-1">
											{{ $t('pkgmgr.settings_blacklist_hint') }}
										</div>
										<div class="text-muted small">
											{{ $t('pkgmgr.settings_blacklist_count', { count: blacklistEntries().length }) }}
										</div>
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
			</div>
		`,
	}
}
