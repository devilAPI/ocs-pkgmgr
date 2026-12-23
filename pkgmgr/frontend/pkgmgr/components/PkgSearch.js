export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")
	const { formatApiError } = await api.importModule("/extensions/pkgmgr/lib/format.js")

	const JobModalMod = await api.importModule("/extensions/pkgmgr/components/PkgJobModal.js")
	const PkgJobModal = await JobModalMod.createComponent(api)

	return {
		name: "PkgSearch",

		components: { Alert, Loader, PkgJobModal },

		props: {
			// managers detected on the fleet, passed down by PkgPage; the
			// fallback list below applies when the prop is absent/empty
			managers: { type: Array, default: null },
		},

		data() {
			return {
				loading: false,
				searchGen: 0,
				errored: false,
				errormsg: null,
				query: "",
				manager: "winget",
				allManagers: [
					"winget",
					"apt",
					"pacman",
					"flatpak",
					"snap",
					"dnf",
					"pkg",
					"brew",
				],
				indexAvailable: false,
				results: [],
				freeTextId: "",
				freeTextManager: "winget",
				jobModalKey: 0,
				deployPackageId: "",
				deployName: "",
				deployPublisher: "",
				deployManager: "",
			}
		},

		computed: {
			managerList() {
				return this.managers && this.managers.length
					? this.managers
					: this.allManagers
			},
		},

		methods: {
			async search() {
				// latest search wins; a slow previous response must not
				// overwrite a newer query's results
				const gen = ++this.searchGen
				this.loading = true
				this.errored = false
				try {
					const res = await this.$api.generic.get("/pkgmgr/search/", {
						q: this.query,
						manager: this.manager,
					})
					if (gen !== this.searchGen) return
					this.results = res?.results ?? []
					this.indexAvailable = res?.index_available ?? false
				} catch (e) {
					if (gen !== this.searchGen) return
					this.errormsg = formatApiError(e)
					this.errored = true
				} finally {
					if (gen === this.searchGen) this.loading = false
				}
			},

			deployFreeText() {
				if (!this.freeTextId.trim()) return
				this.startDeploy(this.freeTextId.trim(), "", "", this.freeTextManager)
			},

			startDeploy(packageId, name, publisher, manager) {
				this.deployPackageId = packageId
				this.deployName = name
				this.deployPublisher = publisher
				this.deployManager = manager || this.manager || ""
				this.jobModalKey++
				this.$nextTick(() => this.$refs.jobModal.open())
			},
		},

		template: `
			<div>
				<Alert v-if="errored" variant="danger" :message="errormsg" />
				<div class="card mb-3">
					<div class="card-header">{{ $t('pkgmgr.search_index') }}</div>
					<div class="card-body">
						<div class="input-group mb-2">
							<select
								id="search-manager"
								v-model="manager"
								class="form-select"
								style="max-width: 180px"
								:aria-label="$t('pkgmgr.search_manager')"
							>
								<option v-for="m in managerList" :key="m" :value="m">
									{{ $t('pkgmgr.manager_' + m) }}
								</option>
							</select>
							<input
								v-model="query"
								class="form-control"
								:placeholder="$t('pkgmgr.search_placeholder')"
								@keyup.enter="search"
							/>
							<button class="btn btn-primary" @click="search">
								{{ $t('generic.search') }}
							</button>
						</div>
						<p class="text-muted small">{{ $t('pkgmgr.search_index_hint') }}</p>
						<Loader v-if="loading" />
						<table v-else-if="results.length" class="table table-striped">
							<thead>
								<tr>
									<th>{{ $t('pkgmgr.package') }}</th>
									<th>{{ $t('pkgmgr.name') }}</th>
									<th>{{ $t('pkgmgr.publisher') }}</th>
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
											v-if="r.Publisher === 'pkgmgr-repository'"
											class="btn btn-sm btn-outline-primary"
											@click="$router.push({ path: '/pkgmgr', query: { tab: 'repositories' } })"
										>
											{{ $t('pkgmgr.repo_rollout') }}
										</button>
										<button
											v-else
											class="btn btn-sm btn-primary"
											@click="startDeploy(r.PackageIdentifier, r.Name, r.Publisher)"
										>
											{{ $t('pkgmgr.deploy') }}
										</button>
									</td>
								</tr>
							</tbody>
						</table>
					</div>
				</div>

				<div class="card">
					<div class="card-header">{{ $t('pkgmgr.search_freetext') }}</div>
					<div class="card-body">
						<div class="input-group">
							<select
								id="freetext-manager"
								v-model="freeTextManager"
								class="form-select"
								style="max-width: 180px"
								:aria-label="$t('pkgmgr.search_manager')"
							>
								<option v-for="m in managerList" :key="m" :value="m">
									{{ $t('pkgmgr.manager_' + m) }}
								</option>
							</select>
							<input
								v-model="freeTextId"
								class="form-control"
								placeholder="7zip.7zip"
								@keyup.enter="deployFreeText"
							/>
							<button class="btn btn-primary" @click="deployFreeText">
								{{ $t('pkgmgr.deploy') }}
							</button>
						</div>
						<p class="text-muted small">{{ $t('pkgmgr.search_freetext_hint') }}</p>
					</div>
				</div>

				<PkgJobModal
					ref="jobModal"
					:key="jobModalKey"
					:type="'install'"
					:package-id="deployPackageId"
					:manager="deployManager"
				/>
			</div>
		`,
	}
}
