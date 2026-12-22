// Bulk "Winget: upgrade all on selection" action for machine lists /
// tag detail views. Registered only if the core frontend exposes a bulk
// action registry (checked in plugin.js); harmless otherwise.
export async function createComponent(api) {
	return {
		name: "WingetBulkAction",

		props: {
			// selected asset ids provided by the host table
			items: { type: Array, default: () => [] },
		},

		data() {
			return {
				busy: false,
				errored: false,
				errormsg: null,
			}
		},

		methods: {
			async upgradeAllSelection() {
				if (!this.items.length) return
				if (
					!confirm(
						this.$t("winget.bulk_confirm", {
							count: this.items.length,
						})
					)
				) {
					return
				}
				this.busy = true
				this.errored = false
				try {
					await this.$api.generic.post("/winget/jobs/", {
						type: "upgrade_all",
						package_id: "",
						target_type: "machine",
						target_ids: this.items,
					})
				} catch (e) {
					this.errormsg = e.message
					this.errored = true
				} finally {
					this.busy = false
				}
			},
		},

		template: `
			<button
				class="btn btn-sm btn-primary"
				:disabled="busy || !items.length"
				@click="upgradeAllSelection"
			>
				{{ $t('winget.bulk_upgrade_all') }}
			</button>
		`,
	}
}
