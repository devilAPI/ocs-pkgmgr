export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")
	const { formatApiError } = await api.importModule("/extensions/pkgmgr/lib/format.js")

	return {
		name: "PkgJobModal",

		components: { Alert, Loader },

		props: {
			// 'upgrade_all' | 'install' | 'upgrade'
			type: { type: String, required: true },
			packageId: { type: String, default: "" },
			// provider the package belongs to (guides the runner's manager
			// resolution); empty = auto-detect on the machine
			manager: { type: String, default: "" },
			// when set, target selection is skipped (e.g. drill-down button)
			fixedTarget: { type: Object, default: null },
			// processes the caller already knows will be closed
			knownCloseProcesses: { type: Array, default: () => [] },
		},

		data() {
			return {
				visible: false,
				loading: false,
				errored: false,
				errormsg: null,
				createdJob: null,
				targetType: "machine",
				targetIds: [],
				assets: [],
				groups: [],
			}
		},

		computed: {
			closeProcessesToConfirm() {
				return this.knownCloseProcesses
			},
			title() {
				if (this.type === "upgrade_all") return this.$t("pkgmgr.upgrade_all")
				if (this.type === "install") return this.$t("pkgmgr.install_package")
				if (this.type === "uninstall") return this.$t("pkgmgr.uninstall_package")
				if (this.type === "reinstall") return this.$t("pkgmgr.reinstall_package")
				return this.$t("pkgmgr.upgrade_package")
			},
		},

		methods: {
			open() {
				this.visible = true
				this.errored = false
				this.createdJob = null
				if (this.fixedTarget) {
					this.targetType = this.fixedTarget.type
					this.targetIds = [...this.fixedTarget.ids]
				} else {
					this.targetType = "machine"
					this.targetIds = []
					this.loadTargets()
				}
			},

			async loadTargets() {
				this.loading = true
				try {
					const route =
						this.targetType === "machine" ? "/asset/bases/" : "/asset/groups/"
					// follow the API's pagination (res.next) so machines
					// beyond the first 500 stay targetable; the cap keeps
					// huge fleets from hammering the browser
					let offset = 0
					let rows = []
					for (;;) {
						const res = await this.$api.generic.get(route, {
							limit: 500,
							offset,
						})
						const results = res?.results ?? res ?? []
						rows = rows.concat(results)
						if (!res?.next || !results.length || rows.length >= 2000) break
						offset += results.length
					}
					const mapped = rows.slice(0, 2000).map((t) => ({
						id: t.id,
						label: t.name,
					}))
					if (this.targetType === "machine") {
						this.assets = mapped
					} else {
						this.groups = mapped
					}
				} catch (e) {
					this.errormsg = formatApiError(e)
					this.errored = true
				} finally {
					this.loading = false
				}
			},

			async submit() {
				this.errored = false
				if (!this.targetIds.length) {
					this.errormsg = this.$t("pkgmgr.error_no_targets")
					this.errored = true
					return
				}
				this.loading = true
				try {
					const payload = {
						type: this.type,
						package_id: this.packageId || "",
						manager: this.manager || "",
						target_type: this.targetType,
						target_ids: this.targetIds,
					}
					this.createdJob = await this.$api.generic.post("/pkgmgr/jobs/", payload)
					this.visible = false
					this.$router.push({ path: "/pkgmgr", query: { tab: "jobs" } })
				} catch (e) {
					this.errormsg = formatApiError(e)
					this.errored = true
				} finally {
					this.loading = false
				}
			},
		},

		template: `
			<div v-if="visible" class="modal d-block" tabindex="-1" role="dialog">
				<div class="modal-dialog modal-lg" role="document">
					<div class="modal-content">
						<div class="modal-header">
							<h5 class="modal-title">{{ title }}</h5>
							<button type="button" class="btn-close" @click="visible = false"></button>
						</div>
						<div class="modal-body">
							<Alert v-if="errored" variant="warning" :message="errormsg" />
							<p v-if="packageId">
								<strong>{{ $t('pkgmgr.package') }}:</strong> {{ packageId }}
							</p>

							<!-- confirmation naming the processes that will be closed -->
							<Alert
								v-if="closeProcessesToConfirm.length"
								variant="warning"
								:message="$t('pkgmgr.close_processes_confirm') + ' ' + closeProcessesToConfirm.join(', ')"
							/>

							<template v-if="!fixedTarget">
								<div class="mb-3">
									<label class="form-label">{{ $t('pkgmgr.target_type') }}</label>
									<select v-model="targetType" class="form-select" @change="loadTargets">
										<option value="machine">{{ $t('pkgmgr.target_machine') }}</option>
										<option value="tag">{{ $t('pkgmgr.target_tag') }}</option>
										<option value="multi_tag">{{ $t('pkgmgr.target_multi_tag') }}</option>
									</select>
								</div>
								<div class="mb-3">
									<label class="form-label">{{ $t('pkgmgr.targets') }}</label>
									<select
										v-model="targetIds"
										class="form-select"
										multiple
										size="8"
									>
										<option
											v-for="t in (targetType === 'machine' ? assets : groups)"
											:key="t.id"
											:value="t.id"
										>
											{{ t.label }}
										</option>
									</select>
									<div class="form-text">{{ $t('pkgmgr.targets_hint') }}</div>
								</div>
							</template>

							<p class="text-muted small">{{ $t('pkgmgr.job_modal_hint') }}</p>
						</div>
						<div class="modal-footer">
							<Loader v-if="loading" />
							<button class="btn btn-secondary" @click="visible = false">
								{{ $t('pkgmgr.cancel') }}
							</button>
							<button class="btn btn-primary" :disabled="loading" @click="submit">
								{{ $t('pkgmgr.confirm') }}
							</button>
						</div>
					</div>
				</div>
			</div>
			<div v-if="visible" class="modal-backdrop fade show"></div>
		`,
	}
}
