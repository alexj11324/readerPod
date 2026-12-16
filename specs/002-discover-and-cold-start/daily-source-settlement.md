# Source coverage on the existing completed collection receipt (#298)

Record settled per-source and per-publisher metadata on the same private daily
marker, bound to its UTC partition and durable existing catalog outbox's
fingerprint. No fetch is added. The receipt counts distinct canonical works
that this intake handed off, not unique PostgreSQL inserts, publication or
recommendations. Observe parsed and bounded samples, complete empty feed,
malformed feed, transport failure, conditional unchanged and not attempted
separately. Missing outbox, old receipt, 304/partial/failure or excluded binding
must not be reported as proven zero supply. One configured canonical publisher
domain aggregates its exact enrolled sources, with no guessed cross-domain
aliases. An article selected once after cross-source dedup counts once for
the actual producing source/publisher.

A review consumer needs the independently approved priority designation. It
treats verified zero and unavailable observation as different reasons for review,
never imposes a display quota, and keys each incident by canonical publisher
and UTC day. This patch adds evidence to the existing receipt, not the later
actor/action audit or alert delivery. Raw observed URLs and article bodies
are not included in this receipt extension. Normal duplicate scheduler
delivery reuses the completed collection marker, not a second origin poll.
