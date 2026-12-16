# ReaderPod Xcode worktree build cache

Every checkout, including the primary checkout, keeps Xcode DerivedData at
`<worktree>/DerivedData`. Do not share DerivedData, products, intermediates,
index data, SwiftPM checkouts, or result bundles between worktrees. Only share
Xcode's local content-addressed compilation cache, at
`~/Library/Caches/app.readerpod.xcode/CompilationCache.noindex` on the same
Mac/user account. Do not clean that shared cache as part of worktree cleanup.

From the worktree root, regenerate the Xcode project with the same XcodeGen step used by CI when the checked-in project is stale; then build:

```sh
(cd ios && xcodegen generate)
scripts/readerpod-xcodebuild.sh -scheme ReaderPodApp -configuration Debug \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

Use the equivalent path to the script from a subdirectory. The wrapper
always passes the exact DerivedData location. For direct Xcode GUI builds, run
`scripts/readerpod-xcodebuild.sh --configure-xcode` once in each checkout before
opening `ios/ReaderPod.xcodeproj`. Xcode can ignore shared DerivedData preferences
when resolving local locations, so the command applies only the two relative
location keys to this checkout's ignored user-workspace settings and enables its optional local cache config. The CLI wrapper enables the shared CAS itself; direct Xcode builds from an unconfigured checkout and hosted CI do not opt in. Xcode may
append a workspace-name folder beneath that DerivedData directory. No other
worktree or global Xcode preferences are changed.
Do not build from a symlink spelling of the checkout.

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

References: [Apple Xcode build settings](https://developer.apple.com/documentation/xcode/build-settings-reference),
[Apple Xcode project locations](https://help.apple.com/xcode/mac/current/en.lproj/deva52afe8a4.html),
[Swift Build's native mapping settings](https://github.com/swiftlang/swift-build/pull/1148).
