// Complete CSV exports via the backend export endpoints
// (/pkgmgr/machines/export/, /pkgmgr/installed/export/).
//
// The backend endpoints apply the same filters as the list endpoints, use
// deterministic ordering, are unpaginated and mitigate spreadsheet formula
// injection server-side. The frontend therefore downloads the CSV straight
// from the endpoint instead of exporting the rows it happens to have loaded -
// no silent partial "export all".
//
// The request goes through the shared axios client ($api.http) so the auth
// token interceptor applies; the response is fetched as a blob and saved
// through an object URL. A plain location.href download would drop the auth
// header.
//
// Abort handling: the caller passes a signal from its own export gate. It is
// forwarded to the request AND checked again after the await, before any DOM
// work / link.click(), so an export aborted while in flight (unmount,
// navigation) never starts a download.

// Throws the signal's own reason (an AbortError for AbortController) when the
// export was cancelled while it was in flight.
export function throwIfAborted(signal) {
	if (!signal || !signal.aborted) return
	const reason = signal.reason
	if (reason instanceof Error) throw reason
	const error = new Error("The export was cancelled")
	error.name = "AbortError"
	throw error
}

// Picks a filename from a Content-Disposition header when present,
// otherwise the fallback. Pure, testable.
export function filenameFromContentDisposition(header, fallback) {
	if (!header || typeof header !== "string") return fallback
	const star = header.match(/filename\*\s*=\s*(?:UTF-8'')?([^;]+)/i)
	const plain = header.match(/filename\s*=\s*"?([^";]+)"?/i)
	const raw = (star?.[1] ?? plain?.[1] ?? "").trim()
	if (!raw) return fallback
	try {
		return decodeURIComponent(raw)
	} catch (e) {
		return raw
	}
}

// Downloads the CSV produced by `url` with `params`. `document`/`URL` are
// injectable for tests.
export async function downloadCsv(
	http,
	url,
	params,
	fallbackFilename,
	{ signal, document: doc, urlApi } = {}
) {
	const res = await http.get(url, { params, signal, responseType: "blob" })
	// the signal may have fired while the response was in flight: never
	// start a download for an aborted/stale export
	throwIfAborted(signal)
	const data = res?.data
	const blob =
		typeof Blob !== "undefined" && data instanceof Blob
			? data
			: new Blob([data ?? ""], { type: "text/csv;charset=utf-8" })

	const disposition =
		res?.headers?.get?.("content-disposition") ??
		res?.headers?.["content-disposition"] ??
		null
	const filename = filenameFromContentDisposition(disposition, fallbackFilename)

	const documentRef = doc ?? (typeof document !== "undefined" ? document : null)
	const urlRef = urlApi ?? (typeof URL !== "undefined" ? URL : null)
	if (!documentRef || !urlRef?.createObjectURL) {
		throw new Error("CSV download is not supported in this environment")
	}
	const href = urlRef.createObjectURL(blob)
	try {
		const link = documentRef.createElement("a")
		link.href = href
		link.setAttribute("download", filename)
		documentRef.body.appendChild(link)
		link.click()
		link.remove()
	} finally {
		urlRef.revokeObjectURL(href)
	}
	return filename
}
