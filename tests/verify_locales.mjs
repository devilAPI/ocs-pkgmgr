// Locale key-parity check for the pkgmgr extension.
// Usage: node verify-locales.mjs  (run from anywhere)
import { readFileSync } from "node:fs"
import { fileURLToPath } from "node:url"
import { dirname, join } from "node:path"

const dir = join(dirname(fileURLToPath(import.meta.url)), "..", "pkgmgr", "frontend", "pkgmgr", "locales")
const locales = ["en", "fr", "de"]

// flatten nested objects into "a.b" key paths (the top-level "pkgmgr"
// namespace and the "category.*" keys live side by side here)
function flatten(obj, prefix = "") {
	const keys = new Set()
	for (const [k, v] of Object.entries(obj)) {
		const path = prefix ? `${prefix}.${k}` : k
		if (v && typeof v === "object" && !Array.isArray(v)) {
			for (const sub of flatten(v, path)) keys.add(sub)
		} else {
			keys.add(path)
		}
	}
	return keys
}

const sets = {}
for (const loc of locales) {
	const raw = readFileSync(join(dir, `${loc}.json`), "utf8")
	sets[loc] = flatten(JSON.parse(raw)) // throws if the file does not parse
	console.log(`${loc}.json: parses OK, ${sets[loc].size} keys`)
}

let ok = true
for (const a of locales) {
	for (const b of locales) {
		if (a === b) continue
		const missing = [...sets[a]].filter((k) => !sets[b].has(k))
		if (missing.length) {
			ok = false
			console.log(`MISSING in ${b}.json (present in ${a}.json): ${missing.join(", ")}`)
		}
	}
}
console.log(ok ? "PASS: all three locales have identical key sets" : "FAIL: locale key sets differ")
process.exit(ok ? 0 : 1)
