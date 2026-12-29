// Fail-closed identification of the synthetic PkgMgr asset tab.
//
// The synthetic category (id 9000, internal name "Package managers", see
// lib/detailTab.js) is rendered by core as a real b-tab. This module finds
// that tab in the asset's vertical tablist WITHOUT ever claiming a real
// category:
//
// - The initial lookup matches the exact internal name "Package managers"
//   within #detail .nav-pills .nav-link and requires EXACTLY ONE match. On
//   duplicates (e.g. an operator-created category with the same name) or
//   ambiguity (missing pane), it fails closed: no marker, no hiding CSS
//   class, no data load. Two matches therefore mean "leave core alone".
// - Only after unique identification are the button/pane marked with
//   data-pkgmgr-tab="9000" / data-pkgmgr-pane="9000" and the hiding CSS
//   class added; the visible label is then replaced with the localized
//   pkgmgr.machine_section_title (the "category.<name>" translation the
//   plugin already uses stays the source of the injected category name).
// - Later lookups use the marker, not the label text.
//
// All functions take a Document-like root (querySelectorAll / querySelector
// / getElementById) so they are testable in Node with a fake DOM.
import {
	PKGMGR_DETAIL_CATEGORY_ID,
	PKGMGR_DETAIL_CATEGORY_NAME,
} from "./detailTab.js"

export const PKGMGR_TAB_MARKER = String(PKGMGR_DETAIL_CATEGORY_ID)
export const PKGMGR_PANE_CLASS = "pkgmgr-ext-pane"

// Selector of the asset detail vertical tablist (core Detail.vue renders
// <b-tabs pills vertical> inside <div id="detail">).
export const TABLIST_SELECTOR = "#detail .nav-pills .nav-link"

// Initial lookup. Returns { button, pane } only when EXACTLY ONE tab button
// carries the exact internal name AND its pane exists; otherwise null (fail
// closed). Never adds classes or attributes itself.
export function findUniqueCategoryTab(
	root,
	internalName = PKGMGR_DETAIL_CATEGORY_NAME
) {
	let links
	try {
		links = root.querySelectorAll(TABLIST_SELECTOR)
	} catch (e) {
		return null
	}
	const buttons = []
	for (const link of links) {
		if ((link.textContent || "").trim() !== internalName) continue
		buttons.push(link)
	}
	// exactly one match required; zero or duplicates both fail closed
	if (buttons.length !== 1) return null
	const button = buttons[0]
	const paneId = button.getAttribute("aria-controls") || ""
	if (!paneId) return null
	let pane = null
	try {
		pane = root.getElementById(paneId)
	} catch (e) {
		return null
	}
	if (!pane) return null
	return { button, pane }
}

// Marker-based lookup for subsequent identifications. Returns
// { button, pane } only when BOTH markers exist and belong to connected
// elements of the current document.
export function findMarkedTab(root) {
	let button = null
	let pane = null
	try {
		button = root.querySelector(`[data-pkgmgr-tab="${PKGMGR_TAB_MARKER}"]`)
		pane = root.querySelector(`[data-pkgmgr-pane="${PKGMGR_TAB_MARKER}"]`)
	} catch (e) {
		return null
	}
	if (!button || !pane) return null
	return { button, pane }
}

// Mark a uniquely identified tab. Adds the data markers and the hiding CSS
// class to the pane. Must only be called after findUniqueCategoryTab
// succeeded; on duplicates/ambiguity this is never reached.
export function markCategoryTab(button, pane) {
	button.setAttribute("data-pkgmgr-tab", PKGMGR_TAB_MARKER)
	pane.setAttribute("data-pkgmgr-pane", PKGMGR_TAB_MARKER)
	pane.classList.add(PKGMGR_PANE_CLASS)
	return { button, pane }
}

// Replace the visible label with the localized title. Only touches the
// button while it still shows the exact internal name (initial replacement)
// or the previous label this extension applied (locale change), so a label
// set by someone else is never clobbered. Returns true when replaced.
export function replaceTabLabel(
	button,
	label,
	internalName = PKGMGR_DETAIL_CATEGORY_NAME,
	previousLabel = null
) {
	const current = (button.textContent || "").trim()
	if (current !== internalName && !(previousLabel && current === previousLabel)) {
		return false
	}
	button.textContent = label
	return true
}
