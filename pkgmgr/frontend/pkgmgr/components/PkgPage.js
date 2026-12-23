export async function createComponent(api) {
	const PageHeader = api.getComponent("PageHeader")
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")

	const DashboardMod = await api.importModule("/extensions/pkgmgr/components/PkgDashboard.js")
	const PkgDashboard = await DashboardMod.createComponent(api)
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

	const BASE_TABS = [
		{ key: "dashboard", label: "pkgmgr.tab_dashboard" },
		{ key: "installed", label: "pkgmgr.tab_installed" },
		{ key: "deploy", label: "pkgmgr.tab_deploy" },
		{ key: "jobs", label: "pkgmgr.tab_jobs" },
		{ key: "schedule", label: "pkgmgr.tab_schedule" },
		{ key: "repositories", label: "pkgmgr.tab_repositories" },
		{ key: "settings", label: "pkgmgr.tab_settings" },
	]

	return {
		name: "PkgPage",

		components: {
			PageHeader,
			Alert,
			Loader,
			PkgDashboard,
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
			tabs() {
				return BASE_TABS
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
			this.checkPermissions().finally(() => {
				this.checking = false
			})
			this.loadManagers()
		},

		methods: {
			async loadManagers() {
				try {
					const stats = await api.http.get("pkgmgr/dashboard/")
					this.managers = stats?.data?.managers || []
					// re-apply the deep-linked tab now that the provider
					// tabs exist (created() ran before they were known)
					const wanted = this.$route.query.tab
					if (wanted) {
						this.activeTab = this.tabKeys.includes(wanted)
							? wanted
							: "dashboard"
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
				if (api.hasPermissions(["pkgmgr_view_pkgpackage"])) return
				try {
					const account = await api.http.get("myaccount/")
					const perms = account?.data?.full_permissions || []
					if (perms.includes("pkgmgr_view_pkgpackage")) {
						localStorage.setItem("permissions", perms.join(","))
						return
					}
				} catch (e) {
					// fall through to the permission error
				}
				this.errormsg = this.$t("message.dont_have_right_to_see")
				this.errored = true
			},

			setTab(tab) {
				this.activeTab = tab
				this.$router.replace({ query: { ...this.$route.query, tab } })
			},
			setInstalledProvider(provider) {
				this.installedProvider = provider
			},
		},

		template: `
			<div id="pkgmgr-page" class="container-xl">
				<PageHeader :page-title="$t('pkgmgr.menu_title')" />
				<div class="page-body">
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
						<PkgDashboard v-if="activeTab === 'dashboard'" />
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
						<PkgRepositories v-if="activeTab === 'repositories'" :managers="managers" />
						<PkgSettingsPanel v-if="activeTab === 'settings'" :managers="managers" />
					</template>
				</div>
			</div>
		`,
	}
}
