// PkgMgr extension entry point.
// The core loader fetches this file and calls register(api) once the
// extension is enabled (see src/extensions/loader.js).
window.OCS_EXTENSIONS = window.OCS_EXTENSIONS || {}

window.OCS_EXTENSIONS["pkgmgr"] = {
	async register(api) {
		const locales = ["en", "fr", "de"]
		for (const loc of locales) {
			const data = await fetch(
				api.withBase(`extensions/pkgmgr/locales/${loc}.json`)
			).then((r) => r.json())
			api.mergeI18n(loc, data)
		}

		const AppLayout = api.getComponent("AppLayout")
		const PageHeader = api.getComponent("PageHeader")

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

		installDetailTab(api)

		// NOTE: a bulk action on machine lists is not possible: the core
		// plugin API has no registerBulkAction and the machine-list slot is
		// commented out in core. Use the Winget page target picker (machine,
		// tag, multi-tag) or the machine detail slot instead.

		void PageHeader
	},
}

// ---------------------------------------------------------------------------
// Asset detail: own top-level tab (no core patch).
//
// The Detail page builds its b-tabs from the categories/ API (one b-tab per
// inventory category) and only offers the afterAccountInfo slot inside the
// first category. To get a real tab we append a synthetic, client-side-only
// protected category to the categories/ response - but only for the call the
// Detail page itself makes, so category pickers, the category config page and
// every other consumer keep seeing the real list.
const PKGMGR_DETAIL_CATEGORY = {
	id: 9000,
	name: "Package managers",
	is_protected: true,
	inventory_sections: [],
}

function isDetailCategoriesCall(url, config) {
	if (typeof url !== "string" || !url.split("?")[0].endsWith("categories/")) return false
	// the Detail page always asks for expanded sections; other callers
	// either use no expand or a different one
	if (config?.params?.expand !== "inventory_sections") return false
	// only the Detail route /inventory/<type>/<id>
	if (!/\/inventory\/[^/]+\/[^/]+\/?$/.test(window.location.pathname)) return false
	return true
}

function installDetailTab(api) {
	const http = api.http
	if (!http || http.__pkgmgrDetailTab) return
	http.__pkgmgrDetailTab = true

	const origGet = http.get.bind(http)
	http.get = (url, config) =>
		origGet(url, config).then((res) => {
			try {
				if (isDetailCategoriesCall(url, config)) {
					const d = res.data
					const list = Array.isArray(d)
						? d
						: d && Array.isArray(d.results)
							? d.results
							: null
					if (list && !list.some((c) => c && c.id === PKGMGR_DETAIL_CATEGORY.id)) {
						list.push(PKGMGR_DETAIL_CATEGORY)
					}
				}
			} catch (e) {
				// never break the host application
			}
			return res
		})

	// hide the "no inventory" fallback core renders inside our empty
	// synthetic category; our teleported UI is the pane's only content
	if (!document.getElementById("pkgmgr-ext-style")) {
		const style = document.createElement("style")
		style.id = "pkgmgr-ext-style"
		style.textContent =
			".pkgmgr-ext-pane > *:not(.pkgmgr-ext-mount){display:none !important;}"
		document.head.appendChild(style)
	}
}
