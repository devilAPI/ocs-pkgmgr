// The console build version must match the backend extension manifest.
//
// A release that bumps extension.json but not lib/version.js ships a console
// that reports the old number on the dashboard's version card, which is
// exactly the diagnostic that is supposed to reveal a stale deployment.
//
// Run: node --test tests/   (from pkgmgr/frontend/pkgmgr)
import test from "node:test"
import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import { dirname, join } from "node:path"
import { fileURLToPath } from "node:url"

import { CONSOLE_VERSION } from "../lib/version.js"

const root = join(dirname(fileURLToPath(import.meta.url)), "..", "..", "..")
const manifest = JSON.parse(
	readFileSync(join(root, "backend", "pkgmgr", "extension.json"), "utf8")
)

test("CONSOLE_VERSION matches extension.json", () => {
	assert.equal(CONSOLE_VERSION, manifest.version)
})

test("CONSOLE_VERSION is a plain numeric triple", () => {
	assert.match(CONSOLE_VERSION, /^\d+\.\d+\.\d+$/)
})
