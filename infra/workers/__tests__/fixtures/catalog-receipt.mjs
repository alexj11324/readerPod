// Mirror DiscoverCatalogSyncResponseSchema for a successful upsert with no blocked items.
export function catalogReceipt(payload) {
  return {
    ok: true, run_date: payload.run_date, sync_key: payload.sync_key,
    sources_upserted: payload.sources.length, items_upserted: payload.items.length,
    blocked_items: 0, skipped_items: 0,
  };
}
