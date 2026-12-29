// Shared target/scope picker (deploy dialog, schedule scope, repository
// rollout).
//
// A **tag** and an **asset group** are different objects in OCS and this
// component keeps them apart:
//
//   machine / asset ids      /asset/bases/    "PPMX"  (#7)
//   asset_group / multi_group /asset/groups/  "Berlin office"  (#3)
//   tag / multi_tag           /pkgmgr/tags/    "prod"  (12 machines)
//
// A tag is the value of the administrative-data field TAG on a machine, so it
// is selected by *value* (a string), not by id. Asset groups are selected by
// id. Both are handed back through v-model exactly as the API expects them:
// numbers for machines/groups, strings for tags.
//
// The list is fetched once per type (bounded, the same ceiling the target
// resolution uses) and filtered client-side, which keeps typing instant; a
// truncated list is always announced, never silently cut.
export async function createComponent(api) {
	const Loader = api.getComponent("Loader")
	const { formatApiError } = await api.importModule("/extensions/pkgmgr/lib/format.js")

	// keep in step with the backend's manual-target ceiling
	const MAX_OPTIONS = 500

	// target types addressed by id and by tag value
	const TAG_TYPES = ["tag", "multi_tag"]
	const GROUP_TYPES = ["asset_group", "multi_group"]
	// types that address exactly one object
	const SINGLE_TYPES = ["asset_group", "tag"]

	return {
		name: "PkgScopePicker",

		components: { Loader },

		props: {
			// selected target ids (numbers) or tag values (strings)
			modelValue: {
				type: Array,
				default: () => [],
			},
			// "machine", "asset_group", "multi_group", "tag" or "multi_tag"
			type: { type: String, default: "machine" },
			// single-select types address one asset group / one tag
			maxSelected: { type: Number, default: MAX_OPTIONS },
			disabled: { type: Boolean, default: false },
			label: { type: String, default: "" },
		},

		emits: ["update:modelValue"],

		data() {
			return {
				loading: false,
				error: null,
				truncated: false,
				// cached per namespace so switching back and forth does not
				// refetch: machines and asset groups are ids, tags are values
				cache: { machine: null, asset_group: null, tag: null },
				truncatedByType: { machine: false, asset_group: false, tag: false },
				// true when the installation has no TAG admin field at all
				tagsConfigured: true,
				filter: "",
				loadGen: 0,
			}
		},

		computed: {
			isTag() {
				return TAG_TYPES.includes(this.type)
			},
			isGroup() {
				return GROUP_TYPES.includes(this.type)
			},
			// which fetched list this type reads from
			typeKey() {
				if (this.isTag) return "tag"
				if (this.isGroup) return "asset_group"
				return "machine"
			},
			options() {
				return this.cache[this.typeKey] || []
			},
			filteredOptions() {
				const needle = (this.filter || "").trim().toLowerCase()
				if (!needle) return this.options
				return this.options.filter((option) => {
					const haystack = `${option.key} ${option.name || ""}`.toLowerCase()
					return haystack.includes(needle)
				})
			},
			selectedKeys() {
				// numbers for ids, strings for tag values - without coercing
				// one into the other, or "prod" would become NaN
				return (this.modelValue || []).filter((value) =>
					this.isTag ? typeof value === "string" && value !== "" : Number(value) > 0
				)
			},
			selectedOptions() {
				// resolve names for selections that are not (or no longer) in
				// the loaded list, e.g. a group that vanished or a tag nobody
				// carries any more
				return this.selectedKeys.map((key) => {
					const found = this.options.find((option) => this.sameKey(option.key, key))
					return {
						key,
						name: found ? found.name : this.isTag ? String(key) : `#${key}`,
						meta: found ? found.meta : "",
						known: !!found,
					}
				})
			},
			selectionLabel() {
				const count = this.selectedKeys.length
				if (!count) return ""
				return this.$t("pkgmgr.scope_selected_count", { count })
			},
			atLimit() {
				return this.selectedKeys.length >= this.effectiveMax
			},
			effectiveMax() {
				// a single-select type can never hold more than one entry, even
				// when a caller forgets to cap maxSelected
				return SINGLE_TYPES.includes(this.type) ? 1 : this.maxSelected
			},
			filterPlaceholder() {
				if (this.isTag) return this.$t("pkgmgr.scope_filter_tags")
				if (this.isGroup) return this.$t("pkgmgr.scope_filter_groups")
				return this.$t("pkgmgr.scope_filter_machines")
			},
			emptyMessage() {
				if (this.filter) return this.$t("pkgmgr.scope_no_match")
				if (this.isTag && !this.tagsConfigured) {
					return this.$t("pkgmgr.scope_no_tags_configured")
				}
				if (this.isTag) return this.$t("pkgmgr.scope_no_tags")
				if (this.isGroup) return this.$t("pkgmgr.scope_no_groups")
				return this.$t("pkgmgr.scope_empty")
			},
		},

		watch: {
			type: {
				immediate: true,
				handler() {
					// switching the namespace must not keep foreign selections
					this.filter = ""
					this.load()
				},
			},
			modelValue(value) {
				// enforce the ceiling, and drop values that cannot belong to
				// this namespace (an id cannot be a tag and vice versa)
				const valid = (value || []).filter((entry) =>
					this.isTag ? typeof entry === "string" && entry !== "" : Number(entry) > 0
				)
				const capped =
					valid.length > this.effectiveMax
						? valid.slice(0, this.effectiveMax)
						: valid
				if (capped.length !== (value || []).length) {
					this.$emit("update:modelValue", capped)
				}
			},
		},

		methods: {
			sameKey(left, right) {
				// tags compare case-insensitively (the backend matches them
				// that way), ids compare as numbers
				if (this.isTag) {
					return String(left).toLowerCase() === String(right).toLowerCase()
				}
				return Number(left) === Number(right)
			},

			async load() {
				const key = this.typeKey
				if (this.cache[key] !== null) {
					this.truncated = !!this.truncatedByType[key]
					this.error = null
					return
				}
				const gen = ++this.loadGen
				this.loading = true
				this.error = null
				try {
					if (key === "tag") {
						// administrative-data tag values (strings), not ids
						const res = await this.$api.generic.get("/pkgmgr/tags/")
						if (gen !== this.loadGen) return
						const rows = res?.tags ?? []
						this.tagsConfigured = res?.configured !== false
						this.cache.tag = rows
							.map((row) => {
								const value = typeof row === "string" ? row : row?.value
								if (!value) return null
								const machines = row?.machines
								return {
									key: String(value),
									name: String(value),
									meta:
										typeof machines === "number"
											? this.$t("pkgmgr.scope_tag_machines", { count: machines })
											: "",
								}
							})
							.filter(Boolean)
						this.truncatedByType.tag = false
						this.truncated = false
						return
					}
					const route = key === "asset_group" ? "/asset/groups/" : "/asset/bases/"
					const res = await this.$api.generic.get(route, { limit: MAX_OPTIONS })
					if (gen !== this.loadGen) return
					const results = res?.results ?? res ?? []
					this.cache[key] = results
						.map((row) => ({
							key: Number(row.id),
							name: row.name || `#${row.id}`,
							meta: `#${row.id}`,
						}))
						.filter((row) => Number.isFinite(row.key) && row.key > 0)
						.sort((a, b) => a.name.localeCompare(b.name))
					this.truncatedByType[key] = !!res?.next
					this.truncated = this.truncatedByType[key]
				} catch (e) {
					if (gen !== this.loadGen) return
					this.error = formatApiError(e)
				} finally {
					if (gen === this.loadGen) this.loading = false
				}
			},

			isSelected(key) {
				return this.selectedKeys.some((value) => this.sameKey(value, key))
			},

			toggle(key) {
				if (this.disabled) return
				const current = this.selectedKeys
				if (this.isSelected(key)) {
					this.emit(current.filter((value) => !this.sameKey(value, key)))
					return
				}
				if (this.effectiveMax === 1) {
					this.emit([key])
					return
				}
				if (this.atLimit) return
				this.emit([...current, key])
			},

			remove(key) {
				if (this.disabled) return
				this.emit(this.selectedKeys.filter((value) => !this.sameKey(value, key)))
			},

			selectAllShown() {
				if (this.disabled) return
				const merged = [...this.selectedKeys]
				for (const option of this.filteredOptions) {
					if (merged.length >= this.effectiveMax) break
					if (!merged.some((value) => this.sameKey(value, option.key))) {
						merged.push(option.key)
					}
				}
				this.emit(merged)
			},

			clear() {
				if (this.disabled) return
				this.emit([])
			},

			emit(values) {
				const unique = []
				for (const value of values) {
					const clean = this.isTag ? String(value) : Number(value)
					if (this.isTag && !clean) continue
					if (!this.isTag && !(clean > 0)) continue
					if (!unique.some((existing) => this.sameKey(existing, clean))) {
						unique.push(clean)
					}
				}
				this.$emit("update:modelValue", unique.slice(0, this.effectiveMax))
			},
		},

		template: `
			<div class="pkgmgr-scope-picker">
				<div class="row g-2 align-items-center mb-2">
					<div class="col">
						<input
							v-model="filter"
							type="search"
							class="form-control form-control-sm"
							:placeholder="filterPlaceholder"
							:aria-label="filterPlaceholder"
							:disabled="disabled"
						/>
					</div>
					<div class="col-auto">
						<button
							type="button"
							class="btn btn-sm btn-outline-secondary"
							:disabled="disabled || !filteredOptions.length || atLimit"
							@click="selectAllShown"
						>
							{{ $t('pkgmgr.scope_select_all_shown') }}
						</button>
					</div>
					<div class="col-auto">
						<button
							type="button"
							class="btn btn-sm btn-outline-secondary"
							:disabled="disabled || !selectedKeys.length"
							@click="clear"
						>
							{{ $t('pkgmgr.scope_clear') }}
						</button>
					</div>
				</div>

				<Loader v-if="loading" />
				<div v-else-if="error" class="alert alert-danger py-2 mb-2">{{ error }}</div>
				<template v-else>
					<div class="border rounded p-2 mb-2" style="max-height: 14rem; overflow-y: auto">
						<div v-if="!filteredOptions.length" class="text-muted small">
							{{ emptyMessage }}
						</div>
						<div
							v-for="option in filteredOptions"
							:key="option.key"
							class="form-check"
						>
							<input
								:id="'pkgmgr-scope-' + type + '-' + option.key"
								class="form-check-input"
								type="checkbox"
								:checked="isSelected(option.key)"
								:disabled="disabled || (!isSelected(option.key) && atLimit)"
								@change="toggle(option.key)"
							/>
							<label
								class="form-check-label"
								:for="'pkgmgr-scope-' + type + '-' + option.key"
							>
								{{ option.name }}
								<span v-if="option.meta" class="text-muted small ms-1">{{ option.meta }}</span>
							</label>
						</div>
					</div>
					<div v-if="truncated" class="alert alert-warning py-2 mb-2">
						{{ $t('pkgmgr.scope_truncated', { limit: 500 }) }}
					</div>
					<div v-if="atLimit" class="alert alert-warning py-2 mb-2">
						{{ $t('pkgmgr.targets_limit_exceeded', { limit: effectiveMax }) }}
					</div>
				</template>

				<div v-if="selectedKeys.length" class="mb-1">
					<span class="text-muted small me-1">{{ selectionLabel }}:</span>
					<span
						v-for="selected in selectedOptions"
						:key="selected.key"
						class="badge text-bg-secondary me-1 mb-1"
					>
						{{ selected.name }}
						<span v-if="selected.meta" class="text-white-50">{{ selected.meta }}</span>
						<button
							v-if="!disabled"
							type="button"
							class="btn-close btn-close-white ms-1"
							style="font-size: 0.6rem"
							:aria-label="$t('pkgmgr.scope_remove')"
							@click="remove(selected.key)"
						></button>
					</span>
				</div>
				<div v-else class="text-muted small">{{ $t('pkgmgr.scope_none_selected') }}</div>
			</div>
		`,
	}
}
