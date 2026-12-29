// Asset detail: own top-level tab via composable Axios interceptors.
//
// The core Detail page (src/pages/Detail/Detail.vue) builds its b-tabs from
// the categories/ API - one b-tab per inventory category. This module appends
// a synthetic, client-side-only protected category to the one categories/
// response the Detail page fetches, so core renders and manages a real b-tab.
// PkgAssetSlot then identifies that tab fail-closed (see lib/assetTab.js)
// and teleports its UI into the tab pane.
//
// Unlike the previous http.get monkey-patch, this uses axios
// request/response interceptors:
// - Interceptors compose with other extensions. The winget/winupdate
//   extensions install their own interceptors; axios runs the whole chain, so
//   every extension still sees every response and nobody replaces http.get.
// - Abort signals are preserved: the request interceptor returns the config
//   untouched apart from a private stamp property; config.signal, headers
//   and params pass through unchanged.
// - Responses are CLONED before the category is added. Cached or shared
//   response objects are never mutated: a new response object, a new data
//   object and a new results array are returned instead. The old wrapper
//   pushed into the host's array in place, which corrupted any cache or
//   shared payload that saw the same object.
//
// Scoping (kept from the hotfix): the category is injected ONLY into the
// request the Detail page itself makes (route /inventory/<type>/<id>, param
// expand=inventory_sections), only after the asset base response for that
// same asset was recorded (so a detail page that failed to load its asset
// never grows a tab), only while the route still shows the same asset
// (generation/route checks against late responses during navigation), and
// only for users holding the pkgmgr view permissions (sync cache fast path,
// authoritative myaccount recheck on a cache miss, fail closed). A categories
// response that arrives before the base response waits for it (bounded)
// instead of losing the tab.
//
// There is no OS gate here, unlike winupdate: pkgmgr collects package data on
// Windows, Linux and macOS, so every asset detail page is a valid target.
//
// Display name: the injected category carries the exact internal name
// "Package managers" and the plugin's own translation of it. The visible tab
// label is looked up through the existing, already-shipped key
// the extension's own locale namespace (see components/PkgAssetSlot.js); no
// top-level locale key is introduced by this mechanism.

// Permissions required to see the PkgMgr asset tab (machine state and
// installed packages, exactly like the PkgPage dashboard tab). The tab is
// injected only for users who hold them: a tab that always 403s is worse than
// no tab.
export const PKGMGR_TAB_PERMISSIONS = [
	"pkgmgr_view_pkgmachinestate",
	"pkgmgr_view_pkginstalled",
]

// Bound on how long the categories response may wait for the base (asset)
// response before the injection is abandoned: the Detail page issues both
// requests concurrently, and an out-of-order categories response must not
// hang the page if the base request errors without a response.
export const BASE_WAIT_MS = 5000

export const PKGMGR_DETAIL_CATEGORY_ID = 9000
// Internal category name. It is the same string the plugin has always
// injected; the label itself comes from the pkgmgr locale namespace, so
// stays the display-name source. The tab lookup matches this exact string
// within the asset's tablist and requires exactly one match, so a second
// category with the same name makes the extension step back instead of
// claiming either of them.
export const PKGMGR_DETAIL_CATEGORY_NAME = "Package managers"

// Shared detail-tab state. The response interceptor maintains it; the asset
// tab component reads injectedAssetId to gate data loading (assets whose
// categories response was never injected never trigger PkgMgr API calls).
export const detailTabState = {
	// asset id (string) whose base response was last recorded
	assetId: null,
	// generation of the last recorded base response
	generation: 0,
	// asset id (string) for which the synthetic category was last injected;
	// null when the current asset has not (yet) received the injection
	injectedAssetId: null,
}

// True when the interceptor has injected the synthetic category for the given
// asset. The asset tab component must verify this BEFORE any tab lookup,
// marking or Teleport: without it, a real category named "Package managers"
// or a stale marked pane from a previous asset could be hidden during
// navigation.
export function injectionMatchesAsset(state, assetId) {
	if (assetId === null || assetId === undefined || assetId === "") return false
	return String(state?.injectedAssetId ?? "") === String(assetId)
}

// Listeners notified after the recorded state changes (base recorded or
// category injected). Used by the asset tab component instead of polling.
const listeners = new Set()

export function onDetailTabEvent(fn) {
	listeners.add(fn)
	return () => listeners.delete(fn)
}

function emitDetailTabEvent() {
	for (const fn of listeners) {
		try {
			fn(detailTabState)
		} catch (e) {
			console.warn("[pkgmgr] detail tab listener failed:", e)
		}
	}
}

// Asset id from a detail route pathname, or null on any other route. pkgmgr
// covers every inventory type (machine, netdevice, ...), so the route is not
// narrowed to /inventory/asset/.
export function pkgmgrDetailAssetId(pathname) {
	const match = String(pathname || "").match(/\/inventory\/[^/]+\/([^/]+)\/?$/)
	return match ? match[1] : null
}

// True for the categories/ call the Detail page itself makes. Other
// consumers (category pickers, config pages) use no expand or a different
// one and must keep seeing the real list.
export function isDetailCategoriesCall(url, params, assetId) {
	if (typeof url !== "string" || !url.split("?")[0].endsWith("categories/")) {
		return false
	}
	if (params?.expand !== "inventory_sections") return false
	return assetId !== null
}

// Pure injection helper. Returns { data, injected }; when injected, data is
// a NEW object/array - the input is never modified, so shared or cached
// responses stay untouched. When the category is already present (or the
// payload has no list), the original reference is returned unchanged.
export function injectDetailCategory(data) {
	const list = Array.isArray(data)
		? data
		: data && Array.isArray(data.results)
			? data.results
			: null
	if (!list) return { data, injected: false }
	if (list.some((c) => c && c.id === PKGMGR_DETAIL_CATEGORY_ID)) {
		return { data, injected: false }
	}
	const category = {
		id: PKGMGR_DETAIL_CATEGORY_ID,
		name: PKGMGR_DETAIL_CATEGORY_NAME,
		is_protected: true,
		inventory_sections: [],
	}
	if (Array.isArray(data)) {
		return { data: [...list, category], injected: true }
	}
	return { data: { ...data, results: [...list, category] }, injected: true }
}

// Creates the interceptor pair. getPathname is injectable for tests; the
// generation/route state lives in the closure so two installations never
// share mutable counters. `checkPermissions(assetId)` returns true / false /
// a Promise<boolean> (an authoritative async recheck); the default grants
// everything so the factory stays testable in isolation.
export function createDetailTabInterceptor({
	getPathname = () => window.location.pathname,
	state = detailTabState,
	notify = emitDetailTabEvent,
	checkPermissions = () => true,
	baseWaitMs = BASE_WAIT_MS,
} = {}) {
	let generation = 0
	let recordedAssetId = null

	// Response-order race handling: the Detail page fetches the asset base
	// and the categories list concurrently. The injection gate needs the
	// recorded base response, so a categories response that arrives FIRST
	// waits (bounded) for the base response instead of being dropped forever.
	let baseWaitPromise = null
	let resolveBaseWait = null
	let baseResponded = false

	function armBaseWait() {
		baseResponded = false
		baseWaitPromise = new Promise((resolve) => {
			resolveBaseWait = resolve
		})
	}

	function settleBaseWait() {
		baseResponded = true
		if (resolveBaseWait) {
			resolveBaseWait()
			resolveBaseWait = null
		}
	}

	// Request interceptor: stamp the calls the Detail page makes with the
	// route asset id captured AT CALL TIME. Late responses can then be
	// checked against the route as it is AT RESPONSE TIME. The config is
	// otherwise returned untouched (abort signal, headers, params preserved).
	function onRequest(config) {
		try {
			const url =
				typeof config?.url === "string" ? config.url.split("?")[0] : ""
			const routeAssetId = pkgmgrDetailAssetId(getPathname())
			if (!routeAssetId) return config

			const baseMatch = url.match(/(?:^|\/)asset\/bases\/([^/]+)\/?$/)
			if (baseMatch && routeAssetId === baseMatch[1]) {
				generation += 1
				armBaseWait()
				config.__pkgmgrDetail = {
					kind: "base",
					assetId: baseMatch[1],
					generation,
				}
				return config
			}

			if (isDetailCategoriesCall(url, config?.params, routeAssetId)) {
				config.__pkgmgrDetail = {
					kind: "categories",
					assetId: routeAssetId,
					generation,
					// null when the base response already arrived: the
					// common, fully synchronous fast path
					waitBase: baseResponded ? null : baseWaitPromise,
				}
			}
		} catch (e) {
			// never break the host application's requests
			console.warn("[pkgmgr] detail tab request stamp failed:", e)
		}
		return config
	}

	function injectCategory(response, stamp) {
		// gates re-evaluated at injection time (after any await): the
		// route and the recorded base must both still match
		const currentAssetId = pkgmgrDetailAssetId(getPathname())
		if (currentAssetId !== stamp.assetId) return response
		if (recordedAssetId !== stamp.assetId) return response
		const { data, injected } = injectDetailCategory(response.data)
		if (!injected) return response
		state.injectedAssetId = stamp.assetId
		notify()
		// clone the response envelope as well: never hand out a mutated
		// shared object
		return { ...response, data }
	}

	// Bounded wait for the base response (only used when the categories
	// response arrived first). unref keeps Node test runs from lingering.
	function waitForBase(waitBase) {
		return Promise.race([
			waitBase,
			new Promise((resolve) => {
				const timer = setTimeout(resolve, baseWaitMs)
				if (typeof timer?.unref === "function") timer.unref()
			}),
		])
	}

	function onResponse(response) {
		try {
			const stamp = response?.config?.__pkgmgrDetail
			if (!stamp) return response
			const currentAssetId = pkgmgrDetailAssetId(getPathname())

			if (stamp.kind === "base") {
				// Record the asset only from the latest base request and
				// only while the route still shows the same asset; a late
				// response from a previous asset must not clobber the
				// recorded state.
				if (
					stamp.generation === generation &&
					currentAssetId === stamp.assetId
				) {
					recordedAssetId = stamp.assetId
					state.assetId = recordedAssetId
					state.generation = generation
					// a new asset invalidates any previous injection
					state.injectedAssetId = null
					notify()
				}
				// always release a waiting categories response, even when
				// this (late/stale) base response recorded nothing
				settleBaseWait()
				return response
			}

			// Permission gate (authz, not just auth): users without the
			// pkgmgr view permissions never get the synthetic tab.
			// checkPermissions returns boolean or a Promise<boolean>
			// (authoritative myaccount recheck on a cache miss).
			let allowed = false
			try {
				allowed = checkPermissions(stamp.assetId)
			} catch (e) {
				console.warn("[pkgmgr] permission check failed:", e)
				allowed = false
			}
			const waitBase = stamp.waitBase ?? null
			const needsAwait =
				!!waitBase || (allowed && typeof allowed.then === "function")

			// fully synchronous fast path (base already recorded,
			// permission from the sync cache)
			if (!needsAwait) {
				if (!allowed) return response
				return injectCategory(response, stamp)
			}
			// axios awaits interceptor return values, so a Promise is a
			// valid result; the common path above stays synchronous.
			return (async () => {
				try {
					if (waitBase) await waitForBase(waitBase)
					if (allowed && typeof allowed.then === "function") {
						allowed = await allowed
					}
				} catch (e) {
					console.warn("[pkgmgr] detail tab gating failed:", e)
					allowed = false
				}
				if (!allowed) return response
				return injectCategory(response, stamp)
			})()
		} catch (e) {
			// never break the host application, but leave a diagnostic
			console.warn("[pkgmgr] detail category injection failed:", e)
			return response
		}
	}

	return { onRequest, onResponse }
}

// The pane-hide rules (see installStyle below). The rules key on the DATA
// ATTRIBUTE, not the class: the b-tab pane's class attribute is managed by
// bootstrap-vue and rewritten on every Vue patch, which silently removes a
// class added by the extension. Custom data attributes survive Vue patches,
// and the attribute is only set after fail-closed unique identification
// (lib/assetTab.js).
export const PKGMGR_PANE_HIDE_CSS = [
	// fast path: the dev console structure (direct children)
	"[data-pkgmgr-pane] > *:not(.pkgmgr-ext-mount){display:none !important;}",
	// depth-independent: any descendant outside the teleported UI
	"[data-pkgmgr-pane] :not(.pkgmgr-ext-mount):not(.pkgmgr-ext-mount *){display:none !important;}",
]

// Hide the "no inventory" fallback core renders inside our empty synthetic
// category; the teleported UI is the pane's only visible content. The rules
// are inert until a pane carries the data-pkgmgr-pane attribute, which is
// only set after fail-closed unique identification (lib/assetTab.js).
//
// Two rules, because the core's wrapper depth is not stable: in the dev
// console the fallback alert sits in a DIRECT child of the pane, but other
// builds nest it deeper (pane > div > .row > .col > .alert). The descendant
// rule hides EVERY descendant of the pane that is not part of the teleported
// UI, at any depth; the mount subtree stays visible because it matches
// ":not(.pkgmgr-ext-mount *)".
function installStyle() {
	if (typeof document === "undefined") return
	try {
		if (document.getElementById("pkgmgr-ext-style")) return
		const style = document.createElement("style")
		style.id = "pkgmgr-ext-style"
		style.textContent = PKGMGR_PANE_HIDE_CSS.join("\n")
		document.head.appendChild(style)
	} catch (e) {
		// Style injection is optional; the tab mechanism must remain usable
		// even in a restricted/legacy host document.
		console.warn("[pkgmgr] detail tab style injection failed:", e)
	}
}

// Real permission check for installDetailTab: sync localStorage-cache fast
// path via api.hasPermissions, then one authoritative myaccount recheck on a
// cache miss (refreshing the cache like PkgPage does). Fails CLOSED on any
// error: a missing tab is better than a tab that always 403s.
function makePermissionChecker(api) {
	return function checkPermissions() {
		try {
			if (typeof api.hasPermissions === "function") {
				if (api.hasPermissions(PKGMGR_TAB_PERMISSIONS)) return true
			}
		} catch (e) {
			console.warn("[pkgmgr] hasPermissions failed:", e)
		}
		try {
			if (typeof api.http?.get !== "function") return false
			return api.http
				.get("myaccount/")
				.then((res) => {
					const perms = new Set(res?.data?.full_permissions || [])
					try {
						if (typeof localStorage !== "undefined") {
							localStorage.setItem("permissions", [...perms].join(","))
						}
					} catch (e) {
						/* storage unavailable: ignore */
					}
					return PKGMGR_TAB_PERMISSIONS.every((perm) => perms.has(perm))
				})
				.catch((e) => {
					console.warn("[pkgmgr] myaccount permission check failed:", e)
					return false
				})
		} catch (e) {
			console.warn("[pkgmgr] myaccount permission check failed:", e)
			return false
		}
	}
}

// Wire the interceptors into the shared axios client. This never replaces or
// wraps http.get itself, it only appends to the axios interceptor chain, so
// it composes with the other suite extensions.
// Returns true when this call performed the installation.
export function installDetailTab(api) {
	const http = api?.http
	if (!http || http.__pkgmgrDetailTab) return false
	if (!http.interceptors?.request || !http.interceptors?.response) return false
	http.__pkgmgrDetailTab = true

	const { onRequest, onResponse } = createDetailTabInterceptor({
		checkPermissions: makePermissionChecker(api),
	})
	http.interceptors.request.use(onRequest)
	http.interceptors.response.use(onResponse)
	installStyle()
	return true
}
