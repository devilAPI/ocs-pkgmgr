// A tag and an asset group are different OCS objects, so the dialog offers both
// separately: "tag" is the value of the administrative-data field TAG on a
// machine, "asset group" is a named collection of machines.
const TAG_TYPES = ["tag", "multi_tag"]
const GROUP_TYPES = ["asset_group", "multi_group"]
// types that address exactly one object
const SINGLE_TARGET_TYPES = ["asset_group", "tag"]

export async function createComponent(api) {
	const Alert = api.getComponent("Alert")
	const Loader = api.getComponent("Loader")
	const { formatApiError, isTargetLimitError, normalizePositiveIds, parsePositiveIdList } =
		await api.importModule("/extensions/pkgmgr/lib/format.js")

	// Same synchronous manual-job ceiling as the backend. Larger fleets
	// must use scheduled automation rather than a manual job/request.
	const MAX_TARGETS = 500

	return {
		name: "PkgJobModal",

		components: { Alert, Loader },

		props: {
			// 'upgrade_all' | 'install' | 'upgrade' | 'uninstall' | 'reinstall'
			type: { type: String, required: true },
			// create uses the normal target editor; retry derives its targets
			// exclusively from the selected job's currently failed Results.
			mode: {
				type: String,
				default: "create",
				validator: (value) => ["create", "retry"].includes(value),
			},
			retryJobId: { type: [Number, String], default: null },
			packageId: { type: String, default: "" },
			// provider the package belongs to (guides the runner's manager
			// resolution); empty = auto-detect on the machine
			manager: { type: String, default: "" },
			// when set, target selection is skipped (e.g. drill-down button)
			fixedTarget: { type: Object, default: null },
			// retained for callers that already know flagged processes; it is
			// deliberately NOT presented as a confirmation before the
			// authoritative server-side preview
			knownCloseProcesses: { type: Array, default: () => [] },
		},

		data() {
			return {
				visible: false,
				maxTargets: MAX_TARGETS,
				// "targets" (pick/review targets) -> "review" (confirm)
				step: "targets",
				loading: false,
				// which request is in flight ("" | "targets" | "preview" |
				// "create" | "retry"); doubles as the duplicate-submit guard
				busyAction: "",
				errored: false,
				errormsg: null,
				createdJob: null,
				targetType: "machine",
				targetIds: [],
				freeTextIds: "",
				// null = not loaded yet (lazy per target type)
				assets: null,
				groups: null,
				tags: null,
				assetsTruncated: false,
				groupsTruncated: false,
				tagsTruncated: false,
				// false when the installation has no TAG administrative field
				tagsConfigured: true,
				targetsTruncated: false,
				// request-generation guard for the target pagination loop
				targetsGen: 0,
				// request-generation guard for preview responses
				previewGen: 0,
				// server preview of the job (target count + close processes)
				preview: null,
				// exact payload sent to the preview endpoint; confirm reuses
				// this snapshot instead of recomputing mutable form state
				previewRequest: null,
				// validation message for IDs supplied through fixedTarget
				fixedTargetError: null,
			}
		},

		computed: {
			isRetry() {
				return this.mode === "retry"
			},
			title() {
				if (this.isRetry) {
					return this.$t("pkgmgr.retry_job_title", { id: this.retryJobId })
				}
				if (this.type === "upgrade_all") return this.$t("pkgmgr.upgrade_all")
				if (this.type === "install") return this.$t("pkgmgr.install_package")
				if (this.type === "uninstall") return this.$t("pkgmgr.uninstall_package")
				if (this.type === "reinstall") return this.$t("pkgmgr.reinstall_package")
				return this.$t("pkgmgr.upgrade_package")
			},
			isTagTarget() {
				return TAG_TYPES.includes(this.targetType)
			},
			isGroupTarget() {
				return GROUP_TYPES.includes(this.targetType)
			},
			// exactly one object: one asset group or one tag value
			isSingleTargetType() {
				return SINGLE_TARGET_TYPES.includes(this.targetType)
			},
			currentTargetOptions() {
				if (this.isTagTarget) return this.tags || []
				if (this.isGroupTarget) return this.groups || []
				return this.assets || []
			},
			// true when the list is empty because the installation has no tags
			targetsEmptyBecauseNoTags() {
				return this.isTagTarget && !this.tagsConfigured
			},
			// A single-select type (one asset group, one tag) exposes a scalar to
			// the UI while targetIds keeps its array shape for the request.
			targetSelection: {
				get() {
					if (this.isSingleTargetType) {
						return this.targetIds.length ? this.targetIds[0] : ""
					}
					return this.targetIds
				},
				set(value) {
					if (this.isSingleTargetType) {
						this.targetIds = value === "" || value === null || value === undefined ? [] : [value]
					} else {
						this.targetIds = Array.isArray(value)
							? value
							: value === "" || value === null || value === undefined
								? []
								: [value]
					}
				},
			},
			freeTextParsed() {
				return parsePositiveIdList(this.freeTextIds)
			},
			selectedTargetParsed() {
				if (this.isTagTarget) {
					// tag values are strings, not ids: never run them through the
					// positive-integer parser, which would report "prod" as invalid
					const values = []
					const invalid = []
					for (const value of this.targetIds || []) {
						if (typeof value === "string" && value.trim()) {
							const clean = value.trim()
							if (!values.includes(clean)) values.push(clean)
						} else {
							invalid.push(value)
						}
					}
					return { ids: values, invalid }
				}
				return normalizePositiveIds(this.targetIds)
			},
			// selected options + manually entered IDs (normalized and
			// deduplicated); confirm never recomputes this after preview
			effectiveTargetIds() {
				const ids = [...this.selectedTargetParsed.ids]
				// the free-text field holds numeric ids, so it can never
				// contribute to a tag target
				if (this.isTagTarget) return ids
				for (const id of this.freeTextParsed.ids) {
					if (!ids.includes(id)) ids.push(id)
				}
				return ids
			},
			targetLimitExceeded() {
				return !this.isRetry && this.effectiveTargetIds.length > MAX_TARGETS
			},
			previewCloseProcesses() {
				return this.preview?.close_processes || []
			},
			previewTargetCount() {
				return (
					this.preview?.target_count ??
					this.preview?.asset_ids?.length ??
					this.previewRequest?.target_ids?.length ??
					0
				)
			},
			// an "install" on a machine that already has the package is a
			// no-op: the runner exits 0 at once and the console can only show
			// a plain "Success", so say it before the operator confirms
			installNoOpNotice() {
				const info = this.preview?.already_installed
				if (!info || this.type !== "install" || !info.count) return ""
				return this.$t("pkgmgr.install_already_present", {
					count: info.count,
					targets: info.targets ?? this.previewTargetCount,
				})
			},
			// the console's own search index can say whether a winget id
			// exists at all; a typo otherwise shows up as a fleet of failures
			unknownPackageNotice() {
				if (this.preview?.package_id_known !== false) return ""
				return this.$t("pkgmgr.package_id_unknown", { packageId: this.packageId })
			},
			// normalized [{os, processes}] from the preview's
			// close_processes_by_os (accepts an object map or an array of
			// {os, processes} entries)
			previewByOs() {
				const byOs = this.preview?.close_processes_by_os
				if (!byOs) return []
				let entries = []
				if (Array.isArray(byOs)) {
					entries = byOs.map((e) => ({
						os: e?.os ?? e?.name ?? "?",
						processes: e?.processes ?? e?.close_processes ?? [],
					}))
				} else if (typeof byOs === "object") {
					entries = Object.entries(byOs).map(([os, procs]) => ({
						os,
						processes: Array.isArray(procs) ? procs : [],
					}))
				}
				return entries.filter((e) => e.processes.length)
			},
			showPreviewByOs() {
				if (!this.previewByOs.length) return false
				// Retry review always shows the authoritative per-OS map,
				// even when its union fits on one OS line.
				return (
					this.isRetry ||
					this.previewByOs.length > 1 ||
					!this.previewCloseProcesses.length
				)
			},
		},

		watch: {
			// any change to the selection invalidates a stale preview:
			// never confirm against targets that were edited afterwards
			targetIds() {
				this.invalidatePreview()
			},
			targetType(newType, oldType) {
				if (newType !== oldType && !this.fixedTarget) {
					// Also covers programmatic changes; the select's change
					// handler performs the corresponding lazy load.
					this.targetIds = []
					this.freeTextIds = ""
				}
				this.invalidatePreview()
			},
			freeTextIds() {
				this.invalidatePreview()
			},
			retryJobId() {
				if (this.isRetry) this.invalidatePreview()
			},
		},

		methods: {
			open() {
				this.visible = true
				this.step = "targets"
				this.preview = null
				this.previewRequest = null
				// invalidate any request belonging to a previous opening
				this.previewGen++
				this.targetsGen++
				this.busyAction = ""
				this.loading = false
				this.errored = false
				this.errormsg = null
				this.createdJob = null
				this.freeTextIds = ""
				this.targetsTruncated = false
				this.fixedTargetError = null
				if (this.isRetry) {
					// Retry targets come only from retry-preview. Do not fire
					// target-list requests or expose the normal target editor.
					this.targetType = "machine"
					this.targetIds = []
					return
				}
				if (this.fixedTarget) {
					this.targetType = this.fixedTarget.type
					const normalized = this.normalizeFixedTargetIds(this.fixedTarget.ids)
					this.targetIds = normalized.ids
					if (normalized.invalid.length) {
						this.fixedTargetError = this.$t("pkgmgr.target_ids_invalid")
					} else {
						// this also enforces exactly one ID for a fixed tag target
						this.fixedTargetError = this.targetCountError(normalized.ids)
					}
					if (this.fixedTargetError) {
						this.errormsg = this.fixedTargetError
						this.errored = true
					}
				} else {
					this.targetType = "machine"
					this.targetIds = []
					this.loadTargets()
				}
			},

			// Validate cardinality separately from the value syntax: the backend
			// accepts exactly one asset group id or one tag value for the
			// single-select types; machine, multi_group and multi_tag may hold
			// several.
			targetCountError(ids) {
				if (!ids.length) return this.$t("pkgmgr.error_no_targets")
				if (ids.length > MAX_TARGETS) {
					return this.$t("pkgmgr.targets_limit_exceeded", { limit: MAX_TARGETS })
				}
				if (this.isSingleTargetType && ids.length !== 1) {
					return this.$t("pkgmgr.target_single_exactly_one")
				}
				return null
			},

			// Normalize IDs coming from routes/props (assetId is often a
			// string) and reject partial garbage instead of passing it to
			// the API. Only safe positive integers are valid target IDs.
			normalizeFixedTargetIds(value) {
				return normalizePositiveIds(value)
			},

			formatError(e) {
				const message = formatApiError(e)
				if (isTargetLimitError(e)) {
					return `${message} ${this.$t("pkgmgr.targets_limit_scheduled", {
						limit: MAX_TARGETS,
					})}`
				}
				return message
			},

			invalidatePreview() {
				if (this.step === "review" || this.busyAction === "preview") {
					this.backToTargets()
				}
			},

			backToTargets() {
				this.step = "targets"
				this.preview = null
				this.previewRequest = null
				// ignore a preview response that arrives after this reset
				this.previewGen++
				if (["preview", "retry"].includes(this.busyAction)) {
					this.busyAction = ""
					this.loading = false
				}
				this.errored = false
				this.errormsg = null
				if (this.fixedTargetError) {
					this.errormsg = this.fixedTargetError
					this.errored = true
				}
			},

			// target type change: never keep IDs selected under the old
			// type (machine IDs and tag IDs are different namespaces)
			onTargetTypeChange() {
				this.targetIds = []
				this.freeTextIds = ""
				this.targetsTruncated = false
				this.backToTargets()
				this.loadTargets()
			},

			// lazy: only the list for the current target type is fetched,
			// and only once per modal instance
			async loadTargets() {
				if (this.fixedTarget || this.isRetry) return
				const type = this.targetType
				const key = this.isTagTarget ? "tags" : this.isGroupTarget ? "groups" : "assets"
				// Increment even for a cached list: this invalidates any
				// older type's in-flight pagination loop.
				const gen = ++this.targetsGen
				if (this[key] !== null) {
					this.targetsTruncated =
						key === "assets"
							? this.assetsTruncated
							: key === "groups"
								? this.groupsTruncated
								: this.tagsTruncated
					if (this.busyAction === "targets") {
						this.busyAction = ""
						this.loading = false
					}
					return
				}
				if (this.isTagTarget) {
					// a tag is an administrative-data value, not an id: it comes
					// from its own endpoint and is selected by name
					this.busyAction = "targets"
					this.loading = true
					try {
						const res = await this.$api.generic.get("/pkgmgr/tags/")
						if (gen !== this.targetsGen || type !== this.targetType) return
						this.tagsConfigured = res?.configured !== false
						this.tags = (res?.tags ?? [])
							.map((row) => {
								const value = typeof row === "string" ? row : row?.value
								if (!value) return null
								return {
									id: String(value),
									label: String(value),
									machines: typeof row?.machines === "number" ? row.machines : null,
								}
							})
							.filter(Boolean)
						this.tagsTruncated = false
						this.targetsTruncated = false
					} catch (e) {
						if (gen !== this.targetsGen || type !== this.targetType) return
						this.errormsg = this.formatError(e)
						this.errored = true
					} finally {
						if (gen === this.targetsGen) {
							this.busyAction = ""
							this.loading = false
						}
					}
					return
				}
				const route = this.isGroupTarget ? "/asset/groups/" : "/asset/bases/"
				this.busyAction = "targets"
				this.loading = true
				try {
					let offset = 0
					let rows = []
					let truncated = false
					for (;;) {
						const res = await this.$api.generic.get(route, {
							limit: 500,
							offset,
						})
						// staleness guard: a newer target load (or a type
						// change) owns the state now
						if (gen !== this.targetsGen || type !== this.targetType) return
						const results = res?.results ?? res ?? []
						rows = rows.concat(results)
						if (
							rows.length > MAX_TARGETS ||
							(res?.next &&
								(rows.length >= MAX_TARGETS || !results.length))
						) {
							truncated = true
							break
						}
						if (!res?.next || !results.length) break
						offset += results.length
					}
					if (gen !== this.targetsGen || type !== this.targetType) return
					this[key] = (truncated ? rows.slice(0, MAX_TARGETS) : rows).map((t) => ({
						id: t.id,
						label: t.name,
					}))
					if (key === "assets") this.assetsTruncated = truncated
					else this.groupsTruncated = truncated
					this.targetsTruncated = truncated
				} catch (e) {
					if (gen !== this.targetsGen || type !== this.targetType) return
					this.errormsg = this.formatError(e)
					this.errored = true
				} finally {
					if (gen === this.targetsGen) {
						this.busyAction = ""
						this.loading = false
					}
				}
			},

			// Retry step 1: the server derives currently failed assets from
			// the selected job. No target IDs or other created-job fields are
			// accepted from the browser, and this endpoint creates nothing.
			async reviewRetry() {
				if (this.busyAction) return
				this.errored = false
				this.errormsg = null
				const normalized = normalizePositiveIds(this.retryJobId)
				if (normalized.invalid.length || normalized.ids.length !== 1) {
					this.errormsg = this.$t("pkgmgr.retry_job_invalid")
					this.errored = true
					return
				}
				const request = { jobId: normalized.ids[0] }
				const gen = ++this.previewGen
				this.step = "targets"
				this.preview = null
				this.previewRequest = null
				this.busyAction = "preview"
				this.loading = true
				try {
					const preview = await this.$api.generic.post(
						`/pkgmgr/jobs/${request.jobId}/retry-preview/`
					)
					if (gen !== this.previewGen) return
					this.previewRequest = request
					this.preview = preview
					this.step = "review"
				} catch (e) {
					if (gen !== this.previewGen) return
					this.errormsg = this.formatError(e)
					this.errored = true
				} finally {
					if (gen === this.previewGen) {
						this.busyAction = ""
						this.loading = false
					}
				}
			},

			// step 1: server-side preview. No job is created here; the
			// preview resolves the targets and computes the exact list of
			// processes that would be closed.
			async review() {
				if (this.isRetry) return this.reviewRetry()
				if (this.busyAction) return
				if (this.fixedTargetError) {
					this.errormsg = this.fixedTargetError
					this.errored = true
					return
				}
				this.errored = false
				this.errormsg = null
				if (this.freeTextParsed.invalid.length || this.selectedTargetParsed.invalid.length) {
					this.errormsg = this.$t("pkgmgr.target_ids_invalid")
					this.errored = true
					return
				}
				const ids = this.effectiveTargetIds
				const countError = this.targetCountError(ids)
				if (countError) {
					this.errormsg = countError
					this.errored = true
					return
				}
				// Snapshot the exact request now. The confirm step must not
				// rebuild it from targetIds/freeTextIds, which may have
				// changed since the preview was shown.
				const request = {
					type: this.type,
					package_id: this.packageId || "",
					manager: this.manager || "",
					target_type: this.targetType,
					target_ids: ids,
				}
				const gen = ++this.previewGen
				this.preview = null
				this.previewRequest = null
				this.busyAction = "preview"
				this.loading = true
				try {
					const preview = await this.$api.generic.post("/pkgmgr/jobs/preview/", request)
					if (gen !== this.previewGen) return
					this.previewRequest = request
					this.preview = preview
					this.step = "review"
				} catch (e) {
					if (gen !== this.previewGen) return
					this.errormsg = this.formatError(e)
					this.errored = true
				} finally {
					if (gen === this.previewGen) {
						this.busyAction = ""
						this.loading = false
					}
				}
			},

			// Retry step 2: confirm only the server-computed values from the
			// reviewed snapshot. Target selection remains server-side.
			async confirmRetry() {
				if (this.busyAction) return
				if (
					!this.preview ||
					!Number.isSafeInteger(this.previewRequest?.jobId) ||
					this.step !== "review"
				) {
					this.backToTargets()
					return
				}
				const request = this.previewRequest
				const preview = this.preview
				const gen = this.previewGen
				this.busyAction = "retry"
				this.loading = true
				this.errored = false
				this.errormsg = null
				try {
					const createdJob = await this.$api.generic.post(
						`/pkgmgr/jobs/${request.jobId}/retry/`,
						{
							confirmed_asset_ids: preview.asset_ids ?? [],
							confirmed_close_processes: preview.close_processes ?? [],
							confirmed_close_processes_by_os: preview.close_processes_by_os ?? {},
						}
					)
					if (gen !== this.previewGen) return
					this.createdJob = createdJob
					this.visible = false
					this.$emit("retry-confirmed", createdJob)
				} catch (e) {
					if (gen !== this.previewGen) return
					if ((e?.response?.status ?? e?.status) === 409) {
						// The failed set or process map changed. Force a new
						// server preview; never fall back to direct retry.
						this.backToTargets()
						this.errormsg = this.$t("pkgmgr.error_preview_stale")
						this.errored = true
					} else {
						this.errormsg = this.formatError(e)
						this.errored = true
					}
				} finally {
					if (gen === this.previewGen) {
						this.busyAction = ""
						this.loading = false
					}
				}
			},

			// step 2: create the job from the exact reviewed request and
			// confirm all server-computed preview values. The backend
			// answers 409 when any of them is stale/mismatched - then a
			// fresh review is required.
			async confirm() {
				if (this.isRetry) return this.confirmRetry()
				if (this.busyAction) return
				if (this.fixedTargetError) {
					this.errormsg = this.fixedTargetError
					this.errored = true
					return
				}
				// no direct creation without a preview and its request snapshot
				if (!this.preview || !this.previewRequest || this.step !== "review") {
					this.backToTargets()
					return
				}
				// snapshot the generation the confirm belongs to; a
				// concurrent backToTargets()/re-open must own the flags
				const gen = this.previewGen
				this.busyAction = "create"
				this.loading = true
				this.errored = false
				this.errormsg = null
				try {
					this.createdJob = await this.$api.generic.post("/pkgmgr/jobs/", {
						// exact preview request; deliberately do not recompute
						// effectiveTargetIds or any other mutable form state here
						...this.previewRequest,
						confirmed_asset_ids: this.preview.asset_ids ?? [],
						confirmed_close_processes: this.preview.close_processes ?? [],
						confirmed_close_processes_by_os: this.preview.close_processes_by_os ?? {},
					})
					this.visible = false
					this.$router.push({ path: "/pkgmgr", query: { tab: "jobs" } })
				} catch (e) {
					if ((e?.response?.status ?? e?.status) === 409) {
						// stale/mismatched preview: force a fresh review
						this.backToTargets()
						this.errormsg = this.$t("pkgmgr.error_preview_stale")
						this.errored = true
					} else {
						this.errormsg = this.formatError(e)
						this.errored = true
					}
				} finally {
					if (gen === this.previewGen) {
						this.busyAction = ""
						this.loading = false
					}
				}
			},
		},

		template: `
			<div v-if="visible" class="modal d-block" tabindex="-1" role="dialog">
				<div class="modal-dialog modal-lg" role="document">
					<div class="modal-content">
						<div class="modal-header">
							<h5 class="modal-title">{{ title }}</h5>
							<button type="button" class="btn-close" @click="visible = false"></button>
						</div>
						<div class="modal-body">
							<Alert v-if="errored" variant="danger" :message="errormsg" />
							<p v-if="packageId">
								<strong>{{ $t('pkgmgr.package') }}:</strong> {{ packageId }}
							</p>

							<!-- step 1: pick targets; close processes are only
								 stated after the authoritative server preview -->
							<template v-if="step === 'targets'">
								<p v-if="isRetry" class="text-muted">
									{{ $t('pkgmgr.retry_targets_hint', { id: retryJobId }) }}
								</p>
								<template v-else>
								<p v-if="fixedTarget" class="text-muted">
									{{ $t('pkgmgr.target_fixed', { type: $t('pkgmgr.target_' + fixedTarget.type), ids: targetIds.join(', ') }) }}
								</p>

								<template v-if="!fixedTarget">
									<div class="mb-3">
										<label class="form-label">{{ $t('pkgmgr.target_type') }}</label>
										<select v-model="targetType" class="form-select" @change="onTargetTypeChange">
											<option value="machine">{{ $t('pkgmgr.target_machine') }}</option>
											<option value="asset_group">{{ $t('pkgmgr.target_asset_group') }}</option>
											<option value="multi_group">{{ $t('pkgmgr.target_multi_group') }}</option>
											<option value="tag">{{ $t('pkgmgr.target_tag') }}</option>
											<option value="multi_tag">{{ $t('pkgmgr.target_multi_tag') }}</option>
										</select>
										<div class="form-text">{{ $t('pkgmgr.target_type_hint') }}</div>
									</div>
									<div class="mb-3">
										<label class="form-label">{{ $t('pkgmgr.targets') }}</label>
										<select
											v-model="targetSelection"
											class="form-select"
											:multiple="!isSingleTargetType"
											:size="isSingleTargetType ? 8 : 8"
										>
											<option
												v-for="t in currentTargetOptions"
												:key="t.id"
												:value="t.id"
											>
												{{ t.label }}<span v-if="t.machines !== null && t.machines !== undefined" class="text-muted"> · {{ $t('pkgmgr.scope_tag_machines', { count: t.machines }) }}</span>
											</option>
										</select>
										<div class="form-text">{{ isTagTarget ? $t('pkgmgr.targets_hint_tag') : $t('pkgmgr.targets_hint') }}</div>
										<div v-if="targetsEmptyBecauseNoTags" class="form-text text-warning">
											{{ $t('pkgmgr.scope_no_tags_configured') }}
										</div>
										<div v-else-if="isSingleTargetType" class="form-text">
											{{ $t('pkgmgr.target_single_exactly_one') }}
										</div>
									</div>
									<div v-if="targetsTruncated" class="alert alert-warning py-2">
										{{ $t('pkgmgr.targets_truncated', { count: currentTargetOptions.length, limit: maxTargets }) }}
									</div>
									<div v-if="!isTagTarget" class="mb-2">
										<label class="form-label">{{ $t('pkgmgr.target_ids_free') }}</label>
										<input
											v-model="freeTextIds"
											type="text"
											class="form-control"
											:class="{ 'is-invalid': freeTextParsed.invalid.length }"
											placeholder="1, 2, 3"
										/>
										<div v-if="freeTextParsed.invalid.length" class="invalid-feedback">
											{{ $t('pkgmgr.target_ids_invalid') }}
										</div>
									</div>
									<div v-if="targetLimitExceeded" class="alert alert-warning py-2">
										{{ $t('pkgmgr.targets_limit_exceeded', { limit: maxTargets }) }}
									</div>
								</template>
								</template>
							</template>

							<!-- step 2: review the server preview, then confirm -->
							<template v-else-if="preview">
								<p>
									<strong>{{ $t(isRetry ? 'pkgmgr.retry_preview_targets' : 'pkgmgr.preview_targets', { count: previewTargetCount }) }}</strong>
								</p>
								<div v-if="previewCloseProcesses.length">
									<p class="mb-1"><strong>{{ $t('pkgmgr.close_processes_confirm') }}</strong></p>
									<ul class="mb-2">
										<li v-for="p in previewCloseProcesses" :key="p">{{ p }}</li>
									</ul>
								</div>
								<p v-if="!previewCloseProcesses.length && !previewByOs.length" class="text-muted">
									{{ $t('pkgmgr.preview_no_processes') }}
								</p>
								<div v-if="showPreviewByOs">
									<p class="mb-1"><strong>{{ $t('pkgmgr.preview_close_by_os') }}</strong></p>
									<ul class="mb-2">
										<li v-for="g in previewByOs" :key="g.os">
											{{ g.os }}: {{ g.processes.join(', ') }}
										</li>
									</ul>
								</div>
								<div v-if="unknownPackageNotice" class="alert alert-danger py-2">
									{{ unknownPackageNotice }}
								</div>
								<div v-if="installNoOpNotice" class="alert alert-warning py-2">
									{{ installNoOpNotice }}
								</div>
								<p class="text-muted small">{{ $t(isRetry ? 'pkgmgr.retry_review_hint' : 'pkgmgr.review_hint') }}</p>
							</template>

							<p v-if="step === 'targets' && !isRetry" class="text-muted small">{{ $t('pkgmgr.job_modal_hint') }}</p>
						</div>
						<div class="modal-footer">
							<Loader v-if="loading" />
							<template v-if="step === 'targets'">
								<button class="btn btn-secondary" @click="visible = false">
									{{ $t('pkgmgr.cancel') }}
								</button>
								<button class="btn btn-primary" :disabled="loading" @click="review">
									{{ $t(isRetry ? 'pkgmgr.retry_review' : 'pkgmgr.review') }}
								</button>
							</template>
							<template v-else>
								<button class="btn btn-secondary" :disabled="loading" @click="backToTargets">
									{{ $t('pkgmgr.back') }}
								</button>
								<button class="btn btn-primary" :disabled="loading" @click="confirm">
									{{ $t(isRetry ? 'pkgmgr.retry_confirm' : 'pkgmgr.confirm') }}
								</button>
							</template>
						</div>
					</div>
				</div>
			</div>
			<div v-if="visible" class="modal-backdrop fade show"></div>
		`,
	}
}
