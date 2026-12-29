export async function createComponent(api) {
	const PageHeader = api.getComponent("PageHeader")
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")

	const DashboardMod = await api.importModule("/extensions/pkgmgr/components/PkgDashboard.js")
	const PkgDashboard = await DashboardMod.createComponent(api)
	const MachinesMod = await api.importModule("/extensions/pkgmgr/components/PkgMachines.js")
	const PkgMachines = await MachinesMod.createComponent(api)
	const InstalledMod = await api.importModule("/extensions/pkgmgr/components/PkgInstalledTable.js")
	const PkgInstalledTable = await InstalledMod.createComponent(api)
	const SearchMod = await api.importModule("/extensions/pkgmgr/components/PkgSearch.js")
	const PkgSearch = await SearchMod.createComponent(api)
	const JobsMod = await api.importModule("/extensions/pkgmgr/components/PkgJobs.js")
	const PkgJobs = await JobsMod.createComponent(api)
	const ScheduleMod = await api.importModule("/extensions/pkgmgr/components/PkgSchedule.js")
	const PkgSchedule = await ScheduleMod.createComponent(api)
	const SettingsMod = await api.importModule("/extensions/pkgmgr/components/PkgSettingsPanel.js")
	const PkgSettingsPanel = await SettingsMod.createComponent(api)
	const ReposMod = await api.importModule("/extensions/pkgmgr/components/PkgRepositories.js")
	const PkgRepositories = await ReposMod.createComponent(api)

	// each tab is gated by the permission of the endpoint it calls
	// (Django DefaultModelPermissions codenames, app label "pkgmgr")
	const TAB_PERMS = {
		dashboard: "pkgmgr_view_pkgmachinestate",
		machines: "pkgmgr_view_pkgmachinestate",
		installed: "pkgmgr_view_pkginstalled",
		deploy: "pkgmgr_view_pkgpackage",
		jobs: "pkgmgr_view_pkgjob",
		schedule: "pkgmgr_change_pkgsettings",
		repositories: "pkgmgr_view_pkgrepository",
		settings: "pkgmgr_change_pkgsettings",
	}
	const PAGE_PERMS = [...new Set(Object.values(TAB_PERMS))]

	const BASE_TABS = [
		{ key: "dashboard", label: "pkgmgr.tab_dashboard", perm: TAB_PERMS.dashboard },
		{ key: "machines", label: "pkgmgr.tab_machines", perm: TAB_PERMS.machines },
		{ key: "installed", label: "pkgmgr.tab_installed", perm: TAB_PERMS.installed },
		{ key: "deploy", label: "pkgmgr.tab_deploy", perm: TAB_PERMS.deploy },
		{ key: "jobs", label: "pkgmgr.tab_jobs", perm: TAB_PERMS.jobs },
		{ key: "schedule", label: "pkgmgr.tab_schedule", perm: TAB_PERMS.schedule },
		{ key: "repositories", label: "pkgmgr.tab_repositories", perm: TAB_PERMS.repositories },
		{ key: "settings", label: "pkgmgr.tab_settings", perm: TAB_PERMS.settings },
	]

	function cachedPermissions() {
		try {
			return (localStorage.getItem("permissions") || "").split(",").filter(Boolean)
		} catch (e) {
			return []
		}
	}

	return {
		name: "PkgPage",

		components: {
			PageHeader,
			Alert,
			Loader,
			PkgDashboard,
			PkgMachines,
			PkgInstalledTable,
			PkgSearch,
			PkgJobs,
			PkgSchedule,
			PkgSettingsPanel,
			PkgRepositories,
		},

		data() {
			return {
				activeTab: "dashboard",
				installedProvider: "all",
				managers: [],
				// null = providers response unavailable; [] = server explicitly
				// reported no enabled repository-capable providers
				repositoryManagers: null,
				// effective permissions (localStorage cache, refined by
				// checkPermissions against the authoritative myaccount endpoint)
				perms: cachedPermissions(),
				// true until checkPermissions() settles: the tab UI must not
				// render (and fire its requests) for a user who ends up
				// denied
				checking: true,
				errored: false,
				errormsg: null,
			}
		},

		computed: {
			// provider sub-tabs inside the "installed" tab
			installedSubTabs() {
				return [
					{ key: "all", label: "pkgmgr.subtab_all" },
					...this.managers.map((m) => ({
						key: m,
						label: `pkgmgr.manager_${m}`,
					})),
				]
			},
			// only the tabs the user actually has permission for
			tabs() {
				return BASE_TABS.filter((t) => this.perms.includes(t.perm))
			},
			tabKeys() {
				return this.tabs.map((t) => t.key)
			},
		},

		watch: {
			// the page is already mounted when PkgJobModal / PkgSearch push
			// ?tab=jobs / ?tab=repositories, so the deep-link handling in
			// created() never runs again - follow the query here
			"$route.query.tab"(tab) {
				if (tab && this.tabKeys.includes(tab)) {
					this.activeTab = tab
				}
			},
		},

		created() {
			if (this.$route.query.tab && this.tabKeys.includes(this.$route.query.tab)) {
				this.activeTab = this.$route.query.tab
			}
			// Do not fire the providers request until the permission check
			// has settled; denied users should not trigger extension data
			// loads at all.
			return this.checkPermissions()
				.catch(() => {})
				.then(() => {
					this.checking = false
					if (!this.errored) return this.loadManagers()
				})
				.catch(() => {
					this.checking = false
				})
		},

		methods: {
			// lightweight providers endpoint: manager names only, NOT the
			// full dashboard aggregates (the dashboard tab fetches those
			// itself, once, when activated)
			async loadManagers() {
				try {
					const res = await api.http.get("pkgmgr/providers/")
					this.managers = Array.isArray(res?.data?.managers)
						? res.data.managers
						: []
					this.repositoryManagers = Array.isArray(res?.data?.repository_managers)
						? res.data.repository_managers
						: null
					// re-apply the deep-linked tab now that the provider
					// tabs exist (created() ran before they were known)
					const wanted = this.$route.query.tab
					if (wanted) {
						this.activeTab = this.tabKeys.includes(wanted)
							? wanted
							: this.tabKeys[0] || "dashboard"
					}
				} catch (e) {
					// the dashboard tab shows its own error; empty provider tabs
					// are acceptable in that case
				}
			},

			// The permission gate must not rely solely on the localStorage
			// cache: it is only refreshed by the core at login / app boot,
			// so a session opened before the extension's permissions were
			// created would block the page even for an admin. On a cache
			// miss, re-check against the authoritative myaccount endpoint
			// and refresh the cache.
			async checkPermissions() {
				if (!this.perms.some((p) => PAGE_PERMS.includes(p))) {
					try {
						const account = await api.http.get("myaccount/")
						const perms = account?.data?.full_permissions || []
						this.perms = perms
						try {
							localStorage.setItem("permissions", perms.join(","))
						} catch (e) {
							/* cache write is best-effort */
						}
					} catch (e) {
						// fall through to the permission error
					}
				}
				if (!this.perms.some((p) => PAGE_PERMS.includes(p))) {
					this.errormsg = this.$t("message.dont_have_right_to_see")
					this.errored = true
				}
				this.ensureActiveTab()
			},

			// fall back to the first allowed tab when the current one is
			// not permitted (e.g. after permissions were refreshed)
			ensureActiveTab() {
				if (this.tabKeys.length && !this.tabKeys.includes(this.activeTab)) {
					this.activeTab = this.tabKeys[0]
				}
			},

			setTab(tab) {
				if (!this.tabKeys.includes(tab)) return
				this.activeTab = tab
				this.$router.replace({ query: { ...this.$route.query, tab } })
			},
			setInstalledProvider(provider) {
				this.installedProvider = provider
			},
		},

		template: `
			<div id="pkgmgr-page" class="container-xl">
				<PageHeader :page-title="$t('pkgmgr.page_title')" />
				<div class="page-body pkgmgr-page">
					<Alert v-if="errored" variant="danger" :message="errormsg" />
					<Loader v-else-if="checking" />
					<template v-else>
						<ul class="nav nav-tabs mb-3">
							<li v-for="tab in tabs" :key="tab.key" class="nav-item">
								<a
									class="nav-link"
									:class="{ active: activeTab === tab.key }"
									href="#"
									@click.prevent="setTab(tab.key)"
								>
									{{ $t(tab.label) }}
								</a>
							</li>
						</ul>
						<!-- v-if (not v-show): tabs fetch on first activation
						instead of all of them hammering the API on page load -->
						<!-- KeepAlive caches the dashboard instance so tab
						     re-entry does not refetch the global aggregates -->
						<KeepAlive>
							<PkgDashboard v-if="activeTab === 'dashboard'" />
						</KeepAlive>
						<PkgMachines v-if="activeTab === 'machines'" />
						<div v-if="activeTab === 'installed'">
							<ul class="nav nav-pills mb-3">
								<li v-for="sub in installedSubTabs" :key="sub.key" class="nav-item">
									<a
										class="nav-link"
										:class="{ active: installedProvider === sub.key }"
										href="#"
										@click.prevent="setInstalledProvider(sub.key)"
									>
										{{ $t(sub.label) }}
									</a>
								</li>
							</ul>
							<PkgInstalledTable
								:key="installedProvider"
								:manager="installedProvider === 'all' ? '' : installedProvider"
							/>
						</div>
						<PkgSearch v-if="activeTab === 'deploy'" :managers="managers" />
						<PkgJobs v-if="activeTab === 'jobs'" />
						<PkgSchedule v-if="activeTab === 'schedule'" />
						<PkgRepositories v-if="activeTab === 'repositories'" :repository-managers="repositoryManagers" />
						<PkgSettingsPanel v-if="activeTab === 'settings'" />
					</template>
				</div>
			</div>
		`,
	}
}
