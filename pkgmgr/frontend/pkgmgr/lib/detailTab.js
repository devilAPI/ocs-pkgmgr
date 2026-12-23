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

const DETAIL_PERMS = ["pkgmgr_view_pkgmachinestate", "pkgmgr_view_pkginstalled"]
let injectionWarned = false

function cachedPermissions() {
	try {
		return (localStorage.getItem("permissions") || "").split(",").filter(Boolean)
	} catch (e) {
		return []
	}
}

function hasDetailPermissions(perms) {
	return DETAIL_PERMS.every((permission) => perms.includes(permission))
}

// The synthetic tab must not be visible to users who cannot read either
// endpoint behind it. Use the same cache-then-myaccount strategy as the
// page/slot, but call the ORIGINAL get for myaccount so the axios wrapper
// cannot recurse into itself. A failed check fails closed and never alters
// the host response.
function createPermissionGate(origGet) {
	let pending = null
	return async function allowed() {
		const cached = cachedPermissions()
		if (hasDetailPermissions(cached)) return true
		if (!pending) {
			pending = (async () => {
				try {
					const account = await origGet("myaccount/")
					const perms =
						account?.data?.full_permissions || account?.full_permissions || []
					try {
						localStorage.setItem("permissions", perms.join(","))
					} catch (e) {
						/* cache write is best-effort */
					}
					return hasDetailPermissions(perms)
				} catch (e) {
					return hasDetailPermissions(cachedPermissions())
				}
			})().finally(() => {
				pending = null
			})
		}
		return pending
	}
}

// Never inject the shared constant itself: core may annotate or mutate the
// category objects it receives, and a shared reference would carry that
// mutation into every later Detail-page response. Each injection gets a
// fresh object and a fresh inventory_sections array.
function freshCategory() {
	return { ...PKGMGR_DETAIL_CATEGORY, inventory_sections: [] }
}

function isDetailCategoriesCall(url, config) {
	if (typeof url !== "string" || !url.split("?")[0].endsWith("categories/")) return false
	// the Detail page always asks for expanded sections; other callers
	// either use no expand or a different one
	if (config?.params?.expand !== "inventory_sections") return false
	// only the Detail route /inventory/<type>/<id>
	if (typeof window === "undefined" || !window.location) return false
	if (!/\/inventory\/[^/]+\/[^/]+\/?$/.test(window.location.pathname)) return false
	return true
}

export function installDetailTab(api) {
	const http = api.http
	if (!http || http.__pkgmgrDetailTab) return
	http.__pkgmgrDetailTab = true

	const origGet = http.get.bind(http)
	const permissionGate = createPermissionGate(origGet)
	http.get = (url, config) => {
		let request
		try {
			request = origGet(url, config)
		} catch (e) {
			// preserve the host client's error behavior even if its get
			// implementation throws synchronously
			return Promise.reject(e)
		}
		return Promise.resolve(request).then(
			async (res) => {
				try {
					if (
						res &&
						isDetailCategoriesCall(url, config) &&
						(await permissionGate())
					) {
						const d = res.data
						const list = Array.isArray(d)
							? d
							: d && Array.isArray(d.results)
								? d.results
								: null
						if (list && !list.some((c) => c && c.id === PKGMGR_DETAIL_CATEGORY.id)) {
							list.push(freshCategory())
						}
					}
				} catch (e) {
					// Never break the host application, but do not fail silently
					// either: a broken injection is hard to debug otherwise.
					// Most importantly, the original response is still returned.
					if (!injectionWarned) {
						injectionWarned = true
						console.warn("[pkgmgr] detail tab category injection failed:", e)
					}
				}
				return res
			},
			(err) => {
				// Failure isolation: rejections pass through untouched; the
				// wrapper never converts a host failure into a success or a
				// different error.
				return Promise.reject(err)
			}
		)
	}

	// hide the "no inventory" fallback core renders inside our empty
	// synthetic category; the teleported UI is the pane's only content
	try {
		if (typeof document !== "undefined" && !document.getElementById("pkgmgr-ext-style")) {
			const style = document.createElement("style")
			style.id = "pkgmgr-ext-style"
			style.textContent =
				".pkgmgr-ext-pane > *:not(.pkgmgr-ext-mount){display:none !important;}"
			document.head.appendChild(style)
		}
	} catch (e) {
		// Style injection is optional; the tab mechanism must remain usable
		// even in a restricted/legacy host document.
		if (!injectionWarned) {
			injectionWarned = true
			console.warn("[pkgmgr] detail tab style injection failed:", e)
		}
	}
}
