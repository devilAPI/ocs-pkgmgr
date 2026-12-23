// Widget injected into the core asset detail page: per-machine package state, installed
// packages, pending upgrades with per-row upgrade, and "Upgrade all".
export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")

	const JobModalMod = await api.importModule("/extensions/pkgmgr/components/PkgJobModal.js")
	const PkgJobModal = await JobModalMod.createComponent(api)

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
			}
		},

		methods: {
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
			<div class="card mb-3" v-if="!errored && state">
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
					<Loader v-if="loading" />
					<table v-else class="table table-striped">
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
			<Alert v-else-if="errored" variant="danger" :message="errormsg" />
			<div v-else></div>
		`,
	}
}
