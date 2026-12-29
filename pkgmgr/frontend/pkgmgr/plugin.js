// PkgMgr extension entry point.
// The core loader fetches this file and calls register(api) once the
// extension is enabled (see src/extensions/loader.js).
;(() => {
	// Permissions that let the page render at all. The console stores them as
	// "<app>_<codename>" - core's myaccount/ joins Django's "app.codename" with
	// an underscore - so a dotted "pkgmgr.view_pkgpackage" NEVER matches and the
	// menu entry silently disappeared for everyone, superusers included.
	const MENU_PERMISSIONS = [
		"pkgmgr_view_pkgmachinestate",
		"pkgmgr_view_pkginstalled",
		"pkgmgr_view_pkgpackage",
	]

	// The core has used both spellings over time; accept either instead of
	// hiding a working page because of a separator.
	function permissionVariants(code) {
		if (!code.includes("_")) return [code]
		const dotted = code.replace("_", ".")
		return dotted === code ? [code] : [code, dotted]
	}

	// Does this operator hold any permission that lets the page render? Any one
	// is enough (the tabs gate themselves); this only decides whether the menu
	// entry is offered at all. The page re-checks authoritatively on mount.
	function hasPkgmgrAccess(api) {
		try {
			if (typeof api.hasPermissions !== "function") return true
			return MENU_PERMISSIONS.some((code) =>
				permissionVariants(code).some((variant) => api.hasPermissions([variant]))
			)
		} catch (e) {
			// never hide the entry because the permission helper broke
			console.warn("[pkgmgr] permission check failed; offering the entry", e)
			return true
		}
	}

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
					const r = await fetch(api.withBase(`extensions/pkgmgr/locales/${loc}.json`))
					if (!r.ok) {
						throw new Error(`HTTP ${r.status} for ${loc}.json`)
					}
					return { loc, data: await r.json() }
				})
			)
			for (const res of results) {
				if (res.status === "fulfilled") {
					try {
						api.mergeI18n(res.value.loc, res.value.data)
					} catch (e) {
						console.warn(`[pkgmgr] locale merge failed (${res.value.loc}); continuing`, e)
					}
				} else {
					console.warn(
						`[pkgmgr] locale could not be loaded (${res.reason}); continuing without it`
					)
				}
			}

			// Every registration step below is isolated. A broken import or a
			// failed registration must never prevent later extension features
			// (asset slot, detail tab) from being installed.
			let PkgPage = null
			try {
				const pageMod = await api.importModule("/extensions/pkgmgr/components/PkgPage.js")
				PkgPage = await pageMod.createComponent(api)
			} catch (e) {
				console.warn("[pkgmgr] page import failed; continuing with other registrations", e)
			}

			if (PkgPage) {
				try {
					const AppLayout = api.getComponent("AppLayout")
					api.addRoute({
						path: "/pkgmgr",
						name: "PkgPage",
						component: PkgPage,
						meta: { layout: AppLayout, requireAuth: true },
					})
				} catch (e) {
					console.warn("[pkgmgr] route registration failed; continuing", e)
				}

				// top-level menu entry (same shape as baseMenu header items).
				// Gated at registration, like runschedules: no view permission,
				// no menu entry (the page would only render an empty shell).
				try {
					if (hasPkgmgrAccess(api)) {
						api.addMenuItem({
							type: "header",
							index: "pkgmgr",
							headerKey: "pkgmgr.menu_title",
							link: "/pkgmgr",
							route: "PkgPage",
							icon: "download",
						})
					} else {
						console.warn("[pkgmgr] no view permission; menu entry not registered")
					}
				} catch (e) {
					console.warn("[pkgmgr] menu registration failed; continuing", e)
				}
			}

			// own tab on the asset detail page (mechanism lives in
			// lib/detailTab.js). Installed BEFORE the slot registration and as
			// early as possible: the axios interceptors must be in the request
			// chain before the Detail page fetches categories/, otherwise the
			// synthetic tab never appears for the first asset the user opens.
			try {
				const tabMod = await api.importModule("/extensions/pkgmgr/lib/detailTab.js")
				tabMod.installDetailTab(api)
			} catch (e) {
				console.warn("[pkgmgr] detail tab registration failed; continuing", e)
			}

			// Machine detail page section. The platform has no extension slot for
			// whole tabs on the asset detail page, so the tab is built without
			// touching core: we inject a synthetic "Package managers" category
			// into the categories/ response the Detail page fetches (only there)
			// and core renders a real b-tab for it. PkgAssetSlot teleports its
			// UI into that tab's pane; see docs/FINDINGS.md. The slot component
			// performs its own authoritative permission check before loading or
			// rendering data, so registration itself remains safe at boot time.
			try {
				const slotMod = await api.importModule(
					"/extensions/pkgmgr/components/PkgAssetSlot.js"
				)
				api.registerSlot("inventory.asset.detail.afterAccountInfo", {
					component: async () => slotMod.createComponent(api),
				})
			} catch (e) {
				console.warn("[pkgmgr] asset slot registration failed; continuing", e)
			}

			// NOTE: a bulk action on machine lists is not possible: the core
			// plugin API has no registerBulkAction and the machine-list slot is
			// commented out in core. Use the Winget page target picker (machine,
			// tag, multi-tag) or the machine detail slot instead.
		},
	}
})()
