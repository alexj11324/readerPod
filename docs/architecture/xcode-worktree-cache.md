# ReaderPod Xcode worktree build cache

Every checkout, including the primary checkout, keeps Xcode DerivedData at
`<worktree>/DerivedData`. Do not share DerivedData, products, intermediates,
index data, SwiftPM checkouts, or result bundles between worktrees. Only share
Xcode's local content-addressed compilation cache, at
`~/Library/Caches/app.readerpod.xcode/CompilationCache.noindex` on the same
Mac/user account. Both `scripts/readerpod-xcodebuild.sh` and
`ios/Config/WorktreeCache.xcconfig` (when `READERPOD_LOCAL_CACHE = YES`) cap
that shared CAS at **`15G`** via `COMPILATION_CACHE_LIMIT_SIZE` by default so
it cannot grow unboundedly across worktrees. Override per CLI invocation with
`READERPOD_CAS_LIMIT_SIZE=<N>[M|G]` (for example `READERPOD_CAS_LIMIT_SIZE=8G`
or `512M`); invalid values fail closed (`exit 2`), and direct
`COMPILATION_CACHE_*` CLI overrides remain refused. Do not clean that shared
cache as part of worktree cleanup.

From the worktree root, regenerate the Xcode project with the same XcodeGen step used by CI when the checked-in project is stale; then build:

```sh
(cd ios && xcodegen generate)
scripts/readerpod-xcodebuild.sh -scheme ReaderPodApp -configuration Debug \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

Use the equivalent path to the script from a subdirectory. The wrapper
always passes the exact DerivedData, SwiftPM checkout, and SwiftPM package-cache locations. Unknown build-setting arguments are refused; the existing signing selectors do not redirect output. For direct Xcode GUI builds, run
`scripts/readerpod-xcodebuild.sh --configure-xcode` once in each checkout before
opening `ios/ReaderPod.xcodeproj`. Xcode can ignore shared DerivedData preferences
when resolving local locations, so the command applies only the two relative
location keys to this checkout's ignored user-workspace settings and enables its optional local cache config. The CLI wrapper enables the shared CAS itself; direct Xcode builds from an unconfigured checkout and hosted CI do not opt in. Xcode may
append a workspace-name folder beneath that DerivedData directory. No other
worktree or global Xcode preferences are changed.
Do not build from a symlink spelling of the checkout.

Managed local build/test commands require 30 GiB free on the worktree and cache
volumes. The managed local helper queues conflicting work against the same
verified destination or worktree output; each device test is serial and
specifies one destination that resolves to an actual available iOS device.
Generic compile-only work has no device lease. Known separate destinations
with verified separate writable outputs can coexist. ReleasePerformance is
host-exclusive among managed runs and waits for active outside Xcode work.
Only direct version/SDK listing is exempt; Xcode settings queries may
resolve packages. Output stays inside this worktree's DerivedData, including
existing TestResults pins. Local
signed archive/export commands retain their existing authorized release path,
not this managed test wrapper. Put no private or persistent files in the
wrapper's marked disposable scratch. The wrapper supplies it as TMPDIR for
one build. It reclaims only that invocation's private scratch after a normal
successful exit, a drained child process group, matching filesystem identity
and completion markers, and an unambiguous bounded no-open-files observation.
An attested tree may contain rebuildable output; linked entries, nested mounts,
special files, retained result/archive/trace evidence and changed or unknown
paths stop reclamation. No build automatically sweeps other runs. An existing
authorized scheduler can invoke `scripts/readerpod-xcodebuild.sh --reap-completed`
**hourly, per owned worktree**, as a fallback for deferred immediate cleanup.
The command does not install a schedule or start Xcode. It uses the same
worktree lease and bounded open-file/identity checks and only reaps private
scratch whose successful run and drained process group were attested at least
one hour ago. A cancellation stops further deletion; previously reclaimed bytes
are not restored. Unattested old scratch, failed builds, and ambiguous
observations are retained. It never purges existing DerivedData products,
result bundles, signed archives, unmanaged files, or CAS. A low
disk refusal never starts a build or cleanup. A second refusal under the
lease may leave only canonical cache/lock bookkeeping created after the
initial successful preflight. A nonempty inherited XCODE_XCCONFIG_FILE is
refused, not changed. GUI
workspace settings select the same DerivedData and CAS locations, but GUI
and raw Xcode invocations do not acquire the managed leases. The CLI waits
before launch when a busy destination or writable output is unverified. It
uses bounded current process probes, and resolves a device name only from an unambiguous current device inventory
for the declared platform; it does not guess, boot, create, or clone a
device. During an owned run it stops only that owned Xcode process on a real
or unverified new conflict or loss of disk headroom, and keeps any result
and scratch evidence. Different worktrees, platform strings, or one
unrelated opened file are not by themselves evidence of safe concurrency.
No new destinations are needed: use the existing already-booted authorized
simulator for the local UI gate. Keep physical Instruments comparisons
exclusive and independently verify real host/device conditions. See
[Apple's Parallel Destination Testing guidance](https://developer.apple.com/videos/play/wwdc2020/10221/).
Recheck the measured cross-worktree hit rate after a lifecycle/toolchain change;
prior cache measurements do not apply to the new wrapper automatically.

Keep source, unpushed changes, and only-copy candidates in dedicated Git
worktrees, never in purgeable build scratch. Push each publishable commit to
its authorized GitHub work branch under ordinary repository gate rules.
Keep private fixtures, credentials and protected proof in approved durable
private custody, never in public branches. Do not push directly to main.

### Host-level private xcconfig hydration (`~/.config/readerpod/`)

Keep every Git worktree stateless and disposable by storing machine-local
private signing and Dev/Release overrides outside any checkout, in
`${XDG_CONFIG_HOME:-$HOME/.config}/readerpod/` (`chmod 700` directory,
`chmod 600` files; keep other projects cleanly isolated in
`~/.config/<project>/`):

- `${XDG_CONFIG_HOME:-$HOME/.config}/readerpod/Local.Development.xcconfig`
- `${XDG_CONFIG_HOME:-$HOME/.config}/readerpod/Local.Release.xcconfig`

Before invoking `xcodebuild` (and during `--configure-xcode`),
`scripts/readerpod-xcodebuild.sh` checks that directory for each file:

- If `<worktree>/ios/Config/<name>` does not yet exist and the host file exists
  as an owned regular non-symlink file, the wrapper verifies that
  `ios/Config/<name>` is both gitignored (`git check-ignore -q`) and untracked
  in this worktree, then installs a `0600` copy into
  `<worktree>/ios/Config/<name>`.
- Existing regular worktree-local files are preserved and never overwritten.
- Symlinked or non-regular paths (host root, host directory, host file,
  `ios/Config`, or worktree target), relative `XDG_CONFIG_HOME` values, and
  non-gitignored or tracked target paths fail closed (`exit 2`) without
  copying.
- Maintenance mode (`--reap-completed`) never hydrates config files.

The project uses Xcode 27's native Swift and Clang source/build prefix mapping,
including a stable virtual prefix for the absolute checkout root. The native
SwiftBuild settings normalize generated paths as well as source paths. Do not add
absolute flags or replace them with `-debug-prefix-map` alone, which does not
normalize the compiler's cache keys. For coverage and cases that intentionally
look up local files through `#filePath`, opt out of mapping with
`READERPOD_PREFIX_MAPPING=NO`; keep CAS enabled. The wrapper does this
automatically for explicit `-enableCodeCoverage YES`. Existing separate
`swift test` invocations do not inherit the Xcode configuration.

A near-100% hit rate is an acceptance target for the same cacheable compile jobs
with unchanged inputs and matching Xcode, SDK, configuration, architecture,
destination and dependency versions. It is not a guarantee for different inputs
or for linking, signing, scripts, resource packing, or other non-compilation
tasks. For a cross-worktree comparison, build A and then B serially with separate
previously unused DerivedData and the same populated CAS, identical inputs, and
compare the emitted hit/miss diagnostics. Do not count an incremental no-op as a
cache hit.

### Registered maintenance entry point

`scripts/readerpod-reap-registered.sh ABSOLUTE_REGISTERED_WORKTREE EXPECTED_HEAD`
is only for an existing maintenance owner that already has permission to reclaim
that one checkout. Use the registered physical path and the full reviewed Git
commit ID. The entry point refuses mismatched checkout/HEAD, symlinked or
modified launch files, and invalid arguments; it never discovers other worktrees.
It executes only the verified committed wrapper and lifecycle blobs, with Git
replacement refs disabled, then hands off to the normal `--reap-completed`
guard. A stale registration returns a refusal; it does not select a newer commit.

The normal guard still owns placement and retention: only completed, quiet
managed scratch within the registered worktree is eligible. Do not reclaim
source changes, signed archives, test results, traces, retained evidence, shared
compiler cache or another worktree. A live, unresolved or interrupted run is
not a successful reclaim. Registration neither installs nor enables a job.

Reproduce the boundary without a Mac or real build output:

```sh
bash scripts/test-readerpod-registered-reaper.sh
```

This disposable Linux test covers one registered invocation, refusal cases and
the two-script replacement regression. It does not prove Mac scheduling, active
process detection, or real disk recovery. Platform activation requires separate
authorization and an observed run on the already approved host.

References: [Apple Xcode build settings](https://developer.apple.com/documentation/xcode/build-settings-reference),
[Apple Xcode project locations](https://help.apple.com/xcode/mac/current/en.lproj/deva52afe8a4.html),
[Swift Build's native mapping settings](https://github.com/swiftlang/swift-build/pull/1148).

