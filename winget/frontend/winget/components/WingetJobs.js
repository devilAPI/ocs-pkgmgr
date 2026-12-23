export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")
	const Datatable = api.getComponent("Datatable")

	return {
		name: "WingetJobs",

		components: { Alert, Loader, Datatable },

		data() {
			return {
				loading: false,
				errored: false,
				errormsg: null,
				rowdata: [],
				rowheader: [
					"id",
					"type",
					"package_id",
					"target_type",
					"targets",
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
					const res = await this.$api.generic.get("/winget/jobs/", { limit: 200 })
					const results = res?.results ?? res ?? []
					this.rowdata = results.map((job) => ({
						...job,
						type: this.$t(`winget.job_type_${job.type}`),
						target_type: this.$t(`winget.target_${job.target_type}`),
						__status_variant: this.statusVariants[job.status] || "secondary",
						__raw_status: job.status,
						status: this.$t(`winget.job_status_${job.status}`),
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
				try {
					await this.$api.generic.post(`/winget/jobs/${row.id}/refresh/`)
					await this.load()
				} catch (e) {
					this.errormsg = e.message
					this.errored = true
				}
			},

			async retryJob(row) {
				try {
					await this.$api.generic.post(`/winget/jobs/${row.id}/retry/`)
					await this.load()
				} catch (e) {
					this.errormsg = e.response?.data?.detail || e.message
					this.errored = true
				}
			},

			async showJobResults(row) {
				try {
					const results = await this.$api.generic.get(`/winget/jobs/${row.id}/results/`)
					this.resultsRows = (results ?? []).map((r) => ({
						...r,
						asset_name: r.asset_name || `#${r.asset}`,
						status: this.$t(`winget.result_status_${r.status}`),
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
					translationkey="winget."
					:badgecells="['status']"
					:canrefresh="true"
					:cansearch="false"
					:hascustomactions="true"
					:canexport="true"
					:candelete="false"
					title="winget/jobs"
					@reload-datatable="load"
				>
					<template v-slot:cell(actions)="slotProps">
						<button
							class="btn btn-sm btn-ghost-dark"
							:title="$t('winget.refresh_status')"
							@click="refreshJob(slotProps.row.item)"
						>
							{{ $t('winget.refresh') }}
						</button>
						<button
							class="btn btn-sm btn-ghost-dark"
							:title="$t('winget.show_results')"
							@click="showJobResults(slotProps.row.item)"
						>
							{{ $t('winget.results') }}
						</button>
						<button
							v-if="['failed', 'partial'].includes(slotProps.row.item.__raw_status)"
							class="btn btn-sm btn-primary"
							@click="retryJob(slotProps.row.item)"
						>
							{{ $t('winget.retry') }}
						</button>
					</template>
				</Datatable>

				<div v-if="showResults" class="card mt-3">
					<div class="card-header d-flex justify-content-between">
						<span>{{ $t('winget.deployment_results') }}</span>
						<button class="btn-close" @click="showResults = false"></button>
					</div>
					<div class="card-body">
						<table class="table table-striped">
							<thead>
								<tr>
									<th>{{ $t('winget.asset') }}</th>
									<th>{{ $t('winget.status') }}</th>
									<th>{{ $t('winget.comment') }}</th>
									<th>{{ $t('winget.date') }}</th>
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
