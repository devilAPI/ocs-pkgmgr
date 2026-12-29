// Widget for the core asset detail page: per-machine package state, installed
// packages, pending upgrades with per-row upgrade, and "Upgrade all".
//
// The platform has no extension slot for whole tabs on the asset detail page
// (see docs/FINDINGS.md), so the tab is built without touching core:
// lib/detailTab.js injects a synthetic "Package managers" category into the
// categories/ response for the Detail page (axios interceptors, cloned
// response); core then renders a real b-tab for it. This component is still
// mounted through the inventory.asset.detail.afterAccountInfo slot (inside
// category 1) and teleports its UI into that tab's pane. Vue and
// bootstrap-vue retain ownership of all tab DOM and state.
//
// Fail-closed identification (lib/assetTab.js): the initial lookup matches the
// exact injected category name within the asset's vertical tablist and
// requires EXACTLY ONE match. On duplicates or ambiguity nothing is marked, no
// hiding CSS class is added and no data is loaded. Only after unique
// identification are the button/pane marked, the pane hidden via the
// pkgmgr-ext-pane class, and the visible label replaced with the plugin's own
// translation of "category.Package managers". Later lookups use the marker.
//
// The pane is found WITHOUT polling: the interceptor notifies through
// onDetailTabEvent when the injection state changes, and a MutationObserver on
// the detail container covers the remaining DOM updates. Data loading is gated
// on BOTH the unique pane existing AND the interceptor having injected the
// category for the current asset, so nothing is rendered or requested without
// a pane.
export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")
	const { formatApiError } = await api.importModule("/extensions/pkgmgr/lib/format.js")

	const JobModalMod = await api.importModule("/extensions/pkgmgr/components/PkgJobModal.js")
	const PkgJobModal = await JobModalMod.createComponent(api)

	const detailTab = await api.importModule("/extensions/pkgmgr/lib/detailTab.js")
	const {
		detailTabState,
		injectionMatchesAsset,
		onDetailTabEvent,
		PKGMGR_DETAIL_CATEGORY_NAME,
	} = detailTab
	const { findMarkedTab, findUniqueCategoryTab, markCategoryTab, replaceTabLabel } =
		await api.importModule("/extensions/pkgmgr/lib/assetTab.js")

	// Display name of the synthetic tab: the plugin's own translation of the
	// injected category name. This is the mechanism that was already shipped
	// (en/fr/de carry "category.Package managers"); no new top-level key is
	// added by the detail-tab rework.
	const CATEGORY_NAME = PKGMGR_DETAIL_CATEGORY_NAME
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
				// re-identify the pane on every navigation: the Detail page
				// may rebuild its tab tree, and a stale (detached) pane
				// element would make the teleport render into a dead DOM node
				handler() {
					this.onAssetChange()
				},
			},
			// re-apply the localized tab label after a locale switch
			"$i18n.locale"() {
				this.applyLabel()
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
				// target) and of the tab button whose label we own; both
				// stay null until fail-closed identification succeeded.
				paneEl: null,
				buttonEl: null,
				// last label this component applied (locale changes)
				appliedLabel: null,
				// asset id (string) for which data was already requested
				loadedAssetId: null,
				// false until mounted: the immediate assetId watcher fires
				// before mounted() and must not touch the DOM or start
				// requests
				active: false,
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
			// non-reactive: DOM observer and interceptor-event subscription
			this.observer = null
			this.unsubscribeDetail = null
			this.checkPermissions()
		},

		mounted() {
			this.active = true
			// The interceptor notifies when the category injection state
			// changes; this closes the gap where the DOM does not mutate
			// after an injection. No polling anywhere.
			this.unsubscribeDetail = onDetailTabEvent(() => this.locateTab())
			this.startObserving()
			this.locateTab()
		},

		beforeUnmount() {
			// invalidate in-flight asset loads
			this.active = false
			this.loadGen++
			this.unsubscribeDetail?.()
			this.unsubscribeDetail = null
			this.stopObserving()
		},

		methods: {
			stateManager(state) {
				return state?.manager || "unknown"
			},

			onAssetChange() {
				// Re-arm identification for the new asset. Never show the
				// previous machine while the new asset is loading (or when
				// navigation clears assetId).
				this.states = []
				this.installed = []
				this.upgradable = []
				this.selectedManager = ""
				this.paneEl = null
				this.buttonEl = null
				this.loadedAssetId = null
				if (!this.active) return
				this.startObserving()
				this.locateTab()
			},

			startObserving() {
				this.stopObserving()
				if (!this.active) return
				if (typeof MutationObserver === "undefined") return
				if (typeof document === "undefined") return
				const target = document.getElementById("detail") || document.body
				if (!target) return
				this.observer = new MutationObserver(() => this.locateTab())
				this.observer.observe(target, { childList: true, subtree: true })
			},

			stopObserving() {
				this.observer?.disconnect()
				this.observer = null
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
					this.maybeLoad()
				} else {
					this.loadGen++
					this.loading = false
				}
			},

			// The label lives in the extension's own namespace: the suite rule is
			// one top-level locale namespace per extension, so no "category.*"
			// key is added to the core i18n tree. Core renders the synthetic
			// category by its internal name and this relabels the tab.
			categoryTitle() {
				try {
					if (this.$te("pkgmgr.machine_category_title")) {
						return this.$t("pkgmgr.machine_category_title")
					}
				} catch (e) {
					/* fall through */
				}
				return CATEGORY_NAME
			},

			applyLabel() {
				const button = this.buttonEl
				if (!button?.isConnected) return
				const label = this.categoryTitle()
				if (
					replaceTabLabel(button, label, CATEGORY_NAME, this.appliedLabel)
				) {
					this.appliedLabel = label
				}
			},

			// `root` defaults to the document; injectable for tests.
			locateTab(root = typeof document !== "undefined" ? document : null) {
				if (!this.active) return
				if (!root) return
				// Fail-closed gate, checked BEFORE the fast path, marker
				// lookup, marking and Teleport: only ever touch the tab when
				// the interceptor injected the synthetic category for the
				// CURRENT asset. Otherwise a real category with the same name
				// or a stale marked pane from a previous asset could be
				// hidden or claimed during navigation.
				if (!injectionMatchesAsset(detailTabState, this.assetId)) {
					this.paneEl = null
					this.buttonEl = null
					return
				}
				// fast path: already identified and still connected
				if (this.paneEl?.isConnected && this.buttonEl?.isConnected) {
					this.maybeLoad()
					return
				}
				this.paneEl = null
				this.buttonEl = null
				// later lookups use the marker; the initial lookup is the
				// fail-closed unique-name identification
				let found = findMarkedTab(root)
				if (!found) {
					const unique = findUniqueCategoryTab(root, CATEGORY_NAME)
					// fail closed: no marker, no class, no data load
					if (!unique) return
					found = markCategoryTab(unique.button, unique.pane)
				}
				this.buttonEl = found.button
				this.paneEl = found.pane
				this.applyLabel()
				this.maybeLoad()
			},

			// Load only when the unique pane exists for the current asset and
			// the interceptor injected the category for this asset.
			maybeLoad() {
				const assetId = this.assetId
				if (!assetId) return
				if (!this.permsOk) return
				if (!this.paneEl?.isConnected) return
				if (!injectionMatchesAsset(detailTabState, assetId)) return
				if (this.loadedAssetId === String(assetId)) return
				this.load()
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
				// remember the asset we are loading so the pane/observer
				// callbacks cannot stack a second identical load
				this.loadedAssetId = String(this.assetId)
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
				<!-- Nothing is rendered without a pane: the pane is identified
				     fail-closed (lib/assetTab.js) and only then does the data
				     load start, so inline fallback content could only ever be
				     an empty shell. Both mount divs are direct pane children so
				     the single-class pane-hide rule keeps them visible. -->
				<div class="pkgmgr-ext-mount" v-if="paneEl && permsChecked && permsOk">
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
				<div v-else-if="paneEl && permsChecked" class="pkgmgr-ext-mount">
					<Alert variant="info" :message="$t('message.dont_have_right_to_see')" />
				</div>
			</Teleport>
		`,
	}
}
