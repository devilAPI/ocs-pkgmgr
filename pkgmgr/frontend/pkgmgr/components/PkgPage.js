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
			if (!api.hasPermissions(["pkgmgr_view_pkgpackage"])) {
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
