// Widget for the core asset detail page: per-machine package state, installed
// packages, pending upgrades with per-row upgrade, and "Upgrade all".
//
// The platform has no extension slot for whole tabs on the asset detail page
// (see docs/FINDINGS.md), so the tab is built without touching core:
// lib/detailTab.js injects a synthetic "Package managers" category into the
// categories/ response for the Detail page; core then renders a real b-tab
// for it. This component is still mounted through the
// inventory.asset.detail.afterAccountInfo slot (inside category 1), locates
// the generated tab pane via the nav pill's aria-controls, and teleports its
// UI there. If anything goes wrong (pane not found, old core), the teleport
// stays disabled and the UI renders inline as before.
export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")
	const { formatApiError } = await api.importModule("/extensions/pkgmgr/lib/format.js")

	const JobModalMod = await api.importModule("/extensions/pkgmgr/components/PkgJobModal.js")
	const PkgJobModal = await JobModalMod.createComponent(api)

	const CATEGORY_NAME = "Package managers"
	// The slot renders both machine state and installed packages, so it
	// requires the permissions of both endpoints it calls.
	const SLOT_PERMS = ["pkgmgr_view_pkgmachinestate", "pkgmgr_view_pkginstalled"]

	// safety cap for the pagination loop below; a machine reporting more
	// than this is pathological, and unbounded DOM growth is worse than
	// a truncated table. Hitting the cap is always surfaced in the UI.
	const MAX_INSTALLED_ROWS = 10000

	function cachedPermissions() {
		try {
			return (localStorage.getItem("permissions") || "").split(",").filter(Boolean)
		} catch (e) {
			return []
		}
	}

	// The current contract returns an array of per-manager states. Accept
	// the older paginated {results: [...]} response and a single legacy
	// state object as well, so an older backend never blanks the tab.
	function normalizeStates(res) {
		if (Array.isArray(res)) return res.filter(Boolean)
		if (res && Array.isArray(res.results)) return res.results.filter(Boolean)
		if (res && typeof res === "object") {
			if (res.data !== undefined) return normalizeStates(res.data)
			return Object.keys(res).length ? [res] : []
		}
		return []
	}

	return {
		name: "PkgAssetSlot",

		components: { Alert, Loader, PkgJobModal },

		props: {
			assetId: { type: [String, Number], default: null },
		},

		watch: {
			assetId: {
				immediate: true,
				// re-locate the pane on every navigation: the Detail page may
				// rebuild its tab tree, and a stale (detached) pane element
				// would make the teleport render into a dead DOM node
				handler() {
					this.paneEl = null
					this.locateTries = 0
					// Never show the previous machine while the new asset is
					// loading (or when navigation clears assetId).
					this.states = []
					this.installed = []
					this.upgradable = []
					this.selectedManager = ""
					this.locateTab()
					this.load()
				},
			},
		},

		data() {
			return {
				loading: false,
				loadGen: 0,
				errored: false,
				errormsg: null,
				// permission gate: render nothing until the authoritative
				// check has settled, and nothing at all when denied
				permsChecked: false,
				permsOk: false,
				// per-manager states (new API), or one legacy state
				states: [],
				selectedManager: "",
				installed: [],
				upgradable: [],
				installedTruncated: false,
				jobModalKey: 0,
				upgradePackageId: "",
				upgradeManager: "",
				closeProcesses: [],
				// DOM element of our tab pane on the detail page (teleport
				// target); null until found -> render inline as fallback.
				paneEl: null,
				locateTimer: null,
				locateTries: 0,
				fallbackWarned: false,
			}
		},

		computed: {
			managerTabs() {
				// Only providers that are actually AVAILABLE on this machine get a
				// sub-tab: e.g. Windows without WSL reports a brew state with
				// pm_available=false and must not show a Homebrew pill.
				const keys = []
				for (const state of this.states) {
					if (state.pm_available === false || state.pm_available === "false") continue
					const key = this.stateManager(state)
					if (!keys.includes(key)) keys.push(key)
				}
				if (keys.length <= 1) return []
				return [
					{ key: "", label: "pkgmgr.subtab_all" },
					...keys.map((key) => ({ key, label: `pkgmgr.manager_${key}` })),
				]
			},
			selectedState() {
				if (this.selectedManager) {
					return (
						this.states.find((state) => this.stateManager(state) === this.selectedManager) ||
						null
					)
				}
				// one state needs no provider selector and retains the old
				// detail presentation; several states show the summary table
				return this.states.length === 1 ? this.states[0] : null
			},
			installedFiltered() {
				if (!this.selectedManager) return this.installed
				return this.installed.filter(
					(row) => this.stateManager(row) === this.selectedManager
				)
			},
			upgradableFiltered() {
				if (!this.selectedManager) return this.upgradable
				return this.upgradable.filter(
					(row) => this.stateManager(row) === this.selectedManager
				)
			},
		},

		created() {
			this.checkPermissions()
		},

		beforeUnmount() {
			// invalidate in-flight asset loads as well as the pane poller
			this.loadGen++
			if (this.locateTimer) {
				clearTimeout(this.locateTimer)
				this.locateTimer = null
			}
		},

		methods: {
			stateManager(state) {
				return state?.manager || "unknown"
			},

			async checkPermissions() {
				let perms = cachedPermissions()
				if (!SLOT_PERMS.every((p) => perms.includes(p))) {
					try {
						// Same authoritative fallback as PkgPage: the core
						// localStorage cache can predate extension permissions.
						const account = await api.http.get("myaccount/")
						perms = account?.data?.full_permissions || []
						try {
							localStorage.setItem("permissions", perms.join(","))
						} catch (e) {
							/* cache write is best-effort */
						}
					} catch (e) {
						// keep the cached permissions on a network failure
					}
				}
				this.permsOk = SLOT_PERMS.every((p) => perms.includes(p))
				this.permsChecked = true
				if (this.permsOk) {
					await this.load()
				} else {
					this.loadGen++
					this.loading = false
				}
			},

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
				if (this.paneEl && this.paneEl.isConnected) return
				this.paneEl = null

				if (this.locateTries >= 20) {
					// stop polling; surface once so ops can see why the
					// section renders at the bottom instead of in its tab
					if (!this.fallbackWarned) {
						this.fallbackWarned = true
						console.warn(
							"[pkgmgr] asset detail tab pane not found; rendering inline"
						)
					}
					return
				}

				try {
					const title = this.categoryTitle()
					// our synthetic category always sorts last (id 9000),
					// so scan from the end; if an admin ever creates a real
					// category with the same name, theirs is found first
					// and skipped below
					const links = Array.from(
						document.querySelectorAll(".nav-pills .nav-link")
					).reverse()
					for (const link of links) {
						if ((link.textContent || "").trim() !== title) continue
						const pane = document.getElementById(
							link.getAttribute("aria-controls") || ""
						)
						if (!pane) continue
						// never claim a real category's pane: core renders
						// actual inventory sections (.detail-section) there,
						// our synthetic category only ever contains the
						// "no inventory" fallback alert
						if (pane.querySelector(".detail-section")) continue
						pane.classList.add("pkgmgr-ext-pane")
						this.paneEl = pane
						break
					}
				} catch (e) {
					/* keep inline fallback */
				}

				if (!this.paneEl) {
					// the detail page may still be loading its categories
					this.locateTries++
					clearTimeout(this.locateTimer)
					this.locateTimer = setTimeout(() => this.locateTab(), 500)
				}
			},

			async fetchInstalled(assetId, gen) {
				let res = await this.$api.generic.get("/pkgmgr/installed/", {
					asset: assetId,
					limit: 500,
				})
				if (gen !== this.loadGen) return []
				let rows = res?.results ?? res ?? []
				// machines can report far more than one page (a pacman/apt
				// host easily has 1000+ packages); a truncated list would
				// silently hide pending upgrades from "Upgrade all"
				while (res?.next && rows.length < MAX_INSTALLED_ROWS) {
					res = await this.$api.generic.get(res.next)
					if (gen !== this.loadGen) return []
					rows = rows.concat(res?.results ?? [])
				}
				if (gen !== this.loadGen) return []
				const truncated = rows.length > MAX_INSTALLED_ROWS || !!res?.next
				this.installedTruncated = truncated
				return truncated ? rows.slice(0, MAX_INSTALLED_ROWS) : rows
			},

			async load() {
				// Increment before the guard so navigation to an empty asset
				// also invalidates the previous machine's in-flight requests.
				const gen = ++this.loadGen
				if (!this.assetId || !this.permsOk) {
					this.loading = false
					return
				}
				// latest asset load wins; navigation must not allow an old
				// machine's states/rows to overwrite the new machine
				this.loading = true
				this.errored = false
				this.installedTruncated = false
				try {
					const [states, rows] = await Promise.all([
						this.$api.generic
							.get("/pkgmgr/machines/", { asset: this.assetId })
							.then((res) => normalizeStates(res)),
						this.fetchInstalled(this.assetId, gen),
					])
					if (gen !== this.loadGen) return
					this.states = states
					if (
						this.selectedManager &&
						!states.some((state) => this.stateManager(state) === this.selectedManager)
					) {
						this.selectedManager = ""
					}
					this.installed = rows.filter((r) => !r.is_upgradable)
					this.upgradable = rows.filter((r) => r.is_upgradable)
				} catch (e) {
					if (gen !== this.loadGen) return
					this.errormsg = formatApiError(e)
					this.errored = true
				} finally {
					if (gen === this.loadGen) this.loading = false
				}
			},

			upgradeAll() {
				this.upgradePackageId = ""
				this.upgradeManager =
					this.selectedManager && this.selectedManager !== "unknown"
						? this.selectedManager
						: ""
				// all processes of the selected provider's flagged packages
				// will be closed by the runner; the modal still requires the
				// authoritative server preview before creation
				const procs = []
				for (const row of this.upgradableFiltered) {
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
						? row.process_list
								.split(",")
								.map((p) => p.trim())
								.filter(Boolean)
						: []
				this.jobModalKey++
				this.$nextTick(() => this.$refs.jobModal.open())
			},
		},

		template: `
			<Teleport :to="paneEl" :disabled="!paneEl">
				<div class="pkgmgr-ext-mount" v-if="permsChecked && permsOk">
					<div v-if="loading && !states.length" class="ocs-loader"><Loader /></div>
					<Alert v-else-if="errored" variant="danger" :message="errormsg" />
					<Alert
						v-else-if="!states.length"
						variant="info"
						:message="$t('pkgmgr.no_data_for_machine')"
					/>
					<template v-else>
						<!-- provider selector for machines reporting multiple managers -->
						<ul v-if="managerTabs.length" class="nav nav-pills mb-3">
							<li v-for="tab in managerTabs" :key="tab.key" class="nav-item">
								<a
									class="nav-link"
									:class="{ active: selectedManager === tab.key }"
									href="#"
									@click.prevent="selectedManager = tab.key"
								>
									{{ $t(tab.label) }}
								</a>
							</li>
						</ul>

						<div class="card mb-3">
							<div class="card-header d-flex justify-content-between align-items-center">
								<span>{{ $t('pkgmgr.machine_section_title') }}</span>
								<button
									v-if="upgradableFiltered.length"
									class="btn btn-sm btn-primary"
									@click="upgradeAll"
								>
									{{ $t('pkgmgr.upgrade_all') }}
								</button>
							</div>
							<div class="card-body">
								<!-- one state, or a specific provider selected -->
								<dl v-if="selectedState" class="row mb-3">
									<dt class="col-sm-3">{{ $t('pkgmgr.manager') }}</dt>
									<dd class="col-sm-9">{{ $t('pkgmgr.manager_' + stateManager(selectedState)) }}</dd>
									<dt class="col-sm-3">{{ $t('pkgmgr.pm_available') }}</dt>
									<dd class="col-sm-9">
										{{ selectedState.pm_available ? $t('generic.yes') : $t('generic.no') }}
									</dd>
									<dt class="col-sm-3">{{ $t('pkgmgr.pm_version') }}</dt>
									<dd class="col-sm-9">{{ selectedState.pm_version || '-' }}</dd>
									<dt class="col-sm-3">{{ $t('pkgmgr.last_scan') }}</dt>
									<dd class="col-sm-9">
										{{ selectedState.last_scan ? new Date(selectedState.last_scan).toLocaleString($i18n.locale) : '-' }}
									</dd>
									<dt class="col-sm-3">{{ $t('pkgmgr.pending_upgrades') }}</dt>
									<dd class="col-sm-9">{{ selectedState.pending_upgrade_count }}</dd>
								</dl>

								<!-- several states with "All" selected: per-provider summary -->
								<div v-else>
									<h6>{{ $t('pkgmgr.machine_states_title') }}</h6>
									<table class="table table-striped mb-3">
										<thead>
											<tr>
												<th>{{ $t('pkgmgr.manager') }}</th>
												<th>{{ $t('pkgmgr.state_status') }}</th>
												<th>{{ $t('pkgmgr.pm_version') }}</th>
												<th>{{ $t('pkgmgr.last_scan') }}</th>
												<th>{{ $t('pkgmgr.pending_upgrades') }}</th>
											</tr>
										</thead>
										<tbody>
											<tr v-for="state in states" :key="state.id || stateManager(state)">
												<td>{{ $t('pkgmgr.manager_' + stateManager(state)) }}</td>
												<td>
													<span
														:class="state.pm_available ? 'badge bg-success' : 'badge bg-danger'"
													>{{
														state.pm_available
															? $t('pkgmgr.state_available')
															: $t('pkgmgr.state_unavailable')
													}}</span>
													<div
														v-if="!state.pm_available && state.last_error"
														class="text-muted small"
														:title="state.last_error"
													>
														{{ state.last_error.length > 80 ? state.last_error.slice(0, 80) + '…' : state.last_error }}
													</div>
												</td>
												<td>{{ state.pm_version || '-' }}</td>
												<td>{{ state.last_scan ? new Date(state.last_scan).toLocaleString($i18n.locale) : '-' }}</td>
												<td>{{ state.pending_upgrade_count }}</td>
											</tr>
										</tbody>
									</table>
								</div>

								<h6 v-if="upgradableFiltered.length">{{ $t('pkgmgr.pending_upgrades') }}</h6>
								<table v-if="upgradableFiltered.length" class="table table-striped">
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
										<tr v-for="row in upgradableFiltered" :key="row.id">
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
										<tr v-for="row in installedFiltered" :key="row.id">
											<td>{{ row.package_id }}</td>
											<td>{{ row.name }}</td>
											<td>{{ row.installed_version }}</td>
											<td>{{ row.source }}</td>
											<td>{{ row.scope }}</td>
										</tr>
										<tr v-if="!installedFiltered.length && !upgradableFiltered.length">
											<td colspan="5" class="text-muted">{{ $t('pkgmgr.no_packages') }}</td>
										</tr>
									</tbody>
								</table>
								<div v-if="installedTruncated" class="alert alert-warning alert-dismissible fade show mt-2 mb-0" role="alert">
									{{ $t('pkgmgr.list_truncated', { count: installed.length + upgradable.length }) }}
									<button type="button" class="btn-close" :aria-label="$t('pkgmgr.dismiss')" @click="installedTruncated = false"></button>
								</div>
							</div>
						</div>
					</template>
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
				<!-- explain a mid-session permission revocation instead of
				     rendering a silently blank tab body -->
				<div v-else-if="permsChecked" class="pkgmgr-ext-mount">
					<Alert variant="info" :message="$t('message.dont_have_right_to_see')" />
				</div>
			</Teleport>
		`,
	}
}
