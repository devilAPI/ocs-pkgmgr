// Asset detail: own top-level tab, without touching core.
//
// The core Detail page (src/pages/Detail/Detail.vue) builds its b-tabs from
// the categories/ API - one b-tab per inventory category - and only offers
// the afterAccountInfo slot inside the first category's pane. There is no
// slot for whole tabs, so this module appends a synthetic, client-side-only
// protected category to the categories/ response the Detail page fetches.
// Core then renders a real "Package managers" tab; PkgAssetSlot teleports
// its UI into that tab's pane (see components/PkgAssetSlot.js). If the pane
// cannot be found, the teleport stays disabled and the section renders
// inline inside the first tab - the old behavior is the fallback.
//
// Scoping: the category is injected ONLY into the request the Detail page
// itself makes (route /inventory/<type>/<id>, param expand=inventory_sections).
// Category pickers, the category config page and every other consumer keep
// seeing the real list. The injection is wrapped in try/catch and must never
// break the host application.
//
// Kept separate from plugin.js so the manifest stays declarative and this
// whole mechanism can be disabled or reviewed in one place.

const PKGMGR_DETAIL_CATEGORY = {
	id: 9000,
	name: "Package managers",
	is_protected: true,
	inventory_sections: [],
}

let injectionWarned = false

function isDetailCategoriesCall(url, config) {
	if (typeof url !== "string" || !url.split("?")[0].endsWith("categories/")) return false
	// the Detail page always asks for expanded sections; other callers
	// either use no expand or a different one
	if (config?.params?.expand !== "inventory_sections") return false
	// only the Detail route /inventory/<type>/<id>
	if (!/\/inventory\/[^/]+\/[^/]+\/?$/.test(window.location.pathname)) return false
	return true
}

export function installDetailTab(api) {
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
				// never break the host application, but do not fail silently
				// either: a broken injection is hard to debug otherwise
				if (!injectionWarned) {
					injectionWarned = true
					console.warn("[pkgmgr] detail tab category injection failed:", e)
				}
			}
			return res
		})

	// hide the "no inventory" fallback core renders inside our empty
	// synthetic category; the teleported UI is the pane's only content
	if (!document.getElementById("pkgmgr-ext-style")) {
		const style = document.createElement("style")
		style.id = "pkgmgr-ext-style"
		style.textContent =
			".pkgmgr-ext-pane > *:not(.pkgmgr-ext-mount){display:none !important;}"
		document.head.appendChild(style)
	}
}
