// Column geometry of the installed table.
//
// The core Datatable builds its headers from the rowheader key list and offers
// no per-column width, so the widths come from CSS keyed on the column
// position - which is why this table renders a fixed column set
// (canshowhide is off) and always shows the manager column: hiding a column
// would shift every width onto its neighbour.
//
// Upgradable and Manager are the two columns that used to eat space they do
// not need (a Yes/No and a short provider badge), while the machine column was
// squeezed although it carries the most text.
const COLUMN_CSS = `
.pkgmgr-installed-dt table thead th:nth-child(5),
.pkgmgr-installed-dt table tbody td:nth-child(5) {
	width: 5.5rem;
	white-space: nowrap;
	text-align: center;
}
.pkgmgr-installed-dt table thead th:nth-child(6),
.pkgmgr-installed-dt table tbody td:nth-child(6) {
	/* 80% of its previous size: the provider badge never needs more */
	font-size: 0.8em;
	white-space: nowrap;
}
.pkgmgr-installed-dt table thead th:nth-child(8),
.pkgmgr-installed-dt table tbody td:nth-child(8) {
	/* the machine column carries every machine of a grouped row */
	width: 26%;
}
.pkgmgr-installed-dt table thead th:nth-child(10),
.pkgmgr-installed-dt table tbody td:nth-child(10) {
	white-space: nowrap;
}
.pkgmgr-installed-dt .pkgmgr-machine-link {
	cursor: pointer;
	text-decoration: underline;
}
`

export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")
	const Datatable = api.getComponent("Datatable")
	const { formatApiError } = await api.importModule("/extensions/pkgmgr/lib/format.js")
	// shared request layer: latest-request gate (abort + generation) and
	// bounded retry for the idempotent GETs of this table
	const { LatestRequestGate, requestWithRetry } = await api.importModule(
		"/extensions/pkgmgr/lib/request.js"
	)

	const JobModalMod = await api.importModule("/extensions/pkgmgr/components/PkgJobModal.js")
	const PkgJobModal = await JobModalMod.createComponent(api)
	// Complete filtered CSV from the backend export endpoint (unpaginated):
	// the table stops loading at MAX_PAGES, so a client-side export of the
	// loaded rows would silently drop everything past the ceiling.
	const { downloadCsv } = await api.importModule(
		"/extensions/pkgmgr/lib/csvExport.js"
	)

	// hard ceiling for the pagination loop below: 40 x 500 = 20000 rows.
	// When the ceiling is hit the table shows a visible truncation warning
	// instead of silently dropping rows.
	const MAX_PAGES = 40

	return {
		name: "PkgInstalledTable",

		components: { Alert, Loader, Datatable, PkgJobModal },

		props: {
			// provider filter: when set, only this manager's packages load
			manager: { type: String, default: "" },
		},

		data() {
			return {
				loading: false,
				// blocking error: the initial load failed and there is
				// nothing to render
				errored: false,
				errormsg: null,
				// dismissible warning: a reload failed but the existing
				// rows are still shown (NOT presented as a failed action)
				listWarning: null,
				// true when the MAX_PAGES ceiling was hit
				truncated: false,
				// rows exactly as the API returned them; the rendered
				// table is a computed view so grouping/search stay local
				rawRows: [],
				upgradableOnly: false,
				// identical packages reported by several machines collapse
				// into one row whose machine column lists every machine;
				// switch off to get one row per machine again
				groupByPackage: true,
				// one free-text box: package id/name, both versions,
				// provider, source and machine name (server side)
				search: "",
				searchTimer: null,
				jobModalKey: 0,
				upgradePackageId: null,
				upgradeManager: "",
				jobType: "upgrade",
				closeProcesses: [],
				fixedTarget: null,
				// machine drilldown: clicking a machine name in the machine
				// column narrows the table to that machine (server side, so
				// the pagination loop respects it)
				assetFilter: null,
				// a complete export is in flight
				exporting: false,
				// rendered into the template so the geometry above applies
				columnCss: COLUMN_CSS,
			}
		},

		computed: {
			// the table: grouping and the display mapping happen here, so
			// toggling the grouping never re-queries the server
			rowdata() {
				return this.compactRows(this.rawRows).map((row) => ({
					...row,
					is_upgradable: row.is_upgradable
						? this.$t("generic.yes")
						: this.$t("generic.no"),
					// raw flag survives the display mapping above
					upgradable: !!row.is_upgradable,
					asset_name: row.asset_name || `#${row.asset}`,
					// the machine column is rendered from these, one link
					// per machine, so a grouped row stays drillable
					machines: row.machines || [],
					assets_label: row.asset_name || `#${row.asset}`,
					actions: "",
				}))
			},
			// distinct machines behind the visible rows
			machineCount() {
				const ids = new Set()
				for (const row of this.rowdata) {
					const list = Array.isArray(row.asset_ids) ? row.asset_ids : []
					for (const id of list) ids.add(id)
				}
				return ids.size
			},
			searchTerm() {
				return (this.search || "").trim()
			},
			searchActive() {
				return this.searchTerm.length > 0
			},
			// on the "All" sub-tab the rows mix providers: show the provider
			// column right before the repository column
			// fixed column set: the width CSS above is positional (see
			// COLUMN_CSS), so the manager column is always rendered and the
			// table does not let the operator hide columns
			rowheader() {
				return [
					"package_id",
					"name",
					"installed_version",
					"available_version",
					"is_upgradable",
					"manager",
					"source",
					"assets_label",
					"scope",
					"actions",
				]
			},
		},

		methods: {
			// The export endpoint takes exactly the filters this table sends to
			// the list endpoint, so the CSV is the complete filtered result set
			// (not the loaded-and-truncated rows, not just one page).
			exportParams() {
				const params = {}
				if (this.upgradableOnly) params.upgradable = "true"
				if (this.manager) params.manager = this.manager
				if (this.searchTerm) params.search = this.searchTerm
				if (this.assetFilter) params.asset = this.assetFilter.id
				return params
			},

			cancelExport() {
				if (this.exportAbort) {
					this.exportAbort.abort()
					this.exportAbort = null
				}
			},

			// complete filtered export from the backend (unpaginated CSV), with
			// its own abort gate: a second click cannot start a second download
			// and unmounting cancels the one in flight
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
						"/pkgmgr/installed/export/",
						this.exportParams(),
						"pkgmgr-installed-export.csv",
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

			// Collapse rows that describe the same package state on several
			// machines into one line, listing every machine in the machine
			// column ("PC-1, PC-2, PC-3").  The identity keeps the versions
			// and the upgradable flag, so a package installed in two different
			// versions stays two rows instead of hiding one of them.
			compactRows(rows) {
				if (!this.groupByPackage) {
					return rows.map((row) => ({
						...row,
						asset_ids: row.asset === null || row.asset === undefined ? [] : [row.asset],
						machines:
							row.asset === null || row.asset === undefined
								? []
								: [{ id: row.asset, name: row.asset_name || `#${row.asset}` }],
						machine_count: 1,
					}))
				}
				const groups = new Map()
				for (const row of rows) {
					const key = [
						row.manager || "",
						row.package_id || "",
						row.installed_version || "",
						row.available_version || "",
						row.is_upgradable ? 1 : 0,
						row.scope || "",
					].join("|")
					let group = groups.get(key)
					if (!group) {
						group = { row, assets: [] }
						groups.set(key, group)
					}
					if (row.asset !== null && row.asset !== undefined) {
						group.assets.push({
							id: row.asset,
							name: row.asset_name || `#${row.asset}`,
						})
					}
				}
				return [...groups.values()].map(({ row, assets }) => {
					const seen = new Set()
					const unique = assets.filter((asset) => {
						if (seen.has(asset.id)) return false
						seen.add(asset.id)
						return true
					})
					unique.sort((a, b) => a.name.localeCompare(b.name))
					return {
						...row,
						asset: unique.length ? unique[0].id : row.asset,
						asset_ids: unique.map((asset) => asset.id),
						// one link per machine, in the same order as the label
						machines: unique,
						asset_name: unique.length
							? unique.map((asset) => asset.name).join(", ")
							: row.asset_name,
						machine_count: unique.length || 1,
					}
				})
			},

			async load() {
				// Latest-wins: two rapid searches used to run two concurrent
				// pagination loops and interleave their rows. The gate aborts
				// the previous run's request (the abort signal reaches axios)
				// and invalidates its token, so a stale loop stops after the
				// page it is on instead of racing the newer one.
				const token = this.gate.begin()
				this.loading = true
				this.errored = false
				this.listWarning = null
				try {
					const query = { limit: 500 }
					if (this.upgradableOnly) query.upgradable = "true"
					if (this.manager) query.manager = this.manager
					// the term is matched server-side across package id/name,
					// both versions, provider, source and machine name
					if (this.searchTerm) query.search = this.searchTerm
					// machine drilldown from the machine column
					if (this.assetFilter) query.asset = this.assetFilter.id
					// the API paginates: follow every page so the table is
					// not silently capped at the first 500 rows (hard
					// ceiling below guards the browser against fleets with
					// several 10k packages)
					let offset = 0
					let rows = []
					let truncated = false
					for (let page = 0; page < MAX_PAGES; page++) {
						const res = await requestWithRetry(
							this.$api.http,
							"/pkgmgr/installed/",
							{ params: { ...query, offset }, signal: token.signal }
						)
						if (!this.gate.isCurrent(token)) return
						const results = res?.data?.results ?? res?.data ?? []
						rows = rows.concat(results)
						if (!res?.data?.next || !results.length) break
						if (page === MAX_PAGES - 1) truncated = true
						offset += results.length
					}
					if (!this.gate.isCurrent(token)) return
					this.truncated = truncated
					this.rawRows = rows
				} catch (e) {
					if (!this.gate.isCurrent(token)) return
					if (this.rawRows.length) {
						// reload failure with existing rows: dismissible
						// warning above the still-rendered table
						this.listWarning = this.$t("pkgmgr.error_refresh_list", {
							error: formatApiError(e),
						})
					} else {
						this.errormsg = formatApiError(e)
						this.errored = true
					}
				} finally {
					if (this.gate.finish(token)) this.loading = false
				}
			},

			// typing should feel instant but must not fire a request per key:
			// 400 ms after the last keystroke, Enter searches immediately
			queueSearch() {
				if (this.searchTimer) clearTimeout(this.searchTimer)
				this.searchTimer = setTimeout(() => {
					this.searchTimer = null
					this.load()
				}, 400)
			},
			clearSearch() {
				this.search = ""
				if (this.searchTimer) {
					clearTimeout(this.searchTimer)
					this.searchTimer = null
				}
				this.load()
			},

			// clicking a machine name narrows the table to that machine;
			// clicking the same machine again removes the drilldown
			filterByAsset(machine) {
				const id = Number(machine && machine.id)
				if (!Number.isFinite(id) || id <= 0) return
				if (this.assetFilter && this.assetFilter.id === id) {
					this.clearAssetFilter()
					return
				}
				this.assetFilter = { id, name: machine.name || `#${id}` }
				this.load()
			},
			clearAssetFilter() {
				this.assetFilter = null
				this.load()
			},

			upgrade(row) {
				this.openActionModal(row, "upgrade")
			},
			reinstall(row) {
				this.openActionModal(row, "reinstall")
			},
			uninstall(row) {
				this.openActionModal(row, "uninstall")
			},
			// Per-row action on one package; the target is ALWAYS the row's
			// own machine(s) - never the mutable assetFilter input, which may
			// have been edited since the rows were loaded. A grouped row
			// targets every machine that reported that package state.
			openActionModal(row, type) {
				this.jobType = type
				this.upgradePackageId = row.package_id
				this.upgradeManager = row.manager || this.manager || ""
				this.closeProcesses = []
				if (row.close_before_install && row.process_list) {
					this.closeProcesses = row.process_list
						.split(",")
						.map((p) => p.trim())
						.filter(Boolean)
				}
				// A grouped row carries every machine that reported this
				// package, so the action targets the whole group. A row without
				// a machine falls back to the manual target picker instead of
				// opening a modal that can only show "invalid target id".
				const targets = Array.isArray(row.asset_ids) && row.asset_ids.length
					? row.asset_ids
					: row.asset === null || row.asset === undefined
						? []
						: [row.asset]
				this.fixedTarget = targets.length ? { type: "machine", ids: targets } : null
				this.jobModalKey++
				this.$nextTick(() => this.$refs.jobModal.open())
			},
		},

		created() {
			// non-reactive: abort/generation protection for overlapping loads
			this.gate = new LatestRequestGate()
		},

		mounted() {
			this.load()
		},

		beforeUnmount() {
			if (this.searchTimer) clearTimeout(this.searchTimer)
			// an export in flight must not download anything after unmount
			this.cancelExport()
			// abort the in-flight page and invalidate its token: a late
			// response must not touch a destroyed component
			this.gate.cancel()
		},

		template: `
			<div>
				<component :is="'style'">{{ columnCss }}</component>
				<div class="row g-2 mb-2 align-items-start">
					<div class="col-md-6">
						<div class="input-group">
							<span class="input-group-text" aria-hidden="true">⌕</span>
							<input
								v-model="search"
								type="search"
								class="form-control"
								:id="'pkgmgr-installed-search'"
								:placeholder="$t('pkgmgr.search_installed_placeholder')"
								:aria-label="$t('pkgmgr.search_installed_placeholder')"
								@input="queueSearch"
								@keyup.enter="load"
							/>
							<button
								v-if="searchActive"
								class="btn btn-outline-secondary"
								type="button"
								:title="$t('pkgmgr.search_clear')"
								@click="clearSearch"
							>
								×
							</button>
						</div>
						<div class="text-muted small mt-1">{{ $t('pkgmgr.search_installed_hint') }}</div>
					</div>
					<div class="col-md-3">
						<div class="form-check">
							<input
								id="group-by-package"
								v-model="groupByPackage"
								type="checkbox"
								class="form-check-input"
							/>
							<label class="form-check-label" for="group-by-package">
								{{ $t('pkgmgr.group_identical') }}
							</label>
						</div>
						<div class="form-check">
							<input
								id="upgradable-only"
								v-model="upgradableOnly"
								type="checkbox"
								class="form-check-input"
								@change="load"
							/>
							<label class="form-check-label" for="upgradable-only">
								{{ $t('pkgmgr.upgradable_only') }}
							</label>
						</div>
					</div>
					<div class="col-md-3 text-end">
						<button class="btn btn-primary" @click="load">
							{{ $t('generic.search') }}
						</button>
						<!-- complete CSV of the filtered result set: the core
							Datatable export is switched off (canexport=false)
							because it could only export the loaded pages -->
						<button
							class="btn btn-outline-secondary ms-1"
							type="button"
							:disabled="exporting"
							:title="$t('pkgmgr.export_csv')"
							@click="exportCsv"
						>
							{{ $t('pkgmgr.export_csv') }}
						</button>
					</div>
				</div>

				<div class="text-muted small mb-2">
					<span v-if="assetFilter" class="badge text-bg-secondary me-1">
						{{ $t('pkgmgr.machine_filter', { machine: assetFilter.name }) }}
						<button
							type="button"
							class="btn-close btn-close-white ms-1"
							:aria-label="$t('pkgmgr.machine_filter_clear')"
							@click="clearAssetFilter"
						></button>
					</span>
					<span v-if="searchActive">
						{{ $t('pkgmgr.search_results_for', { term: searchTerm }) }} ·
					</span>
					{{ $t('pkgmgr.search_results', { rows: rowdata.length, machines: machineCount }) }}
				</div>

				<!-- blocking error only when there is nothing to show -->
				<Alert v-if="errored && !rowdata.length" variant="danger" :message="errormsg" />
				<!-- reload failure with existing rows: dismissible, table stays -->
				<div v-if="listWarning" class="alert alert-warning alert-dismissible fade show" role="alert">
					{{ listWarning }}
					<button type="button" class="btn-close" :aria-label="$t('pkgmgr.dismiss')" @click="listWarning = null"></button>
				</div>
				<!-- visible truncation protection: never silently cap rows -->
				<div v-if="truncated" class="alert alert-warning alert-dismissible fade show" role="alert">
					{{ $t('pkgmgr.list_truncated', { count: rowdata.length }) }}
					<button type="button" class="btn-close" :aria-label="$t('pkgmgr.dismiss')" @click="truncated = false"></button>
				</div>

				<Loader v-if="loading && !rowdata.length" />
				<div
					v-else-if="!loading && !rowdata.length && !errored"
					class="alert alert-info"
					role="status"
				>
					{{ searchActive ? $t('pkgmgr.search_no_match', { term: searchTerm }) : $t('pkgmgr.no_packages') }}
				</div>
				<Datatable
					v-if="!loading || rowdata.length"
					class="pkgmgr-installed-dt"
					:rowdata="rowdata"
					:rowheader="rowheader"
					:canshowhide="false"
					translationkey="pkgmgr."
					:canrefresh="true"
					:cansearch="false"
					:hascustomactions="true"
					:canexport="false"
					:candelete="false"
					title="pkgmgr/installed"
					@reload-datatable="load"
				>
					<template v-slot:cell(assets_label)="slotProps">
						<template v-if="slotProps.row.item.machines && slotProps.row.item.machines.length">
							<template
								v-for="(machine, index) in slotProps.row.item.machines"
								:key="machine.id"
							>
								<span v-if="index" class="text-muted">, </span>
								<a
									href="#"
									class="pkgmgr-machine-link"
									:title="$t('pkgmgr.machine_filter_hint', { machine: machine.name })"
									@click.prevent="filterByAsset(machine)"
								>{{ machine.name }}</a>
							</template>
						</template>
						<span v-else>{{ slotProps.row.item.asset_name || '-' }}</span>
					</template>
					<template v-slot:cell(scope)="slotProps">
					{{ slotProps.row.item.scope }}
					<span
						v-if="slotProps.row.item.user_scope_only"
						class="badge text-bg-warning ms-1"
						:title="$t('pkgmgr.user_scope_only_hint')"
					>
						{{ $t('pkgmgr.user_scope_only') }}
					</span>
				</template>
				<template v-slot:cell(firstActions)="slotProps">
						<button
							v-if="slotProps.row.item.upgradable"
							class="btn btn-sm btn-primary"
							@click="upgrade(slotProps.row.item)"
						>
							{{ $t('pkgmgr.upgrade') }}
						</button>
						<button
							class="btn btn-sm btn-outline-secondary ms-1"
							:title="$t('pkgmgr.reinstall_hint')"
							@click="reinstall(slotProps.row.item)"
						>
							{{ $t('pkgmgr.reinstall') }}
						</button>
						<button
							class="btn btn-sm btn-outline-danger ms-1"
							:title="$t('pkgmgr.uninstall_hint')"
							@click="uninstall(slotProps.row.item)"
						>
							{{ $t('pkgmgr.uninstall') }}
						</button>
					</template>
				</Datatable>

				<PkgJobModal
					ref="jobModal"
					:key="jobModalKey"
					:type="jobType"
					:package-id="upgradePackageId || ''"
					:manager="upgradeManager"
					:fixed-target="fixedTarget"
					:known-close-processes="closeProcesses"
				/>
			</div>
		`,
	}
}
