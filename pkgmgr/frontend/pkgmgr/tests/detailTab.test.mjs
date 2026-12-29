// Node regression tests for the interceptor-based asset detail tab
// (lib/detailTab.js) and its fail-closed identification (lib/assetTab.js).
//
// The two properties that matter most are pinned here:
// - the injected category is a CLONE: the original response object, its data
//   array and its results array are never mutated, so cached or shared
//   payloads stay untouched;
// - identification fails CLOSED: zero or duplicate tab matches, a missing
//   pane, a stale route or a denied permission all leave core's tab alone.
//
// Run: node --test tests/   (from pkgmgr/frontend/pkgmgr)
import test from "node:test"
import assert from "node:assert/strict"

import {
	BASE_WAIT_MS,
	PKGMGR_DETAIL_CATEGORY_ID,
	PKGMGR_DETAIL_CATEGORY_NAME,
	PKGMGR_PANE_HIDE_CSS,
	createDetailTabInterceptor,
	injectDetailCategory,
	injectionMatchesAsset,
	installDetailTab,
	isDetailCategoriesCall,
	pkgmgrDetailAssetId,
} from "../lib/detailTab.js"
import {
	TABLIST_SELECTOR,
	findMarkedTab,
	findUniqueCategoryTab,
	markCategoryTab,
	replaceTabLabel,
} from "../lib/assetTab.js"

// ---------------------------------------------------------------------------
// Harnesses
// ---------------------------------------------------------------------------

// A scripted axios-like client that runs the installed interceptor chain the
// way axios does: request interceptors first, then the transport, then
// response interceptors (awaited, so both sync and async results work).
function makeClient(transport) {
	const requestHooks = []
	const responseHooks = []
	const client = {
		calls: [],
		interceptors: {
			request: { use: (fn) => requestHooks.push(fn) },
			response: { use: (fn) => responseHooks.push(fn) },
		},
		async get(url, config = {}) {
			client.calls.push({ url, config })
			let cfg = { params: {}, ...config, url }
			for (const hook of requestHooks) cfg = await hook(cfg)
			let response = {
				config: cfg,
				data: transport(cfg),
				status: 200,
				headers: {},
			}
			for (const hook of responseHooks) response = await hook(response)
			return response
		},
	}
	return client
}

function makeTab({ pathname = "/inventory/machine/42", options = {} } = {}) {
	const state = {
		assetId: null,
		generation: 0,
		injectedAssetId: null,
	}
	const events = []
	let currentPath = pathname
	const interceptor = createDetailTabInterceptor({
		getPathname: () => currentPath,
		state,
		notify: () => events.push({ ...state }),
		...options,
	})
	return {
		state,
		events,
		interceptor,
		setPath: (path) => {
			currentPath = path
		},
	}
}

// Minimal DOM doubles: the module only uses querySelectorAll / querySelector /
// getElementById / getAttribute / textContent / classList / setAttribute.
function fakeElement({ text, ariaControls, tags = {} }) {
	const attributes = { ...(ariaControls ? { "aria-controls": ariaControls } : {}) }
	return {
		textContent: text ?? "",
		classList: { added: [], add(name) { this.added.push(name) } },
		getAttribute: (name) => attributes[name] ?? null,
		setAttribute: (name, value) => {
			attributes[name] = String(value)
			tags[name] = String(value)
		},
		attributes,
	}
}

function fakeRoot({ links = [], panes = {} } = {}) {
	return {
		querySelectorAll: (selector) => {
			assert.equal(selector, TABLIST_SELECTOR)
			return links
		},
		getElementById: (id) => panes[id] ?? null,
		querySelector: (selector) => {
			const match = selector.match(/^\[data-pkgmgr-(tab|pane)="(\d+)"\]$/)
			if (!match) return null
			const key = match[1] === "tab" ? "data-pkgmgr-tab" : "data-pkgmgr-pane"
			return (
				links.find((link) => link.attributes?.[key] === match[2]) ??
				Object.values(panes).find(
					(pane) => pane.attributes?.[key] === match[2]
				) ??
				null
			)
		},
	}
}

// ---------------------------------------------------------------------------
// Pure helpers
// ---------------------------------------------------------------------------

test("pkgmgrDetailAssetId matches every inventory detail route only", () => {
	assert.equal(pkgmgrDetailAssetId("/inventory/machine/42"), "42")
	assert.equal(pkgmgrDetailAssetId("/inventory/machine/42/"), "42")
	assert.equal(pkgmgrDetailAssetId("/inventory/netdevice/7"), "7")
	assert.equal(pkgmgrDetailAssetId("/prefix/inventory/machine/9"), "9")
	assert.equal(pkgmgrDetailAssetId("/inventory/machine"), null)
	assert.equal(pkgmgrDetailAssetId("/inventory/machine/42/sections"), null)
	assert.equal(pkgmgrDetailAssetId("/pkgmgr"), null)
	assert.equal(pkgmgrDetailAssetId(""), null)
})

test("isDetailCategoriesCall requires the Detail page expand param", () => {
	assert.equal(
		isDetailCategoriesCall("categories/", { expand: "inventory_sections" }, "42"),
		true
	)
	assert.equal(isDetailCategoriesCall("categories/", {}, "42"), false)
	assert.equal(
		isDetailCategoriesCall("categories/", { expand: "other" }, "42"),
		false
	)
	assert.equal(
		isDetailCategoriesCall("other/", { expand: "inventory_sections" }, "42"),
		false
	)
	assert.equal(
		isDetailCategoriesCall("categories/", { expand: "inventory_sections" }, null),
		false
	)
})

test("injectDetailCategory clones array data and never mutates the input", () => {
	const original = [{ id: 1, name: "Software" }]
	const { data, injected } = injectDetailCategory(original)
	assert.equal(injected, true)
	assert.notEqual(data, original)
	assert.equal(original.length, 1, "input array must not be mutated")
	assert.equal(data.length, 2)
	assert.deepEqual(data[0], { id: 1, name: "Software" })
	const added = data[1]
	assert.equal(added.id, PKGMGR_DETAIL_CATEGORY_ID)
	assert.equal(added.id, 9000, "the category id stays 9000")
	assert.equal(added.name, PKGMGR_DETAIL_CATEGORY_NAME)
	assert.equal(added.is_protected, true)
	assert.deepEqual(added.inventory_sections, [])
})

test("injectDetailCategory clones results payloads and preserves siblings", () => {
	const original = { count: 1, next: null, results: [{ id: 1 }] }
	const { data, injected } = injectDetailCategory(original)
	assert.equal(injected, true)
	assert.notEqual(data, original)
	assert.notEqual(data.results, original.results)
	assert.equal(original.results.length, 1, "input results must not be mutated")
	assert.equal(data.count, 1)
	assert.equal(data.results.length, 2)
	assert.equal(data.results[1].id, PKGMGR_DETAIL_CATEGORY_ID)
})

test("injectDetailCategory is a no-op when the category is already present", () => {
	const original = [{ id: PKGMGR_DETAIL_CATEGORY_ID, name: "x" }]
	const { data, injected } = injectDetailCategory(original)
	assert.equal(injected, false)
	assert.equal(data, original, "same reference returned when not injected")
})

test("injectDetailCategory ignores payloads without a list", () => {
	for (const payload of [null, undefined, {}, { results: "nope" }, 42]) {
		const { data, injected } = injectDetailCategory(payload)
		assert.equal(injected, false, String(payload))
		assert.equal(data, payload)
	}
})

test("injectionMatchesAsset compares ids as strings and fails closed", () => {
	assert.equal(
		injectionMatchesAsset({ injectedAssetId: "42" }, 42),
		true,
		"numeric assetId prop matches the string route id"
	)
	assert.equal(injectionMatchesAsset({ injectedAssetId: "42" }, 7), false)
	assert.equal(injectionMatchesAsset({ injectedAssetId: null }, 42), false)
	assert.equal(injectionMatchesAsset({ injectedAssetId: "42" }, null), false)
	assert.equal(injectionMatchesAsset({ injectedAssetId: "42" }, ""), false)
	assert.equal(injectionMatchesAsset(null, 42), false)
})

// ---------------------------------------------------------------------------
// Response interceptors
// ---------------------------------------------------------------------------

test("the categories response gets a cloned envelope and a cloned payload", async () => {
	const tab = makeTab()
	const coreCategories = [{ id: 1, name: "Software" }]
	const coreBase = { id: 42, osname: "Linux" }
	const client = makeClient((cfg) =>
		cfg.url.includes("categories/") ? coreCategories : coreBase
	)
	const { onRequest, onResponse } = tab.interceptor
	client.interceptors.request.use(onRequest)
	client.interceptors.response.use(onResponse)

	// the Detail page fetches both concurrently, base first here
	await client.get("asset/bases/42/")
	const res = await client.get("categories/", {
		params: { expand: "inventory_sections" },
	})

	assert.equal(tab.state.assetId, "42")
	assert.equal(tab.state.injectedAssetId, "42")
	assert.equal(res.data.length, 2)
	assert.equal(res.data[1].id, PKGMGR_DETAIL_CATEGORY_ID)
	assert.equal(coreCategories.length, 1, "the host array is not mutated")
	assert.notEqual(res.data, coreCategories, "the payload is a new array")
	// the state change is announced instead of being polled for
	assert.ok(tab.events.length >= 2)
})

test("the response ENVELOPE is cloned, not mutated in place", async () => {
	const tab = makeTab()
	const shared = {
		config: {},
		data: [{ id: 1, name: "Software" }],
		status: 200,
		headers: { "x-test": "1" },
	}
	const { onRequest, onResponse } = tab.interceptor
	const config = onRequest({
		url: "categories/",
		params: { expand: "inventory_sections" },
	})
	// a base response is required first: the injection is gated on it
	onResponse({ config: onRequest({ url: "asset/bases/42/", params: {} }), data: { id: 42 } })
	const stamped = { ...shared, config }
	const out = onResponse(stamped)
	assert.notEqual(out, stamped, "a new response object is returned")
	assert.notEqual(out.data, stamped.data, "a new data array is returned")
	assert.equal(stamped.data.length, 1, "the shared response data is untouched")
	assert.equal(out.headers, stamped.headers, "untouched fields keep their value")
	assert.equal(out.status, 200)
})

test("a categories response arriving BEFORE the base waits for it", async () => {
	const tab = makeTab()
	const { onRequest, onResponse } = tab.interceptor
	const baseConfig = onRequest({ url: "asset/bases/42/", params: {} })
	const catConfig = onRequest({
		url: "categories/",
		params: { expand: "inventory_sections" },
	})
	const pending = onResponse({ config: catConfig, data: [{ id: 1 }], status: 200 })
	// the base response lands afterwards and releases the waiting response
	const settled = onResponse({ config: baseConfig, data: { id: 42 }, status: 200 })
	void settled
	const out = await pending
	assert.equal(out.data.length, 2)
	assert.equal(out.data[1].id, PKGMGR_DETAIL_CATEGORY_ID)
})

test("a categories response without a base gives up after the bounded wait", async () => {
	const tab = makeTab({ options: { baseWaitMs: 5 } })
	const { onRequest, onResponse } = tab.interceptor
	const catConfig = onRequest({
		url: "categories/",
		params: { expand: "inventory_sections" },
	})
	const out = await onResponse({
		config: catConfig,
		data: [{ id: 1 }],
		status: 200,
	})
	assert.equal(out.data.length, 1, "no injection without a recorded base")
	assert.equal(tab.state.injectedAssetId, null)
	assert.ok(BASE_WAIT_MS >= 1000, "the production wait is a documented bound")
})

test("only the Detail page's own categories call is touched", async () => {
	const tab = makeTab()
	const client = makeClient(() => [{ id: 1 }])
	client.interceptors.request.use(tab.interceptor.onRequest)
	client.interceptors.response.use(tab.interceptor.onResponse)
	await client.get("asset/bases/42/")

	const withoutExpand = await client.get("categories/", { params: {} })
	assert.equal(withoutExpand.data.length, 1)
	const otherExpand = await client.get("categories/", {
		params: { expand: "other" },
	})
	assert.equal(otherExpand.data.length, 1)
	const otherEndpoint = await client.get("templates/1/", {
		params: { expand: "inventory_sections" },
	})
	assert.equal(otherEndpoint.data.length, 1)
})

test("a stale response for a previous asset is never injected", async () => {
	const tab = makeTab({ pathname: "/inventory/machine/42" })
	const { onRequest, onResponse } = tab.interceptor
	const baseConfig = onRequest({ url: "asset/bases/42/", params: {} })
	onResponse({ config: baseConfig, data: { id: 42 }, status: 200 })
	const catConfig = onRequest({
		url: "categories/",
		params: { expand: "inventory_sections" },
	})
	// the user navigated away before the URL response came back
	tab.setPath("/inventory/machine/43")
	const out = onResponse({ config: catConfig, data: [{ id: 1 }], status: 200 })
	assert.equal(out.data.length, 1)
	assert.equal(tab.state.injectedAssetId, null)
})

test("the permission gate fails closed for denied and failing checks", async () => {
	for (const checkPermissions of [
		() => false,
		() => Promise.resolve(false),
		() => {
			throw new Error("permission lookup exploded")
		},
	]) {
		const tab = makeTab({ options: { checkPermissions } })
		const { onRequest, onResponse } = tab.interceptor
		const baseConfig = onRequest({ url: "asset/bases/42/", params: {} })
		onResponse({ config: baseConfig, data: { id: 42 }, status: 200 })
		const catConfig = onRequest({
			url: "categories/",
			params: { expand: "inventory_sections" },
		})
		const out = await onResponse({ config: catConfig, data: [{ id: 1 }], status: 200 })
		assert.equal(out.data.length, 1, "denied users get no synthetic tab")
		assert.equal(tab.state.injectedAssetId, null)
	}
})

test("an async permission grant still injects", async () => {
	const tab = makeTab({ options: { checkPermissions: () => Promise.resolve(true) } })
	const { onRequest, onResponse } = tab.interceptor
	const baseConfig = onRequest({ url: "asset/bases/42/", params: {} })
	onResponse({ config: baseConfig, data: { id: 42 }, status: 200 })
	const catConfig = onRequest({
		url: "categories/",
		params: { expand: "inventory_sections" },
	})
	const out = await onResponse({ config: catConfig, data: [{ id: 1 }], status: 200 })
	assert.equal(out.data.length, 2)
})

test("requests that are not the Detail page pass through untouched", () => {
	const tab = makeTab({ pathname: "/pkgmgr" })
	const config = { url: "asset/bases/42/", params: { a: 1 }, signal: "s" }
	const out = tab.interceptor.onRequest(config)
	assert.equal(out, config)
	assert.equal(out.__pkgmgrDetail, undefined, "no stamp outside a detail route")
	assert.equal(out.signal, "s")
	assert.deepEqual(out.params, { a: 1 })
})

// ---------------------------------------------------------------------------
// installDetailTab
// ---------------------------------------------------------------------------

test("installDetailTab wires the interceptor chain once and composes", () => {
	const client = makeClient(() => [])
	assert.equal(installDetailTab({ http: client }), true)
	assert.equal(installDetailTab({ http: client }), false, "installed only once")

	// no axios interceptor chain on the host object
	assert.equal(installDetailTab({ http: { get: () => {} } }), false)
	assert.equal(installDetailTab(undefined), false)
	assert.equal(installDetailTab({}), false)
})

test("installDetailTab appends to a chain installed by another extension", async () => {
	const seen = []
	const client = makeClient(() => [{ id: 1 }])
	// another extension's interceptor, installed first
	client.interceptors.response.use((response) => {
		seen.push(response.data.length)
		return response
	})
	assert.equal(installDetailTab({ http: client }), true)
	await client.get("asset/bases/42/")
	await client.get("categories/", { params: { expand: "inventory_sections" } })
	assert.deepEqual(seen, [1, 1], "the other extension sees the original payload")
})

test("the pane-hide rules key on the data attribute, not the class", () => {
	assert.equal(PKGMGR_PANE_HIDE_CSS.length, 2)
	for (const rule of PKGMGR_PANE_HIDE_CSS) {
		assert.match(rule, /\[data-pkgmgr-pane\]/, rule)
		assert.match(rule, /pkgmgr-ext-mount/, rule)
	}
})

// ---------------------------------------------------------------------------
// Fail-closed tab identification
// ---------------------------------------------------------------------------

test("findUniqueCategoryTab requires exactly one exact-name match", () => {
	const pane1 = fakeElement({})
	const one = fakeRoot({
		links: [fakeElement({ text: "Software" }), fakeElement({ text: PKGMGR_DETAIL_CATEGORY_NAME, ariaControls: "p1" })],
		panes: { p1: pane1 },
	})
	assert.equal(findUniqueCategoryTab(one).pane, pane1)

	const none = fakeRoot({ links: [fakeElement({ text: "Software" })] })
	assert.equal(findUniqueCategoryTab(none), null)

	// duplicates (e.g. an operator-created category with the same name) fail
	// closed: neither tab is claimed
	const duplicates = fakeRoot({
		links: [
			fakeElement({ text: PKGMGR_DETAIL_CATEGORY_NAME, ariaControls: "p1" }),
			fakeElement({ text: PKGMGR_DETAIL_CATEGORY_NAME, ariaControls: "p2" }),
		],
		panes: { p1: fakeElement({}), p2: fakeElement({}) },
	})
	assert.equal(findUniqueCategoryTab(duplicates), null)

	// a near match (extra whitespace) is trimmed, a prefix is not a match
	const trimmed = fakeRoot({
		links: [fakeElement({ text: `  ${PKGMGR_DETAIL_CATEGORY_NAME}  `, ariaControls: "p1" })],
		panes: { p1: fakeElement({}) },
	})
	assert.ok(findUniqueCategoryTab(trimmed))
	const prefixed = fakeRoot({
		links: [fakeElement({ text: `${PKGMGR_DETAIL_CATEGORY_NAME} 2`, ariaControls: "p1" })],
		panes: { p1: fakeElement({}) },
	})
	assert.equal(findUniqueCategoryTab(prefixed), null)
})

test("findUniqueCategoryTab fails closed without a pane or aria-controls", () => {
	const noPane = fakeRoot({
		links: [fakeElement({ text: PKGMGR_DETAIL_CATEGORY_NAME, ariaControls: "p1" })],
		panes: {},
	})
	assert.equal(findUniqueCategoryTab(noPane), null)

	const noAria = fakeRoot({
		links: [fakeElement({ text: PKGMGR_DETAIL_CATEGORY_NAME })],
		panes: { p1: fakeElement({}) },
	})
	assert.equal(findUniqueCategoryTab(noAria), null)

	// a broken document must not throw into the host application
	const broken = {
		querySelectorAll: () => {
			throw new Error("boom")
		},
	}
	assert.equal(findUniqueCategoryTab(broken), null)
})

test("markCategoryTab sets the 9000 markers and the pane class", () => {
	const button = fakeElement({ text: PKGMGR_DETAIL_CATEGORY_NAME })
	const pane = fakeElement({})
	markCategoryTab(button, pane)
	assert.equal(button.attributes["data-pkgmgr-tab"], "9000")
	assert.equal(pane.attributes["data-pkgmgr-pane"], "9000")
	assert.deepEqual(pane.classList.added, ["pkgmgr-ext-pane"])
	// marked tabs are found again without re-reading the label
	const root = fakeRoot({ links: [button], panes: { p1: pane } })
	assert.equal(findMarkedTab(root).button, button)
})

test("findMarkedTab needs both markers", () => {
	const button = fakeElement({})
	const pane = fakeElement({})
	button.setAttribute("data-pkgmgr-tab", "9000")
	const root = fakeRoot({ links: [button], panes: { p1: pane } })
	assert.equal(findMarkedTab(root), null, "no pane marker -> no claim")
})

test("replaceTabLabel only overwrites a label this extension owns", () => {
	const button = fakeElement({ text: PKGMGR_DETAIL_CATEGORY_NAME })
	assert.equal(replaceTabLabel(button, "Paket-Manager"), true)
	assert.equal(button.textContent, "Paket-Manager")
	// a locale change replaces the label we applied
	assert.equal(replaceTabLabel(button, "Gestionnaires", PKGMGR_DETAIL_CATEGORY_NAME, "Paket-Manager"), true)
	assert.equal(button.textContent, "Gestionnaires")
	// someone else's label is never clobbered
	assert.equal(replaceTabLabel(button, "Mine", PKGMGR_DETAIL_CATEGORY_NAME, "other"), false)
	assert.equal(button.textContent, "Gestionnaires")
})
