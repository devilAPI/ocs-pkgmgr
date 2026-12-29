// Version of the console code in this build.
//
// Keep in step with backend/pkgmgr/extension.json — `tests/test-frontend-fixes.mjs`
// asserts the two match, so a release cannot ship them out of sync. The
// Settings panel compares this value with the version the backend reports, which
// makes a half-finished deployment visible: files copied but the application
// server not restarted leaves the backend on the previous code, and until now
// the console could only say "unknown".
export const CONSOLE_VERSION = "1.3.7"
