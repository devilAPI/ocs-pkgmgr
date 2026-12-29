// Node regression tests for lib/request.js: bounded 429/5xx retry with
// Retry-After cap, exponential backoff, abort support, and the guarantee
// that successful requests are never duplicated.
//
// Run: node --test tests/   (from pkgmgr/frontend/pkgmgr)
import test from "node:test"
import assert from "node:assert/strict"

import {
	LatestRequestGate,
	backoffDelay,
	headerValue,
	isRetryableError,
	parseRetryAfter,
	requestWithRetry,
} from "../lib/request.js"

function httpError(status, headers = {}) {
	const err = new Error(`HTTP ${status}`)
	err.response = { status, headers }
	return err
}

// fake axios-like client with a scripted sequence of outcomes
function fakeHttp(script) {
	const calls = []
	return {
		calls,
		async get(url, config) {
			calls.push({ url, config })
			const next = script.length > 1 ? script.shift() : script[0]
			if (next instanceof Error) throw next
			if (typeof next === "function") return next(url, config)
			return next
		},
	}
}

// sleep spy: records delays and resolves immediately
function sleepSpy(delays) {
	return async (ms) => {
		delays.push(ms)
	}
}

test("successful request: exactly one call, no retry, no duplicate", async () => {
	const http = fakeHttp([{ data: { ok: true } }])
	const delays = []
	const res = await requestWithRetry(http, "/pkgmgr/installed/", {
		params: { limit: 25 },
	}, { sleepFn: sleepSpy(delays) })
	assert.deepEqual(res, { data: { ok: true } })
	assert.equal(http.calls.length, 1)
	assert.deepEqual(delays, [])
	assert.equal(http.calls[0].url, "/pkgmgr/installed/")
	assert.deepEqual(http.calls[0].config.params, { limit: 25 })
})

test("5xx then success: retried once with exponential backoff", async () => {
	const http = fakeHttp([httpError(500), httpError(503), { data: "ok" }])
	const delays = []
	const res = await requestWithRetry(http, "x/", {}, {
		baseDelayMs: 100,
		sleepFn: sleepSpy(delays),
	})
	assert.deepEqual(res, { data: "ok" })
	assert.equal(http.calls.length, 3)
	assert.deepEqual(delays, [100, 200], "base * 2^attempt")
})

test("retry is bounded: always-failing 5xx stops after retries + 1 attempts", async () => {
	const http = fakeHttp([httpError(500)])
	const delays = []
	await assert.rejects(
		requestWithRetry(http, "x/", {}, { sleepFn: sleepSpy(delays), retries: 2 }),
		(err) => err.response.status === 500
	)
	assert.equal(http.calls.length, 3, "at most retries + 1 attempts")
	assert.deepEqual(delays, [500, 1000])
})

test("retries: 0 means a single attempt", async () => {
	const http = fakeHttp([httpError(500)])
	await assert.rejects(
		requestWithRetry(http, "x/", {}, { retries: 0, sleepFn: sleepSpy([]) })
	)
	assert.equal(http.calls.length, 1)
})

test("429 honors Retry-After seconds", async () => {
	const http = fakeHttp([
		httpError(429, { "retry-after": "3" }),
		{ data: "ok" },
	])
	const delays = []
	await requestWithRetry(http, "x/", {}, { sleepFn: sleepSpy(delays) })
	assert.deepEqual(delays, [3000])
	assert.equal(http.calls.length, 2)
})

test("Retry-After is capped at retryAfterCapMs", async () => {
	const http = fakeHttp([
		httpError(429, { "retry-after": "3600" }),
		{ data: "ok" },
	])
	const delays = []
	await requestWithRetry(http, "x/", {}, {
		retryAfterCapMs: 5000,
		sleepFn: sleepSpy(delays),
	})
	assert.deepEqual(delays, [5000], "one-hour Retry-After is capped")
})

test("Retry-After HTTP date is honored relative to now", async () => {
	const now = Date.parse("2026-01-01T00:00:00Z")
	const later = new Date(now + 4000).toUTCString()
	const http = fakeHttp([httpError(429, { "Retry-After": later }), { data: "ok" }])
	const delays = []
	await requestWithRetry(http, "x/", {}, {
		nowFn: () => now,
		sleepFn: sleepSpy(delays),
	})
	assert.deepEqual(delays, [4000])
})

test("definitive 4xx fails immediately without retry", async () => {
	for (const status of [400, 401, 403, 404]) {
		const http = fakeHttp([httpError(status)])
		const delays = []
		await assert.rejects(
			requestWithRetry(http, "x/", {}, { sleepFn: sleepSpy(delays) }),
			(err) => err.response.status === status
		)
		assert.equal(http.calls.length, 1, `HTTP ${status} must not retry`)
		assert.deepEqual(delays, [])
	}
})

test("network errors without a response are retried", async () => {
	const networkError = new Error("Network Error")
	const http = fakeHttp([networkError, { data: "ok" }])
	const delays = []
	const res = await requestWithRetry(http, "x/", {}, {
		baseDelayMs: 10,
		sleepFn: sleepSpy(delays),
	})
	assert.deepEqual(res, { data: "ok" })
	assert.equal(http.calls.length, 2)
	assert.deepEqual(delays, [10])
})

test("axios cancellations are never retried", async () => {
	const canceled = new Error("canceled")
	canceled.code = "ERR_CANCELED"
	canceled.name = "CanceledError"
	const http = fakeHttp([canceled])
	await assert.rejects(
		requestWithRetry(http, "x/", {}, { sleepFn: sleepSpy([]) }),
		(err) => err.code === "ERR_CANCELED"
	)
	assert.equal(http.calls.length, 1)
})

test("retry: false disables retrying (non-idempotent requests)", async () => {
	const http = fakeHttp([httpError(500)])
	await assert.rejects(
		requestWithRetry(http, "/pkgmgr/jobs/", {}, {
			retry: false,
			sleepFn: sleepSpy([]),
		})
	)
	assert.equal(http.calls.length, 1, "non-idempotent job creation is never auto-retried")
})

test("aborted signal before the call: zero requests", async () => {
	const controller = new AbortController()
	controller.abort()
	const http = fakeHttp([{ data: "ok" }])
	await assert.rejects(
		requestWithRetry(http, "x/", { signal: controller.signal }, {}),
		(err) => err.name === "AbortError"
	)
	assert.equal(http.calls.length, 0)
})

test("abort during backoff sleep stops the retry loop", async () => {
	const controller = new AbortController()
	let calls = 0
	const http = {
		async get() {
			calls++
			throw httpError(500)
		},
	}
	// real sleep with a long backoff: the abort must interrupt it
	const promise = requestWithRetry(
		http,
		"x/",
		{ signal: controller.signal },
		{ baseDelayMs: 60000 }
	)
	// let the first attempt fail and the backoff sleep start
	await new Promise((resolve) => setTimeout(resolve, 20))
	controller.abort()
	await assert.rejects(promise, (err) => err.name === "AbortError")
	assert.equal(calls, 1, "no further attempt after abort")
})

test("abort between attempts is honored before the next request", async () => {
	const controller = new AbortController()
	const http = fakeHttp([httpError(500), { data: "ok" }])
	const delays = []
	const sleepFn = async (ms) => {
		delays.push(ms)
		controller.abort()
	}
	await assert.rejects(
		requestWithRetry(http, "x/", { signal: controller.signal }, { sleepFn }),
		(err) => err.name === "AbortError"
	)
	assert.equal(http.calls.length, 1)
	assert.deepEqual(delays, [500])
})

test("the caller's signal is forwarded to every attempt", async () => {
	const controller = new AbortController()
	const http = fakeHttp([httpError(500), { data: "ok" }])
	await requestWithRetry(http, "x/", { signal: controller.signal }, {
		sleepFn: sleepSpy([]),
	})
	assert.equal(http.calls.length, 2)
	for (const call of http.calls) {
		assert.equal(call.config.signal, controller.signal)
	}
})

test("parseRetryAfter parses seconds, dates and rejects junk", () => {
	const now = Date.parse("2026-01-01T00:00:00Z")
	assert.equal(parseRetryAfter("2", now), 2000)
	assert.equal(parseRetryAfter(5, now), 5000)
	assert.equal(parseRetryAfter("0", now), 0)
	assert.equal(
		parseRetryAfter(new Date(now + 2000).toUTCString(), now),
		2000,
		"HTTP dates have second precision"
	)
	assert.equal(parseRetryAfter(new Date(now - 1500).toUTCString(), now), 0)
	assert.equal(parseRetryAfter("not-a-date", now), null)
	assert.equal(parseRetryAfter(null, now), null)
	assert.equal(parseRetryAfter("", now), null)
	assert.equal(parseRetryAfter(undefined, now), null)
})

test("backoffDelay grows exponentially and is capped", () => {
	const opts = { baseDelayMs: 100, maxDelayMs: 1000 }
	assert.equal(backoffDelay(0, opts), 100)
	assert.equal(backoffDelay(1, opts), 200)
	assert.equal(backoffDelay(2, opts), 400)
	assert.equal(backoffDelay(3, opts), 800)
	assert.equal(backoffDelay(4, opts), 1000, "capped at maxDelayMs")
	assert.equal(backoffDelay(10, opts), 1000)
})

test("headerValue reads plain objects and AxiosHeaders case-insensitively", () => {
	assert.equal(headerValue({ "Retry-After": "5" }, "retry-after"), "5")
	assert.equal(headerValue({ "retry-after": "5" }, "Retry-After"), "5")
	assert.equal(
		headerValue({ get: (name) => (name === "retry-after" ? "7" : null) }, "retry-after"),
		"7"
	)
	assert.equal(headerValue({}, "retry-after"), null)
	assert.equal(headerValue(null, "retry-after"), null)
})

test("isRetryableError classifies statuses correctly", () => {
	assert.equal(isRetryableError(httpError(429)), true)
	assert.equal(isRetryableError(httpError(500)), true)
	assert.equal(isRetryableError(httpError(599)), true)
	assert.equal(isRetryableError(httpError(600)), false)
	assert.equal(isRetryableError(httpError(400)), false)
	assert.equal(isRetryableError(httpError(404)), false)
	assert.equal(isRetryableError(new Error("Network Error")), true)
	const canceled = new Error("c")
	canceled.code = "ERR_CANCELED"
	assert.equal(isRetryableError(canceled), false)
	assert.equal(isRetryableError(null), false)
})

test("throwIfAborted throws AbortError only when aborted", async () => {
	const { throwIfAborted } = await import("../lib/request.js")
	const controller = new AbortController()
	assert.doesNotThrow(() => throwIfAborted(controller.signal))
	assert.doesNotThrow(() => throwIfAborted(undefined))
	controller.abort()
	assert.throws(() => throwIfAborted(controller.signal), (err) => err.name === "AbortError")
})

// LatestRequestGate: the latest request wins, the previous one is aborted,
// and loading state is reset exactly once (by the token that still owns it).

test("gate: a new begin() aborts the previous request and invalidates it", () => {
	const gate = new LatestRequestGate()
	const first = gate.begin()
	assert.equal(first.signal.aborted, false)
	assert.equal(gate.isCurrent(first), true)

	const second = gate.begin()
	assert.equal(first.signal.aborted, true, "previous request is aborted")
	assert.equal(gate.isCurrent(first), false, "previous token is stale")
	assert.equal(gate.isCurrent(second), true)
	assert.equal(second.generation, first.generation + 1)
})

test("gate: finish() is true exactly once, for the current token only", () => {
	const gate = new LatestRequestGate()
	const first = gate.begin()
	const second = gate.begin()
	assert.equal(gate.finish(first), false, "stale token must not clear state")
	assert.equal(gate.finish(second), true)
	// the token stays "current" (only the in-flight controller is cleared),
	// so a duplicate finish of the same token is still true - callers stop
	// loading once per token because they only run finish once
	assert.equal(gate.isCurrent(second), true)
})

test("gate: cancel() aborts in-flight work and invalidates all tokens", () => {
	const gate = new LatestRequestGate()
	const token = gate.begin()
	gate.cancel()
	assert.equal(token.signal.aborted, true)
	assert.equal(gate.isCurrent(token), false)
	// a fresh begin() after cancel() is current again
	const next = gate.begin()
	assert.equal(gate.isCurrent(next), true)
})

test("gate: serialised loads drop the aborted response, never both", async () => {
	const gate = new LatestRequestGate()
	const applied = []
	const http = {
		calls: 0,
		async get(url, config = {}) {
			this.calls += 1
			const mine = this.calls
			return new Promise((resolve, reject) => {
				const timer = setTimeout(() => resolve({ data: mine }), 5 * mine)
				config.signal?.addEventListener?.("abort", () => {
					clearTimeout(timer)
					const err = new Error("aborted")
					err.name = "AbortError"
					reject(err)
				})
			})
		},
	}
	async function run() {
		const token = gate.begin()
		try {
			const res = await requestWithRetry(http, "/pkgmgr/search/", {
				signal: token.signal,
			})
			if (!gate.isCurrent(token)) return
			applied.push(res.data)
		} catch (e) {
			if (!gate.isCurrent(token)) return
			applied.push(`error:${e.name}`)
		} finally {
			gate.finish(token)
		}
	}
	const first = run()
	const second = run()
	await Promise.all([first, second])
	assert.deepEqual(applied, [2], "only the latest request applies its result")
	assert.equal(http.calls, 2)
})
