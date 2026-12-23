export async function createComponent(api) {
	const PageHeader = api.getComponent("PageHeader")
	const Alert = api.getComponent("Alert")

	const DashboardMod = await api.importModule("/extensions/winget/components/WingetDashboard.js")
	const WingetDashboard = await DashboardMod.createComponent(api)
	const InstalledMod = await api.importModule("/extensions/winget/components/WingetInstalledTable.js")
	const WingetInstalledTable = await InstalledMod.createComponent(api)
	const SearchMod = await api.importModule("/extensions/winget/components/WingetSearch.js")
	const WingetSearch = await SearchMod.createComponent(api)
	const JobsMod = await api.importModule("/extensions/winget/components/WingetJobs.js")
	const WingetJobs = await JobsMod.createComponent(api)
	const ScheduleMod = await api.importModule("/extensions/winget/components/WingetSchedule.js")
	const WingetSchedule = await ScheduleMod.createComponent(api)
	const SettingsMod = await api.importModule("/extensions/winget/components/WingetSettingsPanel.js")
	const WingetSettingsPanel = await SettingsMod.createComponent(api)

	const TABS = [
		{ key: "dashboard", label: "winget.tab_dashboard" },
		{ key: "installed", label: "winget.tab_installed" },
		{ key: "deploy", label: "winget.tab_deploy" },
		{ key: "jobs", label: "winget.tab_jobs" },
		{ key: "schedule", label: "winget.tab_schedule" },
		{ key: "settings", label: "winget.tab_settings" },
	]

	return {
		name: "WingetPage",

		components: {
			PageHeader,
			Alert,
			WingetDashboard,
			WingetInstalledTable,
			WingetSearch,
			WingetJobs,
			WingetSchedule,
			WingetSettingsPanel,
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
			if (!api.hasPermissions(["winget_view_wingetpackage"])) {
				this.errormsg = this.$t("message.dont_have_right_to_see")
				this.errored = true
			}
			if (this.$route.query.tab && TABS.some((t) => t.key === this.$route.query.tab)) {
				this.activeTab = this.$route.query.tab
			}
		},

		methods: {
			setTab(tab) {
				this.activeTab = tab
				this.$router.replace({ query: { ...this.$route.query, tab } })
			},
		},

		template: `
			<div id="winget-page" class="container-xl">
				<PageHeader :page-title="$t('winget.menu_title')" />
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
						<WingetDashboard v-show="activeTab === 'dashboard'" />
						<WingetInstalledTable v-show="activeTab === 'installed'" />
						<WingetSearch v-show="activeTab === 'deploy'" />
						<WingetJobs v-show="activeTab === 'jobs'" />
						<WingetSchedule v-show="activeTab === 'schedule'" />
						<WingetSettingsPanel v-show="activeTab === 'settings'" />
					</template>
				</div>
			</div>
		`,
	}
}
