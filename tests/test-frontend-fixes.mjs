// Regression tests for the pkgmgr frontend fixes.
// Run with: node tests/test-frontend-fixes.mjs
//
// The frontend files are native ES modules. lib/assetTab.js statically imports
// lib/detailTab.js, exactly as the console loads them, so the whole extension
// directory is mirrored into a temp tree (with its package.json marking the
// files as ES modules) instead of copying single files flat; Node then
// resolves the same relative specifiers the browser does. The small Vue/api
// harness below supplies only the surfaces used by methods.
import assert from "node:assert/strict"
import { execFileSync } from "node:child_process"
import { cpSync, mkdirSync, readdirSync, readFileSync, rmSync } from "node:fs"
import { dirname, join } from "node:path"
import { fileURLToPath, pathToFileURL } from "node:url"

import { LatestRequestGate } from "../pkgmgr/frontend/pkgmgr/lib/request.js"

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..")
const FRONTEND = join(ROOT, "pkgmgr", "frontend", "pkgmgr")
const TMP = join(ROOT, "tests", ".tmp-frontend-fixes")
mkdirSync(TMP, { recursive: true })

// Globals used by plugin.js/detailTab.js and by a few component methods.
globalThis.window = {
	location: { pathname: "/" },
	OCS_EXTENSIONS: {},
	confirm: () => true,
}
globalThis.document = {
	getElementById: () => null,
	createElement: () => ({}),
	head: { appendChild: () => {} },
	querySelectorAll: () => [],
}
const storage = new Map()
globalThis.localStorage = {
	getItem: (key) => (storage.has(key) ? storage.get(key) : null),
	setItem: (key, value) => storage.set(key, String(value)),
	removeItem: (key) => storage.delete(key),
	clear: () => storage.clear(),
}

// Mirror the extension directory once so the modules resolve their relative
// imports (lib/assetTab.js -> lib/detailTab.js) exactly as the console does.
// The copied package.json marks the .js files as ES modules.
const TREE = join(TMP, "tree")
cpSync(FRONTEND, TREE, { recursive: true })

// plugin.js registers on the window object that exists when it is first
// evaluated, and Node caches the module. A test that needs to observe
// registration against its own window therefore imports a private copy.
async function importFreshPlugin() {
	const { writeFileSync } = await import("node:fs")
	const unique = join(TMP, "plugin-fresh-" + Date.now() + "-" + (freshPluginCount++) + ".js")
	writeFileSync(unique, readFileSync(join(TREE, "plugin.js"), "utf8"))
	return import(pathToFileURL(unique).href)
}
let freshPluginCount = 0

const moduleCache = new Map()
async function loadFrontend(relativePath) {
	if (moduleCache.has(relativePath)) return moduleCache.get(relativePath)
	const promise = import(pathToFileURL(join(TREE, relativePath)).href)
	moduleCache.set(relativePath, promise)
	return promise
}

function makeApi(overrides = {}) {
	return Object.assign(
		{
			getComponent: (name) => ({ name }),
			importModule: async (path) =>
				loadFrontend(path.replace(/^\/extensions\/pkgmgr\//, "")),
			hasPermissions: () => true,
			http: { get: async () => ({ data: {} }) },
			withBase: (path) => path,
			mergeI18n: () => {},
			addRoute: () => {},
			addMenuItem: () => {},
			registerSlot: () => {},
		},
		overrides
	)
}

function instantiate(component, { data = {}, props = {}, mocks = {} } = {}) {
	const ctx = {
		...(component.data ? component.data() : {}),
		...props,
		...data,
	}
	ctx.$t = (key, params) =>
		params ? `${key} ${JSON.stringify(params)}` : key
	ctx.$te = () => false
	ctx.$i18n = { locale: "en" }
	ctx.$nextTick = (fn) => Promise.resolve().then(fn)
	ctx.$router = { push: () => {}, replace: () => {} }
	ctx.$route = { query: {} }
	ctx.$refs = { jobModal: { open: () => {} }, retryModal: { open: () => {} } }
	ctx.$emit = () => {}
	for (const [name, fn] of Object.entries(component.methods || {})) {
		ctx[name] = fn.bind(ctx)
	}
	for (const [name, definition] of Object.entries(component.computed || {})) {
		if (typeof definition === "function") {
			Object.defineProperty(ctx, name, {
				configurable: true,
				get: () => definition.call(ctx),
			})
		} else {
			Object.defineProperty(ctx, name, {
				configurable: true,
				get: () => definition.get.call(ctx),
				set: (value) => definition.set.call(ctx, value),
			})
		}
	}
	Object.assign(ctx, mocks)
	// The abort/generation gates live in non-reactive instance fields that
	// created() builds; created() itself is not run here because several
	// components load data from it. Create the gates the same way Vue would
	// so the load methods can be exercised directly.
	ctx.gate = new LatestRequestGate()
	ctx.automationGate = new LatestRequestGate()
	// Components now GET through $api.http, the shared axios client, so that
	// the abort signal reaches the request. The core builds $api.generic on
	// top of exactly that client (generic.get(r, q) ===
	// http.get(r, {params: q}).then(r => r.data)), so model the relationship
	// in reverse: stubs keep speaking the generic service and record
	// generic.calls, and the components see the axios response envelope.
	if (ctx.$api?.generic && !ctx.$api.http) {
		const generic = ctx.$api.generic
		ctx.$api = {
			...ctx.$api,
			http: {
				get: (url, config = {}) =>
					Promise.resolve(generic.get(url, config.params ?? {})).then(
						(data) => ({ data, status: 200, headers: {} })
					),
			},
		}
	}
	return ctx
}

function httpError(status, data = { detail: `HTTP ${status}` }) {
	const error = new Error(`HTTP ${status}`)
	error.response = { status, data }
	return error
}

function makeGeneric(handlers = {}) {
	const calls = []
	async function invoke(method, url, arg) {
		calls.push({ method, url, arg })
		const handler = handlers[method]
		if (typeof handler === "function") return handler(url, arg, calls)
		if (handler && typeof handler === "object") {
			const value = Object.prototype.hasOwnProperty.call(handler, url)
				? handler[url]
				: handler.default
			if (typeof value === "function") return value(url, arg)
			if (value && value.__throw) throw value.error
			return value
		}
		return undefined
	}
	return {
		calls,
		get: (url, arg) => invoke("get", url, arg),
		post: (url, arg) => invoke("post", url, arg),
		patch: (url, arg) => invoke("patch", url, arg),
		delete: (url, arg) => invoke("delete", url, arg),
	}
}

function deferred() {
	let resolve
	let reject
	const promise = new Promise((res, rej) => {
		resolve = res
		reject = rej
	})
	return { promise, resolve, reject }
}

const flush = () => new Promise((resolve) => setImmediate(resolve))

const tests = []
function test(name, fn) {
	tests.push({ name, fn })
}

async function component(relativePath, api = makeApi()) {
	const module = await loadFrontend(relativePath)
	return module.createComponent(api)
}

async function modalContext(generic, props = {}) {
	const comp = await component("components/PkgJobModal.js")
	return instantiate(comp, {
		props: { type: "install", packageId: "pkg", manager: "apt", ...props },
		mocks: { $api: { generic } },
	})
}

// ---------------------------------------------------------------------------
// Syntax, locales, and pure helpers
// ---------------------------------------------------------------------------

test("all frontend JavaScript parses and locale keys stay parallel", async () => {
	for (const relativePath of [
		"plugin.js",
		"lib/csvExport.js",
		"lib/format.js",
		"lib/assetTab.js",
		"lib/detailTab.js",
		"lib/request.js",
		"lib/updateCheck.js",
		"lib/version.js",
		"components/PkgAssetSlot.js",
		"components/PkgDashboard.js",
		"components/PkgInstalledTable.js",
		"components/PkgJobModal.js",
		"components/PkgJobs.js",
		"components/PkgPage.js",
		"components/PkgRepositories.js",
		"components/PkgSchedule.js",
		"components/PkgSearch.js",
		"components/PkgSettingsPanel.js",
	]) {
		execFileSync(process.execPath, ["--input-type=module", "--check"], {
			input: readFileSync(join(FRONTEND, relativePath), "utf8"),
		})
	}
	execFileSync(process.execPath, [join(ROOT, "tests", "verify_locales.mjs")], {
		stdio: "pipe",
	})
})

test("core Datatable, PATCH, and job-refresh conventions are preserved", async () => {
	for (const relativePath of [
		"components/PkgInstalledTable.js",
		"components/PkgJobs.js",
	]) {
		assert.ok(
			readFileSync(join(FRONTEND, relativePath), "utf8").includes(
				"v-slot:cell(firstActions)"
			),
			relativePath
		)
	}
	for (const relativePath of [
		"components/PkgSchedule.js",
		"components/PkgSettingsPanel.js",
	]) {
		assert.ok(
			readFileSync(join(FRONTEND, relativePath), "utf8").includes(
				"this.$api.generic.patch"
			),
			relativePath
		)
	}
	assert.ok(
		readFileSync(join(FRONTEND, "components/PkgJobs.js"), "utf8").includes(
			"post(`/pkgmgr/jobs/${row.id}/refresh/`)"
		)
	)
})

test("formatHour normalizes scheduler values and parsePositiveIdList is strict", async () => {
	const { formatHour, parsePositiveIdList, formatApiError } = await loadFrontend(
		"lib/format.js"
	)
	assert.equal(formatHour("02:00:00"), "02:00")
	assert.equal(formatHour("14:30"), "14:30")
	assert.equal(formatHour(2), "02:00")
	assert.equal(formatHour(null), "-")
	assert.deepEqual(parsePositiveIdList("1, 2"), { ids: [1, 2], invalid: [] })
	assert.deepEqual(parsePositiveIdList("1, 1").ids, [1, 1])
	for (const bad of [
		"1abc",
		"2.5",
		"-3",
		"0",
		"9007199254740992",
		"9007199254740993",
		"0009007199254740993",
	]) {
		assert.deepEqual(parsePositiveIdList(bad).ids, [], bad)
		assert.deepEqual(parsePositiveIdList(bad).invalid, [bad], bad)
	}
	assert.deepEqual(parsePositiveIdList(String(Number.MAX_SAFE_INTEGER)).ids, [
		Number.MAX_SAFE_INTEGER,
	])
	assert.deepEqual(parsePositiveIdList(Number.MAX_SAFE_INTEGER).ids, [
		Number.MAX_SAFE_INTEGER,
	])
	assert.deepEqual(parsePositiveIdList(Number.MAX_SAFE_INTEGER + 1).ids, [])
	assert.equal(formatApiError({ response: { data: { detail: "readable" } } }), "readable")
	const limitDetail = "manual request resolves 501 assets; the synchronous limit is 500"
	assert.equal(
		formatApiError(httpError(413, { detail: limitDetail, limit: 500, target_count: 501 })),
		limitDetail
	)
})

test("schedule scope is edited in a popup on a draft, not in the card", async () => {
	const comp = await component("components/PkgSchedule.js")
	const ctx = instantiate(comp)
	ctx.settings.auto_upgrade_scope_type = "machine"
	ctx.settings.auto_upgrade_scope_ids = [4, 7]

	// opening starts from the applied scope and changes nothing yet
	ctx.openScopeModal()
	assert.equal(ctx.scopeModal, true)
	assert.equal(ctx.scopeDraftType, "machine")
	assert.deepEqual(ctx.scopeDraftIds, [4, 7])

	// editing the draft leaves the applied scope alone
	ctx.scopeDraftIds = [4, 7, 9]
	assert.deepEqual(ctx.settings.auto_upgrade_scope_ids, [4, 7])

	// cancelling throws the draft away
	ctx.cancelScope()
	assert.equal(ctx.scopeModal, false)
	assert.deepEqual(ctx.settings.auto_upgrade_scope_ids, [4, 7])

	// applying replaces the applied scope and closes the popup
	ctx.openScopeModal()
	ctx.scopeDraftIds = [4, 7, 9]
	ctx.applyScope()
	assert.equal(ctx.scopeModal, false)
	assert.deepEqual(ctx.settings.auto_upgrade_scope_ids, [4, 7, 9])

	// the card only shows a summary, never the raw id list
	ctx.$t = (key, params) =>
		params ? `${key}|${Object.values(params).join(",")}` : key
	assert.equal(ctx.scopeSummary, "pkgmgr.scope_summary|pkgmgr.target_machine,3")
	ctx.settings.auto_upgrade_scope_ids = []
	assert.equal(ctx.scopeSummary, "pkgmgr.scope_summary_empty|pkgmgr.target_machine")
})

test("schedule scope popup enforces the single and nonempty rules", async () => {
	const comp = await component("components/PkgSchedule.js")
	const ctx = instantiate(comp)
	ctx.settings.auto_upgrade_enabled = false

	// one asset group is a single-select scope
	ctx.scopeDraftType = "asset_group"
	ctx.scopeDraftIds = [2, 3]
	ctx.applyScope()
	assert.equal(ctx.scopeModal, false)
	assert.equal(ctx.scopeError, "pkgmgr.target_single_exactly_one")
	assert.deepEqual(ctx.settings.auto_upgrade_scope_ids, [])

	// several asset groups are, but only with the multi type
	assert.deepEqual(ctx.settings.auto_upgrade_scope_ids, [])
	ctx.scopeDraftType = "multi_group"
	ctx.scopeDraftIds = [2, 3]
	ctx.applyScope()
	assert.equal(ctx.scopeError, null)
	assert.deepEqual(ctx.settings.auto_upgrade_scope_ids, [2, 3])
	assert.equal(ctx.settings.auto_upgrade_scope_type, "multi_group")

	// switching namespace drops the selection: ids are not tag values
	ctx.scopeDraftType = "machine"
	ctx.scopeDraftIds = [2, 3, 4]
	ctx.scopeDraftType = "tag"
	ctx.onScopeDraftTypeChange()
	assert.deepEqual(ctx.scopeDraftIds, [])

	// an enabled schedule needs a nonempty scope
	ctx.settings.auto_upgrade_enabled = true
	ctx.scopeDraftIds = []
	ctx.applyScope()
	assert.equal(ctx.scopeModal, false)
	assert.equal(ctx.scopeError, "pkgmgr.schedule_scope_required")

	// a tag scope holds tag VALUES (strings), one for "tag"
	ctx.scopeDraftType = "tag"
	ctx.scopeDraftIds = ["prod"]
	ctx.applyScope()
	assert.equal(ctx.scopeModal, false)
	assert.equal(ctx.scopeError, null)
	assert.equal(ctx.settings.auto_upgrade_scope_type, "tag")
	assert.deepEqual(ctx.settings.auto_upgrade_scope_ids, ["prod"])

	// and two tags need the multi type
	ctx.scopeDraftIds = ["prod", "lab"]
	ctx.applyScope()
	assert.equal(ctx.scopeError, "pkgmgr.target_single_exactly_one")
	ctx.scopeDraftType = "multi_tag"
	ctx.applyScope()
	assert.equal(ctx.scopeError, null)
	assert.deepEqual(ctx.settings.auto_upgrade_scope_ids, ["prod", "lab"])

	// a single asset group still applies through the same path
	ctx.scopeDraftType = "asset_group"
	ctx.scopeDraftIds = [5]
	ctx.applyScope()
	assert.equal(ctx.scopeError, null)
	assert.deepEqual(ctx.settings.auto_upgrade_scope_ids, [5])
})

test("schedule card offers the popup button and renders it as a dialog", async () => {
	const source = readFileSync(
		join(FRONTEND, "components/PkgSchedule.js"),
		"utf8"
	)
	assert.match(source, /@click="openScopeModal"/)
	assert.match(source, /v-if="scopeModal"/)
	assert.match(source, /role="dialog"/)
	// the picker lives in the popup, driven by the draft
	assert.match(source, /v-model="scopeDraftIds"/)
	assert.match(source, /:type="scopeDraftType"/)
	// the card itself no longer binds the picker to the saved settings
	assert.doesNotMatch(source, /v-model="settings\.auto_upgrade_scope_ids"/)
})

test("every component template compiles", async () => {
	// The components ship their template as a string, so a broken tag or a
	// stray quote only fails in the browser. Compile them here with the same
	// compiler the core frontend uses; skip when the vendor tree is absent
	// (a bare checkout without node_modules).
	const compilerPath = join(
		ROOT,
		"vendor/OCSInventory-Server-Frontend-Rework/node_modules/@vue/compiler-dom/dist/compiler-dom.cjs.js"
	)
	let compile
	try {
		;({ compile } = await import(pathToFileURL(compilerPath).href))
	} catch {
		process.stdout.write("  skip - @vue/compiler-dom not installed\n")
		return
	}
	const dir = join(FRONTEND, "components")
	const files = readdirSync(dir).filter((name) => name.endsWith(".js"))
	assert.ok(files.length > 10, "the component directory was found")
	for (const name of files) {
		const mod = await loadFrontend(`components/${name}`)
		if (typeof mod.createComponent !== "function") continue
		const comp = await mod.createComponent(makeApi())
		if (!comp.template) continue
		assert.doesNotThrow(
			() => compile(comp.template),
			`${name} template compiles`
		)
	}
})

// ---------------------------------------------------------------------------
// Installed table and request staleness
// ---------------------------------------------------------------------------

const INSTALLED_ROWS = [
	{
		id: 1,
		asset: 7,
		asset_name: "PPMX",
		manager: "winget",
		package_id: "Microsoft.Edge",
		name: "Microsoft Edge",
		installed_version: "159.0.4402.78",
		available_version: "160.0.0.0",
		is_upgradable: true,
		scope: "machine",
	},
	{
		id: 2,
		asset: 8,
		asset_name: "PPNB100",
		manager: "winget",
		package_id: "Microsoft.Edge",
		name: "Microsoft Edge",
		installed_version: "159.0.4402.78",
		available_version: "160.0.0.0",
		is_upgradable: true,
		scope: "machine",
	},
]

test("installed machine column lists one clickable link per machine", async () => {
	const generic = makeGeneric({
		get: async () => ({ results: INSTALLED_ROWS, next: null }),
	})
	const comp = await component("components/PkgInstalledTable.js")
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })
	await ctx.load()

	// the (s) column replaced the plain machine column and keeps the order
	const header = ctx.rowheader
	assert.equal(header.includes("assets_label"), true)
	assert.equal(header.includes("asset_name"), false)
	// a grouped row carries every machine, so each name can be clicked
	assert.deepEqual(ctx.rowdata[0].machines, [
		{ id: 7, name: "PPMX" },
		{ id: 8, name: "PPNB100" },
	])
	assert.equal(ctx.rowdata[0].assets_label, "PPMX, PPNB100")
	assert.equal(ctx.rowdata[0].asset_name, "PPMX, PPNB100")
	// the column set is fixed, so the positional width CSS stays correct
	assert.equal(ctx.rowheader.length, 10)
	assert.equal(ctx.rowheader[4], "is_upgradable")
	assert.equal(ctx.rowheader[5], "manager")
	assert.equal(ctx.rowheader[7], "assets_label")
})

test("clicking a machine narrows the table to that machine and can be undone", async () => {
	const generic = makeGeneric({
		get: async () => ({ results: INSTALLED_ROWS, next: null }),
	})
	const comp = await component("components/PkgInstalledTable.js")
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })
	await ctx.load()
	assert.equal(generic.calls.at(-1).arg.asset, undefined)

	ctx.filterByAsset({ id: 7, name: "PPMX" })
	await flush()
	assert.deepEqual(ctx.assetFilter, { id: 7, name: "PPMX" })
	assert.equal(generic.calls.at(-1).arg.asset, 7)

	// a second click on the same machine removes the drilldown again
	ctx.filterByAsset({ id: 7, name: "PPMX" })
	await flush()
	assert.equal(ctx.assetFilter, null)
	assert.equal(generic.calls.at(-1).arg.asset, undefined)

	// an unusable id never triggers a request
	const before = generic.calls.length
	ctx.filterByAsset({ id: 0, name: "broken" })
	ctx.filterByAsset(null)
	await flush()
	assert.equal(generic.calls.length, before)
})

test("installed table keeps the machine drilldown when the search changes", async () => {
	const generic = makeGeneric({
		get: async () => ({ results: INSTALLED_ROWS, next: null }),
	})
	const comp = await component("components/PkgInstalledTable.js")
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })
	ctx.assetFilter = { id: 8, name: "PPNB100" }
	ctx.search = "edge"
	await ctx.load()
	const call = generic.calls.at(-1).arg
	assert.equal(call.asset, 8)
	assert.equal(call.search, "edge")
})

test("installed table renders the column geometry and a fixed column set", async () => {
	const source = readFileSync(
		join(FRONTEND, "components/PkgInstalledTable.js"),
		"utf8"
	)
	// the core Datatable has no per-column width, so the widths are CSS
	assert.match(source, /columnCss/, "the geometry CSS is rendered")
	assert.match(source, /\.pkgmgr-installed-dt table thead th:nth-child\(5\)/)
	// upgradable: narrow and centred
	assert.match(
		source,
		/th:nth-child\(5\),[\s\S]{0,200}width: 5\.5rem;[\s\S]{0,120}text-align: center;/
	)
	// manager: 80% of its previous size
	assert.match(
		source,
		/th:nth-child\(6\),[\s\S]{0,240}font-size: 0\.8em;/
	)
	// machines: the widest column of the two
	assert.match(source, /th:nth-child\(8\),[\s\S]{0,160}width: 26%;/)
	// positional widths only work with a column set the user cannot hide
	assert.match(source, /:canshowhide="false"/)
})

test("installed row actions target row.asset, never the search term", async () => {
	const comp = await component("components/PkgInstalledTable.js")
	const ctx = instantiate(comp, { data: { search: "999" } })
	let opened = false
	ctx.$refs.jobModal.open = () => {
		opened = true
	}
	ctx.openActionModal(
		{ asset: 5, package_id: "pkg", manager: "apt", close_before_install: false },
		"upgrade"
	)
	await flush()
	assert.deepEqual(ctx.fixedTarget, { type: "machine", ids: [5] })
	assert.equal(ctx.search, "999")
	assert.equal(opened, true)
})

test("installed search queries the server and finds packages, not just machines", async () => {
	const generic = makeGeneric({
		get: async () => ({
			results: [
				{
					id: 1,
					asset: 7,
					asset_name: "PPMX",
					manager: "winget",
					package_id: "Microsoft.Edge",
					name: "Microsoft Edge",
					installed_version: "159.0.4402.78",
					available_version: "",
					is_upgradable: false,
					scope: "machine",
				},
				{
					id: 2,
					asset: 8,
					asset_name: "PPNB100",
					manager: "winget",
					package_id: "Microsoft.Edge",
					name: "Microsoft Edge",
					installed_version: "159.0.4402.78",
					available_version: "",
					is_upgradable: false,
					scope: "machine",
				},
			],
			next: null,
		}),
	})
	const comp = await component("components/PkgInstalledTable.js")
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })

	// no term yet: no search parameter is sent
	await ctx.load()
	assert.equal(generic.calls.at(-1).arg.search, undefined)

	// the term goes to the API (which matches id/name/version/provider/machine)
	ctx.search = "  edge 4402 "
	await ctx.load()
	assert.equal(generic.calls.at(-1).arg.search, "edge 4402")
	assert.equal(ctx.searchActive, true)
	assert.equal(ctx.rowdata.length, 1, "grouped into one package row")
	assert.equal(ctx.machineCount, 2, "two machines behind that row")
	assert.equal(ctx.searchTerm, "edge 4402")
})

test("installed search debounces typing and groups locally without refetching", async () => {
	let calls = 0
	const generic = makeGeneric({
		get: async () => {
			calls += 1
			return {
				results: [
					{
						id: 1,
						asset: 3,
						asset_name: "PPNB100",
						manager: "winget",
						package_id: "Pkg.A",
						installed_version: "1",
						is_upgradable: false,
					},
					{
						id: 2,
						asset: 4,
						asset_name: "PPMX",
						manager: "winget",
						package_id: "Pkg.B",
						installed_version: "1",
						is_upgradable: false,
					},
				],
				next: null,
			}
		},
	})
	const comp = await component("components/PkgInstalledTable.js")
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })
	await ctx.load()
	assert.equal(calls, 1)
	assert.equal(ctx.rowdata.length, 2)
	assert.equal(ctx.machineCount, 2)

	// toggling the grouping is a local view change, not a request
	ctx.groupByPackage = false
	assert.equal(calls, 1, "no request for a pure display toggle")
	assert.equal(ctx.rowdata.length, 2)
	assert.equal(ctx.machineCount, 2)

	// three keystrokes in quick succession produce one request
	ctx.search = "a"
	ctx.queueSearch()
	ctx.search = "ab"
	ctx.queueSearch()
	ctx.search = "abc"
	ctx.queueSearch()
	assert.equal(calls, 1)
	await new Promise((resolve) => setTimeout(resolve, 600))
	assert.equal(calls, 2, "debounced to a single search")

	// clearing the box drops the term and reloads
	ctx.searchTimer = null
	ctx.search = "abc"
	await ctx.clearSearch()
	assert.equal(ctx.search, "")
	assert.equal(calls, 3)
	assert.equal(generic.calls.at(-1).arg.search, undefined)
})

test("installed table collapses identical packages into one machine line", async () => {
	const comp = await component("components/PkgInstalledTable.js")
	const base = {
		manager: "winget",
		package_id: "Microsoft.Edge",
		name: "Microsoft Edge",
		available_version: "",
		is_upgradable: false,
		scope: "machine",
		source: "winget",
	}
	const states = [
		{ ...base, id: 1, asset: 3, asset_name: "PPNB100", installed_version: "159.0.4402.78" },
		{ ...base, id: 2, asset: 1, asset_name: "Hyper-V2025-1", installed_version: "159.0.4402.78" },
		{ ...base, id: 3, asset: 4, asset_name: "PPMX", installed_version: "159.0.4402.78" },
		// an older build on another machine stays its own row
		{ ...base, id: 4, asset: 1, asset_name: "Hyper-V2025-1", installed_version: "158.0.4400.11" },
	]
	const generic = makeGeneric({
		get: (url) => (url === "/pkgmgr/installed/" ? { results: states, next: null } : undefined),
	})
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })
	await ctx.load()
	assert.equal(ctx.rowdata.length, 2)
	const grouped = ctx.rowdata.find((row) => row.installed_version === "159.0.4402.78")
	assert.equal(grouped.asset_name, "Hyper-V2025-1, PPMX, PPNB100")
	assert.deepEqual(grouped.asset_ids, [1, 4, 3])
	assert.equal(grouped.machine_count, 3)
	assert.equal(grouped.asset, 1)

	// the row action targets every machine in the group
	ctx.$refs.jobModal.open = () => {}
	ctx.openActionModal(grouped, "upgrade")
	await flush()
	assert.deepEqual(ctx.fixedTarget, { type: "machine", ids: [1, 4, 3] })

	// turning the grouping off restores one row per machine
	ctx.groupByPackage = false
	await ctx.load()
	assert.equal(ctx.rowdata.length, 4)
	assert.equal(ctx.rowdata[0].machine_count, 1)
})

test("installed pagination ignores stale responses", async () => {
	const first = deferred()
	const second = deferred()
	let call = 0
	const generic = makeGeneric({
		get: () => (++call === 1 ? first.promise : second.promise),
	})
	const comp = await component("components/PkgInstalledTable.js")
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })
	const oldLoad = ctx.load()
	const newLoad = ctx.load()
	second.resolve({
		results: [{ asset: 2, package_id: "new", is_upgradable: false }],
		next: null,
	})
	await newLoad
	first.resolve({
		results: [{ asset: 1, package_id: "old", is_upgradable: false }],
		next: null,
	})
	await oldLoad
	assert.equal(ctx.rowdata.length, 1)
	assert.equal(ctx.rowdata[0].package_id, "new")
})

test("installed-table pagination exposes its hard-cap truncation", async () => {
	let page = 0
	const generic = makeGeneric({
		get: async () => {
			// every page must carry distinct packages, otherwise the grouping
			// correctly collapses the repeated rows into one line
			const base = page++ * 500
			return {
				results: Array.from({ length: 500 }, (_, id) => ({
					asset: id + 1,
					package_id: `pkg-${base + id}`,
					is_upgradable: false,
				})),
				next: "next-page",
			}
		},
	})
	const comp = await component("components/PkgInstalledTable.js")
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })
	await ctx.load()
	assert.equal(ctx.truncated, true)
	assert.equal(ctx.rowdata.length, 20000)
	assert.equal(generic.calls.length, 40)
})

test("search ignores a late response from an older query", async () => {
	const first = deferred()
	const second = deferred()
	let call = 0
	const generic = makeGeneric({
		get: () => (++call === 1 ? first.promise : second.promise),
	})
	const comp = await component("components/PkgSearch.js")
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })
	ctx.query = "old"
	const oldSearch = ctx.search()
	ctx.query = "new"
	const newSearch = ctx.search()
	second.resolve({ results: [{ PackageIdentifier: "new" }], index_available: true })
	await newSearch
	first.resolve({ results: [{ PackageIdentifier: "old" }], index_available: false })
	await oldSearch
	assert.equal(ctx.results[0].PackageIdentifier, "new")
})

test("the search, table, and dashboard loads abort and retry through lib/request.js", async () => {
	// the abort signal reaches the shared axios client, so an overlapping
	// search cancels the previous request instead of only ignoring it
	const http = {
		signals: [],
		get(url, config = {}) {
			this.signals.push(config.signal)
			return Promise.resolve({ data: { results: [], index_available: false } })
		},
	}
	const comp = await component("components/PkgSearch.js")
	const ctx = instantiate(comp, { mocks: { $api: { http } } })
	const firstSearch = ctx.search()
	const secondSearch = ctx.search()
	assert.equal(http.signals.length, 2)
	assert.equal(http.signals[0].aborted, true, "previous request is aborted")
	assert.equal(http.signals[1].aborted, false)
	await Promise.all([firstSearch, secondSearch])

	// a transient 5xx is retried instead of surfacing as a failed action
	const flaky = {
		calls: 0,
		get() {
			this.calls += 1
			if (this.calls === 1) {
				const error = httpError(503)
				error.response.headers = {}
				return Promise.reject(error)
			}
			// `automation` embedded: only the aggregate is requested, so the
			// call count below is exactly the dashboard request plus its retry
			return Promise.resolve({
				data: { by_manager: {}, machines: {}, automation: {} },
			})
		},
	}
	const dashComp = await component("components/PkgDashboard.js")
	const dash = instantiate(dashComp, { mocks: { $api: { http: flaky } } })
	await dash.load()
	assert.equal(flaky.calls, 2, "one retry after the 503")
	assert.equal(dash.errored, false)
	assert.equal(dash.loading, false)
})

// ---------------------------------------------------------------------------
// Job modal preview/confirm contract and target validation
// ---------------------------------------------------------------------------

test("job confirm reuses the exact preview request and confirms server values", async () => {
	const preview = {
		asset_ids: [3, 4],
		target_count: 2,
		close_processes: ["firefox.exe"],
		close_processes_by_os: { windows: ["firefox.exe"] },
	}
	const generic = makeGeneric({
		post: async (url) => {
			if (url === "/pkgmgr/jobs/preview/") return preview
			if (url === "/pkgmgr/jobs/") return { id: 42 }
			throw new Error(`unexpected ${url}`)
		},
	})
	const pushes = []
	const ctx = await modalContext(generic)
	ctx.$router.push = (value) => pushes.push(value)
	ctx.targetIds = ["3"]
	await ctx.review()
	assert.equal(ctx.step, "review")
	const previewCall = generic.calls.find((c) => c.url === "/pkgmgr/jobs/preview/")
	assert.deepEqual(ctx.previewRequest, previewCall.arg)

	// Mutate live form state after the preview. Confirm must use the
	// snapshot, not effectiveTargetIds recomputed from these values.
	ctx.targetIds = [99]
	ctx.freeTextIds = "100"
	await ctx.confirm()
	const createCall = generic.calls.find((c) => c.url === "/pkgmgr/jobs/")
	assert.deepEqual(createCall.arg.target_ids, [3])
	assert.deepEqual(createCall.arg.confirmed_asset_ids, [3, 4])
	assert.deepEqual(createCall.arg.confirmed_close_processes, ["firefox.exe"])
	assert.deepEqual(createCall.arg.confirmed_close_processes_by_os, {
		windows: ["firefox.exe"],
	})
	assert.equal(ctx.visible, false)
	assert.equal(pushes.length, 1)
})

test("job creation is impossible without preview and duplicate confirms are guarded", async () => {
	const generic = makeGeneric({ post: async () => ({ id: 1 }) })
	const ctx = await modalContext(generic)
	await ctx.confirm()
	assert.equal(generic.calls.length, 0)
	assert.equal(ctx.step, "targets")

	const pending = deferred()
	const guardedGeneric = makeGeneric({ post: () => pending.promise })
	const guarded = await modalContext(guardedGeneric)
	guarded.step = "review"
	guarded.previewRequest = {
		type: "install",
		package_id: "pkg",
		manager: "apt",
		target_type: "machine",
		target_ids: [3],
	}
	guarded.preview = {
		asset_ids: [3],
		target_count: 1,
		close_processes: [],
		close_processes_by_os: {},
	}
	const one = guarded.confirm()
	const two = guarded.confirm()
	pending.resolve({ id: 1 })
	await Promise.all([one, two])
	assert.equal(guardedGeneric.calls.filter((c) => c.url === "/pkgmgr/jobs/").length, 1)
})

test("a 409 invalidates the preview and requires a fresh review", async () => {
	let failCreate = false
	const generic = makeGeneric({
		post: async (url) => {
			if (url === "/pkgmgr/jobs/preview/") {
				return {
					asset_ids: [3],
					target_count: 1,
					close_processes: [],
					close_processes_by_os: {},
				}
			}
			if (failCreate) throw httpError(409, { detail: "stale" })
			return { id: 1 }
		},
	})
	const ctx = await modalContext(generic)
	ctx.targetIds = [3]
	await ctx.review()
	failCreate = true
	await ctx.confirm()
	assert.equal(ctx.step, "targets")
	assert.equal(ctx.preview, null)
	assert.equal(ctx.previewRequest, null)
	assert.equal(ctx.errored, true)
	assert.match(ctx.errormsg, /error_preview_stale/)
})

test("fixed target IDs are normalized and validated, including safe integers", async () => {
	const generic = makeGeneric({
		post: async () => ({
			asset_ids: [42],
			target_count: 1,
			close_processes: [],
			close_processes_by_os: {},
		}),
	})
	const ctx = await modalContext(generic, {
		type: "upgrade_all",
		fixedTarget: { type: "machine", ids: ["42"] },
	})
	ctx.open()
	assert.deepEqual(ctx.targetIds, [42])
	assert.equal(ctx.fixedTargetError, null)
	await ctx.review()
	assert.deepEqual(ctx.previewRequest.target_ids, [42])

	for (const bad of ["1abc", "2.5", "-1", "9007199254740993"]) {
		const invalid = await modalContext(generic, {
			fixedTarget: { type: "machine", ids: [bad] },
		})
		invalid.open()
		assert.match(invalid.fixedTargetError, /target_ids_invalid/)
		const before = generic.calls.length
		await invalid.review()
		assert.equal(generic.calls.length, before)
	}
})

test("one asset group and one tag are single-select, several are not", async () => {
	const generic = makeGeneric({ post: async () => ({}) })
	const ctx = await modalContext(generic)

	// an asset group is addressed by id: a single-select type keeps one
	ctx.targetType = "asset_group"
	ctx.targetIds = [7, 8]
	ctx.targetSelection = 7
	assert.deepEqual(ctx.targetIds, [7])
	ctx.targetType = "multi_group"
	ctx.targetSelection = [7, 8]
	assert.deepEqual(ctx.targetIds, [7, 8])

	// a tag is addressed by value: two values are rejected at review for the
	// single-select type, and a numeric id is never a tag
	ctx.targetType = "tag"
	ctx.targetIds = ["prod", "lab"]
	await ctx.review()
	assert.match(ctx.errormsg, /target_single_exactly_one/)
	assert.equal(generic.calls.length, 0)

	ctx.targetIds = ["prod"]
	ctx.targetSelection = "prod"
	assert.deepEqual(ctx.targetIds, ["prod"])
	ctx.targetIds = [7]
	ctx.freeTextIds = ""
	await ctx.review()
	assert.match(ctx.errormsg, /target_ids_invalid/)
	assert.equal(generic.calls.length, 0)

	// the free-text id field can never contribute to a tag target
	ctx.targetType = "multi_tag"
	ctx.targetIds = ["prod"]
	ctx.freeTextIds = "7, 8"
	assert.deepEqual(ctx.effectiveTargetIds, ["prod"])
})

test("changing job target type clears selected IDs", async () => {
	const generic = makeGeneric({ get: async () => ({ results: [], next: null }) })
	const ctx = await modalContext(generic)
	ctx.targetIds = [1, 2]
	ctx.targetType = "tag"
	ctx.onTargetTypeChange()
	assert.deepEqual(ctx.targetIds, [])
	assert.equal(ctx.freeTextIds, "")
	await flush()
})

test("job modal loads only the active target type lazily", async () => {
	const generic = makeGeneric({
		get: async (url) => {
			if (url === "/pkgmgr/tags/") {
				return { tags: [{ value: "prod", machines: 4 }], configured: true }
			}
			return {
				results: [{ id: url === "/asset/bases/" ? 3 : 7, name: "target" }],
				next: null,
			}
		},
	})
	const ctx = await modalContext(generic)
	await ctx.loadTargets()
	assert.equal(ctx.assets.length, 1)
	assert.equal(ctx.groups, null)
	assert.deepEqual(generic.calls.map((c) => c.url), ["/asset/bases/"])
	// an asset group list comes from the core asset-groups endpoint
	ctx.targetType = "asset_group"
	await ctx.loadTargets()
	assert.equal(ctx.groups.length, 1)
	assert.deepEqual(generic.calls.map((c) => c.url), [
		"/asset/bases/",
		"/asset/groups/",
	])

	// a tag list comes from the administrative-data tag endpoint, as values
	ctx.targetType = "tag"
	await ctx.loadTargets()
	assert.equal(ctx.tags.length, 1)
	assert.equal(typeof ctx.tags[0].id, "string")
	assert.deepEqual(generic.calls.map((c) => c.url), [
		"/asset/bases/",
		"/asset/groups/",
		"/pkgmgr/tags/",
	])
})

test("retry mode reviews failed targets and confirms only server preview values", async () => {
	const preview = {
		asset_ids: [3, 4],
		target_count: 2,
		close_processes: ["firefox.exe"],
		close_processes_by_os: { WIN: ["firefox.exe"] },
	}
	const generic = makeGeneric({
		get: async () => {
			throw new Error("retry must not load editable target lists")
		},
		post: async (url, arg) => {
			if (url === "/pkgmgr/jobs/7/retry-preview/") {
				assert.equal(arg, undefined)
				return preview
			}
			if (url === "/pkgmgr/jobs/7/retry/") return { id: 88 }
			throw new Error(`unexpected ${url}`)
		},
	})
	const ctx = await modalContext(generic, {
		mode: "retry",
		retryJobId: "7",
		type: "install",
		packageId: "pkg",
	})
	const events = []
	const pushes = []
	ctx.$emit = (name, payload) => events.push({ name, payload })
	ctx.$router.push = (value) => pushes.push(value)
	ctx.open()
	assert.equal(ctx.step, "targets")
	assert.equal(generic.calls.length, 0)

	// Even programmatic form values are irrelevant: retry targets are derived
	// exclusively by the server from currently failed Results.
	ctx.targetIds = [999]
	ctx.freeTextIds = "1000"
	await ctx.review()
	assert.equal(ctx.step, "review")
	assert.deepEqual(ctx.previewRequest, { jobId: 7 })
	assert.equal(ctx.previewTargetCount, 2)
	assert.equal(ctx.showPreviewByOs, true)
	assert.equal(generic.calls.length, 1)
	assert.equal(generic.calls[0].url, "/pkgmgr/jobs/7/retry-preview/")
	assert.equal(generic.calls[0].arg, undefined)

	await ctx.confirm()
	assert.deepEqual(generic.calls.map((call) => call.url), [
		"/pkgmgr/jobs/7/retry-preview/",
		"/pkgmgr/jobs/7/retry/",
	])
	assert.deepEqual(generic.calls[1].arg, {
		confirmed_asset_ids: [3, 4],
		confirmed_close_processes: ["firefox.exe"],
		confirmed_close_processes_by_os: { WIN: ["firefox.exe"] },
	})
	assert.equal(ctx.visible, false)
	assert.deepEqual(events, [{ name: "retry-confirmed", payload: { id: 88 } }])
	assert.equal(pushes.length, 0)
	const source = readFileSync(join(FRONTEND, "components/PkgJobModal.js"), "utf8")
	assert.ok(source.includes('<p v-if="isRetry"'))
	assert.ok(source.includes("$t(isRetry ? 'pkgmgr.retry_preview_targets'"))
})

test("retry confirmation requires preview and guards duplicate submits", async () => {
	const directGeneric = makeGeneric({ post: async () => ({ id: 1 }) })
	const direct = await modalContext(directGeneric, { mode: "retry", retryJobId: 7 })
	await direct.confirm()
	assert.equal(direct.step, "targets")
	assert.equal(directGeneric.calls.length, 0)

	const pending = deferred()
	const generic = makeGeneric({
		post: async (url) => {
			if (url === "/pkgmgr/jobs/7/retry-preview/") {
				return {
					asset_ids: [3],
					target_count: 1,
					close_processes: [],
					close_processes_by_os: {},
				}
			}
			if (url === "/pkgmgr/jobs/7/retry/") return pending.promise
			throw new Error(`unexpected ${url}`)
		},
	})
	const ctx = await modalContext(generic, { mode: "retry", retryJobId: 7 })
	ctx.open()
	await ctx.review()
	const one = ctx.confirm()
	const two = ctx.confirm()
	assert.equal(ctx.busyAction, "retry")
	pending.resolve({ id: 8 })
	await Promise.all([one, two])
	assert.equal(generic.calls.filter((call) => call.url === "/pkgmgr/jobs/7/retry/").length, 1)
})

test("retry 409 requires fresh review and mutation errors stay in the modal", async () => {
	let failureStatus = 409
	let previewCalls = 0
	const events = []
	const generic = makeGeneric({
		post: async (url) => {
			if (url === "/pkgmgr/jobs/7/retry-preview/") {
				previewCalls++
				return {
					asset_ids: [3],
					target_count: 1,
					close_processes: ["firefox.exe"],
					close_processes_by_os: { WIN: ["firefox.exe"] },
				}
			}
			if (url === "/pkgmgr/jobs/7/retry/") {
				throw httpError(failureStatus, {
					detail: failureStatus === 409 ? "stale" : "cannot retry",
				})
			}
			throw new Error(`unexpected ${url}`)
		},
	})
	const ctx = await modalContext(generic, { mode: "retry", retryJobId: 7 })
	ctx.$emit = (name) => events.push(name)
	ctx.open()
	await ctx.review()
	await ctx.confirm()
	assert.equal(ctx.step, "targets")
	assert.equal(ctx.preview, null)
	assert.equal(ctx.previewRequest, null)
	assert.equal(ctx.busyAction, "")
	assert.equal(ctx.loading, false)
	assert.match(ctx.errormsg, /error_preview_stale/)
	assert.equal(events.length, 0)

	await ctx.review()
	assert.equal(previewCalls, 2)
	assert.equal(ctx.step, "review")
	failureStatus = 400
	await ctx.confirm()
	assert.equal(ctx.errormsg, "cannot retry")
	assert.equal(ctx.step, "review")
	assert.equal(ctx.visible, true)
	assert.equal(events.length, 0)
})

test("an install preview warns when the targets already have the package", async () => {
	// A no-op install must not look like work: the runner exits 0 at once on a
	// machine that already has the package, and the console can only show a
	// plain "Success". The preview therefore counts the targets that already
	// report it and says so before the operator confirms.
	const preview = {
		asset_ids: [1, 2, 3],
		target_count: 3,
		close_processes: [],
		close_processes_by_os: {},
		already_installed: { count: 2, targets: 3 },
	}
	const generic = makeGeneric({
		post: async (url) => {
			if (url === "/pkgmgr/jobs/preview/") return preview
			if (url === "/pkgmgr/jobs/") return { id: 12 }
			throw new Error(`unexpected ${url}`)
		},
	})
	const ctx = await modalContext(generic, { type: "install", packageId: "Mozilla.Firefox" })
	ctx.$t = (key, params) =>
		params ? `${key}|${params.count}/${params.targets}` : key
	ctx.targetIds = [1, 2, 3]
	ctx.preview = preview
	assert.equal(
		ctx.installNoOpNotice,
		"pkgmgr.install_already_present|2/3"
	)

	// nothing to warn about: a fresh install
	ctx.preview = { ...preview, already_installed: { count: 0, targets: 3 } }
	assert.equal(ctx.installNoOpNotice, "")

	// an upgrade is the right action for installed packages: no warning
	ctx.preview = preview
	ctx.type = "upgrade"
	assert.equal(ctx.installNoOpNotice, "")

	// a preview from an older backend carries no count at all
	ctx.type = "install"
	ctx.preview = { asset_ids: [1], target_count: 1 }
	assert.equal(ctx.installNoOpNotice, "")

	// the notice is rendered in the review step
	const source = readFileSync(
		join(FRONTEND, "components/PkgJobModal.js"),
		"utf8"
	)
	assert.match(source, /v-if="installNoOpNotice"/)
})

test("retry preview 413 is readable and directs large fleets to automation", async () => {
	const detail = "manual request resolves 501 assets; the synchronous limit is 500"
	const generic = makeGeneric({
		post: async () => {
			throw httpError(413, { detail, limit: 500, target_count: 501 })
		},
	})
	const ctx = await modalContext(generic, { mode: "retry", retryJobId: 7 })
	ctx.open()
	await ctx.review()
	assert.equal(ctx.step, "targets")
	assert.match(ctx.errormsg, /manual request resolves 501 assets/)
	assert.match(ctx.errormsg, /targets_limit_scheduled/)
	assert.equal(generic.calls.length, 1)
})

test("job target selector enforces the 500 manual-target ceiling", async () => {
	const generic = makeGeneric({
		get: async () => ({
			results: Array.from({ length: 501 }, (_, index) => ({
				id: index + 1,
				name: `machine-${index + 1}`,
			})),
			next: null,
		}),
		post: async () => {
			throw new Error("over-limit review must not reach the API")
		},
	})
	const ctx = await modalContext(generic)
	assert.equal(ctx.maxTargets, 500)
	await ctx.loadTargets()
	assert.equal(ctx.assets.length, 500)
	assert.equal(ctx.targetsTruncated, true)
	assert.equal(generic.calls.filter((call) => call.method === "get").length, 1)
	assert.equal(
		ctx.targetCountError(Array.from({ length: 500 }, (_, index) => index + 1)),
		null
	)

	ctx.freeTextIds = Array.from({ length: 501 }, (_, index) => index + 1).join(",")
	assert.equal(ctx.targetLimitExceeded, true)
	await ctx.review()
	assert.match(ctx.errormsg, /targets_limit_exceeded/)
	assert.equal(generic.calls.filter((call) => call.method === "post").length, 0)
	const en = JSON.parse(readFileSync(join(FRONTEND, "locales/en.json"), "utf8")).pkgmgr
	assert.match(en.targets_limit_exceeded, /scheduled automation/)
	assert.match(en.targets_truncated, /scheduled automation/)
	const source = readFileSync(join(FRONTEND, "components/PkgJobModal.js"), "utf8")
	assert.ok(source.includes('v-if="targetLimitExceeded"'))
})

// ---------------------------------------------------------------------------
// Schedule, settings, and repositories
// ---------------------------------------------------------------------------

test("schedule requires a nonempty scope and one asset group or tag", async () => {
	const generic = makeGeneric({
		patch: async () => ({}),
		get: async () => ({}),
	})
	const comp = await component("components/PkgSchedule.js")
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })
	ctx.settings.auto_upgrade_enabled = true
	ctx.settings.auto_upgrade_scope_type = "machine"
	ctx.settings.auto_upgrade_scope_ids = []
	await ctx.save()
	// machine scope needs a scope too: an enabled schedule never targets
	// "everything" by accident
	assert.match(ctx.scopeError, /schedule_scope_required/)
	assert.equal(generic.calls.filter((c) => c.method === "patch").length, 0)

	// the scope is chosen in the picker, so only the shape is validated: one
	// asset group is single-select
	ctx.settings.auto_upgrade_scope_type = "asset_group"
	ctx.settings.auto_upgrade_scope_ids = [7, 8]
	await ctx.save()
	assert.match(ctx.scopeError, /target_single_exactly_one/)
	assert.equal(generic.calls.filter((c) => c.method === "patch").length, 0)

	// a tag scope holds tag values, not ids: numeric entries are dropped, so
	// the scope is empty and an enabled schedule refuses it
	ctx.settings.auto_upgrade_scope_type = "tag"
	ctx.settings.auto_upgrade_scope_ids = [7, 8]
	await ctx.save()
	assert.match(ctx.scopeError, /schedule_scope_required/)
	assert.equal(generic.calls.filter((c) => c.method === "patch").length, 0)

	// several tags are a valid multi_tag scope
	ctx.settings.auto_upgrade_scope_type = "multi_tag"
	ctx.settings.auto_upgrade_scope_ids = ["prod", "lab"]
	await ctx.save()
	assert.equal(ctx.saved, true)
	const tagPatch = generic.calls.filter((c) => c.method === "patch").at(-1)
	assert.deepEqual(tagPatch.arg.auto_upgrade_scope_ids, ["prod", "lab"])

	// machine scope accepts several machines
	ctx.settings.auto_upgrade_scope_type = "machine"
	ctx.settings.auto_upgrade_scope_ids = [7, 8]
	await ctx.save()
	assert.equal(ctx.saved, true)
	const patch = generic.calls.filter((c) => c.method === "patch").at(-1)
	assert.deepEqual(patch.arg.auto_upgrade_scope_ids, [7, 8])
})

test("schedule uses automation endpoint, handles PATCH response, and separates reload errors", async () => {
	const generic = makeGeneric({
		get: async (url) => {
			if (url === "/pkgmgr/settings/") {
				return { auto_upgrade_scope_ids: [], auto_upgrade_enabled: false }
			}
			if (url === "/pkgmgr/automation/") return { enabled: false }
			if (url === "/asset/groups/") return { results: [], next: null }
			throw new Error(`unexpected ${url}`)
		},
		// the PATCH answer carries the stored scope back: ids for a machine
		// scope stay numbers, they are never coerced into strings
		patch: async () => ({ auto_upgrade_hour: "03:00", auto_upgrade_scope_ids: [1, 2] }),
	})
	const comp = await component("components/PkgSchedule.js")
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })
	await ctx.load()
	const urls = generic.calls.map((c) => c.url)
	assert.ok(urls.includes("/pkgmgr/automation/"))
	assert.ok(!urls.includes("/pkgmgr/dashboard/"))

	ctx.settings.auto_upgrade_enabled = true
	ctx.settings.auto_upgrade_scope_type = "machine"
	ctx.settings.auto_upgrade_scope_ids = [1, 2]
	await ctx.save()
	assert.equal(ctx.saved, true)
	assert.equal(ctx.settings.auto_upgrade_hour, "03:00")
	const patch = generic.calls.find((c) => c.method === "patch")
	assert.deepEqual(patch.arg.auto_upgrade_scope_ids, [1, 2])

	// A failed status reload after a successful save is only a warning.
	const failing = makeGeneric({
		patch: async () => ({}),
		get: async () => {
			throw httpError(500, { detail: "reload failed" })
		},
	})
	const other = instantiate(comp, { mocks: { $api: { generic: failing } } })
	other.settings.auto_upgrade_enabled = false
	other.settings.auto_upgrade_scope_ids = []
	await other.save()
	assert.equal(other.saved, true)
	assert.equal(other.errored, false)
	assert.match(other.refreshWarning, /error_refresh_list/)
})

test("schedule run now has a readable result and no raw JSON dump", async () => {
	const generic = makeGeneric({
		post: async () => ({ detail: "started" }),
		get: async () => ({}),
	})
	const comp = await component("components/PkgSchedule.js")
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })
	await ctx.runNow()
	assert.equal(ctx.runOk, true)
	assert.equal(ctx.runMsg, "started")
	const source = readFileSync(join(FRONTEND, "components/PkgSchedule.js"), "utf8")
	assert.ok(!source.includes("JSON.stringify(runResult)"))
})

test("successful automation run stays successful when status refresh fails", async () => {
	const generic = makeGeneric({
		post: async () => ({ created: 1 }),
		get: async () => {
			throw httpError(500, { detail: "status unavailable" })
		},
	})
	const comp = await component("components/PkgSchedule.js")
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })
	await ctx.runNow()
	assert.equal(ctx.runOk, true)
	assert.equal(ctx.errored, false)
	assert.match(ctx.runMsg, /schedule_run_done/)
	assert.match(ctx.refreshWarning, /error_refresh_list/)
})

test("the quick scan age accepts fractional hours", async () => {
	const comp = await component("components/PkgSettingsPanel.js")
	const source = readFileSync(join(FRONTEND, "components/PkgSettingsPanel.js"), "utf8")
	// 0.5 = older than 30 minutes; the browser must not round it away
	assert.match(source, /v-model\.number="settings\.quick_scan_max_age_hours"/)
	const input = source.slice(
		source.indexOf('v-model.number="settings.quick_scan_max_age_hours"')
	)
	const block = input.slice(0, 400)
	assert.match(block, /step="any"/)
	assert.match(block, /min="0\.1"/)
	assert.match(block, /max="168"/)
	assert.ok(!/min="1"/.test(block), "integer-only lower bound is gone")
	// the label says decimals are allowed
	const en = JSON.parse(readFileSync(join(FRONTEND, "locales/en.json"), "utf8"))
	const zh = en.pkgmgr || en
	assert.match(zh.settings_quick_scan_age, /decimal/i)
	assert.ok(typeof comp.methods.runScanNow === "function")
})

test("settings always lists ALL_MANAGERS and adopts PATCH response values", async () => {
	const generic = makeGeneric({ patch: async () => ({ close_grace_period: 99 }) })
	const comp = await component("components/PkgSettingsPanel.js")
	const ctx = instantiate(comp, {
		props: { managers: ["apt"] },
		mocks: { $api: { generic } },
	})
	assert.deepEqual(ctx.managerList, [
		"winget",
		"choco",
		"apt",
		"apk",
		"pacman",
		"flatpak",
		"snap",
		"nix",
		"dnf",
		"pkg",
		"brew",
	])
	ctx.settings.close_grace_period = 30
	await ctx.save()
	assert.equal(ctx.settings.close_grace_period, 99)
	assert.equal(ctx.saved, true)
})

test("repository form is restricted and rollout targets load lazily", async () => {
	const generic = makeGeneric({
		get: async (url) => {
			if (url === "/asset/bases/") {
				return { results: [{ id: 1, name: "machine" }], next: null }
			}
			if (url === "/asset/groups/") {
				return { results: [{ id: 7, name: "group" }], next: null }
			}
			return { results: [], next: null }
		},
	})
	const comp = await component("components/PkgRepositories.js")
	const ctx = instantiate(comp, {
		props: { repositoryManagers: ["apt", "snap", "dnf"], managers: ["snap"] },
		mocks: { $api: { generic } },
	})
	assert.deepEqual(ctx.managerList, ["apt", "dnf"])
	const fallback = instantiate(comp, { mocks: { $api: { generic } } })
	assert.deepEqual(fallback.managerList, ["apt", "pacman", "dnf", "flatpak", "winget"])
	const none = instantiate(comp, {
		props: { repositoryManagers: [] },
		mocks: { $api: { generic } },
	})
	assert.deepEqual(none.managerList, [])
	comp.watch.managerList.handler.call(none, none.managerList)
	assert.equal(none.form.manager, "")
	await none.saveRepo()
	assert.match(none.actionError, /repo_no_managers/)

	// the rollout modal itself no longer loads or lists targets: the shared
	// scope picker does, and it loads only what the chosen type needs
	const before = generic.calls.length
	await ctx.openRollout({ id: 1, name: "repo" })
	assert.equal(generic.calls.length, before, "no target fetch from the modal")
	assert.deepEqual(ctx.targetIds, [])
	ctx.targetIds = [1, 2]
	ctx.targetType = "tag"
	ctx.onRolloutTargetTypeChange()
	assert.deepEqual(ctx.targetIds, [], "machine and tag ids are separate namespaces")
})

test("scope picker selects machines by name, filters, and keeps tag ids single", async () => {
	const generic = makeGeneric({
		get: async (url) => {
			if (url === "/asset/bases/") {
				return {
					results: [
						{ id: 3, name: "PPMX" },
						{ id: 4, name: "PPNB100" },
						{ id: 5, name: "Hyper-V2025-1" },
					],
					next: null,
				}
			}
			if (url === "/pkgmgr/tags/") {
				return {
					tags: [
						{ value: "prod", machines: 12 },
						{ value: "lab", machines: 3 },
					],
					configured: true,
				}
			}
			if (url === "/asset/groups/") {
				return {
					results: [
						{ id: 7, name: "workstations" },
						{ id: 8, name: "servers" },
					],
					next: null,
				}
			}
			return { results: [], next: null }
		},
	})
	const comp = await component("components/PkgScopePicker.js")
	const emitted = []
	const ctx = instantiate(comp, {
		props: { type: "machine", modelValue: [] },
		mocks: { $api: { $api: {}, generic } },
	})
	ctx.$emit = (name, value) => emitted.push([name, value])
	await ctx.load()
	// sorted by name (locale collation: M before N)
	assert.deepEqual(ctx.options.map((o) => o.name), ["Hyper-V2025-1", "PPMX", "PPNB100"])
	assert.deepEqual(generic.calls.map((c) => c.url), ["/asset/bases/"])

	// filter by name and by id, both narrow the list
	ctx.filter = "pp"
	assert.deepEqual(ctx.filteredOptions.map((o) => o.name), ["PPMX", "PPNB100"])
	ctx.filter = "4"
	assert.deepEqual(ctx.filteredOptions.map((o) => o.name), ["PPNB100"])

	// ticking a machine emits its id, ticking again removes it
	ctx.toggle(4)
	assert.deepEqual(emitted.at(-1), ["update:modelValue", [4]])
	ctx.modelValue = [4]
	ctx.toggle(4)
	assert.deepEqual(emitted.at(-1), ["update:modelValue", []])

	// select-all-shown adds every filtered option without duplicates
	ctx.modelValue = [3]
	ctx.filter = ""
	ctx.selectAllShown()
	assert.deepEqual(emitted.at(-1), ["update:modelValue", [3, 5, 4]])
	ctx.clear()
	assert.deepEqual(emitted.at(-1), ["update:modelValue", []])

	// an asset group scope is single-select and loads asset groups
	ctx.type = "asset_group"
	ctx.modelValue = []
	await ctx.load()
	assert.deepEqual(generic.calls.at(-1).url, "/asset/groups/")
	ctx.toggle(7)
	ctx.toggle(8)
	assert.deepEqual(emitted.at(-1), ["update:modelValue", [8]])
	assert.equal(emitted.at(-1)[1].length, 1)

	// a tag scope loads ADMINISTRATIVE-DATA TAG VALUES, not groups, and emits
	// strings: a tag is a value, never an id
	ctx.type = "tag"
	ctx.modelValue = []
	await ctx.load()
	assert.deepEqual(generic.calls.at(-1).url, "/pkgmgr/tags/")
	assert.deepEqual(ctx.options.map((o) => o.key), ["prod", "lab"])
	assert.equal(typeof ctx.options[0].key, "string")
	ctx.toggle("prod")
	assert.deepEqual(emitted.at(-1), ["update:modelValue", ["prod"]])
	// single-select: a second tag replaces the first
	ctx.modelValue = ["prod"]
	ctx.toggle("lab")
	assert.deepEqual(emitted.at(-1), ["update:modelValue", ["lab"]])
	// a tag scope stays single-select: even a stray numeric value replaces
	// the previous selection instead of stacking up
	ctx.modelValue = ["lab"]
	ctx.toggle(7)
	assert.deepEqual(emitted.at(-1), ["update:modelValue", ["7"]])
})

test("repository rollout enforces one asset group or tag and keeps errors separate", async () => {
	const generic = makeGeneric({
		get: async () => ({ results: [], next: null }),
		post: async () => ({ packages: [], targets: 1 }),
	})
	const comp = await component("components/PkgRepositories.js")
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })
	ctx.rolloutRepo = { id: 4, name: "repo" }
	ctx.targetType = "asset_group"
	ctx.targetIds = [7, 8]
	await ctx.doRollout()
	assert.match(ctx.rolloutMsg, /target_single_exactly_one/)
	assert.equal(generic.calls.filter((c) => c.method === "post").length, 0)

	ctx.targetIds = [7]
	await ctx.doRollout()
	let rollout = generic.calls.filter((c) => c.url === "/pkgmgr/repositories/rollout/").at(-1)
	assert.deepEqual(rollout.arg.target_ids, [7])

	// a tag rollout sends tag values, not ids
	ctx.targetType = "tag"
	ctx.targetIds = ["prod"]
	await ctx.doRollout()
	rollout = generic.calls.filter((c) => c.url === "/pkgmgr/repositories/rollout/").at(-1)
	assert.deepEqual(rollout.arg.target_ids, ["prod"])
	assert.equal(rollout.arg.target_type, "tag")

	// and two tag values are still rejected for the single-select type
	ctx.targetIds = ["prod", "lab"]
	await ctx.doRollout()
	assert.match(ctx.rolloutMsg, /target_single_exactly_one/)

	const failing = makeGeneric({
		post: async () => ({ id: 1 }),
		get: async () => {
			throw httpError(500, { detail: "reload failed" })
		},
	})
	const other = instantiate(comp, { mocks: { $api: { generic: failing } } })
	await other.saveRepo()
	assert.equal(other.saved, true)
	assert.equal(other.actionError, null)
	assert.equal(other.errored, false)
	assert.match(other.listWarning, /error_refresh_list/)
})

test("successful rollout is not marked failed when its reload fails", async () => {
	const generic = makeGeneric({
		post: async () => ({ packages: [1], targets: 2, skipped: [] }),
		get: async () => {
			throw httpError(500, { detail: "reload failed" })
		},
	})
	const comp = await component("components/PkgRepositories.js")
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })
	ctx.rolloutAll = true
	await ctx.doRollout()
	assert.equal(ctx.rolloutOk, true)
	assert.match(ctx.rolloutMsg, /repo_rollout_done/)
	assert.equal(ctx.errored, false)
	assert.match(ctx.listWarning, /error_refresh_list/)
})

test("repository target truncation and the 500-target limit are visible", async () => {
	const generic = makeGeneric({
		get: async (url) => {
			if (url === "/asset/bases/") {
				return {
					results: Array.from({ length: 500 }, (_, id) => ({ id: id + 1, name: `m${id + 1}` })),
					next: "next-page",
				}
			}
			return { results: [], next: null }
		},
	})
	// the picker announces a truncated list itself
	const picker = await component("components/PkgScopePicker.js")
	const pickerCtx = instantiate(picker, {
		props: { type: "machine" },
		mocks: { $api: { generic } },
	})
	await pickerCtx.load()
	assert.equal(pickerCtx.truncated, true)
	assert.equal(pickerCtx.options.length, 500)
	assert.equal(generic.calls.length, 1)

	const comp = await component("components/PkgRepositories.js")
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })
	ctx.rolloutRepo = { id: 1, name: "repo" }
	ctx.targetIds = Array.from({ length: 501 }, (_, index) => index + 1)
	assert.equal(ctx.rolloutTargetLimitExceeded, true)
	await ctx.doRollout()
	assert.match(ctx.rolloutMsg, /targets_limit_exceeded/)
	assert.equal(generic.calls.filter((call) => call.method === "post").length, 0)
})

// ---------------------------------------------------------------------------
// Jobs, dashboard, asset slot, detail tab, page, and plugin registration
// ---------------------------------------------------------------------------

test("jobs keep raw ISO created_at and open retry review without a direct POST", async () => {
	const job = {
		id: 1,
		type: "install",
		package_id: "pkg",
		target_type: "machine",
		targets: 1,
		status: "failed",
		created_by_name: "admin",
		created_at: "2024-01-02T03:04:05Z",
	}
	const generic = makeGeneric({ get: async () => ({ results: [job], next: null }) })
	const comp = await component("components/PkgJobs.js")
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })
	await ctx.load()
	assert.equal(ctx.rowdata[0].created_at, job.created_at)
	assert.equal(ctx.rowdata[0].__raw_type, "install")

	let opened = false
	ctx.$refs.retryModal.open = () => {
		opened = true
	}
	ctx.retryJob(ctx.rowdata[0])
	await flush()
	assert.equal(opened, true)
	assert.equal(ctx.busyId, null)
	assert.deepEqual(ctx.retryTarget, { id: 1, type: "install", packageId: "pkg" })
	assert.equal(generic.calls.filter((call) => call.method === "post").length, 0)
	assert.ok(comp.template.includes('mode="retry"'))
	assert.ok(comp.template.includes('@retry-confirmed="retryConfirmed"'))

	// Only the modal's success event reaches this reload. A reload failure is
	// therefore a warning and cannot be misreported as a failed retry mutation.
	const reloadFailure = makeGeneric({
		get: async () => {
			throw httpError(500, { detail: "reload failed" })
		},
	})
	const other = instantiate(comp, { mocks: { $api: { generic: reloadFailure } } })
	other.rowdata = [{ id: 1 }]
	await other.retryConfirmed()
	assert.equal(other.actionError, null)
	assert.equal(other.errored, false)
	assert.match(other.listWarning, /error_refresh_list/)
})

test("dashboard overview card reports machine coverage, including machines without a manager", async () => {
	const comp = await component("components/PkgDashboard.js")
	const ctx = instantiate(comp)
	// No coverage object from an older backend: zeros, never NaN/undefined.
	ctx.stats = {}
	assert.deepEqual(ctx.coverage, {
		machines_reporting: 0,
		machines_with_manager: 0,
		machines_without_manager: 0,
		manager_coverage_percent: 0,
		machines_with_updates: 0,
		pending_upgrades: 0,
	})
	assert.equal(ctx.coverageVariant, "text-muted")

	ctx.stats = {
		coverage: {
			machines_reporting: 23,
			machines_with_manager: 20,
			machines_without_manager: 3,
			manager_coverage_percent: 87,
			machines_with_updates: 11,
			pending_upgrades: 34,
		},
	}
	// 23 reporting = machines without any package manager included
	assert.equal(ctx.coverage.machines_reporting, 23)
	assert.equal(ctx.coverage.machines_without_manager, 3)
	assert.equal(ctx.coveragePercentText, "87%")
	assert.equal(ctx.coverageVariant, "text-warning")
	ctx.stats.coverage.machines_without_manager = 0
	ctx.stats.coverage.manager_coverage_percent = 100
	ctx.stats.coverage.machines_with_manager = 23
	assert.equal(ctx.coverageVariant, "text-success")
	assert.equal(ctx.coveragePercentText, "100%")

	// The card renders the numbers (the winupdate dashboard style) and a
	// footer that explains what "reporting" means.
	const template = comp.template
	assert.match(template, /pkgmgr\.dashboard_overview/)
	for (const key of [
		"stat_machines_reporting",
		"stat_machines_with_manager",
		"stat_machines_without_manager",
		"stat_manager_coverage",
		"pending_upgrades",
		"dashboard_overview_hint",
		"dashboard_by_manager_hint",
	]) {
		assert.ok(template.includes(`pkgmgr.${key}`), `card uses ${key}`)
	}
	assert.match(template, /coverage\.machines_reporting/)
	// The provider pie counts machine+provider pairs, and its label says so.
	assert.match(template, /pkgmgr\.dashboard_by_manager\)?/)
	assert.equal(ctx.pieOptions.chart.height, 190)
	assert.match(template, /coveragePercentText/)
})

test("the dashboard has no drilldown card and points at the Machines tab", async () => {
	const comp = await component("components/PkgDashboard.js")
	const source = readFileSync(join(FRONTEND, "components/PkgDashboard.js"), "utf8")
	// The per-machine list lives in the Machines tab now; a second, capped
	// table on the dashboard duplicated it (and silently showed one row).
	for (const gone of [
		"showDetail",
		"loadDrilldown",
		"drilldownHeader",
		"dashboard/machines/",
		"v-slot:cell(firstActions)",
	]) {
		assert.ok(!source.includes(gone), `dashboard must not render ${gone}`)
	}
	assert.ok(!("Datatable" in (comp.components || {})), "no Datatable component")
	// The pies stay, they are informational (no click-to-drilldown).
	assert.ok(!source.includes("@dataPointSelection"), "pies are not clickable")
	assert.match(source, /pkgmgr\.dashboard_pie_hint/)
	// machinesSeries still binds the bucket aggregate to the pie.
	assert.ok(typeof comp.computed.machinesSeries === "function")
})

test("global Top 10 uses one capped list for short, long, and empty responses", async () => {
	const comp = await component("components/PkgDashboard.js")
	const ctx = instantiate(comp)
	ctx.stats = {
		top_packages: Array.from({ length: 12 }, (_, index) => ({
			package_identifier: `pkg-${index}`,
			count: 12 - index,
		})),
	}
	// twenty rows fit the chart now, so twelve rows are kept in full
	assert.equal(ctx.topPackages.length, 12)
	// biggest first: apexcharts draws the first horizontal category at the top,
	// so the longest bar must be first in the list, not last
	assert.deepEqual(ctx.topCategories, Array.from({ length: 12 }, (_, index) => `pkg-${index}`))
	assert.deepEqual(ctx.topSeries[0].data, Array.from({ length: 12 }, (_, index) => 12 - index))
	assert.equal(ctx.topCategories.length, ctx.topSeries[0].data.length)

	// an unordered response is sorted by the console, not trusted
	ctx.stats = {
		top_packages: [
			{ package_identifier: "small", count: 1 },
			{ package_identifier: "biggest", count: 9 },
			{ package_identifier: "middle", count: 4 },
		],
	}
	assert.deepEqual(ctx.topCategories, ["biggest", "middle", "small"])
	assert.deepEqual(ctx.topSeries[0].data, [9, 4, 1])
	// even card spacing: one gutter class, one chart height, no floating menu
	assert.ok(comp.template.includes('class="row g-3"'))
	assert.ok(comp.template.includes('class="card h-100"'))
	// the bar chart keeps the card height, the pies are deliberately small
	assert.equal(ctx.topBarOptions.chart.height, 340)
	assert.equal(ctx.pieOptions.chart.height, 190)
	assert.equal(ctx.topBarOptions.chart.toolbar.show, false)

	ctx.stats = { top_packages: [{ package_identifier: "only", count: 2 }] }
	assert.deepEqual(ctx.topCategories, ["only"])
	assert.deepEqual(ctx.topSeries[0].data, [2])
	ctx.stats = {}
	assert.deepEqual(ctx.topPackages, [])
	assert.deepEqual(ctx.topCategories, [])
	assert.deepEqual(ctx.topSeries[0].data, [])
})

test("machines tab aggregates one row per machine and sums available providers", async () => {
	const comp = await component("components/PkgMachines.js")
	const states = [
		{ asset: 1, asset_name: "PC-1", manager: "winget", pm_available: true, pending_upgrade_count: 2, last_scan: "2026-12-29T08:00:00Z" },
		{ asset: 1, asset_name: "PC-1", manager: "brew", pm_available: false, pending_upgrade_count: 0, last_scan: null },
		{ asset: 2, asset_name: "PC-2", manager: "winget", pm_available: true, pending_upgrade_count: 5, last_scan: "2026-12-29T09:00:00Z" },
	]
	const generic = makeGeneric({
		get: (url) => (url === "/pkgmgr/machines/" ? { results: states, next: null } : undefined),
	})
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })
	await ctx.load()
	assert.equal(ctx.errored, false)
	assert.equal(ctx.machines.length, 2)
	// biggest pending count first, unavailable providers contribute nothing
	assert.deepEqual(ctx.rows.map((row) => row.name), ["PC-2", "PC-1"])
	assert.deepEqual(ctx.rows.map((row) => row.pending), [5, 2])
	assert.equal(ctx.totalPending, 7)
	assert.deepEqual(ctx.rows[1].providers, [{ manager: "winget", count: 2 }])
	assert.ok(ctx.rows[1].lastScan)
	// the request itself asks for the worst machines first, so the pagination
	// ceiling cannot hide them; the client sorts again for the rendered table
	assert.equal(generic.calls[0].arg.ordering, "-pending_upgrade_count")

	// header clicks re-sort the same data set without a refetch
	ctx.setSort("pending")
	assert.equal(ctx.sortDir, "asc")
	assert.deepEqual(ctx.rows.map((row) => row.pending), [2, 5])
	ctx.setSort("pending")
	assert.equal(ctx.sortDir, "desc")
	assert.deepEqual(ctx.rows.map((row) => row.pending), [5, 2])
	ctx.setSort("name")
	assert.equal(ctx.sortKey, "name")
	assert.equal(ctx.sortDir, "asc")
	assert.deepEqual(ctx.rows.map((row) => row.name), ["PC-1", "PC-2"])
	ctx.setSort("lastScan")
	assert.equal(ctx.sortKey, "lastScan")
	assert.deepEqual(ctx.rows.map((row) => row.name), ["PC-2", "PC-1"])
	// the server hint follows the chosen column and direction
	assert.equal(ctx.serverOrdering(), "-last_scan")
	ctx.setSort("lastScan")
	assert.equal(ctx.serverOrdering(), "last_scan")
	ctx.setSort("name")
	assert.equal(ctx.serverOrdering(), "")
	// an unsortable column is ignored, and the icons/aria state follow along
	assert.equal(ctx.sortIcon("lastScan"), "↕")
	assert.equal(ctx.sortIcon("name"), "↑")
	assert.equal(ctx.ariaSort("name"), "ascending")
	ctx.setSort("providers")
	assert.equal(ctx.sortKey, "name")

	// the filter narrows the visible rows without touching the totals
	ctx.filter = "pc-1"
	assert.deepEqual(ctx.rows.map((row) => row.name), ["PC-1"])
	assert.equal(ctx.totalPending, 7)

	// an empty fleet renders the empty state instead of an error
	const empty = instantiate(comp, {
		mocks: {
			$api: { generic: makeGeneric({ get: () => ({ results: [], next: null }) }) },
		},
	})
	await empty.load()
	assert.deepEqual(empty.rows, [])
	assert.equal(empty.errored, false)
})

test("provider pie keeps a fixed color and order per package manager", async () => {
	// apexcharts assigns colors by slice index, so a provider used to change
	// color whenever another provider's count/presence changed.
	const comp = await component("components/PkgDashboard.js")
	const ctx = instantiate(comp)

	ctx.stats = { by_manager: { apt: 3, winget: 5 } }
	assert.deepEqual(ctx.managerKeys, ["winget", "apt"], "canonical order")
	const firstColors = ctx.managerPieOptions.colors
	assert.equal(firstColors.length, 2)
	assert.equal(ctx.managerSeries.length, 2)

	// a new provider appears with a bigger count: existing colors must hold
	ctx.stats = { by_manager: { flatpak: 99, winget: 1, apt: 1 } }
	assert.deepEqual(ctx.managerKeys, ["winget", "apt", "flatpak"])
	const colors = ctx.managerPieOptions.colors
	assert.deepEqual(colors.slice(0, 2), firstColors)
	assert.equal(colors[2], "#0dcaf0")
	assert.deepEqual(ctx.managerSeries, [1, 1, 99], "series follows the keys")

	// colors travel with the provider, not with the position
	ctx.stats = { by_manager: { apt: 7, flatpak: 2 } }
	const byKey = Object.fromEntries(
		ctx.managerKeys.map((key, index) => [key, ctx.managerPieOptions.colors[index]])
	)
	assert.equal(byKey.apt, firstColors[1])
	assert.equal(byKey.flatpak, "#0dcaf0")

	// an unknown future provider is stable too, never undefined
	ctx.stats = { by_manager: { zypper: 4, winget: 1 } }
	assert.deepEqual(ctx.managerKeys, ["winget", "zypper"])
	assert.equal(ctx.managerPieOptions.colors[1], "#6c757d")
	assert.equal(ctx.managerPieOptions.labels.length, 2)
})

test("every provider has its own colour and the canonical slice order", async () => {
	const comp = await component("components/PkgDashboard.js")
	const ctx = instantiate(comp)
	const providers = [
		"winget",
		"choco",
		"apt",
		"apk",
		"pacman",
		"flatpak",
		"snap",
		"nix",
		"dnf",
		"pkg",
		"brew",
	]
	ctx.stats = { by_manager: Object.fromEntries(providers.map((key, index) => [key, index + 1])) }
	assert.deepEqual(ctx.managerKeys, providers, "payload order is ignored")
	const colors = ctx.managerPieOptions.colors
	assert.equal(colors.length, providers.length)
	assert.equal(new Set(colors).size, colors.length, "no provider reuses a colour")
	assert.equal(
		new Set(colors.map((value) => value.toLowerCase())).size,
		colors.length,
		"no provider reuses a colour case-insensitively"
	)
	const byKey = Object.fromEntries(providers.map((key, index) => [key, colors[index]]))
	assert.equal(byKey.winget, "#0d6efd")
	assert.equal(byKey.choco, "#8b4513")
	assert.equal(byKey.apk, "#20c997")
	assert.equal(byKey.nix, "#5277c3")
})

test("machines tab opens the machine's inventory page", async () => {
	const pushed = []
	const comp = await component("components/PkgMachines.js")
	const ctx = instantiate(comp)
	ctx.$router = { push: (target) => pushed.push(target) }
	ctx.openMachine({ asset: 42, name: "PPMSTSRVTEST" })
	assert.deepEqual(pushed.at(-1), { path: "/inventory/asset/42" })
	// A row without an id (never happens from the API) must not navigate.
	ctx.openMachine({ name: "no id" })
	ctx.openMachine(null)
	assert.equal(pushed.length, 1)
	// A router that throws must not break the table.
	ctx.$router = {
		push: () => {
			throw new Error("navigation aborted")
		},
	}
	assert.doesNotThrow(() => ctx.openMachine({ asset: 7 }))

	// The name is the clickable element and says what it does.
	const source = readFileSync(join(FRONTEND, "components/PkgMachines.js"), "utf8")
	assert.match(source, /@click="openMachine\(row\)"/)
	assert.match(source, /pkgmgr\.machines_open/)
})

test("machines tab is registered next to the dashboard", async () => {
	const page = await component("components/PkgPage.js")
	assert.ok(page.template.includes("PkgMachines"))
	assert.ok(page.template.includes("activeTab === 'machines'"))
})

test("dashboard fetches omitted automation independently and tolerates its failure", async () => {
	const generic = makeGeneric({
		get: async (url) => {
			if (url === "/pkgmgr/dashboard/") {
				return { machines: {}, by_manager: {}, top_packages: [] }
			}
			if (url === "/pkgmgr/automation/") {
				return { enabled: true, hour: "02:00:00", scope_type: "tag", scope_ids: [1] }
			}
			throw new Error(`unexpected ${url}`)
		},
	})
	const comp = await component("components/PkgDashboard.js")
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })
	await ctx.load()
	assert.equal(ctx.automationStatus.enabled, true)
	assert.deepEqual(generic.calls.map((c) => c.url), [
		"/pkgmgr/dashboard/",
		"/pkgmgr/automation/",
	])

	const failing = makeGeneric({
		get: async (url) => {
			if (url === "/pkgmgr/dashboard/") return { machines: {}, by_manager: {} }
			throw httpError(500, { detail: "automation unavailable" })
		},
	})
	const other = instantiate(comp, { mocks: { $api: { generic: failing } } })
	await other.load()
	assert.equal(other.errored, false)
	assert.match(other.automationWarning, /automation_load_failed/)

	// Embedded automation remains a one-request compatibility path.
	const embedded = makeGeneric({
		get: async () => ({ machines: {}, automation: { enabled: false } }),
	})
	const legacy = instantiate(comp, { mocks: { $api: { generic: embedded } } })
	await legacy.load()
	assert.equal(embedded.calls.length, 1)
	assert.deepEqual(legacy.automationStatus, { enabled: false })
})

test("job results accept paginated responses and follow every page", async () => {
	const generic = makeGeneric({
		get: async (url, arg) => {
			assert.equal(url, "/pkgmgr/jobs/1/results/")
			if (arg.offset === 0) {
				return {
					results: [{ asset: 1, status: 3, date_created: "2024-01-01T00:00:00Z" }],
					next: "next-page",
				}
			}
			return {
				results: [{ asset: 2, status: 0, date_created: "2024-01-01T00:00:00Z" }],
				next: null,
			}
		},
	})
	const comp = await component("components/PkgJobs.js")
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })
	await ctx.showJobResults({ id: 1 })
	assert.equal(ctx.resultsRows.length, 2)
	assert.equal(generic.calls.length, 2)
	assert.equal(ctx.resultsLoading, false)
})

test("results table separates the deploy time from the observed finish", async () => {
	// Core stamps every target of a job with the same date_created, so a single
	// "Date" column read as if the fleet finished at once. The extension now
	// shows the deploy time and the moment it observed a terminal status.
	const generic = makeGeneric({
		get: async () => ({
			results: [
				{
					asset: 1,
					status: 0,
					comment: "Success",
					date_created: "2026-12-29T15:32:25Z",
					status_changed_at: "2026-12-29T15:41:07Z",
				},
				{
					asset: 2,
					status: 1,
					comment: "",
					date_created: "2026-12-29T15:32:25Z",
					status_changed_at: null,
				},
			],
			next: null,
		}),
	})
	const comp = await component("components/PkgJobs.js")
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })
	await ctx.showJobResults({ id: 1 })

	assert.deepEqual(ctx.resultsHeader, [
		"asset_name",
		"status",
		"comment",
		"date_created",
		"status_changed_at",
	])
	const [finished, pending] = ctx.resultsRows
	// both rows keep core's (identical) deploy time...
	assert.equal(finished.date_created, pending.date_created)
	// ...but only the finished one has an observed completion
	assert.notEqual(finished.status_changed_at, "—")
	assert.equal(pending.status_changed_at, "—")

	// the column labels say which is which, and the hint explains the source
	const source = readFileSync(join(FRONTEND, "components/PkgJobs.js"), "utf8")
	assert.match(source, /pkgmgr\.result_deployed/)
	assert.match(source, /pkgmgr\.result_finished/)
	assert.match(source, /pkgmgr\.result_finished_hint/)
})

test("a terminal result without an observation is not shown as pending", async () => {
	// The backend records the finish time (1.8.0+). A terminal result without
	// one means "finished before this extension watched it" (or an older
	// backend) - a dash there would read as "still pending", which is wrong.
	const generic = makeGeneric({
		get: async () => ({
			results: [
				{
					asset: 1,
					status: 0,
					comment: "Success",
					date_created: "2026-12-29T16:05:39Z",
					status_changed_at: "2026-12-29T16:09:02Z",
				},
				{
					asset: 2,
					status: 3,
					comment: "FAILURE exit=1",
					date_created: "2026-12-29T16:05:39Z",
					status_changed_at: null,
				},
				{
					asset: 3,
					status: 1,
					comment: "",
					date_created: "2026-12-29T16:05:39Z",
					status_changed_at: null,
				},
			],
			next: null,
		}),
	})
	const comp = await component("components/PkgJobs.js")
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })
	await ctx.showJobResults({ id: 1 })
	const [recorded, unrecorded, pending] = ctx.resultsRows
	assert.notEqual(recorded.status_changed_at, "—")
	assert.equal(unrecorded.status_changed_at, "pkgmgr.result_finished_unrecorded")
	assert.equal(pending.status_changed_at, "—")
})

test("the preview warns when winget does not know the package id", async () => {
	const comp = await component("components/PkgJobModal.js")
	const ctx = instantiate(comp, {
		props: { type: "install", packageId: "Firefox.Firefox.de" },
	})
	ctx.$t = (key, params) => (params ? `${key}|${params.packageId}` : key)

	ctx.preview = { asset_ids: [1], target_count: 1, package_id_known: false }
	assert.equal(
		ctx.unknownPackageNotice,
		"pkgmgr.package_id_unknown|Firefox.Firefox.de"
	)

	// a known id, an unknown verdict (no index) and a non-winget provider stay silent
	for (const verdict of [true, null, undefined]) {
		ctx.preview = { asset_ids: [1], target_count: 1, package_id_known: verdict }
		assert.equal(ctx.unknownPackageNotice, "")
	}

	const source = readFileSync(join(FRONTEND, "components/PkgJobModal.js"), "utf8")
	assert.match(source, /v-if="unknownPackageNotice"/)
})

test("asset slot renders per-manager states and accepts legacy/empty responses", async () => {
	let machineResponse = [
		{ id: 1, manager: "apt", pm_available: true, pending_upgrade_count: 1 },
		{ id: 2, manager: "flatpak", pm_available: true, pending_upgrade_count: 2 },
	]
	const generic = makeGeneric({
		get: async (url) => {
			if (url === "/pkgmgr/machines/") return machineResponse
			if (url === "/pkgmgr/installed/") {
				return {
					results: [
						{ id: 1, manager: "apt", is_upgradable: false, package_id: "a" },
						{ id: 2, manager: "flatpak", is_upgradable: true, package_id: "b" },
					],
					next: null,
				}
			}
			return []
		},
	})
	const comp = await component("components/PkgAssetSlot.js")
	const ctx = instantiate(comp, {
		props: { assetId: "3" },
		mocks: { $api: { generic } },
	})
	ctx.permsOk = true
	ctx.permsChecked = true
	await ctx.load()
	assert.equal(ctx.states.length, 2)
	assert.deepEqual(ctx.managerTabs.map((t) => t.key), ["", "apt", "flatpak"])
	ctx.selectedManager = "apt"
	assert.equal(ctx.selectedState.manager, "apt")
	assert.deepEqual(ctx.installedFiltered.map((r) => r.package_id), ["a"])
	assert.deepEqual(ctx.upgradableFiltered.map((r) => r.package_id), [])

	machineResponse = { results: [{ id: 3, manager: "apt", pm_available: true }] }
	ctx.selectedManager = ""
	await ctx.load()
	assert.equal(ctx.states.length, 1)
	assert.equal(ctx.selectedState.id, 3)
	machineResponse = { id: 4, manager: "legacy", pm_available: false }
	await ctx.load()
	assert.equal(ctx.states.length, 1)
	assert.equal(ctx.states[0].id, 4)
	machineResponse = []
	await ctx.load()
	assert.deepEqual(ctx.states, [])
})

test("asset slot hides sub-tabs of unavailable providers", async () => {
	// Windows with winget available but WSL/brew not installed: the brew
	// state row (pm_available=false) must not produce a Homebrew pill.
	let machineResponse = {
		results: [
			{ id: 1, manager: "winget", pm_available: true },
			{ id: 2, manager: "brew", pm_available: false },
		],
	}
	const generic = makeGeneric({
		get: async () => {
			if (machineResponse.results) {
				return machineResponse
			}
			return machineResponse
		},
	})
	const comp = await component("components/PkgAssetSlot.js")
	const ctx = instantiate(comp, {
		props: { assetId: "5" },
		mocks: { $api: { generic } },
	})
	ctx.permsOk = true
	ctx.permsChecked = true
	await ctx.load()
	assert.equal(ctx.states.length, 2)
	assert.deepEqual(ctx.managerTabs, [])
	machineResponse = {
		results: [
			{ id: 1, manager: "winget", pm_available: true },
			{ id: 2, manager: "brew", pm_available: false },
			{ id: 3, manager: "apt", pm_available: true },
		],
	}
	await ctx.load()
	assert.deepEqual(ctx.managerTabs.map((t) => t.key), ["", "winget", "apt"])
})

test("asset navigation to an empty ID invalidates the previous load", async () => {
	const pending = deferred()
	const generic = makeGeneric({ get: () => pending.promise })
	const comp = await component("components/PkgAssetSlot.js")
	const ctx = instantiate(comp, {
		props: { assetId: 3 },
		mocks: { $api: { generic } },
	})
	ctx.permsOk = true
	const oldLoad = ctx.load()
	ctx.assetId = null
	await ctx.load()
	pending.resolve([{ id: 99, manager: "apt", is_upgradable: false }])
	await oldLoad
	assert.deepEqual(ctx.states, [])
})

test("asset slot permission gate denies data loads without required permissions", async () => {
	storage.clear()
	const generic = makeGeneric()
	const api = makeApi({
		http: { get: async () => ({ data: { full_permissions: [] } }) },
	})
	const comp = await component("components/PkgAssetSlot.js", api)
	const ctx = instantiate(comp, {
		props: { assetId: 3 },
		mocks: { $api: { generic } },
	})
	await ctx.checkPermissions()
	assert.equal(ctx.permsChecked, true)
	assert.equal(ctx.permsOk, false)
	assert.equal(generic.calls.length, 0)
})

test("detail tab injects a CLONED category through axios interceptors", async () => {
	window.location.pathname = "/inventory/machine/3"
	storage.set(
		"permissions",
		["pkgmgr_view_pkgmachinestate", "pkgmgr_view_pkginstalled"].join(",")
	)
	const { installDetailTab, PKGMGR_DETAIL_CATEGORY_ID } = await loadFrontend(
		"lib/detailTab.js"
	)

	// axios-like client: request/response interceptors compose, the transport
	// returns the core payload
	function makeClient(payload) {
		const request = []
		const response = []
		return {
			interceptors: {
				request: { use: (fn) => request.push(fn) },
				response: { use: (fn) => response.push(fn) },
			},
			async get(url, config = {}) {
				let cfg = { params: {}, ...config, url }
				for (const hook of request) cfg = await hook(cfg)
				let result = {
					config: cfg,
					data: typeof payload === "function" ? payload(cfg) : payload,
					status: 200,
					headers: {},
				}
				for (const hook of response) result = await hook(result)
				return result
			},
		}
	}

	const allowed = { hasPermissions: () => true }
	const core = [{ id: 1, name: "core" }]
	const client = makeClient(core)
	assert.equal(installDetailTab({ http: client, ...allowed }), true)
	assert.equal(installDetailTab({ http: client, ...allowed }), false, "installed once")
	// the Detail page fetches the asset base first; the injection is gated on it
	await client.get("asset/bases/3/")
	const first = await client.get("categories/", {
		params: { expand: "inventory_sections" },
	})
	assert.equal(core.length, 1, "the host payload is never mutated")
	assert.equal(first.data.length, 2)
	const injected = first.data[1]
	assert.equal(injected.id, PKGMGR_DETAIL_CATEGORY_ID)
	assert.equal(injected.id, 9000, "the category id stays 9000")
	assert.equal(injected.name, "Package managers")
	// every injection hands out a fresh object and a fresh sections array
	injected.name = "mutated"
	injected.inventory_sections.push("mutated")
	const second = await client.get("categories/", {
		params: { expand: "inventory_sections" },
	})
	assert.equal(second.data[1].name, "Package managers")
	assert.deepEqual(second.data[1].inventory_sections, [])
	assert.notEqual(second.data[1], injected)

	// a host without an axios interceptor chain is left completely alone
	assert.equal(installDetailTab({ http: { get: () => {} }, ...allowed }), false)

	// outside the detail route nothing is injected
	window.location.pathname = "/pkgmgr"
	const elsewhere = await client.get("categories/", {
		params: { expand: "inventory_sections" },
	})
	assert.equal(elsewhere.data.length, 1)

	// denied permissions fail closed: no synthetic tab at all
	window.location.pathname = "/inventory/machine/3"
	storage.clear()
	const deniedClient = makeClient([{ id: 1, name: "core" }])
	assert.equal(installDetailTab({ http: deniedClient }), true)
	await deniedClient.get("asset/bases/3/")
	const denied = await deniedClient.get("categories/", {
		params: { expand: "inventory_sections" },
	})
	assert.equal(denied.data.length, 1)
	window.location.pathname = "/"
})


test("page uses providers endpoint, filters tabs, and chains providers after permissions", async () => {
	storage.clear()
	storage.set(
		"permissions",
		[
			"pkgmgr_view_pkgmachinestate",
			"pkgmgr_view_pkginstalled",
			"pkgmgr_view_pkgpackage",
			"pkgmgr_view_pkgjob",
			"pkgmgr_view_pkgrepository",
			"pkgmgr_change_pkgsettings",
		].join(",")
	)
	const calls = []
	const api = makeApi({
		http: {
			get: async (url) => {
				calls.push(url)
				if (url === "pkgmgr/providers/") {
					return { data: { managers: ["apt"], repository_managers: ["apt", "pacman"] } }
				}
				return { data: { full_permissions: [] } }
			},
		},
	})
	const comp = await component("components/PkgPage.js", api)
	const ctx = instantiate(comp, { mocks: { $route: { query: {} } } })
	await ctx.loadManagers()
	assert.ok(calls.includes("pkgmgr/providers/"))
	assert.deepEqual(ctx.managers, ["apt"])
	assert.deepEqual(ctx.repositoryManagers, ["apt", "pacman"])
	ctx.perms = ["pkgmgr_view_pkgjob"]
	assert.deepEqual(ctx.tabs.map((t) => t.key), ["jobs"])
	ctx.activeTab = "dashboard"
	ctx.ensureActiveTab()
	assert.equal(ctx.activeTab, "jobs")

	// A cache miss holds the providers request until myaccount settles.
	storage.clear()
	const account = deferred()
	const chainedCalls = []
	const chainedApi = makeApi({
		http: {
			get: (url) => {
				chainedCalls.push(url)
				if (url === "myaccount/") return account.promise
				return {
					data: { managers: ["apt"], repository_managers: ["apt"] },
				}
			},
		},
	})
	const chainedComp = await component("components/PkgPage.js", chainedApi)
	const chained = instantiate(chainedComp, { mocks: { $route: { query: {} } } })
	const initializing = chainedComp.created.call(chained)
	await flush()
	assert.ok(!chainedCalls.includes("pkgmgr/providers/"))
	account.resolve({
		data: {
			full_permissions: ["pkgmgr_view_pkgpackage", "pkgmgr_view_pkgmachinestate"],
		},
	})
	await initializing
	assert.ok(chainedCalls.includes("pkgmgr/providers/"))
	assert.ok(chainedCalls.indexOf("myaccount/") < chainedCalls.indexOf("pkgmgr/providers/"))
})

test("the menu entry is offered for the permission spelling the console stores", async () => {
	// Core's myaccount/ joins Django's "app.codename" with an UNDERSCORE, so a
	// dotted "pkgmgr.view_pkgpackage" never matches what the console holds and
	// the menu entry silently vanished - for superusers too. This is the exact
	// bug that made PkgMgr disappear from the console navigation.
	const oldFetch = globalThis.fetch
	const oldWarn = console.warn
	const oldWindow = globalThis.window
	try {
		globalThis.fetch = async () => ({ ok: true, json: async () => ({}) })
		console.warn = () => {}
		globalThis.window = { location: { pathname: "/" }, OCS_EXTENSIONS: {} }
		await importFreshPlugin()
		const register = globalThis.window.OCS_EXTENSIONS.pkgmgr.register

		async function registerWith(held) {
			let menu = null
			const api = makeApi({
				hasPermissions: (codes) => codes.every((code) => held.includes(code)),
				addMenuItem: (item) => {
					menu = item
				},
			})
			await register(api)
			return menu
		}

		// exactly what core stores for a superuser / granted group
		const stored = [
			"pkgmgr_view_pkgmachinestate",
			"pkgmgr_view_pkginstalled",
			"pkgmgr_view_pkgpackage",
			"pkgmgr_view_pkgjob",
		]
		let menu = await registerWith(stored)
		assert.ok(menu, "the menu entry must be registered for the stored codenames")
		assert.equal(menu.index, "pkgmgr")
		assert.equal(menu.link, "/pkgmgr")

		// one view permission is enough - the tabs gate themselves
		menu = await registerWith(["pkgmgr_view_pkginstalled"])
		assert.ok(menu, "any one view permission offers the entry")

		// a future core that keeps Django's dotted spelling keeps working
		menu = await registerWith(["pkgmgr.view_pkgpackage"])
		assert.ok(menu, "the dotted spelling is accepted as well")

		// and an operator without any pkgmgr permission does not get the entry
		menu = await registerWith(["pkgmgr_view_pkgjob"])
		assert.equal(menu, null)
	} finally {
		globalThis.fetch = oldFetch
		console.warn = oldWarn
		globalThis.window = oldWindow
	}
})

test("no dotted permission codename survives in any frontend module", async () => {
	// the console only ever holds "<app>_<codename>"; a dotted literal can
	// never match, so it silently hides whatever it gates
	const { readdirSync, readFileSync } = await import("node:fs")
	const { join } = await import("node:path")
	const offenders = []
	for (const dir of ["components", "lib", "."]) {
		const base = join(FRONTEND, dir)
		for (const file of readdirSync(base)) {
			if (!file.endsWith(".js")) continue
			const lines = readFileSync(join(base, file), "utf8").split("\n")
			lines.forEach((line, index) => {
				// only the declaration sites of permission lists and the
				// hasPermissions() calls decide visibility
				const gates =
					/hasPermissions?\(/.test(line) ||
					/(MENU_PERMISSIONS|SLOT_PERMS|_PERMISSIONS)\s*[=:]/.test(line) ||
					/^\s*"pkgmgr[._][a-z_]+",?$/.test(line)
				if (!gates) return
				for (const match of line.matchAll(/["']([a-z_]+\.[a-z_]+)["']/g)) {
					offenders.push(`${dir}/${file}:${index + 1}: ${match[1]}`)
				}
			})
		}
	}
	assert.deepEqual(offenders, [])
})

test("plugin registration isolates a failed page import from later steps", async () => {
	const oldFetch = globalThis.fetch
	const oldWarn = console.warn
	const oldWindow = globalThis.window
	let slotRegistered = false
	let detailInstalled = false
	let routeRegistered = false
	try {
		globalThis.fetch = async () => ({ ok: true, json: async () => ({}) })
		console.warn = () => {}
		globalThis.window = { location: { pathname: "/" }, OCS_EXTENSIONS: {} }
		const plugin = await loadFrontend("plugin.js")
		const api = makeApi({
			importModule: async (path) => {
				if (path.includes("PkgPage.js")) throw new Error("broken page import")
				if (path.includes("PkgAssetSlot.js")) return { createComponent: async () => ({}) }
				if (path.includes("detailTab.js")) {
					return { installDetailTab: () => { detailInstalled = true } }
				}
				throw new Error(`unexpected ${path}`)
			},
			addRoute: () => { routeRegistered = true },
			registerSlot: () => { slotRegistered = true },
		})
		await globalThis.window.OCS_EXTENSIONS.pkgmgr.register(api)
		assert.equal(routeRegistered, false)
		assert.equal(slotRegistered, true)
		assert.equal(detailInstalled, true)
		assert.ok(plugin)
	} finally {
		globalThis.fetch = oldFetch
		console.warn = oldWarn
		globalThis.window = oldWindow
	}
})

// Self-update notice: the dashboard compares the installed extension version
// against the latest GitHub release. The check must stay best-effort — offline,
// rate-limited or malformed upstream data may never produce a notice or break
// the page.
function memoryStorage() {
	const data = new Map()
	return {
		getItem: (key) => (data.has(key) ? data.get(key) : null),
		setItem: (key, value) => data.set(key, String(value)),
		removeItem: (key) => data.delete(key),
	}
}

test("updateCheck parses plain and v-prefixed versions", async () => {
	const { parseVersion } = await loadFrontend("lib/updateCheck.js")
	assert.deepEqual(parseVersion("v1.2.3"), [1, 2, 3])
	assert.deepEqual(parseVersion("1.0.0"), [1, 0, 0])
	assert.equal(parseVersion("1.2"), null)
	assert.equal(parseVersion("1.2.3.4"), null)
	assert.equal(parseVersion("v1.2.x"), null)
	assert.equal(parseVersion(""), null)
	assert.equal(parseVersion(null), null)
})

test("updateCheck compares versions numerically and fails closed", async () => {
	const { isNewerVersion } = await loadFrontend("lib/updateCheck.js")
	assert.equal(isNewerVersion("1.1.0", "1.0.0"), true)
	assert.equal(isNewerVersion("1.0.1", "1.0.0"), true)
	assert.equal(isNewerVersion("2.0.0", "1.9.9"), true)
	assert.equal(isNewerVersion("1.0.0", "1.0.0"), false)
	assert.equal(isNewerVersion("1.0.0", "1.1.0"), false)
	// ten is newer than nine, unlike a lexicographic comparison
	assert.equal(isNewerVersion("1.0.10", "1.0.9"), true)
	assert.equal(isNewerVersion("garbage", "1.0.0"), false)
	assert.equal(isNewerVersion("1.0.0", ""), false)
})

test("updateCheck reports a newer GitHub release", async () => {
	const { checkForUpdate } = await loadFrontend("lib/updateCheck.js")
	const calls = []
	const fetchImpl = async (url, options) => {
		calls.push({ url, options })
		return {
			ok: true,
			json: async () => ({
				tag_name: "v9.9.9",
				html_url: "https://github.com/devilAPI/ocs-pkgmgr/releases/tag/v9.9.9",
			}),
		}
	}
	const info = await checkForUpdate("1.0.0", {
		fetchImpl,
		storage: memoryStorage(),
		now: 1000,
	})
	assert.deepEqual(info, {
		version: "9.9.9",
		url: "https://github.com/devilAPI/ocs-pkgmgr/releases/tag/v9.9.9",
	})
	assert.equal(calls.length, 1)
	assert.match(calls[0].url, /ocs-pkgmgr\/releases\/latest$/)
})

test("updateCheck stays silent for an equal or older release", async () => {
	const { checkForUpdate } = await loadFrontend("lib/updateCheck.js")
	for (const tag of ["v1.0.0", "v0.9.0"]) {
		const info = await checkForUpdate("1.0.0", {
			fetchImpl: async () => ({ ok: true, json: async () => ({ tag_name: tag }) }),
			storage: memoryStorage(),
			now: 1000,
		})
		assert.equal(info, null)
	}
})

test("updateCheck never throws when GitHub is unreachable", async () => {
	const { checkForUpdate } = await loadFrontend("lib/updateCheck.js")
	const failing = async () => {
		throw new Error("offline")
	}
	assert.equal(
		await checkForUpdate("1.0.0", {
			fetchImpl: failing,
			storage: memoryStorage(),
			now: 1000,
		}),
		null
	)
	const rateLimited = async () => ({ ok: false, status: 403, json: async () => ({}) })
	assert.equal(
		await checkForUpdate("1.0.0", {
			fetchImpl: rateLimited,
			storage: memoryStorage(),
			now: 1000,
		}),
		null
	)
	const malformed = async () => ({ ok: true, json: async () => ({ tag_name: "nightly" }) })
	assert.equal(
		await checkForUpdate("1.0.0", {
			fetchImpl: malformed,
			storage: memoryStorage(),
			now: 1000,
		}),
		null
	)
})

test("updateCheck skips the network when a fresh lookup is cached", async () => {
	const { checkForUpdate, UPDATE_CHECK_TTL_MS } = await loadFrontend(
		"lib/updateCheck.js"
	)
	const storage = memoryStorage()
	let calls = 0
	const fetchImpl = async () => {
		calls++
		return {
			ok: true,
			json: async () => ({ tag_name: "v2.0.0", html_url: "https://example.test/2" }),
		}
	}
	const first = await checkForUpdate("1.0.0", { fetchImpl, storage, now: 1000 })
	assert.deepEqual(first, { version: "2.0.0", url: "https://example.test/2" })
	const second = await checkForUpdate("1.0.0", {
		fetchImpl,
		storage,
		now: 1000 + UPDATE_CHECK_TTL_MS - 1,
	})
	assert.deepEqual(second, { version: "2.0.0", url: "https://example.test/2" })
	assert.equal(calls, 1, "cached lookup must not hit the API again")
})

test("updateCheck refreshes the cache once it expires", async () => {
	const { checkForUpdate, UPDATE_CHECK_TTL_MS } = await loadFrontend(
		"lib/updateCheck.js"
	)
	const storage = memoryStorage()
	let calls = 0
	const fetchImpl = async () => {
		calls++
		return { ok: true, json: async () => ({ tag_name: "v2.0.0" }) }
	}
	await checkForUpdate("1.0.0", { fetchImpl, storage, now: 1000 })
	await checkForUpdate("1.0.0", { fetchImpl, storage, now: 1000 + UPDATE_CHECK_TTL_MS })
	assert.equal(calls, 2)
})

test("updateCheck does nothing without a parseable installed version", async () => {
	const { checkForUpdate } = await loadFrontend("lib/updateCheck.js")
	let calls = 0
	const fetchImpl = async () => {
		calls++
		return { ok: true, json: async () => ({ tag_name: "v2.0.0" }) }
	}
	assert.equal(await checkForUpdate("", { fetchImpl, storage: memoryStorage() }), null)
	assert.equal(await checkForUpdate("dev", { fetchImpl, storage: memoryStorage() }), null)
	assert.equal(calls, 0)
})

test("dashboard exposes the installed version for the update notice", async () => {
	const comp = await component("components/PkgDashboard.js")
	const state = comp.data()
	assert.equal(state.installedVersion, "")
	assert.equal(state.updateAvailable, null)
	// the notice is dismissible, and the dismissal is per release version
	assert.equal(state.updateDismissed, false)
	const source = readFileSync(join(FRONTEND, "components/PkgDashboard.js"), "utf8")
	assert.match(source, /checkForUpdate/)
	assert.match(source, /stats\?\.installed_version/)
	assert.match(source, /pkgmgr\.update_available/)
})

test("fetchLatestRelease reports the release even when it is not newer", async () => {
	const { fetchLatestRelease } = await loadFrontend("lib/updateCheck.js")
	const latest = await fetchLatestRelease({
		fetchImpl: async () => ({
			ok: true,
			json: async () => ({ tag_name: "v1.1.0", html_url: "https://example.test/1.1.0" }),
		}),
		storage: memoryStorage(),
		now: 1000,
	})
	assert.deepEqual(latest, { version: "1.1.0", url: "https://example.test/1.1.0" })
	// Every test passes fetchImpl explicitly: a test must never touch the
	// network (Node ships a global fetch, so silence it here).
	const savedFetch = globalThis.fetch
	globalThis.fetch = undefined
	try {
		assert.equal(await fetchLatestRelease({ storage: memoryStorage() }), null)
	} finally {
		globalThis.fetch = savedFetch
	}
})

test("fetchLatestRelease force=true ignores a warm cache", async () => {
	const { fetchLatestRelease } = await loadFrontend("lib/updateCheck.js")
	const storage = memoryStorage()
	let calls = 0
	const fetchImpl = async () => {
		calls++
		return { ok: true, json: async () => ({ tag_name: "v2.0.0" }) }
	}
	await fetchLatestRelease({ fetchImpl, storage, now: 1000 })
	const cached = await fetchLatestRelease({ fetchImpl, storage, now: 1500 })
	assert.equal(cached.version, "2.0.0")
	assert.equal(calls, 1)
	const forced = await fetchLatestRelease({ fetchImpl, storage, now: 1500, force: true })
	assert.equal(forced.version, "2.0.0")
	assert.equal(calls, 2, "force must bypass the cache")
})

test("the dashboard notice is dismissible and remembers the dismissed release", async () => {
	// Unified with ocs-winupdate-v3 and ocs-runschedules: both offer a close
	// button. pkgmgr persists the dismissal per release version (runschedules'
	// behaviour) so the notice returns for the NEXT release, not every visit.
	const comp = await component("components/PkgDashboard.js")
	const ctx = instantiate(comp, {
		data: { updateAvailable: { version: "9.9.9", url: "https://example.test" } },
	})
	assert.equal(ctx.updateDismissed, false)
	ctx.dismissUpdateNotice()
	assert.equal(ctx.updateDismissed, true)
	assert.equal(storage.get("pkgmgr_update_dismissed_9.9.9"), "1")
	// a later visit restores the dismissal for that same version...
	assert.equal(ctx.wasNoticeDismissed("9.9.9"), true)
	// ...but a newer release shows the notice again
	assert.equal(ctx.wasNoticeDismissed("10.0.0"), false)

	const source = readFileSync(join(FRONTEND, "components/PkgDashboard.js"), "utf8")
	assert.match(source, /alert-dismissible/)
	assert.match(source, /btn-close/)
	assert.match(source, /updateAvailable && !updateDismissed/)
})

test("settings shows the installed version and can check on demand", async () => {
	const comp = await component("components/PkgSettingsPanel.js")
	const state = comp.data()
	assert.equal(state.checkingUpdate, false)
	assert.equal(state.latestRelease, null)
	assert.equal(state.updateChecked, false)
	assert.equal(typeof comp.methods.refreshUpdateInfo, "function")
	const source = readFileSync(
		join(FRONTEND, "components/PkgSettingsPanel.js"),
		"utf8"
	)
	assert.match(source, /pkgmgr\.version_installed/)
	assert.match(source, /installed_version/)
	assert.match(source, /fetchLatestRelease/)
})

test("console and backend version constants stay in step", async () => {
	const { CONSOLE_VERSION } = await loadFrontend("lib/version.js")
	const manifest = JSON.parse(
		readFileSync(
			join(ROOT, "pkgmgr", "backend", "pkgmgr", "extension.json"),
			"utf8"
		)
	)
	assert.equal(
		CONSOLE_VERSION,
		manifest.version,
		"lib/version.js and extension.json must be bumped together"
	)
})

test("settings names a stale backend instead of showing a bare unknown", async () => {
	const comp = await component("components/PkgSettingsPanel.js")
	// backend reported nothing (files copied, service never restarted)
	const stale = instantiate(comp, { data: { settings: { installed_version: "" } } })
	assert.equal(stale.backendVersion, "")
	assert.equal(stale.backendVersionMissing, true)
	assert.match(stale.updateInfoMessage, /version_backend_missing/)
	assert.equal(stale.updateInfoClass, "text-warning")

	// backend and console disagree
	const behind = instantiate(comp, {
		data: { settings: { installed_version: "1.0.0" } },
	})
	assert.equal(behind.versionMismatch, true)
	assert.match(behind.updateInfoMessage, /version_mismatch/)

	// in step and up to date
	const current = instantiate(comp, {
		data: {
			settings: { installed_version: comp.data().consoleVersion },
			latestRelease: { version: comp.data().consoleVersion, url: "u" },
			updateChecked: true,
		},
	})
	assert.equal(current.versionMismatch, false)
	assert.equal(current.updateInfoMessage, "pkgmgr.version_up_to_date")
})

test("settings keeps the UpgradeAll blacklist as one id per line", async () => {
	const comp = await component("components/PkgSettingsPanel.js")
	const state = comp.data()
	assert.deepEqual(state.settings.upgrade_blacklist, [])
	assert.equal(state.blacklistText, "")

	// blank lines, padding and duplicates are normalised before saving
	const ctx = instantiate(comp, {
		data: { blacklistText: "  Microsoft.Edge \n\nvim\nMicrosoft.Edge\n" },
	})
	assert.deepEqual(ctx.blacklistEntries(), ["Microsoft.Edge", "vim"])

	// the panel sends exactly the parsed list
	assert.match(
		readFileSync(join(FRONTEND, "components/PkgSettingsPanel.js"), "utf8"),
		/upgrade_blacklist: this\.blacklistEntries\(\)/
	)
})

test("settings renders the blacklist editor with its hint", async () => {
	const source = readFileSync(
		join(FRONTEND, "components/PkgSettingsPanel.js"),
		"utf8"
	)
	assert.match(source, /pkgmgr\.settings_blacklist/)
	assert.match(source, /pkgmgr\.settings_blacklist_hint/)
	assert.match(source, /blacklistText/)
	const locale = JSON.parse(
		readFileSync(join(FRONTEND, "locales/en.json"), "utf8")
	)
	assert.equal(typeof locale.pkgmgr.settings_blacklist, "string")
	assert.match(locale.pkgmgr.settings_blacklist_hint, /winget pin/)
})

// ---------------------------------------------------------------------------
// Repository-sourced search hits (custom repositories in Search & deploy)
// ---------------------------------------------------------------------------

test("search labels repository hits and explains repositories it cannot index", async () => {
	const generic = makeGeneric({
		get: async () => ({
			results: [
				{
					PackageIdentifier: "hello-repo-only",
					Name: "hello-repo-only",
					Version: "9.9",
					Publisher: "internal-deb",
					Source: "internal-deb",
					Repository: 7,
					RepositoryName: "internal-deb",
				},
				{ PackageIdentifier: "Debian", Name: "Debian", Publisher: "Debian" },
			],
			index_available: true,
			repositories: [
				{ id: 7, name: "internal-deb", searchable: true, indexed: true, stale: false },
				{
					id: 8,
					name: "flatpak-copy",
					searchable: false,
					indexed: false,
					reason: "OSTree summary is not a package list",
				},
				{
					id: 9,
					name: "not-yet",
					searchable: true,
					indexed: false,
					reason: "no index built yet",
				},
			],
		}),
	})
	const comp = await component("components/PkgSearch.js")
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })
	ctx.manager = "apt"
	ctx.query = "hello"
	await ctx.search()

	// The badged hit names its repository; a built-in hit has no badge.
	assert.equal(ctx.sourceLabel(ctx.results[0]), "internal-deb")
	assert.equal(ctx.sourceLabel(ctx.results[1]), "")
	assert.equal(ctx.repositories.length, 3)

	// Only the repositories that contribute nothing are announced.
	assert.deepEqual(
		ctx.repoSearchNotices.map((n) => n.name),
		["flatpak-copy", "not-yet"]
	)
	assert.match(ctx.repoSearchNotices[0].reason, /OSTree/)

	// Deploying a repository hit keeps the repository name for the hint and
	// still sends the plain package id to the job modal.
	ctx.startDeploy("hello-repo-only", "hello-repo-only", "internal-deb", "", "internal-deb")
	assert.equal(ctx.deployPackageId, "hello-repo-only")
	assert.equal(ctx.deployManager, "apt")
	assert.equal(ctx.deployRepository, "internal-deb")
	ctx.startDeploy("htop", "htop", "", "", "")
	assert.equal(ctx.deployRepository, "", "built-in hits carry no repository hint")

	const source = readFileSync(join(FRONTEND, "components/PkgSearch.js"), "utf8")
	assert.match(source, /badge bg-info/)
	assert.match(source, /sourceLabel\(r\)/)
	assert.match(source, /pkgmgr\.search_repo_notice_title/)
	assert.match(source, /pkgmgr\.search_repo_deploy_hint/)
	assert.match(source, /pkgmgr\.search_source/)
	// the old pseudo-hits (a repository listed as a deployable package) are gone
	assert.doesNotMatch(source, /pkgmgr-repository/)
})

test("repositories tab shows index state and refreshes one or all indexes", async () => {
	const repos = [
		{
			id: 1,
			name: "internal-deb",
			manager: "apt",
			url: "https://repo.example/deb",
			enabled: true,
			repository_index: { searchable: true, indexed: true, stale: false, entry_count: 42 },
		},
		{
			id: 2,
			name: "flathub-copy",
			manager: "flatpak",
			url: "https://repo.example/flatpak",
			enabled: true,
			repository_index: {
				searchable: false,
				indexed: false,
				reason: "OSTree summary is not a package list",
			},
		},
		{
			id: 3,
			name: "not-yet",
			manager: "dnf",
			url: "https://repo.example/rpm",
			enabled: true,
			repository_index: { searchable: true, indexed: false, reason: "no index built yet" },
		},
		{
			id: 4,
			name: "old-mirror",
			manager: "apt",
			url: "https://repo.example/old",
			enabled: true,
			repository_index: { searchable: true, indexed: true, stale: true, reason: "stale" },
		},
		{
			id: 5,
			name: "disabled-repo",
			manager: "apt",
			url: "https://repo.example/off",
			enabled: false,
			repository_index: { searchable: true, indexed: true },
		},
	]
	const generic = makeGeneric({
		get: async () => ({ results: repos, next: null }),
		post: async (url) => {
			assert.equal(url, "/pkgmgr/repositories/refresh/")
			return { refreshed: 1, failed: 0, skipped: 2, ok: true, results: [] }
		},
	})
	const comp = await component("components/PkgRepositories.js")
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })
	await ctx.load()

	const states = Object.fromEntries(ctx.repos.map((r) => [r.name, ctx.repoIndexState(r)]))
	assert.deepEqual(states, {
		"internal-deb": "searchable",
		"flathub-copy": "unsupported",
		"not-yet": "pending",
		"old-mirror": "stale",
		"disabled-repo": "disabled",
	})
	assert.equal(ctx.repoIndexLabel(ctx.repos[1]), "pkgmgr.repo_index_unsupported")
	assert.match(ctx.repoIndexDetail(ctx.repos[1]), /OSTree/)
	assert.match(ctx.repoIndexDetail(ctx.repos[0]), /repo_index_entries/)
	assert.match(ctx.repoIndexClass(ctx.repos[0]), /bg-success/)

	// per-repository refresh sends exactly that repository
	await ctx.refreshRepoIndex(ctx.repos[0])
	let call = generic.calls.filter((c) => c.url === "/pkgmgr/repositories/refresh/").pop()
	assert.deepEqual(call.arg, { repo_ids: [1], force: true })
	assert.equal(ctx.indexOk, true)
	assert.equal(ctx.indexBusyId, null)

	// all-repositories refresh sends an empty id list (=> every repository)
	await ctx.refreshIndex()
	call = generic.calls.filter((c) => c.url === "/pkgmgr/repositories/refresh/").pop()
	assert.deepEqual(call.arg, { repo_ids: [], force: true })
	assert.match(ctx.indexMsg, /repo_index_refresh_done/)

	const source = readFileSync(
		join(FRONTEND, "components/PkgRepositories.js"),
		"utf8"
	)
	assert.match(source, /pkgmgr\.repo_index_refresh_all/)
	assert.match(source, /repoIndexState\(r\)/)
})

test("repository index refresh failure is reported, not swallowed", async () => {
	const post = deferred()
	const generic = makeGeneric({
		get: async () => ({
			results: [
				{
					id: 1,
					name: "internal-deb",
					manager: "apt",
					url: "https://repo.example/deb",
					enabled: true,
					repository_index: { searchable: true, indexed: true, entry_count: 3 },
				},
			],
			next: null,
		}),
		post: () => post.promise,
	})
	const comp = await component("components/PkgRepositories.js")
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })
	await ctx.load()

	const pending = ctx.refreshRepoIndex(ctx.repos[0])
	// in-flight guard: a second click must not start a second refresh
	await ctx.refreshRepoIndex(ctx.repos[0])
	assert.equal(
		generic.calls.filter((c) => c.url === "/pkgmgr/repositories/refresh/").length,
		1
	)
	post.reject(httpError(400, { detail: "force must be a boolean" }))
	await pending
	assert.equal(ctx.indexOk, false)
	assert.match(ctx.indexMsg, /repo_index_refresh_failed/)
	assert.equal(ctx.indexBusyId, null)
})

// ---------------------------------------------------------------------------
// Complete CSV exports (lib/csvExport.js)
// ---------------------------------------------------------------------------

function fakeDownloadDom({ failClick = false } = {}) {
	const clicked = []
	const revoked = []
	return {
		clicked,
		revoked,
		document: {
			createElement: () => ({
				href: null,
				attrs: {},
				setAttribute(name, value) {
					this.attrs[name] = value
				},
				click() {
					if (failClick) throw new Error("click failed")
					clicked.push(this)
				},
				remove() {},
			}),
			body: { appendChild() {} },
		},
		urlApi: {
			createObjectURL: () => "blob:export",
			revokeObjectURL: (href) => revoked.push(href),
		},
	}
}

function blobHttp(response, calls = []) {
	return {
		async get(url, config) {
			calls.push({ url, config })
			return response
		},
	}
}

test("csv export uses the server filename and always revokes the blob URL", async () => {
	const { downloadCsv } = await loadFrontend("lib/csvExport.js")
	const dom = fakeDownloadDom()
	const calls = []
	const http = blobHttp(
		{
			data: new Blob(["package_id\nhtop"]),
			headers: { get: () => 'attachment; filename="pkgmgr-installed-export.csv"' },
		},
		calls
	)
	const filename = await downloadCsv(
		http,
		"/pkgmgr/installed/export/",
		{ search: "edge", upgradable: "true" },
		"fallback.csv",
		{ document: dom.document, urlApi: dom.urlApi }
	)
	assert.equal(filename, "pkgmgr-installed-export.csv")
	assert.equal(calls.length, 1)
	assert.equal(calls[0].url, "/pkgmgr/installed/export/")
	assert.deepEqual(calls[0].config.params, { search: "edge", upgradable: "true" })
	assert.equal(calls[0].config.responseType, "blob", "the CSV arrives as a blob")
	assert.equal(dom.clicked.length, 1)
	assert.equal(dom.clicked[0].attrs.download, "pkgmgr-installed-export.csv")
	assert.deepEqual(dom.revoked, ["blob:export"])
})

test("csv export falls back to its filename and revokes on a failed click", async () => {
	const { downloadCsv, filenameFromContentDisposition } = await loadFrontend(
		"lib/csvExport.js"
	)
	assert.equal(filenameFromContentDisposition(null, "fb.csv"), "fb.csv")
	assert.equal(
		filenameFromContentDisposition(
			"attachment; filename*=UTF-8''pkgmgr%20machines.csv",
			"fb.csv"
		),
		"pkgmgr machines.csv"
	)
	const dom = fakeDownloadDom({ failClick: true })
	await assert.rejects(
		downloadCsv(blobHttp({ data: "x", headers: {} }), "/pkgmgr/machines/export/", {}, "machines.csv", {
			document: dom.document,
			urlApi: dom.urlApi,
		}),
		/click failed/
	)
	assert.deepEqual(dom.revoked, ["blob:export"], "the object URL is always revoked")
})

test("an aborted export never starts a download", async () => {
	const { downloadCsv } = await loadFrontend("lib/csvExport.js")
	const dom = fakeDownloadDom()
	const controller = new AbortController()
	const http = {
		async get() {
			// the export is cancelled while the response is in flight
			controller.abort()
			return { data: new Blob(["a"]), headers: {} }
		},
	}
	await assert.rejects(
		downloadCsv(http, "/pkgmgr/machines/export/", {}, "f.csv", {
			signal: controller.signal,
			document: dom.document,
			urlApi: dom.urlApi,
		}),
		(error) => error.name === "AbortError"
	)
	assert.equal(dom.clicked.length, 0, "no download may start for an aborted export")
	assert.deepEqual(dom.revoked, [], "no blob URL is created before the abort check")
})

test("the export buttons call the backend export endpoints, not a local export", async () => {
	const machines = await component("components/PkgMachines.js")
	const machinesCtx = instantiate(machines, {
		mocks: {
			$api: {
				generic: makeGeneric({ get: () => ({ results: [], next: null }) }),
				http: blobHttp({ data: new Blob(["a"]), headers: {} }),
			},
		},
	})
	const machineUrls = []
	machinesCtx.$api = {
		generic: makeGeneric({ get: () => ({ results: [], next: null }) }),
		http: blobHttp({ data: new Blob(["a"]), headers: {} }, machineUrls),
	}
	globalThis.URL = {
		createObjectURL: () => "blob:export",
		revokeObjectURL: () => {},
	}
	machinesCtx.filter = "pc-1"
	await machinesCtx.exportCsv()
	assert.equal(machineUrls.length, 1)
	assert.equal(machineUrls[0].url, "/pkgmgr/machines/export/")
	assert.equal(machineUrls[0].config.params.search, "pc-1")
	assert.equal(machinesCtx.exporting, false)

	const installed = await component("components/PkgInstalledTable.js")
	const installedCtx = instantiate(installed, {
		mocks: {
			$api: {
				generic: makeGeneric({ get: () => ({ results: [], next: null }) }),
				http: blobHttp({ data: new Blob(["a"]), headers: {} }),
			},
		},
	})
	const installedUrls = []
	installedCtx.$api = {
		generic: makeGeneric({ get: () => ({ results: [], next: null }) }),
		http: blobHttp({ data: new Blob(["a"]), headers: {} }, installedUrls),
	}
	installedCtx.upgradableOnly = true
	installedCtx.search = "edge"
	installedCtx.manager = "winget"
	installedCtx.assetFilter = { id: 7, name: "PC-7" }
	await installedCtx.exportCsv()
	assert.equal(installedUrls.length, 1)
	assert.equal(installedUrls[0].url, "/pkgmgr/installed/export/")
	assert.deepEqual(installedUrls[0].config.params, {
		upgradable: "true",
		manager: "winget",
		search: "edge",
		asset: 7,
	})

	// the core Datatable export is switched off: it could only export the
	// loaded pages, never the complete filtered result set
	const source = readFileSync(
		join(FRONTEND, "components/PkgInstalledTable.js"),
		"utf8"
	)
	assert.match(source, /:canexport="false"/)
})

test("search explains an empty result set instead of showing nothing", async () => {
	const generic = makeGeneric({
		get: () => ({
			results: [],
			index_available: true,
			upstream_note: "the nixpkgs search backend could not be queried",
			apk_index_available: false,
			partial: true,
		}),
	})
	const comp = await component("components/PkgSearch.js")
	const ctx = instantiate(comp, { mocks: { $api: { generic } } })
	ctx.query = "ripgrep"
	ctx.manager = "apk"

	// nothing is announced before a search has run
	assert.equal(ctx.searched, false)
	assert.equal(ctx.upstreamNote, "")
	assert.equal(ctx.indexMissing, false)

	await ctx.search()
	assert.equal(ctx.searched, true)
	assert.equal(ctx.upstreamNote, "the nixpkgs search backend could not be queried")
	// the per-manager index flag (apk_index_available) reaches the component
	assert.equal(ctx.indexMissing, true)

	// a manager without that key is not reported as "index missing"
	generic.get = () => ({ results: [{ PackageIdentifier: "curl" }] })
	ctx.manager = "pacman"
	await ctx.search()
	assert.equal(ctx.indexMissing, false)
	assert.equal(ctx.upstreamNote, "")

	const source = readFileSync(join(FRONTEND, "components/PkgSearch.js"), "utf8")
	assert.match(source, /pkgmgr\.search_no_results/)
	assert.match(source, /pkgmgr\.search_no_results_hint/)
	assert.match(source, /pkgmgr\.search_index_missing/)
	assert.match(source, /v-else-if="searched"/)
	assert.match(source, /data\?\.\[this\.manager \+ "_index_available"\]/)
})

test("nix and apk advertise a working upstream search in the docs and locales", () => {
	const en = JSON.parse(readFileSync(join(FRONTEND, "locales/en.json"), "utf8")).pkgmgr
	for (const key of ["search_no_results", "search_no_results_hint", "search_index_missing"]) {
		assert.equal(typeof en[key], "string", key)
	}
	// the hint no longer claims every provider is index-only
	assert.match(en.search_index_hint, /upstream/)
	assert.match(en.search_no_results_hint, /nixpkgs#firefox/)
})

// ---------------------------------------------------------------------------
// Runner
// ---------------------------------------------------------------------------

let failures = 0
try {
	for (const { name, fn } of tests) {
		try {
			await fn()
			console.log(`ok - ${name}`)
		} catch (error) {
			failures++
			console.error(`not ok - ${name}`)
			console.error(error?.stack || error)
		}
	}
} finally {
	rmSync(TMP, { recursive: true, force: true })
}

console.log(`${tests.length - failures}/${tests.length} frontend regression tests passed`)
if (failures) process.exitCode = 1
