# Protected current-capability cut (GH-296, GH-314, GH-289)

This is the current-capability backend cut, not the later signed-only or
publisher-quota cut. Keep one direct 100% application activation in the
existing protected production environment. Neither workflow changes Cron
Triggers, routes, permissions, secrets, provider behavior or PostgreSQL schema.
The separately approved schedule reconciliation remains outside this change.

## Acceptance

- The incumbent Worker must match the exact successful protected Worker-only
  activation and its typed final tuple. Independently verify the untouched
  deployed Django producer manifest, scheduler-owned completed rollout, and
  running image. A failed prior run, a shared repository name, a source-only
  check, or an old signer ticket cannot establish the current pair.
- The reviewed application pins are the #314 and #289 main runtime trees and
  unchanged migration leaves. The only structural Worker config difference
  allowed is removing the legacy 05:00 cron declaration. Preserve both actual
  provider schedules when uploading and activating the application version.
  A changed binding, runtime target or schedule state holds.
- Keep the existing protected owner/environment, exact canonical CI/artifact,
  fresh signed Worker/Django confirmation, and same-scope rollback checks.
  Before any forward or restorative Worker activation, confirm the original
  completed Django rollout, its operation descriptor, exact application
  revision, OCI transition, and current Worker. Confirm the owned operation
  again immediately before reversing Django, and reject a changed revision in
  the reversal's own fresh preflight even if the OCI is unchanged. Unknown or
  competing ownership is a hold, not authority to restore.
  Do not use this procedure to roll back a later signed-only or quota release
  to an incompatible incumbent.
- After authorized deployment, verify the exact Worker/Django pair and ordinary
  current-capability smoke. Before separately reconciling schedules, verify
  the actual handler ignores obsolete invocations and the retained quarter-hour
  trigger still supplies the normal jobs. Check the provider schedules again
  without a second application cut or forcing a paid replay.
