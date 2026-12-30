export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")
	const { formatApiError } = await api.importModule("/extensions/pkgmgr/lib/format.js")
	// shared request layer: latest-request gate (abort + generation) and
	// bounded retry for the search request
	const { LatestRequestGate, requestWithRetry } = await api.importModule(
		"/extensions/pkgmgr/lib/request.js"
	)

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
				errored: false,
				errormsg: null,
				query: "",
				manager: "winget",
				allManagers: [
					"winget",
					"choco",
					"apt",
					"apk",
					"pacman",
					"flatpak",
					"snap",
					"nix",
					"dnf",
					"pkg",
					"brew",
				],
				indexAvailable: false,
				// set when the provider's search source could not be
				// queried: "backend unreachable" must never look like
				// "no such package"
				upstreamNote: "",
				// the provider's own index was never built (refresh index)
				indexMissing: false,
				// a search has completed at least once: only then is an
				// empty result set worth explaining
				searched: false,
				results: [],
				// per-repository index state from the search response: a
				// repository whose packages cannot be indexed must be
				// visible here instead of silently missing from the results
				repositories: [],
				// set when the current deploy came from a custom repository
				deployRepository: "",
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
			// Repositories of the selected manager whose packages are *not*
			// part of the result set (not searchable, or not indexed yet).
			repoSearchNotices() {
				return (this.repositories || [])
					.filter(
						(repo) =>
							repo &&
							(repo.searchable === false ||
								repo.indexed === false ||
								repo.stale === true)
					)
					.map((repo) => ({
						id: repo.id,
						name: repo.name || "",
						reason: repo.reason || "",
					}))
			},
			managerList() {
				return this.managers && this.managers.length
					? this.managers
					: this.allManagers
			},
		},

		created() {
			// non-reactive: abort/generation protection for overlapping searches
			this.gate = new LatestRequestGate()
		},

		beforeUnmount() {
			this.gate.cancel()
		},

		methods: {
			async search() {
				// latest search wins; a slow previous response must not
				// overwrite a newer query's results. The gate aborts the
				// previous request (the abort signal reaches axios) and
				// invalidates its token.
				const token = this.gate.begin()
				this.loading = true
				this.errored = false
				this.searched = false
				try {
					const res = await requestWithRetry(
						this.$api.http,
						"/pkgmgr/search/",
						{
							params: { q: this.query, manager: this.manager },
							signal: token.signal,
						}
					)
					if (!this.gate.isCurrent(token)) return
					const data = res?.data ?? null
					this.results = data?.results ?? []
					this.indexAvailable = data?.index_available ?? false
					this.repositories = data?.repositories ?? []
					this.upstreamNote = data?.upstream_note || ""
					// per-manager index flag: brew_index_available,
					// apk_index_available, ...
					this.indexMissing =
						data?.[this.manager + "_index_available"] === false
					this.searched = true
				} catch (e) {
					if (!this.gate.isCurrent(token)) return
					this.errormsg = formatApiError(e)
					this.errored = true
				} finally {
					if (this.gate.finish(token)) this.loading = false
				}
			},

			deployFreeText() {
				if (!this.freeTextId.trim()) return
				this.startDeploy(this.freeTextId.trim(), "", "", this.freeTextManager)
			},

			// Where a hit comes from: repository name for index hits, empty
			// for the built-in catalog/upstream sources (no badge).
			sourceLabel(row) {
				if (!row) return ""
				return row.Source || row.RepositoryName || ""
			},

			startDeploy(packageId, name, publisher, manager, repositoryName) {
				this.deployPackageId = packageId
				this.deployName = name
				this.deployPublisher = publisher
				this.deployManager = manager || this.manager || ""
				// A repository hit is only deployable if the target machines
				// already know that repository: the package id is resolved by
				// the client's package manager, not by the console.
				this.deployRepository = repositoryName || ""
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
						<div v-if="repoSearchNotices.length" class="alert alert-warning py-2 mb-2" role="status">
							<div class="small fw-semibold">{{ $t('pkgmgr.search_repo_notice_title') }}</div>
							<ul class="mb-0 small">
								<li v-for="notice in repoSearchNotices" :key="notice.id">
									{{ notice.name }}: {{ notice.reason }}
								</li>
							</ul>
						</div>
						<div
							v-if="upstreamNote"
							class="alert alert-warning py-2 mb-2"
							role="status"
						>
							{{ upstreamNote }}
						</div>
						<div
							v-if="indexMissing"
							class="alert alert-warning py-2 mb-2"
							role="status"
						>
							{{
								$t('pkgmgr.search_index_missing', {
									manager: $t('pkgmgr.manager_' + manager),
								})
							}}
						</div>
						<Loader v-if="loading" />
						<table v-else-if="results.length" class="table table-striped">
							<thead>
								<tr>
									<th>{{ $t('pkgmgr.package') }}</th>
									<th>{{ $t('pkgmgr.name') }}</th>
									<th>{{ $t('pkgmgr.publisher') }}</th>
									<th>{{ $t('pkgmgr.search_source') }}</th>
									<th></th>
								</tr>
							</thead>
							<tbody>
								<tr v-for="(r, i) in results" :key="i">
									<td>{{ r.PackageIdentifier }}</td>
									<td>{{ r.Name }}</td>
									<td>{{ r.Publisher }}</td>
									<td>
										<span
											v-if="sourceLabel(r)"
											class="badge bg-info text-dark"
											:title="$t('pkgmgr.search_repo_deploy_hint', { repo: sourceLabel(r) })"
										>{{ sourceLabel(r) }}</span>
									</td>
									<td>
										<button
											class="btn btn-sm btn-primary"
											@click="startDeploy(r.PackageIdentifier, r.Name, r.Publisher, '', sourceLabel(r))"
										>
											{{ $t('pkgmgr.deploy') }}
										</button>
									</td>
								</tr>
							</tbody>
						</table>
						<div
							v-else-if="searched"
							class="alert alert-secondary py-2 mb-0"
							role="status"
						>
							<div>
								{{
									$t('pkgmgr.search_no_results', {
										term: query,
										manager: $t('pkgmgr.manager_' + manager),
									})
								}}
							</div>
							<div class="small text-muted mt-1">
								{{ $t('pkgmgr.search_no_results_hint') }}
							</div>
						</div>
						<div v-if="deployRepository" class="alert alert-info py-2 mb-0 mt-2" role="status">
							{{ $t('pkgmgr.search_repo_deploy_hint', { repo: deployRepository }) }}
						</div>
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
