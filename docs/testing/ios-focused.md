# Focused iOS developer feedback

Use an isolated worktree. Run the smallest test that can disprove your change. **No default full run, no automatic simulator selection.** This is a local development shortcut, not a substitute for any required acceptance check.

```bash
# Core logic only: no XcodeGen, app build, simulator or sanitizer in this loop.
python3 scripts/ios-focused.py --core FeedAndBodyReliabilityTests
# A single function works, too:
python3 scripts/ios-focused.py --core FeedAndBodyReliabilityTests/truncatedFeedEntriesNeverClassifyFull

# Compile only. The simulator stays off. FastCore contains the app tests, not the Swift package.
python3 scripts/ios-focused.py --app FeedReaderReliabilityTests

# Only with separate permission for the exact, task-owned powered-off simulator:
python3 scripts/ios-focused.py --app FeedReaderReliabilityTests \
  --ui ReaderPodLayoutStabilityUITests/testQueueTopBarAndFloatingSegmentLayoutStability \
  --owned-simulator "$QA_UDID"
```

- Combine selectors in **one invocation** when a device is authorized. A Core selection runs first. With a UI selector, use the existing RuntimeAPI plan for both app and UI checks. Build once for the generic iOS Simulator before booting, then run only the selected tests serially with `test-without-building`. Without a UI selector, app checks use FastCore. Do not prebuild a second plan unnecessarily.
- One compiler job by default (`--jobs 2` maximum), one local runner across worktrees, no worker clones. This limits concurrency, not CPU percentage. If the Mac is under pressure, stop; never retry by booting a second device. A cold SwiftPM build still compiles dependencies. The focused package run and generic build each time out after 10 minutes. Reuse the isolated `.build/ios-feedback` cache; no routine clean. XcodeGen runs in `ios/` for app checks; review generated project/lockfile changes separately, not as feature code.
- No simulator is created, chosen by name, or borrowed from another session. A busy device, failed generic build, unconfirmed boot, empty selection, or failed result stops the run. A successful boot acknowledgement records an owned lease. Interrupts during boot are deferred to a safe cleanup point; boot command and boot status timeouts are 45 and 120 seconds, respectively. The runner shuts down only that device; no erase/delete. If boot acknowledgement or cleanup is missing, inspect the reported UDID and `simulator-lease.json` in the results folder. Confirm the task still owns the device before any manual cleanup. Never auto-stop someone else’s device. Test results go in a unique `results-*/` under the cache. A compile-only result is **not** a test pass.
- For a real article smoke, provide a separately prepared loopback fixture with `--api-port PORT`. The local app build otherwise points to loopback port 1 and supplies no sign-in, payment or analytics keys. No service is started or provisioned. Never use this shortcut to claim production or signed-device acceptance.
- For code review and release, keep [all required gates](../../AGENTS.md) and the [Apple diagnostics matrix](../governance/apple-diagnostics-matrix.md): full Core TSan (`APPLE-DIAG-007`), RuntimeAPI diagnostics, full applicable iPhone/iPad and hardware coverage, accessibility, screenshots, crash and release evidence. No plan, protected workflow or sanitizer requirement is changed.

Runner-only fixture proof (Python standard library, no Apple tools): `python3 -B scripts/__tests__/test_ios_focused.py`.

Apple references: [test plans and feedback](https://developer.apple.com/documentation/xcode/organizing-tests-to-improve-feedback), [selected tests](https://developer.apple.com/documentation/xcode/running-tests-and-interpreting-results), [build once, test separately](https://developer.apple.com/documentation/xcode/configuring-your-xcode-cloud-workflow-s-actions), [diagnostics and sanitizer costs](https://developer.apple.com/documentation/xcode/diagnosing-memory-thread-and-crash-issues-early). Job limits and explicit device ownership are ReaderPod safeguards, not Apple requirements.
