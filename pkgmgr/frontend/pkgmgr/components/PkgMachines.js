export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")
	const { formatApiError } = await api.importModule("/extensions/pkgmgr/lib/format.js")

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
			}
		},

		computed: {
			// one row per machine: the endpoint reports one state row per
			// (machine, provider), the table shows the sum and the per-provider
			// pending counts
			// Default order: the machine with the most pending upgrades on top,
			// ties broken by name so the list is stable between reloads.
			rows() {
				const needle = (this.filter || "").trim().toLowerCase()
				const rows = needle
					? this.machines.filter((m) =>
							(m.name || "").toLowerCase().includes(needle)
						)
					: this.machines
				return [...rows].sort(
					(a, b) =>
						(b.pending - a.pending) || (a.name || "").localeCompare(b.name || "")
				)
			},
			totalPending() {
				return this.machines.reduce((sum, m) => sum + m.pending, 0)
			},
		},

		created() {
			return this.load()
		},

		methods: {
			async load() {
				const gen = ++this.loadGen
				this.loading = true
				this.errored = false
				this.listWarning = null
				this.truncated = false
				try {
					const byAsset = new Map()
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
							ordering: "-pending_upgrade_count",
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

			providerLabel(manager) {
				return this.$t(`pkgmgr.manager_${manager}`)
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
							<button class="btn btn-sm btn-outline-secondary" :disabled="loading" @click="load">
								{{ $t('pkgmgr.refresh') }}
							</button>
						</div>
						<div class="card-body p-0">
							<div class="table-responsive">
								<table class="table table-sm table-hover mb-0">
									<thead>
										<tr>
											<th scope="col">{{ $t('pkgmgr.asset') }}</th>
											<th scope="col">{{ $t('pkgmgr.manager') }}</th>
											<th scope="col" class="text-end">{{ $t('pkgmgr.pending_upgrades') }}</th>
											<th scope="col">{{ $t('pkgmgr.last_scan') }}</th>
										</tr>
									</thead>
									<tbody>
										<tr v-for="row in rows" :key="row.asset">
											<td>{{ row.name }}</td>
											<td>
												<span
													v-for="provider in row.providers"
													:key="provider.manager"
													class="badge me-1"
													:class="provider.count ? 'bg-primary' : 'bg-secondary'"
												>
													{{ providerLabel(provider.manager) }} {{ provider.count }}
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
