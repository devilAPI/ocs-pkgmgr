export async function createComponent(api) {
	const PageHeader = api.getComponent("PageHeader")
	const Alert = api.getComponent("Alert")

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

		created() {
			if (this.$route.query.tab && this.tabKeys.includes(this.$route.query.tab)) {
				this.activeTab = this.$route.query.tab
			}
			this.checkPermissions()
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
						<PkgDashboard v-show="activeTab === 'dashboard'" />
						<div v-show="activeTab === 'installed'">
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
						<PkgSearch v-show="activeTab === 'deploy'" />
						<PkgJobs v-show="activeTab === 'jobs'" />
						<PkgSchedule v-show="activeTab === 'schedule'" />
						<PkgRepositories v-show="activeTab === 'repositories'" />
						<PkgSettingsPanel v-show="activeTab === 'settings'" />
					</template>
				</div>
			</div>
		`,
	}
}
