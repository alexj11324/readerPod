/**
 * Legacy Discover AI Pre-Warming Tombstone & Safe Queue Drain (ADR-0014 / Issue #14).
 *
 * Discover background generative AI pre-warming (translation, AI summary, TTS, STT)
 * is permanently removed. This module retains only the safe queue drain for any
 * legacy in-flight `kind: "discover_prewarm"` messages on the shared `IMPORT_QUEUE`
 * (without deleting the shared queue or historical R2 cache objects).
 */

export const DISCOVER_PREWARM_DISABLED_REASON = "discover_ai_prewarm_disabled_2026_12_09" as const;

export interface DiscoverPrewarmQueueMessage {
  kind: "discover_prewarm";
  url: string;
  idempotencyKey: string;
  enqueuedAt: string;
  force?: boolean;
}

export interface LegacyPrewarmDrainSummary {
  drained: number;
  urls: string[];
  reason: typeof DISCOVER_PREWARM_DISABLED_REASON;
}

function canonicalizeUrl(rawUrl: string): string {
  try {
    const u = new URL(rawUrl.trim());
    u.hash = "";
    return u.toString();
  } catch {
    return rawUrl.trim();
  }
}

/**
 * Safely drains legacy `kind: "discover_prewarm"` messages from `IMPORT_QUEUE` by acknowledging
 * them without invoking any extraction, translation, summary, TTS, or STT providers.
 */
export function drainLegacyPrewarmMessages(
  messages: ReadonlyArray<{ body: DiscoverPrewarmQueueMessage; ack: () => void }>
): LegacyPrewarmDrainSummary {
  const urls: string[] = [];
  for (const msg of messages) {
    if (msg.body?.url) {
      urls.push(canonicalizeUrl(msg.body.url));
    }
    msg.ack();
  }
  if (messages.length > 0) {
    console.info(
      JSON.stringify({
        event: "discover_prewarm_cancelled_legacy",
        drained: messages.length,
        reason: DISCOVER_PREWARM_DISABLED_REASON,
      })
    );
  }
  return {
    drained: messages.length,
    urls,
    reason: DISCOVER_PREWARM_DISABLED_REASON,
  };
}
