// PkgMgr extension entry point.
// The core loader fetches this file and calls register(api) once the
// extension is enabled (see src/extensions/loader.js).
window.OCS_EXTENSIONS = window.OCS_EXTENSIONS || {}

window.OCS_EXTENSIONS["pkgmgr"] = {
	async register(api) {
		// Locales must never take the whole extension down: one 404 or
		// HTML error page used to reject register() and the extension
		// disappeared entirely (no menu, no routes, no detail tab).
		// Each failing locale only drops that language (warned once);
		// registration continues either way.
		const locales = ["en", "fr", "de"]
		const results = await Promise.allSettled(
			locales.map(async (loc) => {
				const r = await fetch(
					api.withBase(`extensions/pkgmgr/locales/${loc}.json`)
				)
				if (!r.ok) {
					throw new Error(`HTTP ${r.status} for ${loc}.json`)
				}
				return { loc, data: await r.json() }
			})
		)
		for (const res of results) {
			if (res.status === "fulfilled") {
				api.mergeI18n(res.value.loc, res.value.data)
			} else {
				console.warn(
					`[pkgmgr] locale could not be loaded (${res.reason}); continuing without it`
				)
			}
		}

		const AppLayout = api.getComponent("AppLayout")

		const pageMod = await api.importModule("/extensions/pkgmgr/components/PkgPage.js")
		const PkgPage = await pageMod.createComponent(api)

		api.addRoute({
			path: "/pkgmgr",
			name: "PkgPage",
			component: PkgPage,
			meta: { layout: AppLayout, requireAuth: true },
		})

		// top-level menu entry (same shape as baseMenu header items),
		// permission-gated by the page itself
		api.addMenuItem({
			type: "header",
			index: "pkgmgr",
			headerKey: "pkgmgr.menu_title",
			link: "/pkgmgr",
			route: "PkgPage",
			icon: "download",
		})

		// machine detail page section. The platform has no extension slot for
		// whole tabs on the asset detail page, so the tab is built without
		// touching core: we inject a synthetic "Package managers" category
		// into the categories/ response the Detail page fetches (only there)
		// and core renders a real b-tab for it. PkgAssetSlot teleports its
		// UI into that tab's pane; see docs/FINDINGS.md.
		const slotMod = await api.importModule(
			"/extensions/pkgmgr/components/PkgAssetSlot.js"
		)
		api.registerSlot("inventory.asset.detail.afterAccountInfo", {
			component: async () => slotMod.createComponent(api),
		})

		// own tab on the asset detail page (mechanism lives in lib/detailTab.js)
		const tabMod = await api.importModule("/extensions/pkgmgr/lib/detailTab.js")
		tabMod.installDetailTab(api)

		// NOTE: a bulk action on machine lists is not possible: the core
		// plugin API has no registerBulkAction and the machine-list slot is
		// commented out in core. Use the Winget page target picker (machine,
		// tag, multi-tag) or the machine detail slot instead.
	},
}
