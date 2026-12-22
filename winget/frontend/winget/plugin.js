// Winget extension entry point.
// The core loader fetches this file and calls register(api) once the
// extension is enabled (see src/extensions/loader.js).
window.OCS_EXTENSIONS = window.OCS_EXTENSIONS || {}

window.OCS_EXTENSIONS["winget"] = {
	async register(api) {
		const locales = ["en", "fr", "de"]
		for (const loc of locales) {
			const data = await fetch(
				api.withBase(`extensions/winget/locales/${loc}.json`)
			).then((r) => r.json())
			api.mergeI18n(loc, data)
		}

		const AppLayout = api.getComponent("AppLayout")
		const PageHeader = api.getComponent("PageHeader")

		const pageMod = await api.importModule("/extensions/winget/components/WingetPage.js")
		const WingetPage = await pageMod.createComponent(api)

		api.addRoute({
			path: "/winget",
			name: "WingetPage",
			component: WingetPage,
			meta: { layout: AppLayout, requireAuth: true },
		})

		// top-level menu entry (same shape as baseMenu header items),
		// permission-gated by the page itself
		api.addMenuItem({
			type: "header",
			index: "winget",
			headerKey: "winget.menu_title",
			link: "/winget",
			route: "WingetPage",
			icon: "download",
		})

		// machine detail page section
		const slotMod = await api.importModule(
			"/extensions/winget/components/WingetAssetSlot.js"
		)
		api.registerSlot("inventory.asset.detail.afterAccountInfo", {
			component: async () => slotMod.createComponent(api),
		})

		// machine-list bulk action slot (if the core exposes one)
		if (typeof api.registerBulkAction === "function") {
			const bulkMod = await api.importModule(
				"/extensions/winget/components/WingetBulkAction.js"
			)
			api.registerBulkAction(await bulkMod.createComponent(api))
		}

		void PageHeader
	},
}
