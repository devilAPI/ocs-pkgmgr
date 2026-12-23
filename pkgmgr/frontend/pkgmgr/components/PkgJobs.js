export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")
	const Datatable = api.getComponent("Datatable")

	return {
		name: "PkgJobs",

		components: { Alert, Loader, Datatable },

		data() {
			return {
				loading: false,
				errored: false,
				errormsg: null,
				rowdata: [],
				// set when the 2000-row cap was hit while paging
				truncated: false,
				// id of the job whose Refresh/Retry is in flight
				busyId: null,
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
				resultsHeader: ["asset_name", "status", "comment", "date_created"],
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
			async load() {
				this.loading = true
				this.errored = false
				try {
					// follow the API's pagination (res.next) instead of
					// silently capping at the first 200 jobs; the cap plus
					// the notice below guard the browser on huge fleets
					let offset = 0
					let rows = []
					for (;;) {
						const res = await this.$api.generic.get("/pkgmgr/jobs/", {
							limit: 200,
							offset,
						})
						const results = res?.results ?? res ?? []
						rows = rows.concat(results)
						if (!res?.next || !results.length) {
							this.truncated = false
							break
						}
						if (rows.length >= 2000) {
							this.truncated = true
							break
						}
						offset += results.length
					}
					if (this.truncated) rows = rows.slice(0, 2000)
					this.rowdata = rows.map((job) => ({
						...job,
						type: this.$t(`pkgmgr.job_type_${job.type}`),
						target_type: this.$t(`pkgmgr.target_${job.target_type}`),
						// the column key is targets_col (see rowheader)
						targets_col: job.targets,
						__status_variant: this.statusVariants[job.status] || "secondary",
						__raw_status: job.status,
						status: this.$t(`pkgmgr.job_status_${job.status}`),
						created_at: new Date(job.created_at).toLocaleString(this.$i18n.locale),
						actions: "",
					}))
				} catch (e) {
					this.errormsg = e.message
					this.errored = true
				} finally {
					this.loading = false
				}
			},

			async refreshJob(row) {
				// per-row busy guard: a double-click used to enqueue the
				// refresh twice
				if (this.busyId !== null) return
				this.busyId = row.id
				try {
					await this.$api.generic.post(`/pkgmgr/jobs/${row.id}/refresh/`)
					await this.load()
				} catch (e) {
					this.errormsg = e.message
					this.errored = true
				} finally {
					this.busyId = null
				}
			},

			async retryJob(row) {
				// per-row busy guard: a double-click used to enqueue two retries
				if (this.busyId !== null) return
				this.busyId = row.id
				try {
					await this.$api.generic.post(`/pkgmgr/jobs/${row.id}/retry/`)
					await this.load()
				} catch (e) {
					this.errormsg = e.response?.data?.detail || e.message
					this.errored = true
				} finally {
					this.busyId = null
				}
			},

			async showJobResults(row) {
				try {
					const results = await this.$api.generic.get(`/pkgmgr/jobs/${row.id}/results/`)
					this.resultsRows = (results ?? []).map((r) => ({
						...r,
						asset_name: r.asset_name || `#${r.asset}`,
						status: this.$t(`pkgmgr.result_status_${r.status}`),
						date_created: new Date(r.date_created).toLocaleString(this.$i18n.locale),
					}))
					this.showResults = true
				} catch (e) {
					this.errormsg = e.message
					this.errored = true
				}
			},
		},

		mounted() {
			this.load()
		},

		template: `
			<div>
				<Alert v-if="errored" variant="danger" :message="errormsg" />
				<Loader v-else-if="loading" />
				<Datatable
					v-else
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
						<table class="table table-striped">
							<thead>
								<tr>
									<th>{{ $t('pkgmgr.asset') }}</th>
									<th>{{ $t('pkgmgr.status') }}</th>
									<th>{{ $t('pkgmgr.comment') }}</th>
									<th>{{ $t('pkgmgr.date') }}</th>
								</tr>
							</thead>
							<tbody>
								<tr v-for="(r, i) in resultsRows" :key="i">
									<td>{{ r.asset_name }}</td>
									<td>{{ r.status }}</td>
									<td>{{ r.comment }}</td>
									<td>{{ r.date_created }}</td>
								</tr>
							</tbody>
						</table>
					</div>
				</div>
			</div>
		`,
	}
}
