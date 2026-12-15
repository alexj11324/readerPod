# Discover metadata and extraction policy separation

This change implements the source-eligibility boundary in [the Discover specification](spec.md), under the existing [implementation plan](plan.md) and [verification plan](verification-plan.md).

- Discover may consider metadata from a currently authorized source even if the extraction policy defines a publisher-specific handoff. The private Worker-to-Django selector `purpose=metadata` applies only to metadata review. Incoming requests without it retain the old reading policy.
- WIRED is explicitly excluded from Discover. Admin denials, inactive or withdrawn source rows, independently preserved legacy adapter pauses, URL provenance, and content eligibility all continue to apply. This change does not reactivate historical rows or reinterpret a directory grant as extraction rights.
- A metadata decision does not let the public reader show a body. The legacy body rules, extraction handoff, paid recovery, and final publication verification are unchanged. Per-article authority for a genuinely public or licensed body is a separate change.
- Verify the old and new selectors on the same enrolled synthetic source, including revoked rights and WIRED; verify that only metadata is persisted and no body-acquisition or provider job is sent. Review all 17 former extraction-list entries with canonical and subdomain controls.
- Roll back via the established protected paired workflow, not a database reversal. Old Worker requests omit the new selector and retain the old Django reading policy.
