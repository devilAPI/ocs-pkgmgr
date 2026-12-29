// Shared target/scope picker (repositories rollout, schedule scope).
//
// Both places used to make the operator type numeric ids into a text field or
// scroll a raw <select multiple size="8">: you had to know that PPMX is id 4.
// This component lists the machines or tags by name, lets you filter them,
// tick them and shows what is selected - and it emits plain numeric ids, so
// the callers keep sending the same payloads to the API.
//
// The list is fetched once per type (limit 500, same ceiling the target
// resolution uses) and filtered client-side, which keeps typing instant and
// predictable; a truncated list is always announced, never silently cut.
export async function createComponent(api) {
	const Loader = api.getComponent("Loader")
	const { formatApiError } = await api.importModule("/extensions/pkgmgr/lib/format.js")

	// keep in step with the backend's manual-target ceiling
	const MAX_OPTIONS = 500

	return {
		name: "PkgScopePicker",

		components: { Loader },

		props: {
			// selected target ids, numeric
			modelValue: {
				type: Array,
				default: () => [],
			},
			// "machine", "tag" or "multi_tag" (tags are named groups in OCS)
			type: { type: String, default: "machine" },
			// tag targets address exactly one group
			maxSelected: { type: Number, default: 500 },
			disabled: { type: Boolean, default: false },
			label: { type: String, default: "" },
		},

		emits: ["update:modelValue"],

		data() {
			return {
				loading: false,
				error: null,
				truncated: false,
				// cached per type so switching back and forth does not refetch
				cache: { machine: null, tag: null, multi_tag: null },
				truncatedByType: { machine: false, tag: false, multi_tag: false },
				filter: "",
				loadGen: 0,
			}
		},

		computed: {
			isTag() {
				// an unset type behaves like the default (machines)
				return this.type === "tag" || this.type === "multi_tag"
			},
			options() {
				// machine and tag/multi_tag ids live in different namespaces;
				// the cache key keeps them apart
				const key = this.isTag ? "tag" : "machine"
				return this.cache[key] || []
			},
			filteredOptions() {
				const needle = (this.filter || "").trim().toLowerCase()
				if (!needle) return this.options
				return this.options.filter((option) => {
					const haystack = `${option.id} ${option.name || ""}`.toLowerCase()
					return haystack.includes(needle)
				})
			},
			selectedIds() {
				return (this.modelValue || []).map(Number).filter((id) => id > 0)
			},
			selectedOptions() {
				// resolve names for ids that are selected but not (or no
				// longer) in the loaded list, e.g. a machine that vanished
				return this.selectedIds.map((id) => {
					const found = this.options.find((option) => Number(option.id) === id)
					return { id, name: found ? found.name : `#${id}`, known: !!found }
				})
			},
			selectionLabel() {
				const count = this.selectedIds.length
				if (!count) return ""
				return this.$t("pkgmgr.scope_selected_count", { count })
			},
			atLimit() {
				return this.selectedIds.length >= this.maxSelected
			},
			typeKey() {
				return this.isTag ? "tag" : "machine"
			},
		},

		watch: {
			type: {
				immediate: true,
				handler() {
					// switching the namespace must not keep foreign ids
					this.filter = ""
					this.load()
				},
			},
			modelValue(value) {
				// a single-target type keeps at most one id
				const ids = (value || []).map(Number).filter((id) => id > 0)
				if (ids.length > this.maxSelected) {
					this.$emit("update:modelValue", ids.slice(0, this.maxSelected))
				}
			},
		},

		methods: {
			async load() {
				const key = this.typeKey
				if (this.cache[key] !== null) {
					this.truncated = !!this.truncatedByType[key]
					this.error = null
					return
				}
				const gen = ++this.loadGen
				const route = this.isTag ? "/asset/groups/" : "/asset/bases/"
				this.loading = true
				this.error = null
				try {
					const res = await this.$api.generic.get(route, {
						limit: MAX_OPTIONS,
					})
					if (gen !== this.loadGen) return
					const results = res?.results ?? res ?? []
					this.cache[key] = results
						.map((row) => ({ id: Number(row.id), name: row.name || `#${row.id}` }))
						.filter((row) => Number.isFinite(row.id) && row.id > 0)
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

			isSelected(id) {
				return this.selectedIds.includes(Number(id))
			},

			toggle(id) {
				if (this.disabled) return
				const numeric = Number(id)
				if (!Number.isFinite(numeric)) return
				const current = this.selectedIds
				if (current.includes(numeric)) {
					this.emit(current.filter((value) => value !== numeric))
					return
				}
				if (this.maxSelected === 1) {
					this.emit([numeric])
					return
				}
				if (this.atLimit) return
				this.emit([...current, numeric])
			},

			remove(id) {
				if (this.disabled) return
				this.emit(this.selectedIds.filter((value) => value !== Number(id)))
			},

			selectAllShown() {
				if (this.disabled) return
				const merged = new Set(this.selectedIds)
				for (const option of this.filteredOptions) {
					if (merged.size >= this.maxSelected) break
					merged.add(Number(option.id))
				}
				this.emit([...merged])
			},

			clear() {
				if (this.disabled) return
				this.emit([])
			},

			emit(ids) {
				const unique = [...new Set(ids.map(Number).filter((id) => id > 0))]
				const capped =
					this.maxSelected === 1 ? unique.slice(0, 1) : unique.slice(0, this.maxSelected)
				this.$emit("update:modelValue", capped)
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
							:placeholder="$t(isTag ? 'pkgmgr.scope_filter_tags' : 'pkgmgr.scope_filter_machines')"
							:aria-label="$t(isTag ? 'pkgmgr.scope_filter_tags' : 'pkgmgr.scope_filter_machines')"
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
							:disabled="disabled || !selectedIds.length"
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
							{{ filter ? $t('pkgmgr.scope_no_match') : $t('pkgmgr.scope_empty') }}
						</div>
						<div
							v-for="option in filteredOptions"
							:key="option.id"
							class="form-check"
						>
							<input
								:id="'pkgmgr-scope-' + type + '-' + option.id"
								class="form-check-input"
								type="checkbox"
								:checked="isSelected(option.id)"
								:disabled="disabled || (!isSelected(option.id) && atLimit)"
								@change="toggle(option.id)"
							/>
							<label
								class="form-check-label"
								:for="'pkgmgr-scope-' + type + '-' + option.id"
							>
								{{ option.name }}
								<span class="text-muted small ms-1">#{{ option.id }}</span>
							</label>
						</div>
					</div>
					<div v-if="truncated" class="alert alert-warning py-2 mb-2">
						{{ $t('pkgmgr.scope_truncated', { limit: 500 }) }}
					</div>
					<div v-if="atLimit" class="alert alert-warning py-2 mb-2">
						{{ $t('pkgmgr.targets_limit_exceeded', { limit: maxSelected }) }}
					</div>
				</template>

				<div v-if="selectedIds.length" class="mb-1">
					<span class="text-muted small me-1">{{ selectionLabel }}:</span>
					<span
						v-for="selected in selectedOptions"
						:key="selected.id"
						class="badge text-bg-secondary me-1 mb-1"
					>
						{{ selected.name }}
						<span class="text-white-50">#{{ selected.id }}</span>
						<button
							v-if="!disabled"
							type="button"
							class="btn-close btn-close-white ms-1"
							style="font-size: 0.6rem"
							:aria-label="$t('pkgmgr.scope_remove')"
							@click="remove(selected.id)"
						></button>
					</span>
				</div>
				<div v-else class="text-muted small">{{ $t('pkgmgr.scope_none_selected') }}</div>
			</div>
		`,
	}
}
