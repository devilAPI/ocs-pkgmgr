// SUITE-SHARED REQUEST LAYER.
//
// This file is byte-identical across the pkgmgr, winget and winupdate
// extensions: it is the one place that knows how the console talks to the
// backend under load. Keep it identical in all three extensions - a fix or a
// behaviour change belongs in every copy, never in just one of them. Only this
// header differs per extension (the file name it lives under); everything
// below must stay the same.
//
// Shared request helper: bounded retry for idempotent GET requests, plus a
// latest-request gate for abort/generation (race) protection.
//
// requestWithRetry:
// - Retries ONLY transient failures: HTTP 429, HTTP 5xx, and network errors
//   (no response at all). Any other status (4xx etc.) fails immediately.
// - Bounded: at most `retries + 1` attempts, always.
// - Honors the Retry-After response header (seconds or HTTP date), capped at
//   `retryAfterCapMs`; otherwise exponential backoff baseDelayMs * 2^attempt,
//   capped at `maxDelayMs`.
// - Abort support: config.signal is honored before every attempt and during
//   backoff sleeps; an aborted request never retries.
// - NEVER use it for non-idempotent requests (e.g. the ingest endpoint):
//   pass { retry: false } or call api.http directly. Automatic retry of a
//   non-idempotent request could apply it twice.
//
// LatestRequestGate:
// - begin() aborts the previous in-flight request and returns a token
//   { signal, generation }.
// - isCurrent(token) tells whether a response still belongs to the latest
//   request; stale responses must be dropped by the caller.
// - finish(token) clears the in-flight marker and returns whether the token
//   was current (callers use it to clear loading state exactly once).
// - cancel() aborts in-flight work and invalidates all outstanding tokens
//   (used on unmount / context change).

export const DEFAULT_RETRY_OPTIONS = {
	retries: 2, // bounded: at most 3 attempts total
	retry: true,
	baseDelayMs: 500,
	maxDelayMs: 10000,
	retryAfterCapMs: 10000,
}

function makeAbortError() {
	if (typeof DOMException === "function") {
		return new DOMException("The operation was aborted", "AbortError")
	}
	const err = new Error("The operation was aborted")
	err.name = "AbortError"
	return err
}

export function isAbortError(error) {
	return (
		error?.name === "AbortError" ||
		error?.name === "CanceledError" ||
		error?.code === "ERR_CANCELED"
	)
}

// Throws an AbortError when the signal is aborted. Used before requests and
// after awaits (e.g. before starting a CSV download) so stale/aborted work
// never produces side effects.
export function throwIfAborted(signal) {
	if (signal?.aborted) throw makeAbortError()
}

// Transient failures are retryable; cancellations and definitive 4xx are not.
export function isRetryableError(error) {
	if (!error || isAbortError(error)) return false
	const status = error?.response?.status
	if (typeof status === "number") {
		return status === 429 || (status >= 500 && status <= 599)
	}
	// no response object: network-level failure, transient by nature
	return true
}

// Case-insensitive header access that works with axios' AxiosHeaders
// (headers.get) and with plain objects.
export function headerValue(headers, name) {
	if (!headers) return null
	if (typeof headers.get === "function") {
		const value = headers.get(name)
		return value === null || value === undefined ? null : value
	}
	const lower = name.toLowerCase()
	for (const key of Object.keys(headers)) {
		if (key.toLowerCase() === lower) return headers[key]
	}
	return null
}

// Parses a Retry-After header value (delta-seconds or HTTP date) into
// milliseconds. Returns null when unparseable.
export function parseRetryAfter(value, now = Date.now()) {
	if (value === null || value === undefined || value === "") return null
	const seconds = Number(value)
	if (Number.isFinite(seconds)) return Math.max(0, seconds * 1000)
	const date = Date.parse(value)
	if (Number.isNaN(date)) return null
	return Math.max(0, date - now)
}

// Exponential backoff for attempt (0-based), capped at maxDelayMs.
export function backoffDelay(attempt, { baseDelayMs, maxDelayMs }) {
	return Math.min(maxDelayMs, baseDelayMs * 2 ** attempt)
}

// Sleep that rejects with an AbortError when the signal aborts.
export function sleep(ms, signal) {
	return new Promise((resolve, reject) => {
		if (signal?.aborted) {
			reject(makeAbortError())
			return
		}
		const timer = setTimeout(() => {
			cleanup()
			resolve()
		}, ms)
		const onAbort = () => {
			clearTimeout(timer)
			cleanup()
			reject(makeAbortError())
		}
		function cleanup() {
			signal?.removeEventListener?.("abort", onAbort)
		}
		signal?.addEventListener?.("abort", onAbort)
	})
}

// GET with bounded retry. `http` is the shared axios client; `url` and
// `config` are passed to http.get (config may carry params and signal).
// Options extend DEFAULT_RETRY_OPTIONS; `sleepFn`/`nowFn` are injectable
// for tests.
export async function requestWithRetry(http, url, config = {}, options = {}) {
	const opts = { ...DEFAULT_RETRY_OPTIONS, ...options }
	const sleepFn = opts.sleepFn ?? sleep
	const nowFn = opts.nowFn ?? Date.now
	const signal = config?.signal
	const attempts = opts.retry === false ? 1 : Math.max(1, opts.retries + 1)

	let lastError = null
	for (let attempt = 0; attempt < attempts; attempt++) {
		throwIfAborted(signal)
		try {
			return await http.get(url, { ...config, signal })
		} catch (error) {
			lastError = error
			if (signal?.aborted || isAbortError(error)) throw error
			const last = attempt + 1 >= attempts
			if (last || !isRetryableError(error)) throw error
			const retryAfter = parseRetryAfter(
				headerValue(error?.response?.headers, "retry-after"),
				nowFn()
			)
			const delay =
				retryAfter !== null
					? Math.min(retryAfter, opts.retryAfterCapMs)
					: backoffDelay(attempt, opts)
			await sleepFn(delay, signal) // rejects on abort
		}
	}
	throw lastError
}

// Abort/generation protection for components that issue overlapping
// requests (page changes, filter changes, navigation).
export class LatestRequestGate {
	constructor() {
		this.generation = 0
		this.controller = null
	}

	begin() {
		this.controller?.abort()
		const controller = new AbortController()
		this.generation += 1
		this.controller = controller
		return { signal: controller.signal, generation: this.generation }
	}

	isCurrent(token) {
		return !!token && token.generation === this.generation
	}

	// Returns true when the token was current; clears the in-flight
	// controller in that case so loading state is reset exactly once.
	finish(token) {
		if (!this.isCurrent(token)) return false
		this.controller = null
		return true
	}

	cancel() {
		this.controller?.abort()
		this.controller = null
		this.generation += 1
	}
}
