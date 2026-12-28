// Extension self-update notice: compare the installed extension version
// against the latest release of the project on GitHub.
//
// checkForUpdate() is strictly best-effort: every failure (offline, GitHub
// unreachable, API rate limit, unavailable storage) resolves to null and the
// console never breaks because of it. A successful lookup is cached for one
// hour so repeated dashboard visits do not hammer the unauthenticated GitHub
// API (60 requests/hour per IP).
//
// The check runs in the browser on purpose: the backend has no outbound
// network policy of its own, and a fleet of agents polling a server-side
// check would multiply the API traffic.

export const GITHUB_REPO_URL = "https://github.com/devilAPI/ocs-pkgmgr"
export const LATEST_RELEASE_API =
	"https://api.github.com/repos/devilAPI/ocs-pkgmgr/releases/latest"
export const UPDATE_CHECK_TTL_MS = 60 * 60 * 1000
const CACHE_KEY = "pkgmgr_latest_release"

// "v1.0.0" / "1.0.0" -> [1, 0, 0]; null for anything that is not a plain
// numeric triple.
export function parseVersion(value) {
	const raw = String(value ?? "").trim()
	const match = raw.replace(/^v/i, "").match(/^(\d+)\.(\d+)\.(\d+)$/)
	if (!match) return null
	return [Number(match[1]), Number(match[2]), Number(match[3])]
}

// True only when latest is strictly newer than installed. Values that cannot
// be parsed fail closed (no notice): a malformed upstream tag must never
// produce a nagging banner.
export function isNewerVersion(latest, installed) {
	const a = parseVersion(latest)
	const b = parseVersion(installed)
	if (!a || !b) return false
	for (let i = 0; i < 3; i++) {
		if (a[i] !== b[i]) return a[i] > b[i]
	}
	return false
}

// Resolves { version, url } when a newer release exists, else null.
// fetchImpl/storage/now are injectable so the console tests can run offline.
export async function checkForUpdate(
	installed,
	{ fetchImpl, storage, now = Date.now(), timeoutMs = 5000 } = {}
) {
	if (!installed || !parseVersion(installed)) return null
	const doFetch = fetchImpl ?? (typeof fetch === "function" ? fetch : null)
	if (!doFetch) return null
	const store =
		storage ?? (typeof localStorage !== "undefined" ? localStorage : null)

	// A fresh cached lookup skips the network entirely.
	let cached = null
	try {
		const raw = store?.getItem?.(CACHE_KEY)
		if (raw) {
			const data = JSON.parse(raw)
			if (
				data &&
				typeof data.ts === "number" &&
				now - data.ts < UPDATE_CHECK_TTL_MS &&
				data.version &&
				data.url
			) {
				cached = data
			}
		}
	} catch (e) {
		cached = null
	}
	if (cached) {
		return isNewerVersion(cached.version, installed)
			? { version: cached.version, url: cached.url }
			: null
	}

	// Bounded fetch: an unresponsive API must not hang the dashboard.
	let controller = null
	let timer = null
	if (typeof AbortController === "function") {
		controller = new AbortController()
		timer = setTimeout(() => controller.abort(), timeoutMs)
		if (typeof timer?.unref === "function") timer.unref()
	}
	try {
		const res = await doFetch(LATEST_RELEASE_API, {
			signal: controller?.signal,
			headers: { Accept: "application/vnd.github+json" },
		})
		if (!res || !res.ok) return null
		const data = await res.json()
		const version = String(data?.tag_name || "").replace(/^v/i, "")
		if (!parseVersion(version)) return null
		const htmlUrl = String(data?.html_url || "")
		const url = htmlUrl.startsWith("http")
			? htmlUrl
			: `${GITHUB_REPO_URL}/releases/latest`
		try {
			store?.setItem?.(CACHE_KEY, JSON.stringify({ ts: now, version, url }))
		} catch (e) {
			/* storage unavailable (private mode, quota): ignore */
		}
		return isNewerVersion(version, installed) ? { version, url } : null
	} catch (e) {
		return null // offline / timeout / rate limit: no notice
	} finally {
		if (timer) clearTimeout(timer)
	}
}
