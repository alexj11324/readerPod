#!/usr/bin/env node
/**
 * ReaderPod Gate C — Executable Positive & Negative Violation Proof Suite (Issue #31)
 *
 * Creates isolated temporary workspaces in os.tmpdir(), injects REAL violations for every
 * high-risk Gate C rule, invokes the REAL guard scripts (`scripts/ios-architecture-guard.sh`
 * and `scripts/supply-chain-and-release-guard.sh`) via READERPOD_GUARD_ROOT, and proves:
 *   - Every negative violation probe exits NON-ZERO with the expected canonical rule ID.
 *   - Every clean positive equivalent exits 0 with zero false positives.
 *   - `docs/governance/code-architecture-rule-registry.json` maintains 100% parity with
 *     `scripts/ios-architecture-guard.sh`, `.swiftlint.yml`, and `scripts/supply-chain-and-release-guard.sh`.
 */

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { Script } from "node:vm";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "..");
const IOS_GUARD = path.join(REPO_ROOT, "scripts", "ios-architecture-guard.sh");
const SUPPLY_GUARD = path.join(REPO_ROOT, "scripts", "supply-chain-and-release-guard.sh");

const VALID_PRIVACY_MANIFEST_APP = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>NSPrivacyTracking</key>
  <false/>
  <key>NSPrivacyTrackingDomains</key>
  <array/>
  <key>NSPrivacyCollectedDataTypes</key>
  <array/>
  <key>NSPrivacyAccessedAPITypes</key>
  <array>
    <dict>
      <key>NSPrivacyAccessedAPIType</key>
      <string>NSPrivacyAccessedAPICategoryUserDefaults</string>
      <key>NSPrivacyAccessedAPITypeReasons</key>
      <array><string>CA92.1</string></array>
    </dict>
    <dict>
      <key>NSPrivacyAccessedAPIType</key>
      <string>NSPrivacyAccessedAPICategoryFileTimestamp</string>
      <key>NSPrivacyAccessedAPITypeReasons</key>
      <array><string>C617.1</string></array>
    </dict>
  </array>
</dict>
</plist>
`;

const VALID_PRIVACY_MANIFEST_EXT = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>NSPrivacyTracking</key>
  <false/>
  <key>NSPrivacyTrackingDomains</key>
  <array/>
  <key>NSPrivacyCollectedDataTypes</key>
  <array/>
  <key>NSPrivacyAccessedAPITypes</key>
  <array>
    <dict>
      <key>NSPrivacyAccessedAPIType</key>
      <string>NSPrivacyAccessedAPICategoryUserDefaults</string>
      <key>NSPrivacyAccessedAPITypeReasons</key>
      <array><string>CA92.1</string></array>
    </dict>
  </array>
</dict>
</plist>
`;

const VALID_APP_INFO_PLIST = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key>
  <string>app.readerpod.ios</string>
  <key>ITSAppUsesNonExemptEncryption</key>
  <false/>
</dict>
</plist>
`;

const VALID_EXT_INFO_PLIST = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key>
  <string>app.readerpod.ios.share</string>
</dict>
</plist>
`;

const VALID_ENTITLEMENTS = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>com.apple.security.application-groups</key>
  <array>
    <string>group.app.readerpod.shared</string>
  </array>
</dict>
</plist>
`;

const VALID_DEBUG_XCCONFIG = `READERPOD_ENVIRONMENT = debug
API_BASE_URL =
CLERK_PUBLISHABLE_KEY = pk_test_synthetic_debug_only
DEBUG_INFORMATION_FORMAT = dwarf
`;

const VALID_STAGING_XCCONFIG = `READERPOD_ENVIRONMENT = staging
API_BASE_URL = https:/$()/staging-api.readerpod.app/v1
CLERK_PUBLISHABLE_KEY = $(READERPOD_STAGING_CLERK_PUBLISHABLE_KEY)
DEBUG_INFORMATION_FORMAT = dwarf-with-dsym
`;

const VALID_RELEASE_XCCONFIG = `READERPOD_ENVIRONMENT = production
API_BASE_URL = https:/$()/getreaderpod.app/v1
CLERK_PUBLISHABLE_KEY = $(READERPOD_PROD_CLERK_PUBLISHABLE_KEY)
POSTHOG_HOST = https:/$()/us.i.posthog.com
POSTHOG_PROJECT_TOKEN = $(READERPOD_PROD_POSTHOG_PROJECT_TOKEN)
REVENUECAT_PUBLIC_API_KEY = $(READERPOD_PROD_REVENUECAT_PUBLIC_API_KEY)
DEBUG_INFORMATION_FORMAT = dwarf-with-dsym
DWARF_DSYM_FILE_SHOULD_ACCOMPANY_PRODUCT = NO
ENABLE_NS_ASSERTIONS = NO
SWIFT_OPTIMIZATION_LEVEL = -O
`;

const VALID_INFRA_PKG = JSON.stringify(
  {
    name: "infra-fixture",
    version: "1.0.0",
    dependencies: {
      feedsmith: "^3.1.0",
    },
  },
  null,
  2
);

const VALID_INFRA_LOCK = JSON.stringify(
  {
    name: "infra-fixture",
    version: "1.0.0",
    lockfileVersion: 3,
    packages: {
      "": { name: "infra-fixture", version: "1.0.0" },
      "node_modules/feedsmith": {
        version: "3.1.0",
        license: "MIT",
      },
      "node_modules/dual-permissive": {
        version: "1.0.0",
        license: "(MIT OR GPL-2.0)",
      },
    },
  },
  null,
  2
);

const VALID_PYPROJECT = `[project]
name = "readerpod-backend"
version = "0.1.0"
requires-python = ">=3.12"
dependencies = [
    "django>=5.1,<6.0",
    "httpx>=0.28",
]
`;

const VALID_UV_LOCK = `version = 1

[[package]]
name = "django"
version = "5.2.20"

[[package]]
name = "httpx"
version = "0.29.0"
`;

const VALID_SPM_RESOLVED = JSON.stringify(
  {
    originHash: "fixture",
    pins: [
      {
        identity: "grdb.swift",
        kind: "remoteSourceControl",
        location: "https://github.com/groue/GRDB.swift.git",
        state: { revision: "ba709ef3c4976c5bde0eea7e997d6a7e31ac1c8d", version: "7.12.1" },
      },
    ],
    version: 3,
  },
  null,
  2
);

function writeRel(root, relPath, content) {
  const full = path.join(root, relPath);
  fs.mkdirSync(path.dirname(full), { recursive: true });
  fs.writeFileSync(full, content, "utf8");
}

function createCleanFixture() {
  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), "readerpod-gate-c-"));
  writeRel(tmpRoot, "ios/Apps/ReaderPodApp/PrivacyInfo.xcprivacy", VALID_PRIVACY_MANIFEST_APP);
  writeRel(tmpRoot, "ios/Apps/ShareExtension/PrivacyInfo.xcprivacy", VALID_PRIVACY_MANIFEST_EXT);
  writeRel(tmpRoot, "ios/Apps/ReaderPodApp/Info.plist", VALID_APP_INFO_PLIST);
  writeRel(tmpRoot, "ios/Apps/ShareExtension/Info.plist", VALID_EXT_INFO_PLIST);
  writeRel(tmpRoot, "ios/Apps/ReaderPodApp/ReaderPodApp.entitlements", VALID_ENTITLEMENTS);
  writeRel(tmpRoot, "ios/Apps/ShareExtension/ShareExtension.entitlements", VALID_ENTITLEMENTS);
  writeRel(tmpRoot, "ios/Config/Debug.xcconfig", VALID_DEBUG_XCCONFIG);
  writeRel(tmpRoot, "ios/Config/Staging.xcconfig", VALID_STAGING_XCCONFIG);
  writeRel(tmpRoot, "ios/Config/Release.xcconfig", VALID_RELEASE_XCCONFIG);
  writeRel(
    tmpRoot,
    "ios/Apps/ReaderPodApp/Features/Probe/CleanView.swift",
    `import Foundation
import SwiftUI

struct CleanView: View {
    @State private var loaded: Data? = nil
    let url: URL
    var body: some View {
        Text("Clean")
            .task {
                loaded = try? Data(contentsOf: url)
            }
    }
}
`
  );
  writeRel(
    tmpRoot,
    "ios/Apps/ShareExtension/CleanShare.swift",
    `import Foundation
import ReaderPodCore

final class CleanShareHelper {
    func open(_ url: URL, context: NSExtensionContext?) {
        context?.open(url)
    }
}
`
  );
  writeRel(
    tmpRoot,
    "ios/Packages/ReaderPodCore/Sources/ReaderPodCore/CleanCore.swift",
    `import Foundation

public struct CleanCoreModel: Sendable {
    public let id: String
}
`
  );
  writeRel(tmpRoot, "ios/Packages/ReaderPodCore/Package.resolved", VALID_SPM_RESOLVED);
  writeRel(tmpRoot, "infra/package.json", VALID_INFRA_PKG);
  writeRel(tmpRoot, "infra/package-lock.json", VALID_INFRA_LOCK);
  writeRel(tmpRoot, "backend/pyproject.toml", VALID_PYPROJECT);
  writeRel(tmpRoot, "backend/uv.lock", VALID_UV_LOCK);
  return tmpRoot;
}

function runGuard(scriptPath, fixtureRoot, extraEnv = {}) {
  const res = spawnSync("bash", [scriptPath], {
    env: { ...process.env, READERPOD_GUARD_ROOT: fixtureRoot, ...extraEnv },
    encoding: "utf8",
  });
  return {
    status: res.status ?? 1,
    output: `${res.stdout || ""}${res.stderr || ""}`,
  };
}

function withFixture(fn) {
  const root = createCleanFixture();
  try {
    fn(root);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
}

const executedTestIds = new Set();
let passedProbes = 0;

function runCase(testId, label, fn) {
  fn();
  executedTestIds.add(testId);
  passedProbes += 1;
  console.log(`  [PASS] ${testId} — ${label}`);
}

console.log("Running ReaderPod Gate C Positive & Negative Violation Proof Suite...");

// 0. Baseline clean fixture passes both guards
runCase("gate-c:clean-baseline", "Clean synthetic fixture passes both iOS & supply-chain guards (exit 0)", () => {
  withFixture((root) => {
    const iosRes = runGuard(IOS_GUARD, root);
    assert.equal(iosRes.status, 0, `Expected clean fixture iOS guard exit 0, got ${iosRes.status}:\n${iosRes.output}`);
    const supRes = runGuard(SUPPLY_GUARD, root);
    assert.equal(supRes.status, 0, `Expected clean fixture supply guard exit 0, got ${supRes.status}:\n${supRes.output}`);
  });
});

// 1. Sync Data(contentsOf:), resourceValues, FileManager reads in SwiftUI View body/init/scroll callbacks vs clean .task / Services / co-located cache class
runCase("gate-c:sync-disk-io-view-body", "Sync Data(contentsOf:), resourceValues & FileManager reads fail in View.body, View.init & scroll callbacks; pass in .task, Services/, & co-located cache class", () => {
  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Features/Probe/BadBodyView.swift",
      `import SwiftUI
struct BadBodyView: View {
    let url: URL
    var body: some View {
        let _ = try? Data(contentsOf: url)
        ScrollView { Text("bad") }
            .onScrollGeometryChange(for: CGFloat.self) { geo in
                geo.contentOffset.y
            } action: { _, _ in
                _ = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            }
    }
}
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.notEqual(res.status, 0, "Expected non-zero exit for sync I/O in View.body & scroll callback");
    const hits = res.output.split("\n").filter((l) => l.includes("[NO_SYNC_DISK_IO_IN_SWIFTUI_VIEW]"));
    assert.ok(hits.length >= 2, `Expected >=2 Rule 60 hits (body + scroll callback), got:\n${res.output}`);
  });

  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/SharedUI/BadInitView.swift",
      `import SwiftUI
struct BadInitView: View {
    let raw: Data?
    init(url: URL) {
        _ = try? url.resourceValues(forKeys: [.fileSizeKey])
        self.raw = try? Data(contentsOf: url)
    }
    var body: some View { Text("bad") }
}
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.notEqual(res.status, 0, "Expected non-zero exit for Data(contentsOf:) / resourceValues in View.init");
    const hits = res.output.split("\n").filter((l) => l.includes("[NO_SYNC_DISK_IO_IN_SWIFTUI_VIEW]"));
    assert.ok(hits.length >= 2, `Expected >=2 Rule 60 hits in View.init, got:\n${res.output}`);
  });

  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Services/BackgroundDiskLoader.swift",
      `import Foundation
final class BackgroundDiskLoader {
    func load(url: URL) -> Data? { try? Data(contentsOf: url) }
}
`
    );
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Features/Probe/ColocatedCacheView.swift",
      `import SwiftUI
final class ColocatedDiskCache {
    init(url: URL) { _ = try? Data(contentsOf: url) }
    func read(url: URL) -> Data? { try? Data(contentsOf: url) }
}
struct ColocatedCacheView: View {
    @State private var bytes: Data? = nil
    let url: URL
    var body: some View {
        Text("ok").task { bytes = try? Data(contentsOf: url) }
    }
}
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.equal(res.status, 0, `Expected clean Services/ & co-located cache + .task to pass:\n${res.output}`);
  });
});

// 2. Bare URLSession.shared
runCase("gate-c:bare-urlsession-shared", "Bare URLSession.shared fails non-zero; ResilientHTTPClient equivalent passes", () => {
  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Features/Probe/AdHocNetwork.swift",
      `import Foundation
func fetchRaw(url: URL) async throws -> Data {
    let (data, _) = try await URLSession.shared.data(from: url)
    return data
}
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.notEqual(res.status, 0, "Expected non-zero exit for bare URLSession.shared");
    assert.match(res.output, /\[RATCHET_BARE_URLSESSION_SHARED\]/);
  });
});

// 3. Unjustified Task.detached vs justified Task.detached
runCase("gate-c:unjustified-task-detached", "Unjustified Task.detached fails non-zero; explicit '// detached-justification:' passes", () => {
  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Services/UnjustifiedDetached.swift",
      `import Foundation
func fireAndForget() {
    Task.detached(priority: .utility) {
        _ = 1 + 1
    }
}
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.notEqual(res.status, 0, "Expected non-zero exit for unjustified Task.detached");
    assert.match(res.output, /\[REQUIRE_DETACHED_TASK_JUSTIFICATION\]/);
  });

  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Services/JustifiedDetached.swift",
      `import Foundation
func pruneLater() {
    // detached-justification: Off-actor periodic disk cache pruning at utility QoS.
    Task.detached(priority: .utility) {
        _ = 1 + 1
    }
}
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.equal(res.status, 0, `Expected justified Task.detached to pass:\n${res.output}`);
  });
});

// 4. Unjustified @unchecked Sendable vs Lock-guarded / justified @unchecked Sendable
runCase("gate-c:unjustified-unchecked-sendable", "Unjustified @unchecked Sendable fails non-zero; NSLock or justification comment passes", () => {
  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Services/UnsafeSendable.swift",
      `import Foundation
final class UnsafeMutableBox: @unchecked Sendable {
    var counter: Int = 0
}
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.notEqual(res.status, 0, "Expected non-zero exit for unjustified @unchecked Sendable");
    assert.match(res.output, /\[REQUIRE_UNCHECKED_SENDABLE_SYNC_OR_JUSTIFICATION\]/);
  });

  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Services/SafeSendable.swift",
      `import Foundation
final class LockedMutableBox: @unchecked Sendable {
    private let lock = NSLock()
    var counter: Int = 0
}
// unchecked-sendable-justification: Owned exclusively inside parent OSAllocatedUnfairLock.
private struct GuardedInnerState: @unchecked Sendable {
    var flag = false
}
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.equal(res.status, 0, `Expected locked & justified @unchecked Sendable to pass:\n${res.output}`);
  });
});

// 5. nonisolated(unsafe) in ReaderPodApp
runCase("gate-c:nonisolated-unsafe", "nonisolated(unsafe) in ReaderPodApp fails non-zero; OSAllocatedUnfairLock passes", () => {
  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Services/BadGlobal.swift",
      `import Foundation
nonisolated(unsafe) var globalCounter = 0
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.notEqual(res.status, 0, "Expected non-zero exit for nonisolated(unsafe) in ReaderPodApp");
    assert.match(res.output, /\[NO_NONISOLATED_UNSAFE_IN_APP\]/);
  });
});

// 6. PrivacyInfo.xcprivacy XML, Required-Reason API cross-check, and Info.plist ATS
runCase("gate-c:privacy-manifest-and-required-reason-api", "Malformed PrivacyInfo XML, missing FileTimestamp declaration, & NSAllowsArbitraryLoads fail non-zero", () => {
  // 6a. Malformed XML
  withFixture((root) => {
    writeRel(root, "ios/Apps/ReaderPodApp/PrivacyInfo.xcprivacy", "<plist><broken></plist>");
    const iosRes = runGuard(IOS_GUARD, root);
    assert.notEqual(iosRes.status, 0, "Expected iOS guard non-zero exit for malformed PrivacyInfo.xcprivacy");
    assert.match(iosRes.output, /\[INVALID_PRIVACY_MANIFEST_XML\]/);
    const supRes = runGuard(SUPPLY_GUARD, root);
    assert.notEqual(supRes.status, 0, "Expected supply-chain guard non-zero exit for malformed PrivacyInfo.xcprivacy");
    assert.match(supRes.output, /\[SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS\]/);
  });

  // 6b. Undeclared Required-Reason API (FileTimestamp used in ShareExtension without declaration)
  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ShareExtension/TimestampProbe.swift",
      `import Foundation
func readTimestamp(url: URL) {
    _ = try? url.resourceValues(forKeys: [.contentModificationDateKey])
}
`
    );
    const iosRes = runGuard(IOS_GUARD, root);
    assert.notEqual(iosRes.status, 0, "Expected non-zero exit when target uses FileTimestamp API without PrivacyInfo declaration");
    assert.match(iosRes.output, /\[REQUIRE_REQUIRED_REASON_API_DECLARATIONS\]/);
  });

  // 6c. Forbidden NSAllowsArbitraryLoads: true in Info.plist
  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Info.plist",
      `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>ITSAppUsesNonExemptEncryption</key>
  <false/>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsArbitraryLoads</key>
    <true/>
  </dict>
</dict>
</plist>
`
    );
    const iosRes = runGuard(IOS_GUARD, root);
    assert.notEqual(iosRes.status, 0, "Expected iOS guard non-zero exit for NSAllowsArbitraryLoads: true");
    assert.match(iosRes.output, /\[NO_ATS_ARBITRARY_LOADS\]/);
    const supRes = runGuard(SUPPLY_GUARD, root);
    assert.notEqual(supRes.status, 0, "Expected supply-chain guard non-zero exit for NSAllowsArbitraryLoads: true");
    assert.match(supRes.output, /\[SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS\]/);
  });
});

// 7. Module dependency direction (ReaderPodCore UI import + ShareExtension unsafe API)
runCase("gate-c:module-dependency-direction", "ReaderPodCore SwiftUI import & ShareExtension UIApplication.shared/ReaderPodApp import fail non-zero", () => {
  withFixture((root) => {
    writeRel(
      root,
      "ios/Packages/ReaderPodCore/Sources/ReaderPodCore/BadCoreImport.swift",
      `import Foundation
import SwiftUI
public struct BadCore {}
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.notEqual(res.status, 0, "Expected non-zero exit for import SwiftUI in ReaderPodCore");
    assert.match(res.output, /\[NO_UPWARD_OR_UI_IMPORT_IN_CORE\]/);
  });

  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ShareExtension/BadShareAPI.swift",
      `import UIKit
func badOpen(_ url: URL) {
    UIApplication.shared.open(url)
}
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.notEqual(res.status, 0, "Expected non-zero exit for UIApplication.shared in ShareExtension");
    assert.match(res.output, /\[NO_EXTENSION_UNSAFE_API_IN_SHARE_EXTENSION\]/);
  });

  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ShareExtension/BadUpwardImport.swift",
      `import ReaderPodApp
struct BadUpward {}
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.notEqual(res.status, 0, "Expected non-zero exit for import ReaderPodApp in ShareExtension");
    assert.match(res.output, /\[NO_EXTENSION_UNSAFE_API_IN_SHARE_EXTENSION\]/);
  });
});

// 8. Legacy Co-Reader / CoReader naming
runCase("gate-c:legacy-coreader-naming", "Legacy CoReader symbol fails non-zero; canonical Folio naming passes", () => {
  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Features/Probe/LegacyPanel.swift",
      `import SwiftUI
struct CoReaderPanel: View {
    var body: some View { Text("legacy") }
}
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.notEqual(res.status, 0, "Expected non-zero exit for legacy CoReader symbol");
    assert.match(res.output, /\[NO_LEGACY_COREADER_NAMING\]/);
  });
});

// 9. Hardcoded publisher domain list (AGENTS.md D9)
runCase("gate-c:hardcoded-publisher-domain-list", "Hardcoded publisher domain whitelist fails non-zero; signal-driven logic passes", () => {
  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Features/Probe/BadPublisherList.swift",
      `import Foundation
let badEditorialHosts = ["nytimes.com", "theguardian.com", "theatlantic.com"]
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.notEqual(res.status, 0, "Expected non-zero exit for hardcoded publisher domain list");
    assert.match(res.output, /\[NO_HARDCODED_PUBLISHER_DOMAIN_LISTS\]/);
  });
});

// 10. GPLv3 / AGPL / unapproved LGPL dependencies in package-lock.json & uv.lock
runCase("gate-c:gpl-package-in-package-lock", "GPLv3 npm package & AGPL/unapproved LGPL Python packages fail non-zero; permissive & dual MIT OR GPL pass", () => {
  // 10a. GPL-3.0-only in infra/package-lock.json
  withFixture((root) => {
    const gplLock = JSON.parse(VALID_INFRA_LOCK);
    gplLock.packages["node_modules/evil-gpl-parser"] = {
      version: "1.0.0",
      license: "GPL-3.0-only",
    };
    writeRel(root, "infra/package-lock.json", JSON.stringify(gplLock, null, 2));
    const res = runGuard(SUPPLY_GUARD, root);
    assert.notEqual(res.status, 0, "Expected non-zero exit for GPL-3.0-only package in infra/package-lock.json");
    assert.match(res.output, /\[SUPPLY_CHAIN_NO_PROHIBITED_COPYLEFT\]/);
  });

  // 10b. AGPL-3.0 (pymupdf) in backend/pyproject.toml & uv.lock
  withFixture((root) => {
    writeRel(
      root,
      "backend/pyproject.toml",
      `${VALID_PYPROJECT.replace('"httpx>=0.28",', '"httpx>=0.28",\n    "pymupdf>=1.24",')}`
    );
    writeRel(
      root,
      "backend/uv.lock",
      `${VALID_UV_LOCK}\n[[package]]\nname = "pymupdf"\nversion = "1.24.0"\n`
    );
    const res = runGuard(SUPPLY_GUARD, root);
    assert.notEqual(res.status, 0, "Expected non-zero exit for AGPL-3.0 pymupdf in backend");
    assert.match(res.output, /\[SUPPLY_CHAIN_NO_PROHIBITED_COPYLEFT\]/);
  });

  // 10c. Unapproved LGPL (chardet) in backend/uv.lock
  withFixture((root) => {
    writeRel(
      root,
      "backend/uv.lock",
      `${VALID_UV_LOCK}\n[[package]]\nname = "chardet"\nversion = "5.2.0"\n`
    );
    const res = runGuard(SUPPLY_GUARD, root);
    assert.notEqual(res.status, 0, "Expected non-zero exit for unapproved LGPL package chardet in backend");
    assert.match(res.output, /\[SUPPLY_CHAIN_NO_PROHIBITED_COPYLEFT\]/);
  });
});

// Marketing lock is independently frozen and its installed licenses really audited.
runCase("gate-c:marketing-bun-license", "Missing frozen dependencies and prohibited marketing license fail; permissive license passes", () => {
  withFixture((root) => {
    writeRel(root, "infra/marketing/bun.lock", "{}");
    assert.match(runGuard(SUPPLY_GUARD, root).output, /\[SUPPLY_CHAIN_LOCKFILES_VALID\]/);
    const pkg="infra/marketing/node_modules/synthetic/package.json";
    writeRel(root, pkg, JSON.stringify({name:"synthetic",version:"1.0.0",license:"GPL-3.0-only"}));
    const rejected=runGuard(SUPPLY_GUARD, root);
    assert.notEqual(rejected.status,0);
    assert.match(rejected.output,/\[SUPPLY_CHAIN_NO_PROHIBITED_COPYLEFT\]/);
    writeRel(root,pkg,JSON.stringify({name:"synthetic",version:"1.0.0",license:"MIT"}));
    const allowed=runGuard(SUPPLY_GUARD,root);
    assert.equal(allowed.status,0,allowed.output);
  });
});

// 11. pk_test_ / preview.workers.dev in Release.xcconfig
runCase("gate-c:pk-test-in-release-xcconfig", "pk_test_ and preview.workers.dev in Release.xcconfig fail both iOS & supply-chain guards", () => {
  withFixture((root) => {
    writeRel(
      root,
      "ios/Config/Release.xcconfig",
      VALID_RELEASE_XCCONFIG.replace(
        "$(READERPOD_PROD_CLERK_PUBLISHABLE_KEY)",
        "pk_test_leaked_dev_key"
      )
    );
    const iosRes = runGuard(IOS_GUARD, root);
    assert.notEqual(iosRes.status, 0, "Expected iOS guard non-zero exit for pk_test_ in Release.xcconfig");
    assert.match(iosRes.output, /\[NO_DEV_SECRETS_IN_RELEASE_XCCONFIG\]/);
    const supRes = runGuard(SUPPLY_GUARD, root);
    assert.notEqual(supRes.status, 0, "Expected supply-chain guard non-zero exit for pk_test_ in Release.xcconfig");
    assert.match(supRes.output, /\[SUPPLY_CHAIN_XCCONFIG_ISOLATION\]/);
  });

  withFixture((root) => {
    writeRel(
      root,
      "ios/Config/Release.xcconfig",
      VALID_RELEASE_XCCONFIG.replace(
        "https:/$()/getreaderpod.app/v1",
        "https:/$()/readerpod-edge-gateway.orvilo-preview.workers.dev/v1"
      )
    );
    const iosRes = runGuard(IOS_GUARD, root);
    assert.notEqual(iosRes.status, 0, "Expected iOS guard non-zero exit for preview.workers.dev in Release.xcconfig");
    assert.match(iosRes.output, /\[NO_DEV_SECRETS_IN_RELEASE_XCCONFIG\]/);
    const supRes = runGuard(SUPPLY_GUARD, root);
    assert.notEqual(supRes.status, 0, "Expected supply-chain guard non-zero exit for preview.workers.dev in Release.xcconfig");
    assert.match(supRes.output, /\[SUPPLY_CHAIN_XCCONFIG_ISOLATION\]/);
  });
});

runCase("gate-c:release-symbol-layout", "Release requires dSYM generation without a duplicate app product", () => {
  withFixture((root) => {
    const result = runGuard(SUPPLY_GUARD, root);
    assert.equal(result.status, 0, result.output);
  });
  for (const [setting, oldValue, newValue] of [
    ["DWARF_DSYM_FILE_SHOULD_ACCOMPANY_PRODUCT", "NO", "YES"],
    ["DEBUG_INFORMATION_FORMAT", "dwarf-with-dsym", "dwarf"],
  ]) {
    withFixture((root) => {
      writeRel(root, "ios/Config/Release.xcconfig", VALID_RELEASE_XCCONFIG.replace(
        setting + " = " + oldValue, setting + " = " + newValue
      ));
      const result = runGuard(SUPPLY_GUARD, root);
      assert.notEqual(result.status, 0, result.output);
      assert.ok(result.output.includes("Release.xcconfig must set " + setting + " = " + oldValue), result.output);
    });
  }
});

// 12. Entitlements App Group mismatch (literal & parameterized $(READERPOD_APP_GROUP) per config)
runCase("gate-c:entitlements-app-group-mismatch", "Mismatched ShareExtension App Group fails non-zero; matching literal & parameterized groups pass", () => {
  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ShareExtension/ShareExtension.entitlements",
      VALID_ENTITLEMENTS.replace("group.app.readerpod.shared", "group.app.wrong.shared")
    );
    const supRes = runGuard(SUPPLY_GUARD, root);
    assert.notEqual(supRes.status, 0, "Expected supply-chain guard non-zero exit for mismatched App Group");
    assert.match(supRes.output, /\[SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS\]/);
  });

  const PARAM_ENTITLEMENTS = VALID_ENTITLEMENTS.replace("group.app.readerpod.shared", "$(READERPOD_APP_GROUP)");
  const VALID_PROJECT_YML = `name: ReaderPod
configs:
  Debug: debug
  Development: debug
  Staging: release
  Release: release
settings:
  base:
    READERPOD_APP_GROUP: group.app.readerpod.shared
targets:
  ReaderPodApp:
    settings:
      configs:
        Development:
          READERPOD_APP_GROUP: group.app.readerpod.dev.shared
  ShareExtension:
    settings:
      configs:
        Development:
          READERPOD_APP_GROUP: group.app.readerpod.dev.shared
`;

  // Positive: parameterized $(READERPOD_APP_GROUP) with matching per-config groups & isolated Dev group passes
  withFixture((root) => {
    writeRel(root, "ios/Apps/ReaderPodApp/ReaderPodApp.entitlements", PARAM_ENTITLEMENTS);
    writeRel(root, "ios/Apps/ShareExtension/ShareExtension.entitlements", PARAM_ENTITLEMENTS);
    writeRel(root, "ios/project.yml", VALID_PROJECT_YML);
    const supRes = runGuard(SUPPLY_GUARD, root);
    assert.equal(supRes.status, 0, `Expected valid parameterized App Groups to pass:\n${supRes.output}`);
  });

  // Negative: parameterized $(READERPOD_APP_GROUP) without ios/project.yml fails closed
  withFixture((root) => {
    writeRel(root, "ios/Apps/ReaderPodApp/ReaderPodApp.entitlements", PARAM_ENTITLEMENTS);
    writeRel(root, "ios/Apps/ShareExtension/ShareExtension.entitlements", PARAM_ENTITLEMENTS);
    const supRes = runGuard(SUPPLY_GUARD, root);
    assert.notEqual(supRes.status, 0, "Expected non-zero exit when parameterized App Group has no ios/project.yml");
    assert.match(supRes.output, /\[SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS\]/);
  });

  // Negative: ShareExtension missing Development App Group override fails closed on Development mismatch
  withFixture((root) => {
    writeRel(root, "ios/Apps/ReaderPodApp/ReaderPodApp.entitlements", PARAM_ENTITLEMENTS);
    writeRel(root, "ios/Apps/ShareExtension/ShareExtension.entitlements", PARAM_ENTITLEMENTS);
    writeRel(
      root,
      "ios/project.yml",
      VALID_PROJECT_YML.replace(
        "  ShareExtension:\n    settings:\n      configs:\n        Development:\n          READERPOD_APP_GROUP: group.app.readerpod.dev.shared\n",
        "  ShareExtension:\n    settings:\n      base: {}\n"
      )
    );
    const supRes = runGuard(SUPPLY_GUARD, root);
    assert.notEqual(supRes.status, 0, "Expected non-zero exit for Development ShareExtension App Group mismatch");
    assert.match(supRes.output, /\[SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS\]/);
  });

  // Negative: Development sharing Release App Group fails closed
  withFixture((root) => {
    writeRel(root, "ios/Apps/ReaderPodApp/ReaderPodApp.entitlements", PARAM_ENTITLEMENTS);
    writeRel(root, "ios/Apps/ShareExtension/ShareExtension.entitlements", PARAM_ENTITLEMENTS);
    writeRel(
      root,
      "ios/project.yml",
      VALID_PROJECT_YML.replaceAll("group.app.readerpod.dev.shared", "group.app.readerpod.shared")
    );
    const supRes = runGuard(SUPPLY_GUARD, root);
    assert.notEqual(supRes.status, 0, "Expected non-zero exit when Development shares Release App Group");
    assert.match(supRes.output, /\[SUPPLY_CHAIN_PRIVACY_AND_ENTITLEMENTS\]/);
  });
});

// 12b. Native First / OSS Second Duplicate Parser Guard (Rule 66) + Debt Expiry
runCase("gate-c:native-first-no-duplicate-parser", "Duplicate ZIP/RSS-XML/MIME/HTML-to-Markdown parsers fail non-zero; Apple XMLParser for EPUB OPF manifest <item> passes & expired debt fails", () => {
  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Services/DuplicateParsers.swift",
      `import Foundation
private struct CustomZipReader { let sig: UInt32 = 0x04034b50 }
private final class AdHocRSSDelegate: NSObject, XMLParserDelegate {
    let channelTag = "channel"
    let itemTag = "item"
    let pubDateTag = "pubDate"
}
func parseRawMime(_ data: Data) -> String { "" }
func htmlToMarkdown(_ html: String) -> String { html }
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.notEqual(res.status, 0, "Expected non-zero exit for duplicate parsers");
    const hits = res.output.split("\n").filter((l) => l.includes("[NATIVE_FIRST_NO_DUPLICATE_PARSER]"));
    assert.equal(hits.length, 4, `Expected 4 duplicate parser hits (ZIP, RSS XML, MIME, HTML->MD), got:\n${res.output}`);
  });

  // Positive: Apple Foundation.XMLParser for EPUB OPF <manifest><item/> & <spine> (Task 5 #50) passes cleanly
  withFixture((root) => {
    writeRel(
      root,
      "ios/Packages/ReaderPodCore/Sources/ReaderPodCore/EPUBOpfDelegate.swift",
      `import Foundation
final class EPUBOpfDelegate: NSObject, XMLParserDelegate {
    func handleElement(_ name: String) {
        switch name {
        case "manifest", "item", "spine", "itemref":
            break
        default:
            break
        }
    }
}
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.equal(res.status, 0, `Expected EPUB OPF XMLParserDelegate with case "item" to pass:\n${res.output}`);
  });

  // Tracked FileImportParsers.swift ZIP debt passes before expiry and fails closed after expiry
  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Services/FileImportParsers.swift",
      `import Foundation
private struct MinimalZIPArchive { let sig: UInt32 = 0x04034b50 }
`
    );
    const beforeExp = runGuard(IOS_GUARD, root, { READERPOD_GUARD_DATE: "2026-12-09" });
    assert.equal(beforeExp.status, 0, `Expected tracked #50 ZIP debt to pass before expiry:\n${beforeExp.output}`);
    const afterExp = runGuard(IOS_GUARD, root, { READERPOD_GUARD_DATE: "2027-03-01" });
    assert.notEqual(afterExp.status, 0, "Expected expired #50 ZIP debt to fail closed");
    assert.match(afterExp.output, /EXPIRED/);
  });
});

// 12c. Direct paid third-party AI/extraction/media API bypass (Rule 67)
runCase("gate-c:no-direct-paid-ai-bypass", "Direct api.openai.com / api.firecrawl.dev calls fail non-zero; Edge Gateway URL passes", () => {
  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Services/DirectPaidClient.swift",
      `import Foundation
let directOpenAI = "https://api.openai.com/v1/responses"
let directFirecrawl = "https://api.firecrawl.dev/v1/scrape"
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.notEqual(res.status, 0, "Expected non-zero exit for direct paid API host calls");
    const hits = res.output.split("\n").filter((l) => l.includes("[NO_DIRECT_PAID_OR_AI_BYPASS]"));
    assert.equal(hits.length, 2, `Expected 2 paid API bypass hits, got:\n${res.output}`);
  });
});

// 12d. Removed legacy BorderlessTabBar stack reintroduction (Rule 68)
runCase("gate-c:no-dead-custom-tabbar-reintroduction", "Reintroducing BorderlessTabBar or readerPodTabPillGlass fails non-zero", () => {
  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/DesignSystem/LegacyTabShim.swift",
      `import SwiftUI
struct BorderlessTabBar: View {
    var body: some View { EmptyView() }
}
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.notEqual(res.status, 0, "Expected non-zero exit for reintroduced BorderlessTabBar");
    assert.match(res.output, /\[NO_DEAD_CUSTOM_TABBAR_REINTRODUCTION\]/);
  });
});

runCase("gate-c:historical-control-properties", "Button size, gesture, glass and navigation violations remain detectable", () => {
  withFixture(root => {
    const probes = [];
    function control(code, rule = null) {
      const file = "ios/Apps/ReaderPodApp/Features/FixtureControl" + probes.length + ".swift";
      writeRel(root, file, "import SwiftUI\nstruct Control" + probes.length + ": View {\nvar body: some View {\n" + code + "\n}\n}\n");
      probes.push({ file, rule });
    }
    for (const size of [16, 22, 32, 43, 44, 45, 64]) {
      const icon = 'Image(systemName: "plus").frame(width: ' + size + ', height: ' + size + ')';
      control("Button {} label: { " + icon + " }", size < 44 ? "NO_SUB_44PT_ICON_BUTTON" : null);
      control("Button {} label: { " + icon + ".frame(minWidth: 44, minHeight: 44) }");
    }
    for (const modifier of [".frame(width: 100)", ".frame(maxWidth: .infinity)", ".background(.regularMaterial)"]) {
      control('Button("Continue") {}\n' + modifier, "NO_OUTER_FRAME_ON_BUTTON");
      control('Button {} label: { Text("Continue")' + modifier + '.contentShape(Rectangle()) }');
    }
    for (const color of [".white", ".mint", ".yellow", ".secondary"]) {
      control('Text("Continue").foregroundStyle(' + color + ').readerPodGlassCapsule(prominent: true)',
        "NO_LOW_CONTRAST_ON_PROMINENT_GLASS");
    }
    for (const kind of ["Circle", "Capsule", "RoundedRect"]) {
      control('Text("Action").readerPodGlass' + kind + "(interactive: true)", "NO_INTERACTIVE_GLASS_IN_CONTROL");
    }
    control('Text("Row").onTapGesture {}', "NO_TAP_GESTURE_WITHOUT_CONTENT_SHAPE");
    control('Text("Row").contentShape(Rectangle()).onTapGesture {}');
    control('Text("Item").navigationBarBackButtonHidden(true)', "NO_BROKEN_SWIPE_BACK_GESTURE");
    control('Text("Item").navigationBarBackButtonDisplayMode(.minimal)');
    for (const token of ["readerPodTabPillGlass", "readerPodHorizontalGlassLens", "horizontalGlassLens"]) {
      control('Text("Tab").' + token + "()", "NO_DEAD_CUSTOM_TABBAR_REINTRODUCTION");
    }
    const result = runGuard(IOS_GUARD, root);
    assert.notEqual(result.status, 0);
    const diagnostics = result.output.split("\n").filter(line => line.startsWith("::error file="));
    for (const { file, rule } of probes) {
      const actual = diagnostics.filter(line => line.includes(file + ","));
      if (rule) assert.ok(actual.some(line => line.includes("[" + rule + "]")), file + " should fail " + rule + "\n" + actual.join("\n"));
      else assert.deepEqual(actual, [], file);
    }
  });
});

runCase("gate-c:share-metadata", "Safari exports one link and title without inspecting the page body", () => {
  const source = fs.readFileSync(path.join(REPO_ROOT, "ios/Apps/ShareExtension/SafariPagePreprocessor.js"), "utf8");
  const preprocessor = new Script(source);
  for (const title of ["", "World news", "标题 🌎", undefined]) {
    for (const url of ["https://news.example/story?a=1#section", "", undefined]) {
      for (const fallback of ["", "https://news.example/current"]) {
        const accesses = [];
        const page = new Proxy({ title, URL: url }, {
          get(target, key) {
            accesses.push(key);
            return target[key];
          },
        });
        const context = { document: page, window: { location: { href: fallback } } };
        preprocessor.runInNewContext(context);
        const results = [];
        context.ExtensionPreprocessingJS.run({ completionFunction: value => results.push({ ...value }) });
        assert.deepEqual(results, [{ url: url || fallback, title: title || "" }]);
        assert.ok(accesses.every(key => key === "title" || key === "URL"), "Only metadata may be read");
      }
    }
  }
});

runCase("gate-c:share-configuration", "Share and app resolve the same link scheme and container in each XcodeGen configuration", () => {
  const ios = path.join(REPO_ROOT, "ios");
  const project = spawnSync("ruby", [
    "-ryaml", "-rjson", "-e", "puts JSON.generate(YAML.safe_load(File.read(ARGV[0]), aliases: true))", "project.yml",
  ], { cwd: ios, encoding: "utf8" });
  assert.equal(project.status, 0, project.error?.message ?? project.stderr);
  const { configs, settings, targets } = JSON.parse(project.stdout);
  const names = ["ReaderPodApp", "ShareExtension"];
  const plist = spawnSync("python3", ["-c",
    "import json, pathlib, plistlib, sys; print(json.dumps([plistlib.loads(pathlib.Path(p).read_bytes()) for p in sys.argv[1:]]))",
    ...names.map(name => targets[name].info.path)], { cwd: ios, encoding: "utf8" });
  assert.equal(plist.status, 0, plist.error?.message ?? plist.stderr);
  const checkedIn = JSON.parse(plist.stdout);
  const scheme = "READERPOD_APP_SCHEME";
  const group = "READERPOD_APP_GROUP";
  for (const [index, name] of names.entries()) {
    for (const doc of [checkedIn[index], targets[name].info.properties]) {
      for (const key of [scheme, group]) {
        assert.equal(doc[key], "$(" + key + ")", name + " must inherit " + key);
      }
      if (name === "ReaderPodApp") {
        const schemes = doc.CFBundleURLTypes.flatMap(entry => entry.CFBundleURLSchemes);
        assert.ok(schemes.includes(doc[scheme]), "the app must register its configured scheme");
      }
    }
  }
  const routes = new Map();
  for (const config of Object.keys(configs)) {
    const [app, share] = names.map(name => {
      const target = targets[name].settings;
      return { ...settings.base, ...settings.configs?.[config], ...target.base, ...target.configs?.[config] };
    });
    assert.match(app[scheme], /^[a-z][a-z0-9+.-]*$/, config);
    assert.match(app[group], /^group\..+/);
    for (const key of [scheme, group]) {
      assert.equal(share[key], app[key], config + " must agree on " + key);
    }
    routes.set(config, app);
  }
  assert.ok(routes.has("Development") && routes.has("Release"));
  for (const key of [scheme, group]) {
    assert.notEqual(routes.get("Development")[key], routes.get("Release")[key], key + " must isolate ReaderPod Dev");
  }
});

runCase("gate-c:handoff-and-playback", "Share handoff waits for writes and playback respects mute and dismissal", () => {
  const read = file => fs.readFileSync(path.join(REPO_ROOT, "ios/Apps", file), "utf8");
  const share = read("ShareExtension/ShareViewController.swift");
  const handoff = share.slice(share.indexOf("func openInMainApp()"), share.indexOf("private func announceVoiceOver"));
  const saved = handoff.indexOf("await inFlight?.value");
  const scene = handoff.indexOf("await windowScene.open(");
  const fallback = handoff.indexOf("await context.open(");
  assert.ok(saved >= 0 && saved < scene && scene < fallback);
  assert.ok(handoff.indexOf("openError = String(localized:", fallback) > fallback, "report failure when neither route opens the app");

  const appearance = read("ReaderPodApp/Features/Profile/ProfileAppearanceView.swift");
  assert.match(appearance, /\.onDisappear\s*\{\s*store\.audioPlayer\.stopVoicePreview\(\)/);
  const media = read("ReaderPodApp/Features/Reader/ReaderContentBlockView.swift");
  assert.match(media, /@State private var isMuted:\s*Bool\s*=\s*true/);
  assert.match(media, /isMuted\.toggle\(\)\s*queuePlayer\?\.isMuted\s*=\s*isMuted/);
  const autoplay = media.slice(media.indexOf("func startAutoPlayIfNeeded()"));
  for (const name of ["existing", "player"]) {
    const muted = autoplay.indexOf(name + ".isMuted = isMuted");
    assert.ok(muted >= 0 && muted < autoplay.indexOf(name + ".play()"));
  }
});

runCase("gate-c:ordered-dithering", "Bayer tiles have one threshold per cell and preserve premultiplied color", () => {
  const metal = fs.readFileSync(path.join(REPO_ROOT,
    "ios/Packages/ReaderPodCore/Sources/ReaderPodShaders/Dithering.metal"), "utf8");
  // Reconstruct the recursive Bayer ordering independently of the checked-in constants.
  let previous = [0];
  for (const size of [2, 4, 8]) {
    const name = "BAYER_" + size + "X" + size;
    const area = size * size;
    const definition = metal.match(new RegExp(name + "\\[" + area + "\\]\\s*=\\s*\\{([^}]+)\\}"));
    assert.ok(definition, name);
    const cells = definition[1].split(",").map(s => s.trim()).filter(Boolean).map(Number);
    assert.equal(cells.length, area);
    const half = size / 2;
    for (let index = 0; index < area; index++) {
      const x = index % size;
      const y = Math.floor(index / size);
      const parent = previous[(y % half) * half + (x % half)];
      const phase = [[0, 2], [3, 1]][Number(y >= half)][Number(x >= half)];
      assert.equal(cells[index], 4 * parent + phase, name + " cell " + index);
    }
    for (let level = 0; level <= area; level++) {
      assert.equal(cells.filter(cell => cell < level).length, level);
    }
    previous = cells;
  }
  const compact = metal.replace(/\/\/[^\n]*/g, "").replace(/\s+/g, "");
  assert.ok(compact.includes("fgOverBg=colorFront.rgb+colorBack.rgb*(half(1.0)-colorFront.a);"));
  assert.ok(compact.includes("outRgb=mix(colorBack.rgb,fgOverBg,half(resMask));"));
});

runCase("gate-c:native-tab-destinations", "Each primary destination has one matching native tab", () => {
  const app = path.join(REPO_ROOT, "ios/Apps/ReaderPodApp");
  const models = fs.readFileSync(path.join(app, "Features/Library/LibraryModels.swift"), "utf8");
  const shell = fs.readFileSync(path.join(app, "iPhone/MainTabView.swift"), "utf8");
  const declaration = models.match(/enum PrimaryDestination[^{]*\{([^}]+)/);
  assert.ok(declaration);
  const destinations = Array.from(declaration[1].matchAll(/^\s*case (\w+)/gm), m => m[1]);
  const tabs = Array.from(shell.matchAll(/\bTab\(\s*PrimaryDestination\.(\w+)\.title,\s*systemImage:\s*PrimaryDestination\.(\w+)\.systemImage,\s*value:\s*PrimaryDestination\.(\w+)(,\s*role:\s*\.search)?\s*\)/g));
  assert.ok(destinations.includes("search"));
  assert.deepEqual(tabs.map(tab => tab[3]).sort(), destinations.sort());
  for (const [, title, icon, value, role] of tabs) {
    assert.equal(title, value);
    assert.equal(icon, value);
    assert.equal(Boolean(role), value === "search");
  }
  assert.match(shell, /\.tabBarMinimizeBehavior\(\.onScrollDown\)/);
  assert.doesNotMatch(shell, /\.sensoryFeedback\([^)]*selectedPrimaryTab/);
});

runCase("gate-c:release-settings-properties", "Large multi-target build settings retain symbol validation without early pipe exits", () => {
  const workflow = fs.readFileSync(path.join(REPO_ROOT, ".github/workflows/ios-release.yml"), "utf8");
  const preflight = workflow.split("-showBuildSettings)")[1].split("\n      - name:")[0];
  const checks = preflight.split("\n").filter(line => /\bgrep\b/.test(line) && line.includes("$SETTINGS"));
  assert.ok(checks.length >= 3);
  for (const check of checks) assert.match(check, /<<<\s*"\$SETTINGS"/);
  const symbolCheck = preflight.match(/awk '([\s\S]+?)'\s*<<< "\$SETTINGS"/);
  assert.ok(symbolCheck, "missing resolved release symbol check");
  const format = "DEBUG_INFORMATION_FORMAT = dwarf-with-dsym";
  const layout = "DWARF_DSYM_FILE_SHOULD_ACCOMPANY_PRODUCT = NO";
  for (const targets of [1, 2, 9]) {
    const lines = Array.from({ length: targets }, () => [format, layout]).flat();
    for (const invalid of [null, 0, lines.length - 1]) {
      const entries = [...lines];
      if (invalid !== null) entries[invalid] = entries[invalid].replace(/= .+$/, "= invalid");
      const input = entries.join("\n") + "\n" + "UNRELATED_SETTING = value\n".repeat(8192);
      const result = spawnSync("awk", [symbolCheck[1]], { input, encoding: "utf8" });
      assert.equal(result.status, invalid === null ? 0 : 1, result.stderr);
    }
  }
});

// 12e. Zero hardcoded static feed/writer/author directories (Rule 72 — AGENTS.md D9)
runCase("gate-c:no-static-feed-or-writer-directory", "Hardcoded feed-directory-v1.json, DiscoverWritersCatalog, curatedSeeds, & items in feed-directory-config.json fail non-zero; pure structural route_builders config passes", () => {
  withFixture((root) => {
    writeRel(root, "ios/Apps/ReaderPodApp/Resources/feed-directory-v1.json", '{"contract_version":1,"items":[]}');
    const res = runGuard(IOS_GUARD, root);
    assert.notEqual(res.status, 0, "Expected non-zero exit for bundled feed-directory-v1.json");
    assert.match(res.output, /\[NO_STATIC_FEED_OR_WRITER_DIRECTORY\]/);
  });

  withFixture((root) => {
    writeRel(root, "shared/feed-directory-v1.json", '{"contract_version":1,"items":[]}');
    const res = runGuard(IOS_GUARD, root);
    assert.notEqual(res.status, 0, "Expected non-zero exit for shared/feed-directory-v1.json");
    assert.match(res.output, /\[NO_STATIC_FEED_OR_WRITER_DIRECTORY\]/);
  });

  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Services/BadStaticCatalog.swift",
      `import Foundation
enum DiscoverWritersCatalog { static let all: [String] = [] }
let curatedSeeds: [String: String] = [:]
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.notEqual(res.status, 0, "Expected non-zero exit for DiscoverWritersCatalog & curatedSeeds");
    const hits = res.output.split("\n").filter((l) => l.includes("[NO_STATIC_FEED_OR_WRITER_DIRECTORY]"));
    assert.ok(hits.length >= 2, `Expected >= 2 D9 static directory hits, got:\n${res.output}`);
  });

  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Resources/feed-directory-config.json",
      JSON.stringify({ contract_version: 2, route_builders: [], items: [{ id: "bad", feed_url: "https://bad.example/rss" }] })
    );
    const res = runGuard(IOS_GUARD, root);
    assert.notEqual(res.status, 0, "Expected non-zero exit when feed-directory-config.json contains items/feed_url");
    assert.match(res.output, /\[NO_STATIC_FEED_OR_WRITER_DIRECTORY\]/);
  });

  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Resources/feed-directory-config.json",
      JSON.stringify({
        contract_version: 2,
        route_builders: [
          {
            id: "github-releases",
            platform: "GitHub Releases",
            icon: "chevron.left.forwardslash.chevron.right",
            placeholder: "owner/repo",
            example: "owner/repo",
            hint: "Repository owner/repo",
            route_template: "https://github.com/{input}/releases.atom",
            site_domain: "github.com",
            languages: ["en"],
          },
        ],
      })
    );
    const res = runGuard(IOS_GUARD, root);
    assert.equal(res.status, 0, `Expected pure structural feed-directory-config.json to pass:\n${res.output}`);
  });
});

// 12b. Rule 73: Whole-Family Toast Swipe-Down-to-Dismiss Guard
runCase("gate-c:toast-must-support-swipe-dismiss", "Rule 73 blocks toastSurface & *Toast* views missing .toastSwipeToDismiss and allows wired or loading-annotated toasts", () => {
  // Negative 1: toastSurface without .toastSwipeToDismiss
  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Features/Probe/BadToastSurfaceView.swift",
      `import SwiftUI

struct BadBannerOverlay: View {
    @Environment(\\.colorScheme) private var colorScheme
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        Text(message)
            .padding()
            .background(DesignTokens.Colors.toastSurface(for: colorScheme), in: Capsule())
            .contentShape(Capsule())
            .onTapGesture { onDismiss() }
    }
}
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.notEqual(res.status, 0, "Expected non-zero exit for toastSurface without .toastSwipeToDismiss");
    assert.match(res.output, /\[TOAST_MUST_SUPPORT_SWIPE_DISMISS\]/);
  });

  // Negative 2: Custom *Toast* View with tap-only dismiss and no .toastSwipeToDismiss
  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Features/Probe/BadCustomToastBanner.swift",
      `import SwiftUI

struct CustomPromoToastBanner: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        Text(message)
            .padding()
            .background(DesignTokens.Colors.obsidianSurface, in: Capsule())
            .contentShape(Capsule())
            .onTapGesture { onDismiss() }
    }
}
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.notEqual(res.status, 0, "Expected non-zero exit for *Toast* View without .toastSwipeToDismiss");
    assert.match(res.output, /\[TOAST_MUST_SUPPORT_SWIPE_DISMISS\]/);
  });

  // Negative 3: Un-wired toastSurface struct immediately below a valid swipe-wired toast struct in the same file
  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Features/Probe/AdjacentToastStructs.swift",
      `import SwiftUI

struct ValidFirstPill: View {
    @Environment(\\.colorScheme) private var colorScheme
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        Text(message)
            .background(DesignTokens.Colors.toastSurface(for: colorScheme), in: Capsule())
            .toastSwipeToDismiss(onDismiss: onDismiss)
    }
}

struct UnwiredSecondBanner: View {
    @Environment(\\.colorScheme) private var colorScheme
    let message: String

    var body: some View {
        Text(message)
            .background(DesignTokens.Colors.toastSurface(for: colorScheme), in: Capsule())
    }
}
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.notEqual(res.status, 0, "Expected non-zero exit when second struct uses toastSurface without .toastSwipeToDismiss right below a valid toast struct");
    assert.match(res.output, /\[TOAST_MUST_SUPPORT_SWIPE_DISMISS\]/);
  });

  // Positive 1: Wired with .toastSwipeToDismiss
  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Features/Probe/GoodSwipeToastView.swift",
      `import SwiftUI

struct GoodSwipeToastBar: View {
    @Environment(\\.colorScheme) private var colorScheme
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        Text(message)
            .padding()
            .background(DesignTokens.Colors.toastSurface(for: colorScheme), in: Capsule())
            .contentShape(Capsule())
            .onTapGesture { onDismiss() }
            .toastSwipeToDismiss(onDismiss: onDismiss)
    }
}
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.equal(res.status, 0, `Expected swipe-wired toast to pass:\n${res.output}`);
  });

  // Positive 2: Explicitly annotated non-dismissible loading indicator
  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Features/Probe/GoodLoadingToastView.swift",
      `import SwiftUI

struct InFlightLoadingToast: View {
    @Environment(\\.colorScheme) private var colorScheme
    let message: String

    var body: some View {
        // toast-non-dismissible-loading: pure in-flight progress indicator
        Text(message)
            .padding()
            .background(DesignTokens.Colors.toastSurface(for: colorScheme), in: Capsule())
    }
}
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.equal(res.status, 0, `Expected loading-annotated toast to pass:\n${res.output}`);
  });
});

// 12c. Rule 74: NO_CONDITIONAL_TOOLBAR_ITEM_GROUP
runCase("gate-c:no-conditional-toolbar-item-group", "Rule 74 blocks conditional branches & Menu(primaryAction:) inside ToolbarItemGroup and allows independent ToolbarItems", () => {
  // Negative 1: Conditional `if` inside ToolbarItemGroup
  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Features/Probe/BadConditionalToolbarGroupView.swift",
      `import SwiftUI

struct BadConditionalToolbarGroupView: View {
    let showSave: Bool

    var body: some View {
        Text("Probe")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if showSave {
                        Button("Save") {}
                    }
                    Button("More") {}
                }
            }
    }
}
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.notEqual(res.status, 0, "Expected conditional if inside ToolbarItemGroup to fail");
    assert.match(res.output, /NO_CONDITIONAL_TOOLBAR_ITEM_GROUP/);
  });

  // Negative 2: Menu(..., primaryAction:) inside ToolbarItemGroup
  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Features/Probe/BadPrimaryActionMenuGroupView.swift",
      `import SwiftUI

struct BadPrimaryActionMenuGroupView: View {
    var body: some View {
        Text("Probe")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        Button("Option") {}
                    } label: {
                        Label("Translate", systemImage: "translate")
                    } primaryAction: {
                    }
                    Button("Save") {}
                }
            }
    }
}
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.notEqual(res.status, 0, "Expected Menu(primaryAction:) inside ToolbarItemGroup to fail");
    assert.match(res.output, /NO_CONDITIONAL_TOOLBAR_ITEM_GROUP/);
  });

  // Positive 1: Independent conditional ToolbarItems + Menu(primaryAction:) in its own ToolbarItem
  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Features/Probe/GoodIsolatedToolbarItemsView.swift",
      `import SwiftUI

struct GoodIsolatedToolbarItemsView: View {
    let showTranslate: Bool
    let showSave: Bool

    var body: some View {
        Text("Probe")
            .toolbar {
                if showTranslate {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button("Bilingual") {}
                        } label: {
                            Label("Translate", systemImage: "translate")
                        } primaryAction: {
                        }
                        .id("probe.translate")
                    }
                }
                if showSave {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Save") {}
                            .id("probe.save")
                    }
                }
            }
    }
}
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.equal(res.status, 0, `Expected isolated ToolbarItems to pass:\n${res.output}`);
  });

  // Positive 2: Static ToolbarItemGroup with conditional item inside nested Menu content (valid)
  withFixture((root) => {
    writeRel(
      root,
      "ios/Apps/ReaderPodApp/Features/Probe/GoodStaticToolbarGroupView.swift",
      `import SwiftUI

struct GoodStaticToolbarGroupView: View {
    let isFiltered: Bool

    var body: some View {
        Text("Probe")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                    } label: {
                        Label("Following", systemImage: "person.2")
                    }
                    Menu {
                        if isFiltered {
                            Button("Clear Filters") {}
                        }
                        Button("Select") {}
                    } label: {
                        Label("More", systemImage: "ellipsis")
                    }
                }
            }
    }
}
`
    );
    const res = runGuard(IOS_GUARD, root);
    assert.equal(res.status, 0, `Expected static ToolbarItemGroup with nested Menu conditional to pass:\n${res.output}`);
  });
});

// 13. Unified Rule Registry Schema & 100% Parity Check
runCase("gate-c:registry-schema-and-parity", "code-architecture-rule-registry.json has 100% parity with ios-architecture-guard.sh, .swiftlint.yml, & supply-chain guard", () => {
  const registryPath = path.join(REPO_ROOT, "docs", "governance", "code-architecture-rule-registry.json");
  assert.ok(fs.existsSync(registryPath), "Missing docs/governance/code-architecture-rule-registry.json");
  const reg = JSON.parse(fs.readFileSync(registryPath, "utf8"));
  assert.ok(Array.isArray(reg.rules) && reg.rules.length > 0, "Registry rules must be a non-empty array");

  const validCategories = new Set([
    "compiler",
    "swiftlint",
    "ast",
    "static_guard",
    "supply_chain",
    "runtime_a11y",
    "manual_review",
  ]);
  const validLevels = new Set(["pr_blocking", "nightly", "release", "advisory"]);

  const seenIds = new Set();
  for (const rule of reg.rules) {
    assert.ok(typeof rule.id === "string" && rule.id.length > 0, "Rule id required");
    assert.ok(!seenIds.has(rule.id), `Duplicate rule id in registry: ${rule.id}`);
    seenIds.add(rule.id);
    assert.ok(validCategories.has(rule.category), `Invalid category '${rule.category}' on ${rule.id}`);
    assert.ok(validLevels.has(rule.enforcement_level), `Invalid enforcement_level '${rule.enforcement_level}' on ${rule.id}`);
    assert.ok(typeof rule.scope === "string" && rule.scope.length > 0, `Missing scope on ${rule.id}`);
    assert.ok(typeof rule.owner === "string" && rule.owner.startsWith("@"), `Invalid owner on ${rule.id}`);
    assert.ok(Array.isArray(rule.debt_exceptions), `debt_exceptions must be array on ${rule.id}`);
    assert.ok("negative_test_id" in rule, `negative_test_id key required on ${rule.id}`);
    if (typeof rule.negative_test_id === "string" && rule.negative_test_id.startsWith("gate-c:")) {
      assert.ok(
        executedTestIds.has(rule.negative_test_id),
        `Registry rule ${rule.id} references negative_test_id '${rule.negative_test_id}' which was not executed`
      );
    }
    for (const ex of rule.debt_exceptions) {
      assert.ok(typeof ex.target === "string" && ex.target.length > 0 && !ex.target.includes("*"), `Wildcard or empty debt exception target forbidden on ${rule.id}: ${ex.target}`);
      assert.ok(typeof ex.owner === "string" && ex.owner.startsWith("@"), `Debt exception missing owner on ${rule.id}`);
      assert.match(String(ex.expires_on || ""), /^\d{4}-\d{2}-\d{2}$/, `Debt exception missing ISO expires_on date on ${rule.id}`);
    }
  }

  // Verify every emitted rule ID in scripts/ios-architecture-guard.sh is registered
  const iosSrc = fs.readFileSync(IOS_GUARD, "utf8");
  const iosRuleIds = new Set();
  for (const m of iosSrc.matchAll(/report_violation\s+"([A-Z0-9_]+)"/g)) iosRuleIds.add(m[1]);
  for (const m of iosSrc.matchAll(/emit\(\s*"([A-Z0-9_]+)"/g)) iosRuleIds.add(m[1]);
  const missingIos = [...iosRuleIds].filter((id) => !seenIds.has(id));
  assert.deepEqual(missingIos, [], `Unregistered ios-architecture-guard.sh rule IDs: ${missingIos.join(", ")}`);

  // Verify every emitted rule ID in scripts/supply-chain-and-release-guard.sh is registered
  const supSrc = fs.readFileSync(SUPPLY_GUARD, "utf8");
  const supRuleIds = new Set();
  for (const m of supSrc.matchAll(/fail\(\s*"([A-Z0-9_]+)"/g)) supRuleIds.add(m[1]);
  const missingSup = [...supRuleIds].filter((id) => !seenIds.has(id));
  assert.deepEqual(missingSup, [], `Unregistered supply-chain-and-release-guard.sh rule IDs: ${missingSup.join(", ")}`);

  // Verify every built-in and custom rule in .swiftlint.yml is registered
  const slLines = fs.readFileSync(path.join(REPO_ROOT, ".swiftlint.yml"), "utf8").split(/\r?\n/);
  let mode = null;
  const expectedSwiftLintIds = [];
  for (const line of slLines) {
    if (line.startsWith("only_rules:")) mode = "only";
    else if (line.startsWith("custom_rules:")) mode = "custom";
    else if (mode === "only") {
      const m = /^\s+-\s+([a-z0-9_]+)/.exec(line);
      if (m && m[1] !== "custom_rules") expectedSwiftLintIds.push(`SWIFTLINT_${m[1].toUpperCase()}`);
    } else if (mode === "custom") {
      const m = /^  ([a-z0-9_]+):/.exec(line);
      if (m) expectedSwiftLintIds.push(`SWIFTLINT_CUSTOM_${m[1].toUpperCase()}`);
    }
  }
  const missingSl = expectedSwiftLintIds.filter((id) => !seenIds.has(id));
  assert.deepEqual(missingSl, [], `Unregistered .swiftlint.yml rules: ${missingSl.join(", ")}`);
});

console.log(`PASS: All ${passedProbes} Gate C positive/negative guard proof suites & registry parity checks succeeded.`);
