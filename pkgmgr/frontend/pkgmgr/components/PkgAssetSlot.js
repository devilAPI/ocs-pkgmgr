// Widget for the core asset detail page: per-machine package state, installed
// packages, pending upgrades with per-row upgrade, and "Upgrade all".
//
// The platform has no extension slot for whole tabs on the asset detail page
// (see docs/FINDINGS.md), so the tab is built without touching core:
// plugin.js injects a synthetic "Package managers" category into the
// categories/ response for the Detail page; core then renders a real b-tab
// for it. This component is still mounted through the
// inventory.asset.detail.afterAccountInfo slot (inside category 1), locates
// the generated tab pane via the nav pill's aria-controls, and teleports its
// UI there. If anything goes wrong (pane not found, old core), the teleport
// stays disabled and the UI renders inline as before.
export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")

	const JobModalMod = await api.importModule("/extensions/pkgmgr/components/PkgJobModal.js")
	const PkgJobModal = await JobModalMod.createComponent(api)

	const CATEGORY_NAME = "Package managers"

	return {
		name: "PkgAssetSlot",

		components: { Alert, Loader, PkgJobModal },

		props: {
			assetId: { type: [String, Number], default: null },
		},

		watch: {
			assetId: { immediate: true, handler: "load" },
		},

		data() {
			return {
				loading: false,
				errored: false,
				errormsg: null,
				state: null,
				installed: [],
				upgradable: [],
				jobModalKey: 0,
				upgradePackageId: "",
				upgradeManager: "",
				closeProcesses: [],
				// DOM element of our tab pane on the detail page (teleport
				// target); null until found -> render inline as fallback.
				paneEl: null,
				locateTimer: null,
				locateTries: 0,
			}
		},

		mounted() {
			this.locateTab()
		},

		beforeUnmount() {
			if (this.locateTimer) {
				clearTimeout(this.locateTimer)
				this.locateTimer = null
			}
		},

		methods: {
			categoryTitle() {
				try {
					if (this.$te("category." + CATEGORY_NAME)) {
						return this.$t("category." + CATEGORY_NAME)
					}
				} catch (e) {
					/* fall through */
				}
				return CATEGORY_NAME
			},

			locateTab() {
				if (this.paneEl || this.locateTries >= 20) return
				try {
					const title = this.categoryTitle()
					const links = document.querySelectorAll(".nav-pills .nav-link")
					for (const link of links) {
						if ((link.textContent || "").trim() !== title) continue
						const pane = document.getElementById(
							link.getAttribute("aria-controls") || ""
						)
						if (pane) {
							pane.classList.add("pkgmgr-ext-pane")
							this.paneEl = pane
						}
						break
					}
				} catch (e) {
					/* keep inline fallback */
				}
				if (!this.paneEl) {
					// the detail page may still be loading its categories
					this.locateTries++
					this.locateTimer = setTimeout(() => this.locateTab(), 500)
				}
			},

			async load() {
				if (!this.assetId) return
				this.loading = true
				this.errored = false
				try {
					this.state = await this.$api.generic.get("/pkgmgr/machines/", {
						asset: this.assetId,
					}).then((r) => (r?.results ?? r ?? [])[0] ?? null)
					const res = await this.$api.generic.get("/pkgmgr/installed/", {
						asset: this.assetId,
						limit: 500,
					})
					const rows = res?.results ?? res ?? []
					this.installed = rows.filter((r) => !r.is_upgradable)
					this.upgradable = rows.filter((r) => r.is_upgradable)
				} catch (e) {
					this.errormsg = e.message
					this.errored = true
				} finally {
					this.loading = false
				}
			},

			upgradeAll() {
				this.upgradePackageId = ""
				// all processes of flagged packages will be closed by the runner
				const procs = []
				for (const row of this.upgradable) {
					if (row.close_before_install && row.process_list) {
						for (const p of row.process_list.split(",")) {
							const name = p.trim()
							if (name && !procs.includes(name)) procs.push(name)
						}
					}
				}
				this.closeProcesses = procs
				this.jobModalKey++
				this.$nextTick(() => this.$refs.jobModal.open())
			},

			upgradeOne(row) {
				this.upgradePackageId = row.package_id
				this.upgradeManager = row.manager || ""
				this.closeProcesses =
					row.close_before_install && row.process_list
						? row.process_list.split(",").map((p) => p.trim())
						: []
				this.jobModalKey++
				this.$nextTick(() => this.$refs.jobModal.open())
			},
		},

		template: `
			<Teleport :to="paneEl" :disabled="!paneEl">
				<div class="pkgmgr-ext-mount">
					<div v-if="loading" class="ocs-loader"><Loader /></div>
					<Alert v-else-if="errored" variant="danger" :message="errormsg" />
					<Alert
						v-else-if="!state"
						variant="info"
						:message="$t('pkgmgr.no_data_for_machine')"
					/>
					<div class="card mb-3" v-else>
						<div class="card-header d-flex justify-content-between align-items-center">
							<span>{{ $t('pkgmgr.machine_section_title') }}</span>
							<button
								v-if="state.pm_available && upgradable.length"
								class="btn btn-sm btn-primary"
								@click="upgradeAll"
							>
								{{ $t('pkgmgr.upgrade_all') }}
							</button>
						</div>
						<div class="card-body">
							<dl class="row mb-3">
								<dt class="col-sm-3">{{ $t('pkgmgr.pm_available') }}</dt>
								<dd class="col-sm-9">
									{{ state.pm_available ? $t('generic.yes') : $t('generic.no') }}
								</dd>
								<dt class="col-sm-3">{{ $t('pkgmgr.pm_version') }}</dt>
								<dd class="col-sm-9">{{ state.pm_version || '-' }}</dd>
								<dt class="col-sm-3">{{ $t('pkgmgr.last_scan') }}</dt>
								<dd class="col-sm-9">
									{{ state.last_scan ? new Date(state.last_scan).toLocaleString($i18n.locale) : '-' }}
								</dd>
								<dt class="col-sm-3">{{ $t('pkgmgr.pending_upgrades') }}</dt>
								<dd class="col-sm-9">{{ state.pending_upgrade_count }}</dd>
							</dl>

							<h6 v-if="upgradable.length">{{ $t('pkgmgr.pending_upgrades') }}</h6>
							<table v-if="upgradable.length" class="table table-striped">
								<thead>
									<tr>
										<th>{{ $t('pkgmgr.package') }}</th>
										<th>{{ $t('pkgmgr.installed_version') }}</th>
										<th>{{ $t('pkgmgr.available_version') }}</th>
										<th>{{ $t('pkgmgr.source') }}</th>
										<th></th>
									</tr>
								</thead>
								<tbody>
									<tr v-for="row in upgradable" :key="row.id">
										<td>{{ row.name || row.package_id }}</td>
										<td>{{ row.installed_version }}</td>
										<td>{{ row.available_version }}</td>
										<td>{{ row.source }}</td>
										<td>
											<button class="btn btn-sm btn-primary" @click="upgradeOne(row)">
												{{ $t('pkgmgr.upgrade') }}
											</button>
										</td>
									</tr>
								</tbody>
							</table>

							<h6>{{ $t('pkgmgr.installed_packages') }}</h6>
							<table class="table table-striped">
								<thead>
									<tr>
										<th>{{ $t('pkgmgr.package') }}</th>
										<th>{{ $t('pkgmgr.name') }}</th>
										<th>{{ $t('pkgmgr.installed_version') }}</th>
										<th>{{ $t('pkgmgr.source') }}</th>
										<th>{{ $t('pkgmgr.scope') }}</th>
									</tr>
								</thead>
								<tbody>
									<tr v-for="row in installed" :key="row.id">
										<td>{{ row.package_id }}</td>
										<td>{{ row.name }}</td>
										<td>{{ row.installed_version }}</td>
										<td>{{ row.source }}</td>
										<td>{{ row.scope }}</td>
									</tr>
									<tr v-if="!installed.length && !upgradable.length">
										<td colspan="4" class="text-muted">{{ $t('pkgmgr.no_packages') }}</td>
									</tr>
								</tbody>
							</table>
						</div>
					</div>
					<PkgJobModal
						ref="jobModal"
						:key="jobModalKey"
						:type="upgradePackageId ? 'upgrade' : 'upgrade_all'"
						:package-id="upgradePackageId"
						:manager="upgradeManager"
						:fixed-target="{ type: 'machine', ids: [assetId] }"
						:known-close-processes="closeProcesses"
					/>
				</div>
			</Teleport>
		`,
	}
}
