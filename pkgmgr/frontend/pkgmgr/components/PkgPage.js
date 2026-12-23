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

	const TABS = [
		{ key: "dashboard", label: "pkgmgr.tab_dashboard" },
		{ key: "installed", label: "pkgmgr.tab_installed" },
		{ key: "deploy", label: "pkgmgr.tab_deploy" },
		{ key: "jobs", label: "pkgmgr.tab_jobs" },
		{ key: "schedule", label: "pkgmgr.tab_schedule" },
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
		},

		data() {
			return {
				activeTab: "dashboard",
				tabs: TABS,
				errored: false,
				errormsg: null,
			}
		},

		created() {
			if (this.$route.query.tab && TABS.some((t) => t.key === this.$route.query.tab)) {
				this.activeTab = this.$route.query.tab
			}
			this.checkPermissions()
		},

		methods: {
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
						<PkgInstalledTable v-show="activeTab === 'installed'" />
						<PkgSearch v-show="activeTab === 'deploy'" />
						<PkgJobs v-show="activeTab === 'jobs'" />
						<PkgSchedule v-show="activeTab === 'schedule'" />
						<PkgSettingsPanel v-show="activeTab === 'settings'" />
					</template>
				</div>
			</div>
		`,
	}
}
