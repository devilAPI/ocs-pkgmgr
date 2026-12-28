// Shared formatting helpers for the pkgmgr frontend components.
//
// formatApiError turns an API error (the axios error objects thrown by
// this.$api.generic / api.http) into a readable, user-facing message.
// The DRF backend answers errors with a plain {detail: "..."} object or
// with per-field errors ({field: ["msg", ...]}); stringifying those leaks
// raw JSON into the UI, so extract the most readable fragment instead.

export function formatApiError(e) {
	const data = e?.response?.data
	if (data) {
		// plain-text error body
		if (typeof data === "string" && data) return data
		// DRF {detail: "..."}
		if (typeof data.detail === "string" && data.detail) return data.detail
		// first field-error value: {field: "msg"} or {field: ["msg", ...]}
		for (const value of Object.values(data)) {
			if (typeof value === "string" && value) return value
			if (Array.isArray(value)) {
				const first = value.find((v) => typeof v === "string" && v)
				if (first) return first
			}
		}
	}
	// network error / non-JSON response: axios message, never JSON.stringify
	return e?.message || String(e)
}

// Formats an automation hour value as "HH:MM". The scheduler API has
// returned "HH:MM:SS" strings, plain "HH:MM" strings and bare numbers
// over time; all of them are normalized here so the dashboard and the
// schedule tab never show raw seconds or unpadded hours.
export function formatHour(value) {
	if (value === null || value === undefined || value === "") return "-"
	if (typeof value === "number") {
		if (!isFinite(value) || value < 0 || value > 23) return String(value)
		return `${String(value).padStart(2, "0")}:00`
	}
	const s = String(value).trim()
	const m = s.match(/^(\d{1,2})(?::(\d{1,2}))?(?::\d{1,2})?$/)
	if (!m) return s
	const h = parseInt(m[1], 10)
	const min = m[2] ? parseInt(m[2], 10) : 0
	if (h > 23 || min > 59) return s
	return `${String(h).padStart(2, "0")}:${String(min).padStart(2, "0")}`
}

// Normalize one ID or an array of IDs without allowing JavaScript number
// rounding to change an identifier. Strings are trimmed and must contain
// digits only; numbers must already be safe positive integers. The return
// shape is shared by fixed targets, selected options and free-text input.
export function normalizePositiveIds(value, deduplicate = true) {
	const values = Array.isArray(value) ? value : [value]
	const ids = []
	const invalid = []
	const maxSafe = BigInt(Number.MAX_SAFE_INTEGER)
	for (const entry of values) {
		let id = null
		if (typeof entry === "number" && Number.isSafeInteger(entry) && entry > 0) {
			id = entry
		} else if (typeof entry === "string" && /^[0-9]+$/.test(entry.trim())) {
			// Compare as BigInt before converting to Number: parseInt would
			// round values just above MAX_SAFE_INTEGER into an apparently
			// valid, but different, ID.
			const parsed = BigInt(entry.trim())
			if (parsed > BigInt(0) && parsed <= maxSafe) id = Number(parsed)
		}
		if (id === null) {
			invalid.push(entry)
		} else if (!deduplicate || !ids.includes(id)) {
			ids.push(id)
		}
	}
	return { ids, invalid }
}

// True when the API rejected a request because the number of targets
// exceeded the backend's synchronous manual-job ceiling (HTTP 413).
// Shared by PkgJobModal and PkgRepositories to append the "use scheduled
// automation" hint without duplicating the status sniff.
export function isTargetLimitError(e) {
	return (e?.response?.status ?? e?.status) === 413
}

// Parses a comma/whitespace-separated list of target/tag IDs. Every token
// must be a safe positive integer: "1abc", "2.5", "-3", "0", oversized
// integers and partial garbage are rejected. Returns
// {ids: [int, ...], invalid: [token, ...]}.
export function parsePositiveIdList(text) {
	const trimmed = String(text ?? "").trim()
	if (!trimmed) return { ids: [], invalid: [] }
	// Keep the parser's historical duplicate-preserving behavior; target
	// selectors opt into deduplication through normalizePositiveIds().
	return normalizePositiveIds(trimmed.split(/[,\s]+/).filter(Boolean), false)
}
