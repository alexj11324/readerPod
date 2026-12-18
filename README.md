# ReaderPod recovery archive

Captured on 2026-12-18 for the 05:29 UTC backup. This branch preserves committed history for recovery only. Do not merge it into a development or release branch.

[refs.json](refs.json) maps 63 local reference labels to 60 full Git commit IDs across four repositories. The first path component identifies the source repository. The remaining path names the branch, a detached checkout, a held reference, or a pending merge target. The archive commit has 40 independent parents. Every mapped commit is reachable through those parents, including the other 20 commits already contained in their histories.

| Source | References |
| --- | ---: |
| main | 37 |
| docs | 12 |
| qa | 9 |
| membership | 5 |

## Recover one commit

From a clone of the private ReaderPod repository, fetch this branch and select the desired entry from the map. This example creates a new local branch without changing the current checkout.

```sh
git fetch origin refs/heads/backup/20261218-0529-refs
archive=$(git rev-parse FETCH_HEAD)
sha=$(git show "$archive:refs.json" | jq -er '."main/main"')
git merge-base --is-ancestor "$sha" "$archive" && git branch recovered-readerpod "$sha"
```

The pending merge entry preserves the target commit. The index, conflict resolutions, uncommitted files and stashes are outside this archive.
