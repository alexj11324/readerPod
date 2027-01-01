# Stored article lifecycle

文章首次收录成功后，禁止再次检查文章状态或回源。只有管理员明确撤回或更新才能改变已收录版本。

The first readable, permitted article stored for a canonical identity and access scope wins. A failed fetch, a metadata placeholder or a blocked error page does not establish that edition. An owner may complete a failed private import with a lawful first capture. Preserve an existing authorized media edition.

## Server acceptance

- Normal imports, repeated extension captures, queue deliveries and feed refreshes must leave an accepted body, version, metadata and anchors intact. Do not schedule checks or consult the publisher about it. Authentication, ownership and stored-object integrity still apply. A new device may download the stored edition.
- Before acquiring a missing body, consult the library. Ordinary manual re-extraction must obtain the owner-scoped stored-edition decision before any source request, and reuse any accepted winner under the publication lock. A corrupt or unavailable accepted body is not an origin-fetch permission. Before publishing, serialize writers on the canonical article and reuse any committed edition that won the race. This holds for late HTTP successes, denials, errors, empty content, previews, different formats and trusted Edge results.
- Only an explicit administrative update or withdrawal, authorized by the product owner for that exact edition, may change the accepted edition. The reviewed correction command is the existing technical entry point for approved public web corrections; its dry run does not constitute approval, and `--apply` requires the owner’s explicit authorization and the repository’s named Change ID. It does not itself persist an approval receipt. The existing [reviewed correction command](../../../backend/apps/library/management/commands/publish_article_correction.py) requires a matching public article and expected version and protects reading anchors. A version number, a changed URL response or a missing discovery entry conveys no such decision.
- Personal permanent deletion remains explicit. Remove an unreferenced private edition after commit. Keep enough server-generated, owner-scoped deletion metadata to retry an interrupted cleanup without affecting new saves at the same URL. A database rollback preserves all objects. Client input cannot identify storage keys to purge.

## Verification

Use the Django import, extension, content and sync routes with local PostgreSQL and isolated object storage. Prove absence of origin requests on an existing edition, preserve the winner of interleaved initial submissions, and retain the administrative correction suite as a positive control. Interrupt deletion of a body, transcript or translation. Replay single, bulk and sync deletion and confirm only the original owner's retired content is removed.
