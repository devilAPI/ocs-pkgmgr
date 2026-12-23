export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")

	return {
		name: "PkgRepositories",

		components: { Alert, Loader },

		data() {
			return {
				loading: false,
				errored: false,
				errormsg: null,
				saved: false,
				repos: [],
				rolloutBusy: false,
				rolloutMsg: null,
				rolloutOk: false,
				// rollout modal state
				rolloutRepo: null,
				rolloutAll: false,
				rolloutOverride: false,
				targetType: "machine",
				targetIds: [],
				assets: [],
				groups: [],
				// add form
				form: {
					name: "",
					manager: "apt",
					url: "",
					key_url: "",
					suite: "",
					components: "",
					extra_args: "",
					enabled: true,
					notes: "",
				},
				managers: ["apt", "pacman", "dnf", "flatpak", "winget"],
			}
		},

		methods: {
			async load() {
				this.loading = true
				this.errored = false
				try {
					const res = await this.$api.generic.get("/pkgmgr/repositories/", { limit: 500 })
					this.repos = res?.results ?? res ?? []
				} catch (e) {
					this.errormsg = e.message
					this.errored = true
				} finally {
					this.loading = false
				}
			},

			async saveRepo() {
				this.errored = false
				this.errormsg = null
				try {
					await this.$api.generic.post("/pkgmgr/repositories/", this.form)
					this.saved = true
					this.form = {
						name: "", manager: "apt", url: "", key_url: "",
						suite: "", components: "", extra_args: "",
						enabled: true, notes: "",
					}
					await this.load()
				} catch (e) {
					this.errormsg = e.response?.data
						? JSON.stringify(e.response.data)
						: e.message
					this.errored = true
				}
			},

			async removeRepo(repo) {
				this.errored = false
				if (!window.confirm(this.$t("pkgmgr.repo_delete_confirm", { name: repo.name }))) return
				try {
					await this.$api.generic.delete(`/pkgmgr/repositories/${repo.id}/`)
					await this.load()
				} catch (e) {
					this.errormsg = e.response?.data
						? JSON.stringify(e.response.data)
						: e.message
					this.errored = true
				}
			},

			// ---- rollout (register on clients) -----------------------
			async openRollout(repo) {
				this.rolloutRepo = repo
				this.rolloutAll = false
				this.rolloutOverride = false
				this.targetType = "machine"
				this.targetIds = []
				this.rolloutMsg = null
				if (!this.assets.length) {
					try {
						const res = await this.$api.generic.get("/asset/bases/", { limit: 500 })
						this.assets = res?.results ?? res ?? []
					} catch (e) { /* picker stays empty */ }
				}
				if (!this.groups.length) {
					try {
						const res = await this.$api.generic.get("/asset/groups/", { limit: 500 })
						this.groups = res?.results ?? res ?? []
					} catch (e) { /* picker stays empty */ }
				}
			},

			// the global "re-register on all clients" button
			openReregisterAll() {
				this.rolloutRepo = null
				this.rolloutAll = true
				this.rolloutOverride = false
				this.rolloutMsg = null
			},

			async doRollout() {
				this.rolloutBusy = true
				this.rolloutMsg = null
				try {
					const payload = {
						repo_ids: this.rolloutRepo ? [this.rolloutRepo.id] : [],
						target_type: this.rolloutAll ? "all" : this.targetType,
						target_ids: this.rolloutAll ? [] : this.targetIds,
						override: this.rolloutOverride,
					}
					const res = await this.$api.generic.post(
						"/pkgmgr/repositories/rollout/", payload
					)
					this.rolloutOk = true
					this.rolloutMsg = this.$t("pkgmgr.repo_rollout_done", {
						packages: (res?.packages || []).length,
						targets: res?.targets ?? 0,
					}) + (res?.skipped?.length ? " (" + res.skipped.join(", ") + ")" : "")
					this.rolloutRepo = null
					this.rolloutAll = false
					await this.load()
				} catch (e) {
					this.rolloutOk = false
					this.rolloutMsg = e.response?.data?.detail
						|| (e.response?.data ? JSON.stringify(e.response.data) : e.message)
				} finally {
					this.rolloutBusy = false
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
				<Alert v-if="rolloutMsg" :variant="rolloutOk ? 'success' : 'danger'" :message="rolloutMsg" />

				<div class="d-flex justify-content-between align-items-center mb-3">
					<button class="btn btn-outline-primary" @click="openReregisterAll">
						{{ $t('pkgmgr.repo_reregister_all') }}
					</button>
				</div>

				<div class="card mb-3">
					<div class="card-header">{{ $t('pkgmgr.repo_list') }}</div>
					<div class="card-body">
						<Loader v-if="loading" />
						<table v-else-if="repos.length" class="table table-striped">
							<thead>
								<tr>
									<th>{{ $t('pkgmgr.repo_name') }}</th>
									<th>{{ $t('pkgmgr.manager') }}</th>
									<th>{{ $t('pkgmgr.repo_url') }}</th>
									<th>{{ $t('pkgmgr.repo_last_rollout') }}</th>
									<th>{{ $t('pkgmgr.actions') }}</th>
								</tr>
							</thead>
							<tbody>
								<tr v-for="r in repos" :key="r.id">
									<td>{{ r.name }}</td>
									<td>{{ r.manager }}</td>
									<td class="text-break">{{ r.url }}</td>
									<td>{{ formatDate(r.last_rollout) }}</td>
									<td>
										<button class="btn btn-sm btn-primary" @click="openRollout(r)">
											{{ $t('pkgmgr.repo_rollout') }}
										</button>
										<button class="btn btn-sm btn-outline-danger ms-1" @click="removeRepo(r)">
											{{ $t('generic.delete') }}
										</button>
									</td>
								</tr>
							</tbody>
						</table>
						<p v-else class="text-muted mb-0">{{ $t('pkgmgr.repo_empty') }}</p>
					</div>
				</div>

				<div class="card mb-3">
					<div class="card-header">{{ $t('pkgmgr.repo_add') }}</div>
					<div class="card-body">
						<div class="row g-2 mb-2">
							<div class="col-md-3">
								<input v-model="form.name" class="form-control" :placeholder="$t('pkgmgr.repo_name')" />
							</div>
							<div class="col-md-2">
								<select v-model="form.manager" class="form-select">
									<option v-for="m in managers" :key="m" :value="m">{{ $t('pkgmgr.manager_' + m) }}</option>
								</select>
							</div>
							<div class="col-md-7">
								<input v-model="form.url" class="form-control" placeholder="https://..." />
							</div>
						</div>
						<div class="row g-2 mb-2">
							<div class="col-md-4">
								<input v-model="form.key_url" class="form-control" :placeholder="$t('pkgmgr.repo_key_url')" />
							</div>
							<template v-if="form.manager === 'apt'">
								<div class="col-md-2">
									<input v-model="form.suite" class="form-control" :placeholder="$t('pkgmgr.repo_suite')" />
								</div>
								<div class="col-md-3">
									<input v-model="form.components" class="form-control" :placeholder="$t('pkgmgr.repo_components')" />
								</div>
							</template>
							<div class="col-md-3">
								<input v-model="form.extra_args" class="form-control" :placeholder="$t('pkgmgr.repo_extra_args')" />
							</div>
						</div>
						<button class="btn btn-primary" @click="saveRepo">{{ $t('generic.save') }}</button>
					</div>
				</div>

				<!-- rollout / re-register modal -->
				<div
					v-if="rolloutRepo || rolloutAll"
					class="modal d-block"
					tabindex="-1"
					style="background: rgba(0,0,0,.5)"
				>
					<div class="modal-dialog">
						<div class="modal-content">
							<div class="modal-header">
								<h5 class="modal-title">
									{{ rolloutAll ? $t('pkgmgr.repo_reregister_all') : $t('pkgmgr.repo_rollout') + ': ' + (rolloutRepo ? rolloutRepo.name : '') }}
								</h5>
								<button type="button" class="btn-close" @click="rolloutRepo = null; rolloutAll = false"></button>
							</div>
							<div class="modal-body">
								<template v-if="!rolloutAll">
									<label class="form-label">{{ $t('pkgmgr.target_type') }}</label>
									<select v-model="targetType" class="form-select mb-2">
										<option value="machine">{{ $t('pkgmgr.target_machine') }}</option>
										<option value="tag">{{ $t('pkgmgr.target_tag') }}</option>
										<option value="multi_tag">{{ $t('pkgmgr.target_multi_tag') }}</option>
									</select>
									<select v-if="targetType === 'machine'" v-model="targetIds" multiple class="form-select mb-2">
										<option v-for="a in assets" :key="a.id" :value="a.id">{{ a.name }}</option>
									</select>
									<select v-else v-model="targetIds" multiple class="form-select mb-2">
										<option v-for="g in groups" :key="g.id" :value="g.id">{{ g.name }}</option>
									</select>
								</template>
								<p v-else class="text-muted">{{ $t('pkgmgr.repo_reregister_all_hint') }}</p>
								<div class="form-check mt-3">
									<input id="rolloutOverride" v-model="rolloutOverride" type="checkbox" class="form-check-input" />
									<label class="form-check-label" for="rolloutOverride">
										{{ $t('pkgmgr.repo_override') }}
									</label>
								</div>
								<p class="form-text mb-0">{{ $t('pkgmgr.repo_override_hint') }}</p>
							</div>
							<div class="modal-footer">
								<button class="btn btn-secondary" @click="rolloutRepo = null; rolloutAll = false">
									{{ $t('generic.cancel') }}
								</button>
								<button class="btn btn-primary" :disabled="rolloutBusy || (!rolloutAll && !targetIds.length)" @click="doRollout">
									{{ $t('pkgmgr.repo_rollout') }}
								</button>
							</div>
						</div>
					</div>
				</div>
			</div>
		`,
	}
}
