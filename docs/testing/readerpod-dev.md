# ReaderPod Dev next to the App Store app

Use the **ReaderPodDev** scheme and its **Development** configuration for an
iPhone build that can coexist with the App Store app. Do not install a Debug,
Staging, or Release build of the ordinary ReaderPodApp scheme for this purpose:
those configurations still use the App Store bundle ID.

| | ReaderPod Dev | App Store |
|---|---|---|
| App | `app.readerpod.ios.dev` | `app.readerpod.ios` |
| Share extension | `app.readerpod.ios.dev.share` | `app.readerpod.ios.share` |
| App Group | `group.app.readerpod.dev.shared` | `group.app.readerpod.shared` |
| Clerk callback | `app.readerpod.ios.dev://callback` | `app.readerpod.ios://callback` |
| ReaderPod URLs | `readerpod-dev://` | `readerpod://` |

In the gitignored `ios/Config/Local.Development.xcconfig`, set the development
team, target-specific ReaderPod Dev profile names, the independently deployed
development HTTPS API, the Clerk **development** publishable key, and the
RevenueCat **Test Store** public key:

```xcconfig
DEVELOPMENT_TEAM =
READERPOD_DEV_APP_PROFILE =
READERPOD_DEV_SHARE_PROFILE =
READERPOD_DEV_API_BASE_URL =
READERPOD_DEV_CLERK_PUBLISHABLE_KEY =
READERPOD_DEV_REVENUECAT_TEST_STORE_KEY =
```

**Recommended host-level storage (multi-worktree safe):** Store
`Local.Development.xcconfig` (and optional `Local.Release.xcconfig`) once
outside any checkout under `${XDG_CONFIG_HOME:-$HOME/.config}/readerpod/`
(`chmod 700` directory, `chmod 600` files; keep other projects isolated under
`~/.config/<project>/`). Every managed `scripts/readerpod-xcodebuild.sh` build
and `--configure-xcode` run automatically copies missing gitignored files into
`<worktree>/ios/Config/` with `0600` permissions (preserving existing regular
worktree files and failing closed on symlinks or non-gitignored paths), so
worktrees stay disposable without losing signing or Dev/Release settings.
See [Xcode worktree build cache](../architecture/xcode-worktree-cache.md) for
the full hydration and shared CAS cap (`READERPOD_CAS_LIMIT_SIZE`, default
`15G`) contract.

Use `https:/$()/` for the HTTPS scheme in xcconfig files. The Dev API must
verify the Clerk development instance and use isolated storage. Sign in with
Apple and Google require the Dev app registered in that Clerk instance. Do
not substitute production configuration or real Apple subscriptions for
these requirements. Telemetry and the Gmail connection flow are disabled
for Dev; the latter's existing callback targets the App Store app.

Verify both signed bundle IDs and their group entitlements before installing.
Then read back both versions on the device. Test Store is for development UX
and fixtures; it does not certify an App Store purchase or a production
account entitlement.
