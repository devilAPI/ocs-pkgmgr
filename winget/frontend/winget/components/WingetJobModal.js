export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")

	return {
		name: "WingetJobModal",

		components: { Alert, Loader },

		props: {
			// 'upgrade_all' | 'install' | 'upgrade'
			type: { type: String, required: true },
			packageId: { type: String, default: "" },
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
				if (this.type === "upgrade_all") return this.knownCloseProcesses
				return this.knownCloseProcesses
			},
			title() {
				if (this.type === "upgrade_all") return this.$t("winget.upgrade_all")
				if (this.type === "install") return this.$t("winget.install_package")
				return this.$t("winget.upgrade_package")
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
					if (this.targetType === "machine") {
						const res = await this.$api.generic.get("/asset/inventorybase/", {
							limit: 500,
						})
						this.assets = (res?.results ?? res ?? []).map((a) => ({
							id: a.id,
							label: a.name,
						}))
					} else {
						const res = await this.$api.generic.get("/group/assetgroups/", {
							limit: 500,
						})
						this.groups = (res?.results ?? res ?? []).map((g) => ({
							id: g.id,
							label: g.name,
						}))
					}
				} catch (e) {
					this.errormsg = e.message
					this.errored = true
				} finally {
					this.loading = false
				}
			},

			async submit() {
				this.errored = false
				if (!this.targetIds.length) {
					this.errormsg = this.$t("winget.error_no_targets")
					this.errored = true
					return
				}
				this.loading = true
				try {
					const payload = {
						type: this.type,
						package_id: this.packageId || "",
						target_type: this.targetType,
						target_ids: this.targetIds,
					}
					this.createdJob = await this.$api.generic.post("/winget/jobs/", payload)
					this.visible = false
					this.$router.push({ path: "/winget", query: { tab: "jobs" } })
				} catch (e) {
					this.errormsg = e.response?.data
						? JSON.stringify(e.response.data)
						: e.message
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
							<Alert v-if="errored" variant="danger">{{ errormsg }}</Alert>
							<p v-if="packageId">
								<strong>{{ $t('winget.package') }}:</strong> {{ packageId }}
							</p>

							<!-- confirmation naming the processes that will be closed -->
							<Alert v-if="closeProcessesToConfirm.length" variant="warning">
								{{ $t('winget.close_processes_confirm') }}
								<strong>{{ closeProcessesToConfirm.join(', ') }}</strong>
							</Alert>

							<template v-if="!fixedTarget">
								<div class="mb-3">
									<label class="form-label">{{ $t('winget.target_type') }}</label>
									<select v-model="targetType" class="form-select" @change="loadTargets">
										<option value="machine">{{ $t('winget.target_machine') }}</option>
										<option value="tag">{{ $t('winget.target_tag') }}</option>
										<option value="multi_tag">{{ $t('winget.target_multi_tag') }}</option>
									</select>
								</div>
								<div class="mb-3">
									<label class="form-label">{{ $t('winget.targets') }}</label>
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
									<div class="form-text">{{ $t('winget.targets_hint') }}</div>
								</div>
							</template>

							<p class="text-muted small">{{ $t('winget.job_modal_hint') }}</p>
						</div>
						<div class="modal-footer">
							<Loader v-if="loading" />
							<button class="btn btn-secondary" @click="visible = false">
								{{ $t('generic.cancel') }}
							</button>
							<button class="btn btn-primary" :disabled="loading" @click="submit">
								{{ $t('generic.confirm') }}
							</button>
						</div>
					</div>
				</div>
			</div>
			<div v-if="visible" class="modal-backdrop fade show"></div>
		`,
	}
}
