# Source coverage on the existing completed collection receipt (#298)

Record settled per-source and per-publisher metadata on the same private daily
marker, bound to its UTC partition and durable existing catalog outbox's
fingerprint. No fetch is added. The receipt counts distinct canonical works
that this intake handed off, not unique PostgreSQL inserts, publication or
recommendations. Observe parsed, partial and bounded samples, complete empty feed,
malformed feed, transport failure, conditional unchanged and not attempted
separately. A bounded publication index records parsed, partially parsed, malformed and unavailable
attempts separately, even when it returned no matching links. It is never a
complete source observation. Missing outbox, old receipt, 304/partial/failure or excluded binding
must not be reported as proven zero supply. One configured canonical publisher
domain aggregates its exact enrolled sources, with no guessed cross-domain
aliases. An article selected once after cross-source dedup counts once for
the actual producing source/publisher.

The existing Edge outbox attaches the private aggregate evidence and exact
fingerprint to the same authenticated run update. PostgreSQL stores it in the
current daily ledger only after all item chunks are acknowledged and the
final run-only response confirms that exact outbox. An explicit complete empty
intake writes an empty outbox and a known-empty receipt without substituting
the prior snapshot, deleting history, or starting publication. An interrupted,
unobserved or unknown run does not use this empty path. A separately verified owner action can record one
decision per exact publisher and UTC day against that evidence under the
existing row lock. Exact replay returns the prior decision; a conflicting
actor or reason cannot replace it, even if later intake evidence becomes
indeterminate. An absence of an exact enrollment is distinct from monitored
but unavailable, conditional unchanged, and confirmed zero. This action
does not mutate a source, alter paywall policy, or contact any publisher.

Production review needs independently approved priority identity mapping and
an authorized owner ingress. Neither is enabled by this patch. No designation
is inferred from recommendation ranking or inferred aliases. No recommendation
quota or automatic source action is added; no raw observed URL, article body,
or free-form owner note is included. Normal duplicate scheduler/queue delivery
does not record a second intake receipt or poll the origin again.
