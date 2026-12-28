export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")
	const Datatable = api.getComponent("Datatable")
	const { formatApiError } = await api.importModule("/extensions/pkgmgr/lib/format.js")

	const JobModalMod = await api.importModule("/extensions/pkgmgr/components/PkgJobModal.js")
	const PkgJobModal = await JobModalMod.createComponent(api)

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
				// request-generation guard: the newest load wins, stale
				// pagination loops drop their results
				loadGen: 0,
				// blocking error: the initial load failed and there is
				// nothing to render
				errored: false,
				errormsg: null,
				// dismissible warning: a reload failed but the existing
				// rows are still shown (NOT presented as a failed action)
				listWarning: null,
				// true when the MAX_PAGES ceiling was hit
				truncated: false,
				rowdata: [],
				upgradableOnly: false,
				assetFilter: "",
				jobModalKey: 0,
				upgradePackageId: null,
				upgradeManager: "",
				jobType: "upgrade",
				closeProcesses: [],
				fixedTarget: null,
			}
		},

		computed: {
			// on the "All" sub-tab the rows mix providers: show the provider
			// column right before the repository column
			rowheader() {
				const cols = [
					"package_id",
					"name",
					"installed_version",
					"available_version",
					"is_upgradable",
				]
				if (!this.manager) cols.push("manager")
				cols.push("source", "asset_name", "scope", "actions")
				return cols
			},
		},

		methods: {
			async load() {
				// generation guard (latest wins): two rapid searches used to
				// run two concurrent pagination loops and interleave their
				// rows; now a stale loop drops its results after each page
				const gen = ++this.loadGen
				this.loading = true
				this.errored = false
				this.listWarning = null
				try {
					const query = { limit: 500 }
					if (this.upgradableOnly) query.upgradable = "true"
					if (this.assetFilter) query.asset = this.assetFilter
					if (this.manager) query.manager = this.manager
					// the API paginates: follow every page so the table is
					// not silently capped at the first 500 rows (hard
					// ceiling below guards the browser against fleets with
					// several 10k packages)
					let offset = 0
					let rows = []
					let truncated = false
					for (let page = 0; page < MAX_PAGES; page++) {
						const res = await this.$api.generic.get("/pkgmgr/installed/", {
							...query,
							offset,
						})
						if (gen !== this.loadGen) return
						const results = res?.results ?? res ?? []
						rows = rows.concat(results)
						if (!res?.next || !results.length) break
						if (page === MAX_PAGES - 1) truncated = true
						offset += results.length
					}
					if (gen !== this.loadGen) return
					this.truncated = truncated
					this.rowdata = rows.map((row) => ({
						...row,
						is_upgradable: row.is_upgradable
							? this.$t("generic.yes")
							: this.$t("generic.no"),
						// raw flag survives the display mapping above
						upgradable: !!row.is_upgradable,
						asset_name: row.asset_name || `#${row.asset}`,
						actions: "",
					}))
				} catch (e) {
					if (gen !== this.loadGen) return
					if (this.rowdata.length) {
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
					if (gen === this.loadGen) this.loading = false
				}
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
			// per-row action on one package; the target is ALWAYS the row's
			// own machine - never the mutable assetFilter input, which may
			// have been edited since the rows were loaded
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
				// Defensive: if the row somehow lacks its asset id, fall
			// back to the manual target picker instead of opening a
			// modal that can only show "invalid target id"
			this.fixedTarget =
				row.asset === null || row.asset === undefined
					? null
					: { type: "machine", ids: [row.asset] }
				this.jobModalKey++
				this.$nextTick(() => this.$refs.jobModal.open())
			},
		},

		mounted() {
			this.load()
		},

		template: `
			<div>
				<div class="row mb-3">
					<div class="col-md-6">
						<input
							v-model="assetFilter"
							class="form-control"
							:placeholder="$t('pkgmgr.filter_asset_id')"
							@keyup.enter="load"
						/>
					</div>
					<div class="col-md-3">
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
					</div>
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
				<Datatable
					v-if="!loading || rowdata.length"
					:rowdata="rowdata"
					:rowheader="rowheader"
					translationkey="pkgmgr."
					:canrefresh="true"
					:cansearch="false"
					:hascustomactions="true"
					:canexport="true"
					:candelete="false"
					title="pkgmgr/installed"
					@reload-datatable="load"
				>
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
