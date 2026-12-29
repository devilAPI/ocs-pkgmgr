export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")
	const { formatApiError, isTargetLimitError, normalizePositiveIds } =
		await api.importModule("/extensions/pkgmgr/lib/format.js")
	const ScopePickerMod = await api.importModule(
		"/extensions/pkgmgr/components/PkgScopePicker.js"
	)
	const PkgScopePicker = await ScopePickerMod.createComponent(api)

	// Repository registration is supported only by these providers. Do not
	// offer snap/pkg/brew (or every detected manager) in the add form.
	const REPO_MANAGERS = ["apt", "pacman", "dnf", "flatpak", "winget"]
	// Repository rollouts create manual jobs and share the backend's
	// synchronous 500-asset ceiling; larger fleets use scheduled automation.
	const MAX_TARGETS = 500
	const MAX_REPOS = 2000

	return {
		name: "PkgRepositories",

		components: { Alert, Loader, PkgScopePicker },

		props: {
			// provided by PkgPage from GET /pkgmgr/providers/; the fixed
			// fallback below keeps the form usable if that request fails
			repositoryManagers: { type: Array, default: null },
			// kept for compatibility with older callers; detected fleet
			// managers must not widen the repository form's choices
			managers: { type: Array, default: null },
		},

		data() {
			return {
				maxTargets: MAX_TARGETS,
				loading: false,
				loadGen: 0,
				errored: false,
				errormsg: null,
				// reload failure after a successful mutation: warning only
				listWarning: null,
				// save/delete mutation failure: dismissible, content stays
				actionError: null,
				saved: false,
				repos: [],
				reposTruncated: false,
				saving: false,
				deletingId: null,
				rolloutBusy: false,
				rolloutMsg: null,
				rolloutOk: false,
				// repository search-index actions (Search & deploy)
				indexBusyId: null,
				indexMsg: null,
				indexOk: false,
				// rollout modal state
				rolloutRepo: null,
				rolloutAll: false,
				rolloutOverride: false,
				targetType: "machine",
				targetIds: [],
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
			}
		},

		computed: {
			managerList() {
				// null/undefined means the lightweight endpoint was not
				// available; an explicit [] must remain empty (all capable
				// providers may be disabled).
				if (!Array.isArray(this.repositoryManagers)) return REPO_MANAGERS
				return this.repositoryManagers.filter((m) => REPO_MANAGERS.includes(m))
			},
			// one asset group or one tag is a single-select target; machine and
			// the multi types accept any number (up to the manual ceiling).
			isSingleRolloutType() {
				return ["asset_group", "tag"].includes(this.targetType)
			},
			isTagRolloutType() {
				return ["tag", "multi_tag"].includes(this.targetType)
			},
			// The picker emits ids (numbers) for machines/groups and tag values
			// (strings) for tags, so normalization depends on the type: running
			// a tag value through the positive-integer parser would drop it.
			rolloutEffectiveTargetIds() {
				const values = Array.isArray(this.targetIds) ? this.targetIds : []
				if (this.isTagRolloutType) {
					const tags = []
					for (const value of values) {
						if (typeof value === "string" && value.trim()) {
							const clean = value.trim()
							if (!tags.includes(clean)) tags.push(clean)
						}
					}
					return tags
				}
				return normalizePositiveIds(values).ids
			},
			rolloutTargetLimitExceeded() {
				return !this.rolloutAll && this.rolloutEffectiveTargetIds.length > MAX_TARGETS
			},
			indexBusy() {
				return this.indexBusyId !== null
			},
		},

		watch: {
			// Clear IDs for programmatic type changes too. The select's
			// change handler owns lazy loading and truncation state.
			targetType(newType, oldType) {
				// ids (machines, asset groups) and tag values are different
				// namespaces; a stale selection must never survive the switch
				if (newType === oldType) return
				this.targetIds = []
			},
			// Keep the add-form value valid when the providers response
			// arrives or changes (including an explicitly empty list).
			managerList: {
				immediate: true,
				handler(list) {
					if (!list.includes(this.form.manager)) {
						this.form.manager = list[0] || ""
					}
				},
			},
		},

		methods: {
			// options.soft is used after a successful mutation: a reload
			// failure then produces a warning, never a "save/rollout failed"
			// error. The generation guard makes the newest load win.
			async load(options = {}) {
				const soft = options?.soft === true
				const gen = ++this.loadGen
				this.loading = true
				this.errored = false
				this.listWarning = null
				try {
					let offset = 0
					let rows = []
					let truncated = false
					for (;;) {
						const res = await this.$api.generic.get("/pkgmgr/repositories/", {
							limit: 500,
							offset,
						})
						if (gen !== this.loadGen) return
						const results = res?.results ?? res ?? []
						rows = rows.concat(results)
						if (!res?.next || !results.length) break
						if (rows.length >= MAX_REPOS) {
							truncated = true
							break
						}
						offset += results.length
					}
					if (gen !== this.loadGen) return
					this.repos = truncated ? rows.slice(0, MAX_REPOS) : rows
					this.reposTruncated = truncated
				} catch (e) {
					if (gen !== this.loadGen) return
					if (soft || this.repos.length) {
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

			async saveRepo() {
				// in-flight guard: a double-click used to create the repo twice
				if (this.saving) return
				this.errored = false
				this.errormsg = null
				this.actionError = null
				this.listWarning = null
				this.saved = false
				if (!this.managerList.includes(this.form.manager)) {
					if (this.managerList.length) {
						// Props can arrive after the form was created; never
						// submit a manager that is not in the offered list.
						this.form.manager = this.managerList[0]
					} else {
						this.actionError = this.$t("pkgmgr.repo_no_managers")
						return
					}
				}
				this.saving = true
				try {
					await this.$api.generic.post("/pkgmgr/repositories/", this.form)
				} catch (e) {
					this.actionError = formatApiError(e)
					this.saving = false
					return
				}
				this.saving = false
				this.saved = true
				this.form = {
					name: "",
					manager: this.managerList[0] || "",
					url: "",
					key_url: "",
					suite: "",
					components: "",
					extra_args: "",
					enabled: true,
					notes: "",
				}
				// separate reload: its failure must not turn a successful
				// save into an error
				await this.load({ soft: true })
			},

			async removeRepo(repo) {
				// in-flight guard: a second click while the DELETE is
				// running used to 404 (repo already gone server-side)
				if (this.deletingId !== null) return
				this.actionError = null
				this.listWarning = null
				if (!window.confirm(this.$t("pkgmgr.repo_delete_confirm", { name: repo.name }))) return
				this.deletingId = repo.id
				try {
					await this.$api.generic.delete(`/pkgmgr/repositories/${repo.id}/`)
				} catch (e) {
					this.actionError = formatApiError(e)
					this.deletingId = null
					return
				}
				this.deletingId = null
				await this.load({ soft: true })
			},

			// ---- rollout (register on clients) -----------------------
			formatError(e) {
				const message = formatApiError(e)
				if (isTargetLimitError(e)) {
					return `${message} ${this.$t("pkgmgr.targets_limit_scheduled", {
						limit: MAX_TARGETS,
					})}`
				}
				return message
			},

			// Load only the currently selected target type, and only when
			// the rollout modal needs it. The pagination cap is always
			// accompanied by a visible warning; free-text IDs still count
			// toward the same 500-target request ceiling.

			async openRollout(repo) {
				this.rolloutRepo = repo
				this.rolloutAll = false
				this.rolloutOverride = false
				this.targetType = "machine"
				this.targetIds = []
				this.rolloutMsg = null
				this.rolloutOk = false
			},

			// Never carry selected IDs across target types: machine IDs and
			// tag IDs belong to different namespaces.
			onRolloutTargetTypeChange() {
				this.targetIds = []
			},

			// the global "re-register on all clients" button
			openReregisterAll() {
				this.rolloutRepo = null
				this.rolloutAll = true
				this.rolloutOverride = false
				this.rolloutMsg = null
				this.targetIds = []
			},

			async doRollout() {
				// explicit in-flight guard against duplicate rollouts
				if (this.rolloutBusy) return
				this.rolloutMsg = null
				this.rolloutOk = false
				let targetIds = []
				if (!this.rolloutAll) {
					targetIds = this.rolloutEffectiveTargetIds
					if (!targetIds.length) {
						this.rolloutMsg = this.$t("pkgmgr.error_no_targets")
						return
					}
					if (targetIds.length > MAX_TARGETS) {
						this.rolloutMsg = this.$t("pkgmgr.targets_limit_exceeded", {
							limit: MAX_TARGETS,
						})
						return
					}
					if (this.isSingleRolloutType && targetIds.length !== 1) {
						this.rolloutMsg = this.$t("pkgmgr.target_single_exactly_one")
						return
					}
				}
				this.rolloutBusy = true
				let res = null
				try {
					res = await this.$api.generic.post("/pkgmgr/repositories/rollout/", {
						repo_ids: this.rolloutRepo ? [this.rolloutRepo.id] : [],
						target_type: this.rolloutAll ? "all" : this.targetType,
						target_ids: this.rolloutAll ? [] : targetIds,
						override: this.rolloutOverride,
					})
				} catch (e) {
					this.rolloutOk = false
					this.rolloutMsg = this.formatError(e)
					this.rolloutBusy = false
					return
				}
				this.rolloutBusy = false
				this.rolloutOk = true
				this.rolloutMsg =
					this.$t("pkgmgr.repo_rollout_done", {
						packages: (res?.packages || []).length,
						targets: res?.targets ?? 0,
					}) + (res?.skipped?.length ? " (" + res.skipped.join(", ") + ")" : "")
				this.rolloutRepo = null
				this.rolloutAll = false
				// A reload failure is a warning, not a failed rollout.
				await this.load({ soft: true })
			},

			// ---- search index (Search & deploy) -----------------------
			// The backend exposes the state of each repository's searchable
			// index as repository_index; a repository without a readable
			// index must say so here instead of silently missing hits.
			repoIndex(repo) {
				const info = repo ? repo.repository_index : null
				return info && typeof info === "object" ? info : null
			},

			repoIndexState(repo) {
				if (!repo) return "unknown"
				if (!repo.enabled) return "disabled"
				const info = this.repoIndex(repo)
				if (!info) return "unknown"
				if (info.searchable === false) return "unsupported"
				if (!info.indexed) return "pending"
				if (info.stale) return "stale"
				return "searchable"
			},

			repoIndexLabel(repo) {
				return this.$t(`pkgmgr.repo_index_${this.repoIndexState(repo)}`)
			},

			repoIndexClass(repo) {
				const state = this.repoIndexState(repo)
				if (state === "searchable") return "bg-success"
				if (state === "stale") return "bg-warning text-dark"
				if (state === "pending") return "bg-secondary"
				return "bg-light text-dark border"
			},

			repoIndexDetail(repo) {
				const info = this.repoIndex(repo)
				if (!info) return ""
				if (info.reason) return info.reason
				if (info.indexed) {
					return this.$t("pkgmgr.repo_index_entries", {
						count: info.entry_count ?? 0,
					})
				}
				return ""
			},

			async refreshIndex() {
				await this.runIndexRefresh(null)
			},

			async refreshRepoIndex(repo) {
				await this.runIndexRefresh(repo)
			},

			// One repository or all of them: the endpoint isolates failures,
			// so a broken mirror only shows up in its own result row.
			async runIndexRefresh(repo) {
				if (this.indexBusyId !== null) return
				this.indexMsg = null
				this.indexOk = false
				this.actionError = null
				this.indexBusyId = repo ? repo.id : 0
				let res = null
				try {
					res = await this.$api.generic.post("/pkgmgr/repositories/refresh/", {
						repo_ids: repo ? [repo.id] : [],
						force: true,
					})
				} catch (e) {
					this.indexOk = false
					this.indexMsg = this.$t("pkgmgr.repo_index_refresh_failed", {
						error: formatApiError(e),
					})
					this.indexBusyId = null
					return
				}
				this.indexBusyId = null
				const row = repo
					? (res?.results || []).find((entry) => entry.repo_id === repo.id)
					: null
				if (repo && row) {
					this.indexOk = row.ok === true
					this.indexMsg = `${repo.name}: ${row.message || row.status}`
				} else {
					this.indexOk = res?.ok === true
					this.indexMsg = this.$t("pkgmgr.repo_index_refresh_done", {
						refreshed: res?.refreshed ?? 0,
						failed: res?.failed ?? 0,
						skipped: res?.skipped ?? 0,
					})
				}
				await this.load({ soft: true })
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
				<Alert v-if="errored && !repos.length" variant="danger" :message="errormsg" />
				<div v-if="actionError" class="alert alert-danger alert-dismissible fade show" role="alert">
					{{ actionError }}
					<button type="button" class="btn-close" :aria-label="$t('pkgmgr.dismiss')" @click="actionError = null"></button>
				</div>
				<div v-if="listWarning" class="alert alert-warning alert-dismissible fade show" role="alert">
					{{ listWarning }}
					<button type="button" class="btn-close" :aria-label="$t('pkgmgr.dismiss')" @click="listWarning = null"></button>
				</div>
				<Alert v-if="saved" variant="success" :message="$t('pkgmgr.settings_saved')" />
				<Alert v-if="rolloutMsg" :variant="rolloutOk ? 'success' : 'danger'" :message="rolloutMsg" />

				<div class="d-flex justify-content-between align-items-center mb-3">
					<button class="btn btn-outline-primary" @click="openReregisterAll">
						{{ $t('pkgmgr.repo_reregister_all') }}
					</button>
					<button class="btn btn-outline-secondary" :disabled="indexBusy || !repos.length" @click="refreshIndex">
						{{ $t('pkgmgr.repo_index_refresh_all') }}
					</button>
				</div>

				<Alert
					v-if="indexMsg"
					:variant="indexOk ? 'success' : 'warning'"
					:message="indexMsg"
				/>

				<div class="card mb-3">
					<div class="card-header">{{ $t('pkgmgr.repo_list') }}</div>
					<div class="card-body">
						<Loader v-if="loading && !repos.length" />
						<table v-else-if="repos.length" class="table table-striped">
							<thead>
								<tr>
									<th>{{ $t('pkgmgr.repo_name') }}</th>
									<th>{{ $t('pkgmgr.manager') }}</th>
									<th>{{ $t('pkgmgr.repo_url') }}</th>
									<th>{{ $t('pkgmgr.repo_index') }}</th>
									<th>{{ $t('pkgmgr.repo_last_rollout') }}</th>
									<th>{{ $t('pkgmgr.actions') }}</th>
								</tr>
							</thead>
							<tbody>
								<tr v-for="r in repos" :key="r.id">
									<td>{{ r.name }}</td>
									<td>{{ r.manager }}</td>
									<td class="text-break">{{ r.url }}</td>
									<td>
										<span class="badge" :class="repoIndexClass(r)">{{ repoIndexLabel(r) }}</span>
										<div v-if="repoIndexDetail(r)" class="text-muted small">
											{{ repoIndexDetail(r) }}
										</div>
									</td>
									<td>{{ formatDate(r.last_rollout) }}</td>
									<td>
										<button class="btn btn-sm btn-primary" @click="openRollout(r)">
											{{ $t('pkgmgr.repo_rollout') }}
										</button>
										<button
											class="btn btn-sm btn-outline-secondary ms-1"
											:disabled="indexBusy || repoIndexState(r) === 'unsupported' || repoIndexState(r) === 'disabled' || repoIndexState(r) === 'unknown'"
											@click="refreshRepoIndex(r)"
										>
											{{ $t('pkgmgr.repo_index_refresh') }}
										</button>
										<button
											class="btn btn-sm btn-outline-danger ms-1"
											:disabled="deletingId === r.id"
											@click="removeRepo(r)"
										>
											{{ $t('generic.delete') }}
										</button>
									</td>
								</tr>
							</tbody>
						</table>
						<p v-else class="text-muted mb-0">{{ $t('pkgmgr.repo_empty') }}</p>
						<div v-if="reposTruncated" class="alert alert-warning alert-dismissible fade show mt-2 mb-0" role="alert">
							{{ $t('pkgmgr.list_truncated', { count: repos.length }) }}
							<button type="button" class="btn-close" :aria-label="$t('pkgmgr.dismiss')" @click="reposTruncated = false"></button>
						</div>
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
								<select v-model="form.manager" class="form-select" :disabled="!managerList.length">
									<option v-for="m in managerList" :key="m" :value="m">{{ $t('pkgmgr.manager_' + m) }}</option>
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
						<p v-if="!managerList.length" class="text-muted small">
							{{ $t('pkgmgr.repo_no_managers') }}
						</p>
						<button class="btn btn-primary" :disabled="saving || !managerList.length" @click="saveRepo">{{ $t('generic.save') }}</button>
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
									<select v-model="targetType" class="form-select mb-2" @change="onRolloutTargetTypeChange">
										<option value="machine">{{ $t('pkgmgr.target_machine') }}</option>
										<option value="asset_group">{{ $t('pkgmgr.target_asset_group') }}</option>
										<option value="multi_group">{{ $t('pkgmgr.target_multi_group') }}</option>
										<option value="tag">{{ $t('pkgmgr.target_tag') }}</option>
										<option value="multi_tag">{{ $t('pkgmgr.target_multi_tag') }}</option>
									</select>
									<PkgScopePicker
										v-model="targetIds"
										:type="targetType"
										:max-selected="isSingleRolloutType ? 1 : maxTargets"
										:disabled="rolloutBusy"
									/>
									<div v-if="isSingleRolloutType" class="form-text">
										{{ $t('pkgmgr.target_single_exactly_one') }}
									</div>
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
								<button class="btn btn-primary" :disabled="rolloutBusy || (!rolloutAll && !rolloutEffectiveTargetIds.length)" @click="doRollout">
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
