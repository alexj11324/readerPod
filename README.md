# ReaderPod worktree recovery

This private backup from 2026-12-18 preserves 10 unfinished worktrees and 230 changed paths. Each link opens a complete snapshot, including the untracked files in the inventory. One absolute symlink is recorded separately as described below. Keep this branch for recovery only. Do not merge it into a release or development branch.

| Worktree | Changed paths | Original HEAD | Snapshot |
| --- | ---: | --- | --- |
| [main-00-main](https://github.com/alexj11324/readerPod/tree/4cc6df751ae6de4124d2ffa559a9803ed1c2e348) | 57 | `6c0bd53ac3e2` | `4cc6df751ae6` |
| [main-12-fix-reinstall-keychain-logout](https://github.com/alexj11324/readerPod/tree/25edb304fc0639b5e82c6b92db49a167dd480235) | 98 | `68cf1110a8d4` | `25edb304fc06` |
| [main-17-release-build-5](https://github.com/alexj11324/readerPod/tree/cae283884505593bc535d047472993ac7821df64) | 2 | `e2e0049e6f49` | `cae283884505` |
| [main-18-chore-ios-focused-feedback-1214](https://github.com/alexj11324/readerPod/tree/eecc95be56384361d4f084a165d6b803b801e12b) | 4 | `4427e332ed31` | `eecc95be5638` |
| [main-19-feat-discover-recently-read-1214](https://github.com/alexj11324/readerPod/tree/0e626047476fecf6d3098dd849ea799d74d3095b) | 22 | `4427e332ed31` | `0e626047476f` |
| [main-25-fix-31-semantic-guards](https://github.com/alexj11324/readerPod/tree/82696b0e4adbd1729d1d944e813b6bf7c27e5996) | 1 | `182c08ed3cd7` | `82696b0e4adb` |
| [docs-04-397-internal-native-checkpoint](https://github.com/alexj11324/readerPod/tree/4e1af82cb9a6634b142a80e8c836e25b8053faa2) | 3 | `d7ff2480e02c` | `4e1af82cb9a6` |
| [docs-10-source](https://github.com/alexj11324/readerPod/tree/e29665f7454652abd7ca49ebdf942e894632ad21) | 3 | `6270abf5ef78` | `e29665f74546` |
| [docs-11-source](https://github.com/alexj11324/readerPod/tree/9fa9f4ccc7dd6d552b78b851fc32b2575b2773a8) | 37 | `c964ee351c1a` | `9fa9f4ccc7dd` |
| [qa-03-qa-343-lifecycle-rehearsal](https://github.com/alexj11324/readerPod/tree/134c793957f1be5bd39c4866a3380c1265c9881c) | 3 | `311ee1bbf723` | `134c793957f1` |

[manifest.json](manifest.json) records the full commit IDs, the two status columns from Git, file modes and blob IDs. The archive excludes build caches, simulator data, dependencies and ignored files.

## Recover a snapshot

From a clone of the private ReaderPod repository, fetch this branch and select a worktree key from the table. Use an unused destination. For example, to recover the Recently Read files with their original uncommitted state, run the following commands.

```sh
git fetch origin refs/heads/backup/20261218-0529-worktrees
archive=$(git rev-parse FETCH_HEAD)
key=main-19-feat-discover-recently-read-1214
snapshot=$(git show "$archive:manifest.json" | jq -er --arg key "$key" '.[$key].snapshot')
git worktree add --detach ../readerpod-recovered "$snapshot"
git -C ../readerpod-recovered reset --mixed "$snapshot^1"
```

The mixed reset is only for the newly created recovery checkout. It leaves the snapshot files on disk and restores the original HEAD. To inspect the snapshot as a commit, omit the reset.

For main-00-main, the original absolute symlink at `.agents/skills/kubai-design-tips` is stored only as a target relative to HOME in the manifest. Recreate it locally with `ln -s "$HOME/.vibedesign-skills/skills/kubai-design-tips" .agents/skills/kubai-design-tips` from the restored checkout. The external skill directory itself is outside this backup.

## Restore the pending merge

For main-12-fix-reinstall-keychain-logout, follow the recovery commands above with that key, including the mixed reset. The file on disk still contains the original conflict. The first parent is the original HEAD and the second parent is MERGE_HEAD. To restore the index and merge metadata in the new recovery checkout, continue from the same shell.

```sh
git show "$archive:merge/index-info.txt" | git -C ../readerpod-recovered update-index --index-info
admin=$(git -C ../readerpod-recovered rev-parse --absolute-git-dir)
for name in MERGE_HEAD MERGE_MODE MERGE_MSG ORIG_HEAD AUTO_MERGE
do
  git show "$archive:merge/$name" > "$admin/$name"
done
git -C ../readerpod-recovered status --short
```

Expect 97 staged files and one unresolved LiveServicesManager.swift. The [three index stages](merge/stages) preserve the merge base, ours and theirs. These instructions leave the conflict unresolved.
