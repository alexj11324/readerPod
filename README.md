# ReaderPod stash recovery · 2026-12-18 UTC

This private backup contains three independent work-in-progress snapshots.
Each parent of the archive commit is a Git stash. The index, tracked changes,
and untracked files remain separate. See [stashes.json](stashes.json) for
the original and archived object IDs.

| Source | Archive parent | Archived stash |
| --- | --- | --- |
| main-0 | ^1 | `7c2ed7a23cd9905b9a0955963136dde5d501fe53` |
| docs-0 | ^2 | `8c37670249c5022887b306a2bd6f406baa4cbef8` |
| docs-1 | ^3 | `570c7d8da27b0420b1fc53b6cecd81659c810ede` |

## Recover one snapshot

Run these commands from a clone of the private ReaderPod repository. Choose
`n=1` for main-0, `n=2` for docs-0, or `n=3` for docs-1. Each restore uses
a new detached worktree at the stash's original base. Use an unused directory.

```sh
git fetch origin refs/heads/backup/20261218-0529-stashes
n=1
snapshot=$(git rev-parse "FETCH_HEAD^$n")
dest="../readerpod-recovered-$n"
git worktree add --detach "$dest" "$snapshot^1" &&
  git -C "$dest" stash apply --index "$snapshot"
```

For **main-0 only**, the original machine-specific symlink is stored as a
HOME-relative record in the manifest. Recreate the link after a successful
apply with the following command. The external skill directory is not bundled.

```sh
ln -s "$HOME/.vibedesign-skills/skills/kubai-design-tips" "$dest/.agents/skills/kubai-design-tips"
```

Inspect the recovered changes with `git -C "$dest" status --short`.
The backup does not modify your stash list.
