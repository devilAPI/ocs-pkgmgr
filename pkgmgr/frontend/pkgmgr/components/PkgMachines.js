export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")
	const { formatApiError } = await api.importModule("/extensions/pkgmgr/lib/format.js")
	// Complete filtered CSV from the backend export endpoint (unpaginated);
	// the table itself only ever holds the pages it loaded, so a client-side
	// export could only ever export a partial list.
	const { downloadCsv } = await api.importModule(
		"/extensions/pkgmgr/lib/csvExport.js"
	)

	// hard ceiling for the pagination loop: 20 x 500 = 10000 state rows.
	const MAX_PAGES = 20

	return {
		name: "PkgMachines",

		components: { Alert, Loader },

		data() {
			return {
				loading: false,
				loadGen: 0,
				errored: false,
				errormsg: null,
				listWarning: null,
				truncated: false,
				machines: [],
				filter: "",
				// a complete export is in flight
				exporting: false,
				// clickable header sorting: default is "most updates first"
				sortKey: "pending",
				sortDir: "desc",
			}
		},

		computed: {
			// one row per machine: the endpoint reports one state row per
			// (machine, provider), the table shows the sum and the per-provider
			// pending counts
			// Default order: the machine with the most pending upgrades on top,
			// ties broken by name so the list is stable between reloads. The
			// header cells flip key and direction (see setSort).
			rows() {
				const needle = (this.filter || "").trim().toLowerCase()
				const rows = needle
					? this.machines.filter((m) =>
							(m.name || "").toLowerCase().includes(needle)
						)
					: this.machines
				const key = this.sortKey
				const dir = this.sortDir === "asc" ? 1 : -1
				return [...rows].sort((a, b) => {
					// dir = 1 for ascending, -1 for descending; comparing a
					// against b and multiplying by dir keeps every column on
					// the same rule
					let result
					if (key === "name") {
						result = dir * (a.name || "").localeCompare(b.name || "")
					} else if (key === "lastScan") {
						const left = a.lastScanAt ? a.lastScanAt.getTime() : 0
						const right = b.lastScanAt ? b.lastScanAt.getTime() : 0
						// desc = newest first, asc = oldest (never scanned) first
						result = dir * (left - right)
					} else {
						result = dir * (a.pending - b.pending)
					}
					return result || (a.name || "").localeCompare(b.name || "")
				})
			},
			sortableColumns() {
				return ["name", "pending", "lastScan"]
			},
			totalPending() {
				return this.machines.reduce((sum, m) => sum + m.pending, 0)
			},
		},

		created() {
			return this.load()
		},

		beforeUnmount() {
			// an export in flight must not download anything after unmount
			this.cancelExport()
		},

		methods: {
			// The endpoint filters the machine states server-side; the export
			// carries exactly the narrowing the operator applied here.
			exportParams() {
				const params = {}
				const search = (this.filter || "").trim()
				if (search) params.search = search
				const ordering = this.serverOrdering()
				if (ordering) params.ordering = ordering
				return params
			},

			cancelExport() {
				if (this.exportAbort) {
					this.exportAbort.abort()
					this.exportAbort = null
				}
			},

			// complete filtered export from the backend (unpaginated CSV),
			// with its own abort gate: a second click cannot start a second
			// download and unmounting cancels the one in flight
			async exportCsv() {
				if (this.exporting) return
				this.exporting = true
				this.listWarning = null
				this.cancelExport()
				const controller =
					typeof AbortController !== "undefined" ? new AbortController() : null
				this.exportAbort = controller
				try {
					await downloadCsv(
						this.$api.http,
						"/pkgmgr/machines/export/",
						this.exportParams(),
						"pkgmgr-machines-export.csv",
						{ signal: controller ? controller.signal : undefined }
					)
				} catch (e) {
					if (controller && controller.signal.aborted) return
					// a failed export never hides the rows that are still shown
					this.listWarning = this.$t("pkgmgr.error_export", {
						error: formatApiError(e),
					})
				} finally {
					if (this.exportAbort === controller) this.exportAbort = null
					this.exporting = false
				}
			},

			async load() {
				const gen = ++this.loadGen
				this.loading = true
				this.errored = false
				this.listWarning = null
				this.truncated = false
				try {
					const byAsset = new Map()
					// an empty ordering keeps the backend default (by machine)
					const orderingHint = this.serverOrdering()
					let offset = 0
					let pages = 0
					for (;;) {
						// Ask for the worst machines first: the pagination loop
						// has a hard row ceiling, and without an explicit order
						// a large fleet could push the machines with the most
						// pending upgrades behind that ceiling.
						const res = await this.$api.generic.get("/pkgmgr/machines/", {
							limit: 500,
							offset,
							ordering: orderingHint,
						})
						if (gen !== this.loadGen) return
						const results = res?.results ?? res ?? []
						for (const state of results) {
							// rows without a machine are not addressable
							if (state?.asset == null) continue
							const key = state.asset
							if (!byAsset.has(key)) {
								byAsset.set(key, {
									asset: key,
									name: state.asset_name || `#${key}`,
									pending: 0,
									lastScan: "",
									providers: [],
								})
							}
							const row = byAsset.get(key)
							const count = Number(state.pending_upgrade_count) || 0
							if (state.pm_available) {
								row.pending += count
								row.providers.push({ manager: state.manager, count })
								const scan = state.last_scan ? new Date(state.last_scan) : null
								if (scan && (!row.lastScanAt || scan > row.lastScanAt)) {
									row.lastScanAt = scan
									row.lastScan = scan.toLocaleString(this.$i18n.locale)
								}
							}
						}
						pages += 1
						if (!res?.next || !results.length) break
						if (pages >= MAX_PAGES) {
							this.truncated = true
							break
						}
						offset += results.length
					}
					if (gen !== this.loadGen) return
					this.machines = [...byAsset.values()]
				} catch (e) {
					if (gen !== this.loadGen) return
					this.errormsg = formatApiError(e)
					this.errored = true
				} finally {
					if (gen === this.loadGen) this.loading = false
				}
			},

			// The machine name opens the core inventory page of that asset
			// (route /inventory/asset/<id>); the pkgmgr detail tab is mounted
			// there, so a click leads to the machine's own package list.
			openMachine(row) {
				const asset = row?.asset
				if (asset === null || asset === undefined) return
				try {
					this.$router.push({ path: `/inventory/asset/${asset}` })
				} catch (e) {
					// navigation must never break the list
				}
			},

			providerLabel(manager) {
				return this.$t(`pkgmgr.manager_${manager}`)
			},

			// header click: same column toggles the direction, a new column
			// starts with its natural order (worst/biggest/oldest first)
			setSort(key) {
				if (!this.sortableColumns.includes(key)) return
				if (this.sortKey === key) {
					this.sortDir = this.sortDir === "asc" ? "desc" : "asc"
					return
				}
				this.sortKey = key
				this.sortDir = key === "name" ? "asc" : "desc"
			},

			sortIcon(key) {
				if (this.sortKey !== key) return "↕"
				return this.sortDir === "asc" ? "↑" : "↓"
			},

			ariaSort(key) {
				if (this.sortKey !== key) return "none"
				return this.sortDir === "asc" ? "ascending" : "descending"
			},

			// The API orders the pages it returns, so the first page already
			// carries the rows the user asked to see first; the client sorts
			// again for display.
			serverOrdering() {
				const direction = this.sortDir === "asc" ? "" : "-"
				if (this.sortKey === "lastScan") return `${direction}last_scan`
				if (this.sortKey === "name") return ""
				return `${direction}pending_upgrade_count`
			},
		},

		template: `
			<div>
				<Alert v-if="errored" variant="danger" :message="errormsg" />
				<Loader v-else-if="loading && !machines.length" />
				<template v-else>
					<div
						v-if="listWarning"
						class="alert alert-warning alert-dismissible fade show"
						role="alert"
					>
						{{ listWarning }}
						<button type="button" class="btn-close" :aria-label="$t('pkgmgr.dismiss')" @click="listWarning = null"></button>
					</div>
					<div v-if="truncated" class="alert alert-warning" role="alert">
						{{ $t('pkgmgr.list_truncated', { count: machines.length }) }}
					</div>
					<div class="row g-3 mb-3">
						<div class="col-md-4">
							<div class="card h-100">
								<div class="card-body">
									<div class="text-muted small">{{ $t('pkgmgr.machines_total') }}</div>
									<div class="h4 mb-0">{{ machines.length }}</div>
								</div>
							</div>
						</div>
						<div class="col-md-4">
							<div class="card h-100">
								<div class="card-body">
									<div class="text-muted small">{{ $t('pkgmgr.pending_upgrades') }}</div>
									<div class="h4 mb-0">{{ totalPending }}</div>
								</div>
							</div>
						</div>
						<div class="col-md-4">
							<div class="card h-100">
								<div class="card-body">
									<label class="form-label small text-muted" for="pkgmgr-machine-filter">
										{{ $t('pkgmgr.machines_filter') }}
									</label>
									<input
										id="pkgmgr-machine-filter"
										v-model="filter"
										type="search"
										class="form-control"
									/>
								</div>
							</div>
						</div>
					</div>
					<div class="card">
						<div class="card-header d-flex justify-content-between align-items-center">
							<span>{{ $t('pkgmgr.tab_machines') }}</span>
							<span class="d-flex gap-2">
								<button
									class="btn btn-sm btn-outline-secondary"
									type="button"
									:disabled="exporting"
									:title="$t('pkgmgr.export_csv')"
									@click="exportCsv"
								>
									{{ $t('pkgmgr.export_csv') }}
								</button>
								<button class="btn btn-sm btn-outline-secondary" :disabled="loading" @click="load">
									{{ $t('pkgmgr.refresh') }}
								</button>
							</span>
						</div>
						<div class="card-body p-0">
							<div class="table-responsive">
								<table class="table table-sm table-hover mb-0">
									<thead>
										<tr>
											<th scope="col" :aria-sort="ariaSort('name')">
												<button
													type="button"
													class="btn btn-link p-0 text-decoration-none text-reset"
													@click="setSort('name')"
												>
													{{ $t('pkgmgr.asset_name') }}
													<span class="text-muted small">{{ sortIcon('name') }}</span>
												</button>
											</th>
											<th scope="col">{{ $t('pkgmgr.manager') }}</th>
											<th scope="col" class="text-end" :aria-sort="ariaSort('pending')">
												<button
													type="button"
													class="btn btn-link p-0 text-decoration-none text-reset"
													@click="setSort('pending')"
												>
													{{ $t('pkgmgr.pending_upgrades') }}
													<span class="text-muted small">{{ sortIcon('pending') }}</span>
												</button>
											</th>
											<th scope="col" :aria-sort="ariaSort('lastScan')">
												<button
													type="button"
													class="btn btn-link p-0 text-decoration-none text-reset"
													@click="setSort('lastScan')"
												>
													{{ $t('pkgmgr.last_scan') }}
													<span class="text-muted small">{{ sortIcon('lastScan') }}</span>
												</button>
											</th>
										</tr>
									</thead>
									<tbody>
										<tr v-for="row in rows" :key="row.asset">
											<td>
												<button
													type="button"
													class="btn btn-link p-0 text-decoration-none"
													:title="$t('pkgmgr.machines_open')"
													@click="openMachine(row)"
												>
													{{ row.name }}
												</button>
											</td>
											<td>
												<span
													v-for="provider in row.providers"
													:key="provider.manager"
													class="badge me-1"
													:class="provider.count ? 'bg-primary' : 'bg-secondary'"
													:title="$t('pkgmgr.machines_provider_pending', {
														manager: providerLabel(provider.manager),
														count: provider.count,
													})"
												>
													{{ providerLabel(provider.manager) }}
												</span>
												<span v-if="!row.providers.length" class="text-muted small">
													{{ $t('pkgmgr.state_unavailable') }}
												</span>
											</td>
											<td class="text-end">{{ row.pending }}</td>
											<td class="text-muted small">{{ row.lastScan || '-' }}</td>
										</tr>
										<tr v-if="!rows.length">
											<td colspan="4" class="text-muted text-center py-3">
												{{ $t('pkgmgr.machines_empty') }}
											</td>
										</tr>
									</tbody>
								</table>
							</div>
						</div>
					</div>
					<p class="text-muted small mt-2">{{ $t('pkgmgr.machines_hint') }}</p>
				</template>
			</div>
		`,
	}
}
