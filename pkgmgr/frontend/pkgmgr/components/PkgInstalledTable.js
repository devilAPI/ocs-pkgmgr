export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")
	const Datatable = api.getComponent("Datatable")

	const JobModalMod = await api.importModule("/extensions/pkgmgr/components/PkgJobModal.js")
	const PkgJobModal = await JobModalMod.createComponent(api)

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
				errored: false,
				errormsg: null,
				rowdata: [],
				rowheader: [
					"package_id",
					"name",
					"installed_version",
					"available_version",
					"is_upgradable",
					"source",
					"asset_name",
					"scope",
					"actions",
				],
				upgradableOnly: false,
				assetFilter: "",
				jobModalKey: 0,
				upgradePackageId: null,
				upgradeManager: "",
				closeProcesses: [],
				fixedTarget: null,
			}
		},

		methods: {
			async load() {
				this.loading = true
				this.errored = false
				try {
					const query = { limit: 500 }
					if (this.upgradableOnly) query.upgradable = "true"
					if (this.assetFilter) query.asset = this.assetFilter
					if (this.manager) query.manager = this.manager
					const res = await this.$api.generic.get("/pkgmgr/installed/", query)
					const results = res?.results ?? res ?? []
					this.rowdata = results.map((row) => ({
						...row,
						is_upgradable: row.is_upgradable
							? this.$t("generic.yes")
							: this.$t("generic.no"),
						asset_name: row.asset_name || `#${row.asset}`,
						actions: "",
					}))
				} catch (e) {
					this.errormsg = e.message
					this.errored = true
				} finally {
					this.loading = false
				}
			},

			async upgrade(row) {
				// per-row upgrade of one upgradable package on one machine
				this.upgradePackageId = row.package_id
				this.upgradeManager = row.manager || this.manager || ""
				this.closeProcesses = []
				if (row.close_before_install && row.process_list) {
					this.closeProcesses = row.process_list.split(",").map((p) => p.trim())
				}
				this.fixedTarget = this.assetFilter
					? { type: "machine", ids: [parseInt(this.assetFilter, 10)] }
					: null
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

				<Alert v-if="errored" variant="danger" :message="errormsg" />
				<Loader v-else-if="loading" />
				<Datatable
					v-else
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
				<template v-slot:cell(actions)="slotProps">
						<button
							v-if="slotProps.row.item.available_version"
							class="btn btn-sm btn-primary"
							@click="upgrade(slotProps.row.item)"
						>
							{{ $t('pkgmgr.upgrade') }}
						</button>
					</template>
				</Datatable>

				<PkgJobModal
					ref="jobModal"
					:key="jobModalKey"
					:type="'upgrade'"
					:package-id="upgradePackageId || ''"
					:manager="upgradeManager"
					:fixed-target="fixedTarget"
					:known-close-processes="closeProcesses"
				/>
			</div>
		`,
	}
}
