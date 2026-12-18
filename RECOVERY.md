# ReaderPod recovery files

This folder contains source material outside the normal working trees. Entries under `workspace` retain their names relative to the home directory. Entries under `temp` retain their names relative to the system temporary directory. The four temporary patches contain only the Git diff and omit mail headers.

## Neutral snapshot

The source inventory is `workspace/readerpod-qa-recovery.7gVkk0/neutral-index.tsv`. Its 1,107 paths describe the entire snapshot, including the original checksum manifest. The original source identifies its tree as `e00c6c5b4f6cbccfc3c2e22bb165958b7bbf92c7`. The reconstruction baseline is ReaderPod commit `83b255509d2a9f658e84a10714b9f5faacea9614`.

Restore into an empty directory with the private ReaderPod history available. Use exactly the paths in the inventory. All paths were regular files with no executable bit.

- For `base`, read the matching file from the baseline commit.
- For `history`, read the named object with `git cat-file blob <blob>`.
- For `copy`, copy the corresponding file from `neutral-e00-source` next to the inventory.
- For `patch`, start with the baseline copy of `AGENTS.md` and apply `neutral-e00-source/AGENTS.md.patch` from the restoration root with `git apply --unidiff-zero`.

Check each restored file against the inventory with `git hash-object --no-filters`. The restored `custody/manifest.json` also provides SHA-256 checksums for the other 1,106 files.

## Other material

The five three-way drafts preserve their original state, including unresolved conflict markers. They are separate from the neutral snapshot.

- Draft 0 corresponds to `infra/workers/__tests__/author-registry-pipeline.test.mjs`.
- Draft 1 corresponds to `infra/workers/__tests__/daily-reading.test.mjs`.
- Draft 5 corresponds to `infra/workers/discover.ts`.
- Draft 8 corresponds to `infra/workers/index.ts`.
- Draft 9 corresponds to `infra/workers/reading-catalog.ts`.

The audio routing archive is represented by its source, tests, documentation and configuration. Generated dry-run output and evidence records are omitted. The QA folders contain only standalone Xcode project files. The remaining patches and code samples are independent recovery material.
