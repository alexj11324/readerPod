// Synthetic-only review adapter. No bucket, remote calls or production credentials.
import { DatabaseSync } from "node:sqlite";
import { randomUUID } from "node:crypto";
import { reviewInventoryBatch } from "../../reading-inventory.ts";

export function journal(path = ":memory:") {
  const db = new DatabaseSync(path);
  db.exec(
    "CREATE TABLE IF NOT EXISTS head (id INTEGER PRIMARY KEY, version INTEGER, progress TEXT);" +
    "INSERT OR IGNORE INTO head VALUES (1,0,'null');" +
    "CREATE TABLE IF NOT EXISTS receipts (delivery TEXT PRIMARY KEY, payload TEXT);" +
    "CREATE TABLE IF NOT EXISTS outcomes (digest TEXT PRIMARY KEY, status TEXT, expiry INTEGER)"
  );
  return {
    close: () => db.close(),
    snapshot: () => ({
      ...db.prepare("SELECT version,progress FROM head WHERE id=1").get(),
      receipts: db.prepare("SELECT * FROM receipts ORDER BY delivery").all(),
      outcomes: db.prepare("SELECT * FROM outcomes ORDER BY digest").all(),
    }),
    async lookup(digests) {
      const statement = db.prepare("SELECT digest,status,expiry AS until FROM outcomes WHERE digest=?");
      return new Map(digests.flatMap(digest => {
        const row = statement.get(digest);
        return row ? [[digest, row]] : [];
      }));
    },
    async begin(delivery) {
      const row = db.prepare("SELECT payload FROM receipts WHERE delivery=?").get(delivery);
      if (row) return { receipt: JSON.parse(row.payload) };
      const head = db.prepare("SELECT * FROM head WHERE id=1").get();
      return { generation: head.version, progress: JSON.parse(head.progress) };
    },
    async commit({ delivery, expectedGeneration, progress, rows, receipt }) {
      db.exec("BEGIN IMMEDIATE");
      try {
        const changed = db.prepare("UPDATE head SET version=version+1,progress=? WHERE id=1 AND version=?")
          .run(JSON.stringify(progress), expectedGeneration);
        if (!changed.changes) {
          db.exec("ROLLBACK");
          return "conflict";
        }
        const save = db.prepare("INSERT OR REPLACE INTO outcomes VALUES (?,?,?)");
        for (const row of rows) save.run(row.digest, row.status, row.until ?? null);
        if (this.failBeforeCommit) throw new Error("interrupted");
        db.prepare("INSERT INTO receipts VALUES (?,?)").run(delivery, JSON.stringify(receipt));
        db.exec("COMMIT");
      } catch (error) {
        db.exec("ROLLBACK");
        throw error;
      }
      if (this.loseAck) throw new Error("lost_ack");
      return "committed";
    },
  };
}

export function makeProof(row, assessment, at) {
  return {
    assessment: { ...assessment, id: row.id, catalog_source_id: row.source_id },
    proof: {
      uploadedAt: at,
      outcome: "saved",
      article: {
        canonical_url: row.canonical_url, access_state: "public_full",
        quality_signals: { word_count: 325 }, markdown_body: "Synthetic public text",
        blocks: [1,2,3].map(n => ({ plain_text: "Paragraph " + n + " article ".repeat(12) })),
      },
    },
  };
}

export function harness(rows, at, store = journal()) {
  const approvals = new Map(rows.map(row => [
    row.id, { current: row, authorizedUntil: at + 100000, rssOnly: new Set() },
  ]));
  const proofs = new Map(rows.map(row => [row.id, makeProof(row, row, at)]));
  const pages = [];
  const ports = {
    ...store,
    async read(window, limit) {
      pages.push({ ...window, limit });
      const matches = rows.filter(r => r.id > window.cursor &&
        Date.parse(r.discovered_at) <= window.through &&
        (window.after == null || Date.parse(r.discovered_at) > window.after))
        .sort((a, b) => a.id.localeCompare(b.id));
      const items = matches.slice(0, limit);
      return {
        items, scanned: items.length,
        next_cursor: matches.length > limit ? items.at(-1).id : "",
      };
    },
    async verify(ids) {
      return new Map(ids.filter(id => approvals.has(id)).map(id => [id, approvals.get(id)]));
    },
    async evidence(row) { return proofs.get(row.id) ?? {}; },
  };
  return {
    ports, approvals, proofs, pages,
    run: (budget, delivery = randomUUID(), now = at) =>
      reviewInventoryBatch({}, ports, delivery, budget, () => now),
  };
}
