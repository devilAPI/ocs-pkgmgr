export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")
	const Datatable = api.getComponent("Datatable")
	const { formatApiError } = await api.importModule("/extensions/pkgmgr/lib/format.js")
	const JobModalMod = await api.importModule("/extensions/pkgmgr/components/PkgJobModal.js")
	const PkgJobModal = await JobModalMod.createComponent(api)

	// safety cap for the jobs pagination loop; hitting it shows the
	// visible truncation notice below instead of silently dropping jobs
	const MAX_JOBS = 2000
	const MAX_RESULTS = 2000

	return {
		name: "PkgJobs",

		components: { Alert, Loader, Datatable, PkgJobModal },

		data() {
			return {
				loading: false,
				loadGen: 0,
				// blocking error: initial load failed, nothing to render
				errored: false,
				errormsg: null,
				// dismissible warning: a reload after a successful action
				// failed (the action itself succeeded!)
				listWarning: null,
				// dismissible danger: a row action (refresh/retry/results)
				// itself failed; the table stays rendered
				actionError: null,
				rowdata: [],
				// set when the 2000-row cap was hit while paging
				truncated: false,
				// id of the job whose Refresh is in flight or whose retry
				// review is being opened; the modal owns retry mutation busy state
				busyId: null,
				retryTarget: null,
				retryModalKey: 0,
				rowheader: [
					"id",
					"type",
					"package_id",
					"target_type",
					"targets_col",
					"status",
					"created_by_name",
					"created_at",
					"actions",
				],
				// deployment results drill-down
				showResults: false,
				resultsLoading: false,
				resultsGen: 0,
				resultsTruncated: false,
				resultsHeader: [
					"asset_name",
					"status",
					"comment",
					"date_created",
					"status_changed_at",
				],
				resultsRows: [],
				statusVariants: {
					pending: "secondary",
					packaged: "info",
					assigned: "info",
					done: "success",
					partial: "warning",
					failed: "danger",
				},
			}
		},

		methods: {
			async load(options = {}) {
				// generation guard: the newest load wins; a stale pagination
				// loop drops its results after each page. soft is used after
				// a successful mutation so reload errors stay warnings.
				const soft = options?.soft === true
				const gen = ++this.loadGen
				this.loading = true
				this.errored = false
				this.listWarning = null
				try {
					// follow the API's pagination (res.next) instead of
					// silently capping at the first 200 jobs; the cap plus
					// the notice below guard the browser on huge fleets
					let offset = 0
					let rows = []
					let truncated = false
					for (;;) {
						const res = await this.$api.generic.get("/pkgmgr/jobs/", {
							limit: 200,
							offset,
						})
						if (gen !== this.loadGen) return
						const results = res?.results ?? res ?? []
						rows = rows.concat(results)
						if (!res?.next || !results.length) break
						if (rows.length >= MAX_JOBS) {
							truncated = true
							break
						}
						offset += results.length
					}
					if (gen !== this.loadGen) return
					this.truncated = truncated
					if (truncated) rows = rows.slice(0, MAX_JOBS)
					this.rowdata = rows.map((job) => ({
						...job,
						__raw_type: job.type,
						type: this.$t(`pkgmgr.job_type_${job.type}`),
						target_type: this.$t(`pkgmgr.target_${job.target_type}`),
						// the column key is targets_col (see rowheader)
						targets_col: job.targets,
						__status_variant: this.statusVariants[job.status] || "secondary",
						__raw_status: job.status,
						status: this.$t(`pkgmgr.job_status_${job.status}`),
						// raw ISO timestamp: the core Datatable formats
						// date columns itself
						created_at: job.created_at,
						actions: "",
					}))
				} catch (e) {
					if (gen !== this.loadGen) return
					if (soft || this.rowdata.length) {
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

			async refreshJob(row) {
				// per-row busy guard: a double-click used to enqueue the
				// refresh twice
				if (this.busyId !== null) return
				this.busyId = row.id
				this.actionError = null
				try {
					// job statuses only refresh via POST .../refresh/
					await this.$api.generic.post(`/pkgmgr/jobs/${row.id}/refresh/`)
				} catch (e) {
					// the mutation itself failed: dismissible alert above
					// the still-rendered table
					this.actionError = formatApiError(e)
					this.busyId = null
					return
				}
				this.busyId = null
				// reload separately: a reload failure must never be
				// presented as a failed refresh (load() shows a warning)
				await this.load({ soft: true })
			},

			retryJob(row) {
				// Opening the review is guarded against double-clicks. The
				// modal owns preview/confirm busy state; no retry POST happens here.
				if (this.busyId !== null) return
				this.busyId = row.id
				this.actionError = null
				this.retryTarget = {
					id: row.id,
					type: row.__raw_type || row.type,
					packageId: row.package_id || "",
				}
				this.retryModalKey++
				this.$nextTick(() => {
					this.$refs.retryModal?.open()
					this.busyId = null
				})
			},

			async retryConfirmed() {
				// Called only after the modal's reviewed retry mutation succeeds.
				// Reload independently so a list failure is a warning, not a
				// failed retry; mutation errors never reach this handler.
				this.retryTarget = null
				this.busyId = null
				this.actionError = null
				await this.load({ soft: true })
			},

			// A terminal result without an observation was finished before this
			// extension started recording (or the backend is older than 1.8.0) -
			// a plain dash would read as "still pending", which is wrong.
			finishLabel(result) {
				if (result.status_changed_at) {
					return new Date(result.status_changed_at).toLocaleString(this.$i18n.locale)
				}
				if ([0, 3].includes(result.status)) {
					return this.$t("pkgmgr.result_finished_unrecorded")
				}
				return "—"
			},

			async showJobResults(row) {
				// Results are paginated on newer backends and a plain array on
				// older ones. Follow every page, with the same latest-request
				// and visible-truncation protections as the jobs list.
				const gen = ++this.resultsGen
				this.actionError = null
				// never show the previously opened job's rows under the
				// new job's results card (stale-data hazard on failure)
				this.resultsRows = []
				this.resultsLoading = true
				this.resultsTruncated = false
				this.showResults = true
				try {
					let offset = 0
					let rows = []
					let truncated = false
					for (;;) {
						const res = await this.$api.generic.get(`/pkgmgr/jobs/${row.id}/results/`, {
							limit: 500,
							offset,
						})
						if (gen !== this.resultsGen) return
						const results = res?.results ?? res ?? []
						rows = rows.concat(results)
						if (!res?.next || !results.length) break
						if (rows.length >= MAX_RESULTS) {
							truncated = true
							break
						}
						offset += results.length
					}
					if (gen !== this.resultsGen) return
					this.resultsTruncated = truncated
					this.resultsRows = (truncated ? rows.slice(0, MAX_RESULTS) : rows).map((r) => ({
						...r,
						asset_name: r.asset_name || `#${r.asset}`,
						status: this.$t(`pkgmgr.result_status_${r.status}`),
						date_created: new Date(r.date_created).toLocaleString(this.$i18n.locale),
						// core stamps every target with the deploy time; the finish
						// time is what this extension observed
						status_changed_at: this.finishLabel(r),
					}))
				} catch (e) {
					if (gen !== this.resultsGen) return
					this.actionError = formatApiError(e)
				} finally {
					if (gen === this.resultsGen) this.resultsLoading = false
				}
			},
		},

		mounted() {
			this.load()
		},

		template: `
			<div>
				<!-- blocking error only when there is nothing to show -->
				<Alert v-if="errored && !rowdata.length" variant="danger" :message="errormsg" />
				<!-- row-action failure: dismissible, table stays rendered -->
				<div v-if="actionError" class="alert alert-danger alert-dismissible fade show" role="alert">
					{{ actionError }}
					<button type="button" class="btn-close" :aria-label="$t('pkgmgr.dismiss')" @click="actionError = null"></button>
				</div>
				<!-- reload failure after a successful action: warning, not an error -->
				<div v-if="listWarning" class="alert alert-warning alert-dismissible fade show" role="alert">
					{{ listWarning }}
					<button type="button" class="btn-close" :aria-label="$t('pkgmgr.dismiss')" @click="listWarning = null"></button>
				</div>
				<Loader v-if="loading && !rowdata.length" />
				<Datatable
					v-if="!loading || rowdata.length"
					:rowdata="rowdata"
					:rowheader="rowheader"
					translationkey="pkgmgr."
					:badgecells="['status']"
					:canrefresh="true"
					:cansearch="false"
					:hascustomactions="true"
					:canexport="true"
					:candelete="false"
					title="pkgmgr/jobs"
					@reload-datatable="load"
				>
					<template v-slot:cell(firstActions)="slotProps">
						<button
							class="btn btn-sm btn-ghost-dark"
							:title="$t('pkgmgr.refresh_status')"
							:disabled="busyId === slotProps.row.item.id"
							@click="refreshJob(slotProps.row.item)"
						>
							{{ $t('pkgmgr.refresh') }}
						</button>
						<button
							class="btn btn-sm btn-ghost-dark"
							:title="$t('pkgmgr.show_results')"
							@click="showJobResults(slotProps.row.item)"
						>
							{{ $t('pkgmgr.results') }}
						</button>
						<button
							v-if="['failed', 'partial'].includes(slotProps.row.item.__raw_status)"
							class="btn btn-sm btn-primary"
							:disabled="busyId === slotProps.row.item.id"
							@click="retryJob(slotProps.row.item)"
						>
							{{ $t('pkgmgr.retry') }}
						</button>
					</template>
				</Datatable>

				<Alert
					v-if="truncated"
					variant="warning"
					:message="$t('pkgmgr.jobs_truncated')"
					class="mb-0"
				/>

				<div v-if="showResults" class="card mt-3">
					<div class="card-header d-flex justify-content-between">
						<span>{{ $t('pkgmgr.deployment_results') }}</span>
						<button class="btn-close" @click="showResults = false"></button>
					</div>
					<div class="card-body">
						<Loader v-if="resultsLoading" />
						<div v-if="resultsTruncated" class="alert alert-warning alert-dismissible fade show" role="alert">
							{{ $t('pkgmgr.list_truncated', { count: resultsRows.length }) }}
							<button type="button" class="btn-close" :aria-label="$t('pkgmgr.dismiss')" @click="resultsTruncated = false"></button>
						</div>
						<table v-if="!resultsLoading" class="table table-striped">
							<thead>
								<tr>
									<th>{{ $t('pkgmgr.asset_name') }}</th>
									<th>{{ $t('pkgmgr.status') }}</th>
									<th>{{ $t('pkgmgr.comment') }}</th>
									<th>{{ $t('pkgmgr.result_deployed') }}</th>
								<th :title="$t('pkgmgr.result_finished_hint')">
									{{ $t('pkgmgr.result_finished') }}
								</th>
								</tr>
							</thead>
							<tbody>
								<tr v-for="(r, i) in resultsRows" :key="i">
									<td>{{ r.asset_name }}</td>
									<td>{{ r.status }}</td>
									<td>{{ r.comment }}</td>
									<td>{{ r.date_created }}</td>
									<td :title="$t('pkgmgr.result_finished_hint')">
										{{ r.status_changed_at }}
									</td>
								</tr>
							</tbody>
						</table>
					</div>
				</div>

				<PkgJobModal
					v-if="retryTarget"
					:key="retryModalKey"
					ref="retryModal"
					mode="retry"
					:type="retryTarget.type"
					:retry-job-id="retryTarget.id"
					:package-id="retryTarget.packageId"
					@retry-confirmed="retryConfirmed"
				/>
			</div>
		`,
	}
}
