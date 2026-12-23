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
