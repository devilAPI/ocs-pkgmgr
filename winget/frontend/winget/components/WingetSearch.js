export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")

	const JobModalMod = await api.importModule("/extensions/winget/components/WingetJobModal.js")
	const WingetJobModal = await JobModalMod.createComponent(api)

	return {
		name: "WingetSearch",

		components: { Alert, Loader, WingetJobModal },

		data() {
			return {
				loading: false,
				errored: false,
				errormsg: null,
				query: "",
				indexAvailable: false,
				results: [],
				freeTextId: "",
				jobModalKey: 0,
				deployPackageId: "",
				deployName: "",
				deployPublisher: "",
			}
		},

		methods: {
			async search() {
				this.loading = true
				this.errored = false
				try {
					const res = await this.$api.generic.get("/winget/search/", { q: this.query })
					this.results = res?.results ?? []
					this.indexAvailable = res?.index_available ?? false
				} catch (e) {
					this.errormsg = e.message
					this.errored = true
				} finally {
					this.loading = false
				}
			},

			deployFreeText() {
				if (!this.freeTextId.trim()) return
				this.startDeploy(this.freeTextId.trim(), "", "")
			},

			startDeploy(packageId, name, publisher) {
				this.deployPackageId = packageId
				this.deployName = name
				this.deployPublisher = publisher
				this.jobModalKey++
				this.$nextTick(() => this.$refs.jobModal.open())
			},
		},

		template: `
			<div>
				<Alert v-if="errored" variant="danger">{{ errormsg }}</Alert>
				<div class="card mb-3">
					<div class="card-header">{{ $t('winget.search_index') }}</div>
					<div class="card-body">
						<div class="input-group mb-2">
							<input
								v-model="query"
								class="form-control"
								:placeholder="$t('winget.search_placeholder')"
								@keyup.enter="search"
							/>
							<button class="btn btn-primary" @click="search">
								{{ $t('generic.search') }}
							</button>
						</div>
						<p class="text-muted small">{{ $t('winget.search_index_hint') }}</p>
						<Loader v-if="loading" />
						<table v-else-if="results.length" class="table table-striped">
							<thead>
								<tr>
									<th>{{ $t('winget.package') }}</th>
									<th>{{ $t('winget.name') }}</th>
									<th>{{ $t('winget.publisher') }}</th>
									<th></th>
								</tr>
							</thead>
							<tbody>
								<tr v-for="(r, i) in results" :key="i">
									<td>{{ r.PackageIdentifier }}</td>
									<td>{{ r.Name }}</td>
									<td>{{ r.Publisher }}</td>
									<td>
										<button
											class="btn btn-sm btn-primary"
											@click="startDeploy(r.PackageIdentifier, r.Name, r.Publisher)"
										>
											{{ $t('winget.deploy') }}
										</button>
									</td>
								</tr>
							</tbody>
						</table>
					</div>
				</div>

				<div class="card">
					<div class="card-header">{{ $t('winget.search_freetext') }}</div>
					<div class="card-body">
						<div class="input-group">
							<input
								v-model="freeTextId"
								class="form-control"
								placeholder="7zip.7zip"
								@keyup.enter="deployFreeText"
							/>
							<button class="btn btn-primary" @click="deployFreeText">
								{{ $t('winget.deploy') }}
							</button>
						</div>
						<p class="text-muted small">{{ $t('winget.search_freetext_hint') }}</p>
					</div>
				</div>

				<WingetJobModal
					ref="jobModal"
					:key="jobModalKey"
					:type="'install'"
					:package-id="deployPackageId"
				/>
			</div>
		`,
	}
}
