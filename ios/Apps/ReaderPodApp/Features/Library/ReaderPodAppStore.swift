import Foundation
import Observation
import ReaderPodCore
import SwiftUI
import UserNotifications

// MARK: - Main App Store

@MainActor
@Observable
public final class ReaderPodAppStore {
    public static let appGroupIdentifier = "group.app.readerpod.shared"
    public static weak var current: ReaderPodAppStore?
    private static let onboardingDefaultsKey = "readerpod.hasCompletedOnboarding"
    private static let seedVersionKey = "readerpod.seedVersion"
    private static let startTabDefaultsKey = "readerpod.customize.startTab"
    private static let readerThemeDefaultsKey = "readerpod.reader.theme"
    private static let legacyReaderThemeDefaultsKey = "readerpod.appearance.readerTheme"
    private static let readerFontFamilyDefaultsKey = "readerpod.reader.fontFamily"
    private static let readerChineseFontFamilyDefaultsKey = "readerpod.reader.chineseFontFamily"
    private static let readerFontSizeDefaultsKey = "readerpod.reader.fontSize"
    private static let readerLineSpacingDefaultsKey = "readerpod.reader.lineSpacing"
    private static let readerMarginWidthDefaultsKey = "readerpod.reader.marginWidth"
    private static let previewStyleDefaultsKey = "readerpod.library.previewStyle"
    private static let queueSortDefaultsKey = "readerpod.library.queueSort"
    private static let readingActivityTimestampsDefaultsKey = "readerpod.readingActivity.lastReadAt.v1"
    private static let getStartedDismissedDefaultsKey = "readerpod.getStartedDismissed"
    private static let saveFromPhoneDefaultsKey = "readerpod.hasEnabledSaveFromPhone"
    static let subscriptionsDefaultsKey = "readerpod.persisted.subscriptions.v1"
    private static let annotationsDefaultsKey = "readerpod.persisted.annotations.v1"
    private static let languagePreferencesDefaultsKey = "readerpod.persisted.languagePreferences.v1"
    internal nonisolated static let forwardingAliasDefaultsKey = "readerpod.forwarding.inboxAlias"
    private static let currentSeedVersion = 5

    private var isHydratingPersistedState: Bool = true

    public var isAuthenticated: Bool = LiveServicesManager.isSignedIn
    private(set) var productAccount: LiveServicesManager.ProductAccount? = LiveServicesManager.productAccount
    enum AccountSetupState: Equatable { case notStarted, checking, ready, needsRetry }
    private(set) var accountSetupState: AccountSetupState = .notStarted
    @ObservationIgnored private var accountSetupTask: Task<Bool, Never>?
    @ObservationIgnored private var accountSetupOperation: UUID?
    private var shareOpeningSession = UUID()
    private var previousPairedShareOpening: ReaderPodDatabase.ShareAccountOpening?
    var canUseCurrentProductAccount: Bool {
        guard hasCurrentProductAccount else { return false }
        return apiClient == nil || accountSetupState == .ready ||
            (isOfflineMode && currentPairedShareScopeMatchesPrevious)
    }
    var hasCurrentProductAccount: Bool {
        guard !discoverSessionClosing, isAuthenticated, let productAccount else { return false }
        return productAccount == LiveServicesManager.productAccount
    }
    public var hasCompletedOnboarding: Bool {
        didSet {
            UserDefaults.standard.set(hasCompletedOnboarding, forKey: Self.onboardingDefaultsKey)
        }
    }
    public var isProEntitled: Bool = false
    public var trialDaysRemaining: Int = 0
    public var isGetStartedDismissed: Bool = UserDefaults.standard.bool(forKey: "readerpod.getStartedDismissed") {
        didSet {
            UserDefaults.standard.set(isGetStartedDismissed, forKey: Self.getStartedDismissedDefaultsKey)
        }
    }
    public var hasEnabledSaveFromPhone: Bool = UserDefaults.standard.bool(forKey: "readerpod.hasEnabledSaveFromPhone") {
        didSet {
            UserDefaults.standard.set(hasEnabledSaveFromPhone, forKey: Self.saveFromPhoneDefaultsKey)
        }
    }
    public var hasEnabledSaveFromComputer: Bool = false
    private var activeSaveCount: Int = 0
    public var isAddingArticleToastVisible: Bool {
        activeSaveCount > 0
    }
    var connectionGenerations: [IntegrationTarget: UUID] = [:]
    public var shuffleSeed: UInt64 = 1

    public var selectedPrimaryTab: PrimaryDestination = .queue
    public var activeReaderDepth: Int = 0
    public var selectedSidebarDestination: SidebarDestination? = .primary(.queue)
    public var selectedArticleID: String? = nil
    /// Incremented whenever background artwork backfill updates `PodcastArtworkCache` so rows refresh immediately.
    public var artworkRevision: Int = 0

    public var previewStyle: ListPreviewStyle = .summary {
        didSet {
            guard !isHydratingPersistedState else { return }
            UserDefaults.standard.set(previewStyle.rawValue, forKey: Self.previewStyleDefaultsKey)
        }
    }
    public var queueSort: LibrarySortOption = .manual {
        didSet {
            guard !isHydratingPersistedState else { return }
            UserDefaults.standard.set(queueSort.rawValue, forKey: Self.queueSortDefaultsKey)
        }
    }
    public var queueFilter = LibraryFilterCriteria()
    public var inboxFilter = LibraryFilterCriteria()

    public var isPresentingSaveLinkSheet: Bool = false
    public var pendingPaywallNoticeItem: LibraryItemViewModel? = nil
    public var isPresentingProPaywall: Bool = false
    public var isPresentingSubscriptions: Bool = false
    public let sourceAddCoordinator = SourceAddCoordinator()
    public var isPresentingProfileSheet: Bool = false
    public var isPresentingOnboardingReplay: Bool = false
    public var isPresentingRootAudioSheet: Bool = false
    public var searchQuery: String = ""

    /// Tracked generation counter bumped on every `items` mutation so indexed readers
    /// retain SwiftUI `@Observable` invalidation without linearly scanning `items`.
    internal var itemsRevision: Int = 0
    @ObservationIgnored internal var indexedItemsRevision: Int? = nil
    @ObservationIgnored internal var itemIndexByID: [String: Int] = [:]
    @ObservationIgnored internal var itemIndicesByPublicStory: [String: [Int]] = [:]
    @ObservationIgnored internal var itemIDsByArticleID: [String: [String]] = [:]

    public var items: [LibraryItemViewModel] {
        didSet {
            itemsRevision &+= 1
        }
    }
    var feedWorkspace = FeedWorkspace()
    public var subscriptions: [FeedSubscriptionItem] {
        get { currentFeedLease == nil ? [] : feedWorkspace.rows }
        set { _ = updateFeedRows(newValue) }
    }
    public var isRefreshingFeeds: Bool = false
    public private(set) var undoSnapshot: LibraryUndoSnapshot?
    private struct UndoPlan {
        let owner: String?
        let field: LibraryStore.UndoField
        let rows: [LocalLibraryRecord]
        let offsets: [String: Int]
        let removedAnnotations: [ReaderAnnotation]
        let previousDates: [String: TimeInterval]
        var expectedDates: [String: TimeInterval] = [:]
        var applied: [String: LocalLibraryRecord] = [:]
        var cancelledLinks = CancelledLinkImports()
    }
    @ObservationIgnored private var undoPlan: UndoPlan?
    private var undoAutoDismissTask: Task<Void, Never>?
    public var bannerMessage: String?

    // MARK: - 002–007 Feature State (Live Edge/Cloud Discover)
    public var discoverCatalog: [DiscoverSectionModel] = []
    public var liveDiscoverSections: [LiveDiscoverSectionModel] = []
    #if DEBUG
    @ObservationIgnored var discoverPullProbe: (@MainActor () -> Void)?
    @ObservationIgnored var discoverSignalProbe: (@MainActor (String, String, String?) -> Void)?
    var discoverWireSubject: String? = "isolated-viewport-replay"
    @ObservationIgnored var discoverWireProbe: (@MainActor (URLRequest) -> DiscoverResult<LiveDiscoverFeedResponse>)?
    // Read-only transport test seam. A probe cannot create an owner, acquire
    // credentials, call a live API, or authorize any other reader operation.
    @ObservationIgnored var discoverProbeLease: (@MainActor () -> DiscoverRelatedSession?)?
    @ObservationIgnored var discoverFeedProbe: (@MainActor (Bool) -> DiscoverResult<LiveDiscoverFeedResponse>)?
    #endif
    public var discoverRankingEngine: String? = nil
    public var isLoadingDiscover: Bool = false
    private(set) var discoverReloadIssue: DiscoverReloadIssue?
    public var discoverErrorMessage: String? {
        discoverReloadIssue?.message(showingLast: !visibleLiveDiscoverSections.isEmpty)
    }
    enum DiscoverAvailability: Equatable {
        case normal, selectionEnded, insufficientDiversity, signInRequired, accessRestricted
    }
    private(set) var discoverAvailability: DiscoverAvailability = .normal
    var needsFirstDiscoverLoad: Bool {
        discoverAvailability == .normal && liveDiscoverSections.isEmpty &&
            !canAdvanceDiscover && !requestingDiscover && discoverErrorMessage == nil
    }
    private(set) var discoverAccountID: String? = LiveServicesManager.currentUserID
    private var discoverSessionClosing = false
    private var pendingDiscoverFeed: DiscoverTicket?
    private var nextDiscoverSelection: DiscoverAdvance?
    // Opaque cursors are compared as bytes, never parsed as positions.
    // A cycle invalidates this traversal instead of hiding a missing page.
    private var discoverScanTokens: Set<String> = []
    private struct FailedDiscoverAdvance {
        let advance: DiscoverAdvance
        let trial: DiscoverTrialPull?
        let epoch: UUID
    }
    private var failedDiscoverAdvance: FailedDiscoverAdvance?
    private var discoverScanID: UUID?
    @ObservationIgnored private var discoverScanTask: Task<Void, Never>?
    var findingDiscoverSelection: Bool { discoverScanID != nil }
    var discoverContinuationIsManual: Bool { nextDiscoverSelection?.requiresExplicitAdvance == true }
    private struct TrialSnapshot {
        let scope: DiscoverScope
        let generation: UUID
        let issued: DiscoverIssuedViewport
        var visible: Set<String> = []
    }
    private var discoverTrialSnapshot: TrialSnapshot?
    // No card, cursor, or local visibility guesses survive a rollover. This
    // stores only the exact previously submitted subset of one signed window.
    private struct UnacknowledgedViewport {
        let session: UUID
        let pull: DiscoverTrialPull
    }
    private var unacknowledgedViewport: UnacknowledgedViewport?
    #if DEBUG
    // Unit and mounted isolated fixture only. Never populated from app headers,
    // local preferences or launch arguments. Production membership remains off.
    @ObservationIgnored var discoverTrialFixtureScope: DiscoverScope?
    #endif
    private func trialFixtureMatches(_ scope: DiscoverScope) -> Bool {
        #if DEBUG
        return scope.ownerID != nil && scope == discoverTrialFixtureScope
        #else
        return false
        #endif
    }
    var discoverTrialViewport: DiscoverTrialViewport? {
        let scope = discoverScope
        guard let snapshot = discoverTrialSnapshot,
              snapshot.scope == scope, !discoverSessionClosing else { return nil }
        return DiscoverTrialViewport(generation: snapshot.generation) { [weak self] id, generation in
            self?.recordDiscoverTrialVisible(cardID: id, generation: generation)
        }
    }
    private func recordDiscoverTrialVisible(cardID: String, generation: UUID) {
        let scope = discoverScope
        guard !discoverSessionClosing,
              let snapshot = discoverTrialSnapshot, snapshot.scope == scope,
              snapshot.generation == generation,
              let tag = snapshot.issued.tags[cardID], !snapshot.visible.contains(tag) else { return }
        discoverTrialSnapshot?.visible.insert(tag)
    }
    #if DEBUG
    /// No IDs or tags exposed outside the in-memory UI fixture.
    var syntheticViewportCount: Int? {
        guard discoverWireProbe != nil, apiClient == nil, LiveServicesManager.currentUserID == nil,
              let snapshot = discoverTrialSnapshot, snapshot.scope == discoverScope else { return nil }
        return snapshot.visible.count
    }
    var syntheticViewportSuffixes: String? {
        guard syntheticViewportCount != nil, let snapshot = discoverTrialSnapshot else { return nil }
        return snapshot.visible.sorted().map { String($0.suffix(2)) }.joined(separator: ",")
    }
    #endif
    var canAdvanceDiscover: Bool {
        guard let nextDiscoverSelection else { return false }
        return nextDiscoverSelection.scope == discoverScope && !discoverSessionClosing
    }
    var requestingDiscover: Bool {
        pendingDiscoverFeed != nil || pendingDiscoverPreference != nil || findingDiscoverSelection
    }
    private var pendingDiscoverPreference: DiscoverTicket?
    private var activePresentation: DiscoverPresentation?

    var canShowCurrentDiscoverPresentation: Bool {
        guard !discoverSessionClosing else { return false }
        guard let activePresentation else { return true }
        let scope = discoverScope
        return activePresentation.scope == scope && isAuthenticated == (scope.ownerID != nil)
    }
    private(set) var discoverPreference: Bool?
    private(set) var discoverPreferenceError: String?
    private(set) var discoverReserve: [DiscoverCardItem] = []
    var changingDiscoverPreference: Bool { pendingDiscoverPreference != nil }
    public var personalizationEnabled: Bool { isAuthenticated && discoverPreference != false }
    var discoverHidden = DiscoverHiddenItems()
    @ObservationIgnored var discoverCommandTask: Task<Void, Never>?

    public var appearance = ReaderAppearanceSettings() {
        didSet {
            guard !isHydratingPersistedState else { return }
            persistAppearance()
        }
    }
    public var lastReadTimestamps: [String: TimeInterval] = [:] {
        didSet {
            guard !isHydratingPersistedState else { return }
            persistReadingActivityTimestamps()
        }
    }
    public var languagePreferences = LanguageAudioPreferences() {
        didSet {
            guard !isHydratingPersistedState else { return }
            persistLanguagePreferences()
        }
    }
    /// Tracked generation counter bumped on every `annotations` mutation so O(1) lookup helpers
    /// notify SwiftUI views while reading from `@ObservationIgnored` indexes.
    internal var annotationsRevision: Int = 0
    @ObservationIgnored internal var indexedAnnotationsRevision: Int? = nil
    @ObservationIgnored internal var indexedAnnotationsItemsRevision: Int? = nil
    @ObservationIgnored internal var annotationsByItemID: [String: [ReaderAnnotation]] = [:]
    @ObservationIgnored internal var annotationsByItemAndLocator: [String: [String: [ReaderAnnotation]]] = [:]

    public var annotations: [ReaderAnnotation] = [] {
        didSet {
            annotationsRevision &+= 1
            guard !isHydratingPersistedState else { return }
            persistAnnotations()
        }
    }
    let speechModelRouting = SpeechModelRouting()
    let episodeTranscripts = EpisodeTranscriptCoordinator()
    public var audioPlayer = AudioPlayerController()
    public var folioThreads: [String: [FolioMessage]] = [:]
    public var isOfflineMode: Bool = false {
        didSet {
            guard oldValue != isOfflineMode, apiClient != nil else { return }
            if isOfflineMode, canUseCurrentProductAccount {
                try? publishSignedShareOpening()
                reloadFromDatabase()
            } else if !canUseCurrentProductAccount {
                clearLibraryPresentation()
            }
        }
    }
    public var pendingJumpLocatorID: String? = nil

    public var newsletterForwardingAddress: String = ""
    public var lastExportStatusMessage: String? = nil
    public var isSpotlightIndexingEnabled: Bool = false
    public var includePrivateSpotlightContent: Bool = false
    public var isUpdatingSpotlightIndex: Bool = false
    public var spotlightStatusMessage: String? = nil

    public nonisolated static func generateForwardingAlias() -> String {
        let raw = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return String(raw.prefix(8))
    }

    public nonisolated static func loadOrCreateForwardingAddress() -> String {
        // Do not reveal or adopt the legacy device-global alias as an
        // account property. A future owner-issued receipt can supply it.
        ""
    }

    private let database: ReaderPodDatabase?
    let libraryStore: LibraryStore?
    @ObservationIgnored var libraryPull = LibraryPullSession()
    @ObservationIgnored var discoverSaveBindings: [String: DiscoverSaveBinding] = [:]
    @ObservationIgnored var discoverSaveRetryTask: Task<Void, Never>?
    var discoverSaveNotice: String?
    var discoverLinkChoices: [DiscoverLinkChoice] = []
    var discoverBookmarkIDs: Set<String> = []
    var discoverGuardedBodyIDs: Set<String> = []
    private var pausedSharedLinks = [String: RetryableSharedLink]()
    private(set) var retryingSharedLinks = Set<String>()
    var discoverSaveCanRetry = false
    var discoverSaveSyncBusy = false
    @ObservationIgnored var libraryRestoreTask: Task<Bool, Never>?
    @ObservationIgnored var libraryRestoreID: UUID?
    @ObservationIgnored var libraryWriteTask: Task<Void, Never>?
    @ObservationIgnored var libraryBodyRequests: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var hiddenLibraryAnnotations: [ReaderAnnotation] = []
    @ObservationIgnored private var annotationScope: LibraryScope?
    public private(set) var hasUnverifiedDeviceSaves = false

    /// A live authenticated subject, an explicit device library, or a
    /// transitional/locked state with no authority. Never fall back to
    /// device records while an account is unresolved.
    var localLibraryScope: LibraryScope? {
        guard !discoverSessionClosing, !AppleSessionBoundary.shared.locked else { return nil }
        if isAuthenticated {
            // Search indexing is optional, not an authentication source.
            // A mounted API must have a current identity and the same live
            // reading session. A nil Spotlight identity cannot veto it.
            if apiClient != nil {
                guard canUseCurrentProductAccount,
                      let current = ReadingProjection.ownerKey(productAccount?.subject),
                      signedReadingOwner == current else { return nil }
                return .account(current)
            }
            guard let owner = ReadingProjection.ownerKey(activeSpotlightAccountID) else { return nil }
            return .account(owner)
        }
        // Device-only repositories still exist for isolated component tests,
        // not as a signed-out product or a source for account adoption.
        guard apiClient == nil, LiveServicesManager.currentUserID == nil,
              activeSpotlightAccountID == nil else { return nil }
        return .device
    }

    func isVisibleLibraryItem(_ item: LibraryItemViewModel) -> Bool {
        localLibraryScope?.permits(item.readOwnerKey, revision: item.readRevision) == true
    }

    struct OriginalPDFSelection: Equatable {
        let edition: ReadSelection.Edition
        let canonicalURL: String
    }

    /// A local Files original belongs to a live owner and the exact saved edition, not the URL alone.
    func originalPDFSelection(_ item: LibraryItemViewModel) -> OriginalPDFSelection? {
        guard let owner = localLibraryScope?.owner,
              item.readOwnerKey == owner,
              let current = items.first(where: { $0.id == item.id }),
              current.articleID == item.articleID, current.contentVersion == item.contentVersion,
              current.canonicalURL == item.canonicalURL, current.readOwnerKey == owner,
              current.sourceType == .pdf, current.savedVia == .fileImport, current.accessState == .authorizedFull,
              current.canonicalURL.hasPrefix("readerpod://local-pdf/"),
              let edition = ReadSelection(current, epoch: discoverSessionEpoch)?.edition
        else { return nil }
        return .init(edition: edition, canonicalURL: current.canonicalURL)
    }

    func originalPDFURL(_ selection: OriginalPDFSelection) -> URL? {
        guard let owner = selection.edition.owner,
              selection.edition.epoch == discoverSessionEpoch,
              let item = items.first(where: { $0.id == selection.edition.itemID }),
              originalPDFSelection(item) == selection
        else { return nil }
        return LocalDocumentParser.localOriginalURL(forCanonicalURL: selection.canonicalURL, owner: owner)
    }
    var libraryAnchorConflicts: [LibraryAnchorDraft] = []
    var libraryDeletionHold: Set<String> {
        guard let plan = undoPlan, plan.field == .deletion else { return [] }
        return Set(plan.rows.map(\.id))
    }
    private let apiBaseURL: URL?
    private let authTokenProvider: (any AuthTokenProvider)?
    let apiClient: ReaderPodAPIClient?
    private let syncEngine: OfflineImportSyncEngine?
    internal let spotlightIndexService: CoreSpotlightIndexService
    @ObservationIgnored internal let spotlightAccountIDProvider: @MainActor () -> String?
    @ObservationIgnored internal var lastReconciledSpotlightAccountID: String? = nil
    @ObservationIgnored internal var activeSpotlightOperationCount: Int = 0
    @ObservationIgnored internal var spotlightPreferenceMutationVersion: Int = 0
    private var isHealingIncompleteQueueItems: Bool = false
    private var healQueueAttemptedItemIDs: Set<String> = []
    private var mediaHealAttemptedItemIDs: Set<String> = []
    private var avatarHydrationAttemptedItemIDs: Set<String> = []
    private var podcastArtworkAttemptedItemIDs: Set<String> = []

    public init(
        database: ReaderPodDatabase? = nil,
        seedItems: [LibraryItemViewModel] = [],
        subscriptions: [FeedSubscriptionItem] = [],
        apiBaseURL: URL? = LiveServicesManager.apiBaseURL,
        authTokenProvider: (any AuthTokenProvider)? = nil,
        overrideOnboardingCompleted: Bool? = nil,
        spotlightIndexService: CoreSpotlightIndexService = .shared,
        spotlightAccountIDProvider: (@MainActor () -> String?)? = nil
    ) {
        let resolvedDatabase = database ?? Self.openPersistentDatabase()
        self.database = resolvedDatabase
        self.libraryStore = resolvedDatabase.map { LibraryStore(database: $0) }
        self.apiBaseURL = apiBaseURL
        self.authTokenProvider = authTokenProvider
        self.spotlightIndexService = spotlightIndexService
        self.spotlightAccountIDProvider = spotlightAccountIDProvider ?? { LiveServicesManager.currentUserID }
        if spotlightIndexService === CoreSpotlightIndexService.shared {
            self.isSpotlightIndexingEnabled = UserDefaults.standard.bool(
                forKey: SpotlightPrivacySettings.enabledDefaultsKey
            )
            self.includePrivateSpotlightContent = UserDefaults.standard.bool(
                forKey: SpotlightPrivacySettings.includePrivateContentDefaultsKey
            )
        }
        if let apiBaseURL {
            let client = ReaderPodAPIClient(
                baseURL: apiBaseURL,
                tokenProvider: authTokenProvider ?? StaticAuthTokenProvider(token: nil),
                requireAuthToken: true
            )
            self.apiClient = client
            self.syncEngine = resolvedDatabase.map { OfflineImportSyncEngine(database: $0, apiClient: client) }
        } else {
            self.apiClient = nil
            self.syncEngine = nil
        }
        self.hasCompletedOnboarding = overrideOnboardingCompleted
            ?? UserDefaults.standard.bool(forKey: Self.onboardingDefaultsKey)

        if apiBaseURL != nil { previousPairedShareOpening = try? resolvedDatabase?.signedShareOpening() }
        self.annotations = []
        let persistedLanguagePrefs = Self.loadPersistedLanguagePreferences()
        var initialLanguagePrefs = persistedLanguagePrefs ?? LanguageAudioPreferences()
        if LanguagePreferences.shared.followsSystemLanguage || persistedLanguagePrefs == nil {
            let resolvedLanguage = LanguagePreferences.shared.preferredReadingLanguage
            initialLanguagePrefs.preferredReadLanguage = resolvedLanguage
            if persistedLanguagePrefs == nil {
                initialLanguagePrefs.preferredAudioLanguage = resolvedLanguage
            }
            self.languagePreferences = initialLanguagePrefs
        } else {
            self.languagePreferences = initialLanguagePrefs
            LanguagePreferences.shared.preferredReadingLanguage = initialLanguagePrefs.preferredReadLanguage
        }
        self.items = []
        if let savedStartTab = UserDefaults.standard.string(forKey: Self.startTabDefaultsKey),
           let destination = PrimaryDestination(rawValue: savedStartTab) {
            self.selectedPrimaryTab = destination
            self.selectedSidebarDestination = .primary(destination)
        }
        self.appearance = Self.loadPersistedAppearance()
        if let savedPreviewRaw = UserDefaults.standard.string(forKey: Self.previewStyleDefaultsKey),
           let savedPreview = ListPreviewStyle(rawValue: savedPreviewRaw) {
            self.previewStyle = savedPreview
        }
        if let savedSortRaw = UserDefaults.standard.string(forKey: Self.queueSortDefaultsKey),
           let savedSort = LibrarySortOption(rawValue: savedSortRaw) {
            self.queueSort = savedSort
        }
        self.lastReadTimestamps = Self.loadPersistedReadingActivityTimestamps()

        loadOrSeedFromDatabase(seedItems: seedItems)
        scopeLibraryAnnotations()
        loadFeedWorkspace(seed: subscriptions)
        normalizePersistedAuthors()
        deduplicateLibraryItems()
        self.isHydratingPersistedState = false
        if apiBaseURL != nil {
            if database == nil {
                Self.current = self
            } else if Self.current == nil {
                Self.current = self
            }
        }
    }

    /// Convenience factory for SwiftUI previews and isolated tests using an in-memory SQLite database.
    public static func previewStore() -> ReaderPodAppStore {
        ReaderPodAppStore(
            database: try? ReaderPodDatabase.inMemory(),
            overrideOnboardingCompleted: true
        )
    }

    #if DEBUG
    /// Ensures `--acceptance-screen queue` UI & performance tests always start with a ready,
    /// unread Queue article row (without persisting legacy stubs to SQLite) even on a fresh
    /// simulator or if prior acceptance/fuzz tests mutated Queue state or failed live network extraction.
    public func ensureDeterministicAcceptanceQueueItemIfNeeded() {
        queueFilter.reset()
        queueSort = .manual
        let hasReadyUnreadQueueItem = items.contains { item in
            item.state == .queue
                && !item.isCompleted
                && !item.isTranscriptItem
                && item.importStatus == "ready"
                && item.blocks.count >= 4
        }
        guard !hasReadyUnreadQueueItem,
              var fallback = Self.sampleItems.first(where: {
                  $0.state == .queue && !$0.isCompleted && !$0.isTranscriptItem
              }) else {
            return
        }
        let topOrder = items.filter { $0.state == .queue }.map(\.queueOrder).min() ?? 1000.0
        fallback.queueOrder = topOrder - 100.0
        fallback.savedAt = Date()
        fallback.isPinned = false
        items.removeAll { $0.id == fallback.id }
        items.insert(fallback, at: 0)
    }
    #endif

    public static func openPersistentDatabase() -> ReaderPodDatabase? {
        if let sharedDB = try? ReaderPodDatabase.appGroup(identifier: appGroupIdentifier) {
            return sharedDB
        }
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let fallbackURL = appSupport
                .appendingPathComponent("ReaderPod", isDirectory: true)
                .appendingPathComponent("readerpod.sqlite", isDirectory: false)
            if let fallbackDB = try? ReaderPodDatabase.atPath(fallbackURL.path) {
                return fallbackDB
            }
        }
        return try? ReaderPodDatabase.inMemory()
    }

    private func resetAccountSetup() {
        accountSetupTask?.cancel()
        accountSetupTask = nil
        accountSetupOperation = nil
        accountSetupState = .notStarted
    }

    @discardableResult
    func initializeProductAccount(retrying: Bool = false) async -> Bool {
        guard hasCurrentProductAccount, let identity = productAccount,
              let apiClient, !isOfflineMode, !Task.isCancelled else { return false }
        if accountSetupState == .ready { return true }
        if let existing = accountSetupTask { return await existing.value }
        guard accountSetupState != .needsRetry || retrying else { return false }
        let operation = UUID()
        accountSetupOperation = operation
        accountSetupState = .checking
        let task = Task { @MainActor [weak self] in
            guard let self else { return false }
            defer {
                if self.accountSetupOperation == operation { self.accountSetupTask = nil }
            }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && !self.isOfflineMode && self.hasCurrentProductAccount &&
                    self.productAccount == identity && self.accountSetupOperation == operation
            }
            do {
                let client = try await apiClient.authorizedSnapshot()
                guard isCurrent() else {
                    if self.accountSetupOperation == operation && self.isOfflineMode {
                        self.accountSetupState = .notStarted
                    }
                    return false
                }
                try await client.initializeProductAccount()
                guard isCurrent() else {
                    if self.accountSetupOperation == operation && self.isOfflineMode {
                        self.accountSetupState = .notStarted
                    }
                    return false
                }
                self.accountSetupState = .ready
                try? self.publishSignedShareOpening()
                self.reloadFromDatabase()
                return true
            } catch {
                if isCurrent() { self.accountSetupState = .needsRetry }
                else if self.accountSetupOperation == operation && self.isOfflineMode {
                    self.accountSetupState = .notStarted
                }
                return false
            }
        }
        accountSetupTask = task
        return await task.value
    }

    public func reconcileAuthenticationState() {
        guard !discoverSessionClosing else { return }
        LiveServicesManager.configureIfNeeded()
        let account = LiveServicesManager.productAccount
        let previousAccountID = lastReconciledSpotlightAccountID
        let changedProductAccount = productAccount != account
        if changedProductAccount {
            if productAccount != nil { previousPairedShareOpening = nil }
            resetAccountSetup()
            // Close the cross-process routing slot before publishing a new
            // account or doing slower in-memory cleanup on this actor.
            if apiClient != nil { try? database?.setShareRecipient(nil) }
            shareOpeningSession = UUID()
            resetDiscoverSession()
            clearLibraryPresentation()
            ReaderCloudSharing.shared.reset()
        }
        productAccount = account
        let signedIn = account != nil
        isAuthenticated = signedIn
        if changedProductAccount || !signedIn { ReaderPodDailyReminderScheduler.clearAccountReminder() }
        if !LiveServicesManager.billingIdentityIsCurrent { isProEntitled = false }
        try? publishSignedShareOpening()
        reconcileDiscoverAccount()
        if signedIn {
            if let email = LiveServicesManager.currentUserEmail?.trimmingCharacters(in: .whitespacesAndNewlines),
               !email.isEmpty {
                UserDefaults.standard.set(email, forKey: "readerpod.account.email")
            }
        } else {
            UserDefaults.standard.removeObject(forKey: "readerpod.account.email")
        }
        let currentAccountID = signedIn ? activeSpotlightAccountID : nil
        lastReconciledSpotlightAccountID = currentAccountID
        scheduleSpotlightAccountReconciliation(
            previousAccountID: previousAccountID,
            currentAccountID: currentAccountID,
            isAuthorized: isAuthorizedForSpotlight
        )
    }

    public func completeSignIn() {
        reconcileAuthenticationState()
        guard hasCurrentProductAccount else { return }
        NotificationCenter.default.post(
            name: Notification.Name("app.readerpod.authDidChange"),
            object: nil
        )
        Task { [weak self] in
            await self?.refreshFromCloud()
        }
    }

    public func completeOnboarding() {
        guard hasCurrentProductAccount || apiClient == nil else { return }
        hasCompletedOnboarding = true
        isPresentingOnboardingReplay = false
        reconcileAuthenticationState()
        Task { [weak self] in
            await self?.refreshFromCloud()
        }
    }

    public func signOut() async {
        guard !discoverSessionClosing else { return }
        if let scope = localLibraryScope, scope.owner != nil { closeConnections(in: scope) }
        discoverSessionClosing = true
        resetAccountSetup()
        productAccount = nil
        ReaderPodDailyReminderScheduler.clearAccountReminder()
        shareOpeningSession = UUID()
        previousPairedShareOpening = nil
        try? database?.setShareRecipient(nil)
        resetDiscoverSession()
        clearLibraryPresentation()
        defer {
            discoverSessionClosing = false
            reconcileAuthenticationState()
            if annotationScope == nil { reloadFromDatabase() }
        }
        let previousAccountID = lastReconciledSpotlightAccountID ?? activeSpotlightAccountID
        lastReconciledSpotlightAccountID = nil
        // Purge only the old local OS search domain without waiting on an
        // unrelated network/SDK billing transition.
        async let clearedOldSpotlight = spotlightIndexService.handleSignOut(previousAccountID: previousAccountID)
        await LiveServicesManager.signOut()
        _ = await clearedOldSpotlight
        guard LiveServicesManager.currentUserID == nil else { return }
        isAuthenticated = false
        isProEntitled = false
        hasCompletedOnboarding = false
        spotlightPreferenceMutationVersion &+= 1
        isSpotlightIndexingEnabled = false
        includePrivateSpotlightContent = false
        spotlightStatusMessage = nil
        _ = await spotlightIndexService.updateSettings(
            SpotlightPrivacySettings(
                isSpotlightIndexingEnabled: false,
                includePrivateNewslettersAndDocs: false
            ),
            activeAccountID: nil,
            isAuthorized: false,
            currentCandidates: []
        )
        guard LiveServicesManager.currentUserID == nil else { return }
        lastReadTimestamps = [:]
        selectedArticleID = nil

        let credentialKeys: [IntegrationCredentialKey] = [
            .gmailAccessToken,
            .gmailRefreshToken,
            .gmailAccountEmail,
            .gmailTokenExpiresAt,
            .readwiseToken
        ]
        for key in credentialKeys {
            IntegrationCredentialStore.delete(key)
        }
        IntegrationsService.setGmailSessionExpired(false)

        let defaults = UserDefaults.standard

        defaults.removeObject(forKey: Self.readingActivityTimestampsDefaultsKey)
        defaults.removeObject(forKey: "readerpod.gmail.followedSendersJSON")
        defaults.removeObject(forKey: "readerpod.gmail.lastSyncTimestamp")
        defaults.removeObject(forKey: "readerpod.gmail.lastSyncCount")
        newsletterForwardingAddress = ""

        clearLocalCachesAndNotifications()

        NotificationCenter.default.post(
            name: Notification.Name("app.readerpod.gmailAuthDidChange"),
            object: nil
        )
        NotificationCenter.default.post(
            name: Notification.Name("app.readerpod.authDidChange"),
            object: nil
        )
    }

    /// Discard presentation only. Neither sign-out nor a rejected session
    /// authorizes deletion or migration of anyone's device data.
    private func clearLibraryPresentation() {
        let hydrating = isHydratingPersistedState
        isHydratingPersistedState = true
        defer { isHydratingPersistedState = hydrating }
        audioPlayer.stop()
        ReaderPodDailyReminderScheduler.clearAccountReminder()
        dismissUndo()
        items.removeAll()
        annotationScope = nil
        feedWorkspace = FeedWorkspace()
        isRefreshingFeeds = false
        isPresentingSubscriptions = false
        hiddenLibraryAnnotations.removeAll()
        annotations.removeAll()
        annotationsByItemID.removeAll()
        annotationsByItemAndLocator.removeAll()
        libraryAnchorConflicts.removeAll()
        discoverSaveBindings.removeAll()
        discoverLinkChoices.removeAll()
        discoverBookmarkIDs.removeAll()
        discoverGuardedBodyIDs.removeAll()
        pausedSharedLinks.removeAll()
        retryingSharedLinks.removeAll()
        hasUnverifiedDeviceSaves = false
        folioThreads.removeAll()
        pendingPaywallNoticeItem = nil
        searchQuery = ""
        pendingJumpLocatorID = nil
        selectedArticleID = nil
        queueFilter.reset()
        inboxFilter.reset()
        bannerMessage = nil
        ArticleDocumentProjectionCache.shared.clearAll()
        LiveTranslationCache.shared.clearAll()
        ArticleAISummaryCache.shared.clearAll()
        RemoteVoiceCatalog.shared.resetAccountCatalog()
        AuthorDirectory.clearCache()
        AuthorAvatarCache.clearMemoryCache()
        RemoteImageCache.shared.clearMemoryCache()
    }

    /// Must execute synchronously while the verified signed lease still
    /// exists. A failed transaction retains the receipt and permits retry.
    internal func eraseVerifiedAccountLibrary(owner: String) throws {
        guard localLibraryScope == .account(owner), signedReadingOwner == owner,
              let database else { throw LibrarySyncError.staleCommit }
        try database.eraseVerifiedLibrary(owner: owner) {
            guard let root = LocalDocumentParser.storedOriginalDirectory() else {
                throw LocalDocumentOriginal.Failure.invalidLocation
            }
            try LocalDocumentOriginal.erase(owner: owner, root: root)
        }
        closeConnections(in: .account(owner))
        clearLibraryPresentation()
    }

    public func persistAppearance() {
        let defaults = UserDefaults.standard
        defaults.set(appearance.theme.rawValue, forKey: Self.readerThemeDefaultsKey)
        defaults.set(appearance.theme.rawValue, forKey: Self.legacyReaderThemeDefaultsKey)
        defaults.set(appearance.fontFamily.rawValue, forKey: Self.readerFontFamilyDefaultsKey)
        defaults.set(appearance.chineseFontFamily.rawValue, forKey: Self.readerChineseFontFamilyDefaultsKey)
        defaults.set(appearance.fontSize, forKey: Self.readerFontSizeDefaultsKey)
        defaults.set(appearance.lineSpacing, forKey: Self.readerLineSpacingDefaultsKey)
        defaults.set(appearance.marginWidth.rawValue, forKey: Self.readerMarginWidthDefaultsKey)
    }

    public func syncThemeForSystemColorScheme(_ scheme: ColorScheme) {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: "readerpod.reader.themeExplicitOverride") else { return }
        let themeMode = defaults.string(forKey: "readerpod.appearance.appTheme") ?? "system"
        guard themeMode == "system" else { return }
        let resolved: ReaderTheme
        if scheme == .dark {
            let darkID = defaults.string(forKey: "readerpod.appearance.darkInterfaceColor") ?? "carbon"
            switch darkID {
            case "black": resolved = .pureBlack
            case "winter": resolved = .winter
            case "forest": resolved = .forest
            default: resolved = .carbon
            }
        } else {
            let lightID = defaults.string(forKey: "readerpod.appearance.lightInterfaceColor") ?? "white"
            switch lightID {
            case "sepia": resolved = .sepia
            case "dawn": resolved = .dawn
            case "paper": resolved = .paper
            default: resolved = .light
            }
        }
        if appearance.theme != resolved {
            appearance.theme = resolved
        }
    }

    private var readingDeliveryEpoch: UUID?
    private var recentlyReadOwner: String?
    private var recentlyReadToken: String?
    private var recentlyReadCursor: Int64?
    private var recentlyReadTaskID: UUID?
    private var recentlyReadRows: [RecentReadEntry] = []
    // Confirmed private preview receipts only bridge an already-rendered
    // selection and the next signed scan. Do not turn them into a forever
    // blacklist if another device subsequently marks the article unread.
    private var completedPreviews: [String: String] = [:]
    private var discoverReadWindow = DiscoverReadWindow()
    private(set) var recentReadingError: String?
    private(set) var readingSyncPending = false
    private(set) var readingConfirmationNeeded = false

    var signedReadingOwner: String? { ReadingProjection.ownerKey(discoverSignalSession?.ownerID) }
    var readingEpoch: UUID? { discoverSignalSession?.epoch }
    var recentReadingRows: [RecentReadEntry] {
        guard let owner = signedReadingOwner, recentlyReadOwner == owner else { return [] }
        return recentlyReadRows
    }
    var isLoadingRecentReading: Bool { recentlyReadTaskID != nil }
    var hasMoreRecentReading: Bool { recentlyReadToken != nil }
    var currentCompletedKeys: Set<String> {
        let saved = DiscoverProjection.completedKeys(items, ownerKey: signedReadingOwner)
        guard signedReadingOwner != nil else { return saved }
        return saved.union(completedPreviews.keys)
    }

    var currentHomeExclusions: Set<String> {
        guard let owner = signedReadingOwner, let epoch = readingEpoch else { return currentCompletedKeys }
        return currentCompletedKeys.union(discoverReadWindow.exclusions(for: owner, epoch: epoch, items: items))
    }

    func recentItem(for row: RecentReadEntry) -> LibraryItemViewModel? {
        guard let owner = signedReadingOwner, owner == recentlyReadOwner, let id = row.libraryItemID else { return nil }
        return items.first { $0.id == id && $0.articleID == row.articleID && $0.readOwnerKey == owner }
    }

    func reloadRecentReading(next: Bool = false) async {
        guard let lease = discoverSignalSession, let owner = ReadingProjection.ownerKey(lease.ownerID),
              let apiClient, !next || recentlyReadToken != nil else { return }
        let requestID = UUID()
        recentlyReadTaskID = requestID
        defer { if recentlyReadTaskID == requestID { recentlyReadTaskID = nil } }
        let token = next ? recentlyReadToken : nil
        let cursor = recentlyReadCursor
        func isCurrent() -> Bool {
            !Task.isCancelled && discoverSignalSession == lease && recentlyReadTaskID == requestID
        }
        do {
            let pinned = try await apiClient.authorizedSnapshot()
            guard isCurrent() else { return }
            var appending = next
            let page: RecentReadPage
            do {
                page = try await pinned.recentReading(after: token)
            } catch is RecentReadingWindowChanged {
                // This one typed continuation is no longer a grant. Forget any
                // old links before the only permitted fresh first-page request.
                guard isCurrent(), next, recentlyReadOwner == owner, token == recentlyReadToken else { return }
                recentlyReadRows = []
                recentlyReadToken = nil
                recentlyReadCursor = nil
                appending = false
                page = try await pinned.recentReading()
            }
            guard isCurrent() else { return }
            if appending {
                guard recentlyReadOwner == owner, cursor == page.cursor,
                      Set(recentlyReadRows.map(\.articleID)).isDisjoint(with: page.items.map(\.articleID)) else {
                    throw ReaderPodAPIError.decodingFailed("History changed")
                }
                recentlyReadRows.append(contentsOf: page.items)
            } else {
                recentlyReadRows = page.items
            }
            recentlyReadCursor = page.cursor
            recentlyReadOwner = owner
            recentlyReadToken = page.next
            recentReadingError = nil
        } catch {
            guard isCurrent() else { return }
            // A previous permission or a stale link isn't a grant to reopen.
            recentlyReadRows = []
            recentlyReadToken = nil
            recentlyReadCursor = nil
            recentReadingError = "Couldn’t confirm reading history. Refresh to try again."
        }
    }

    private func clearReadingPresentation() {
        recentlyReadOwner = nil
        recentlyReadRows = []
        recentlyReadToken = nil
        recentlyReadCursor = nil
        recentlyReadTaskID = nil
        completedPreviews.removeAll()
        discoverReadWindow = DiscoverReadWindow()
        readingDeliveryEpoch = nil
        readingSyncPending = false
        readingConfirmationNeeded = false
        recentReadingError = nil
    }

    func submitReadingVisit(_ visit: ForegroundReadingVisit, duration: Int, completed: Bool) {
        let work = visit.work
        guard let owner = signedReadingOwner, let libraryStore, work.owner == owner,
              work.epoch == readingEpoch else { return }
        let command: ReadingIntent?
        if let url = work.previewURL {
            guard !items.contains(where: {
                $0.readOwnerKey == owner && $0.readRevision != nil && $0.accessState == .publicFull && $0.canonicalURL == url
            }) else { return }
            command = ReadingIntent(
                ownerKey: owner, canonicalURL: url, desiredCompletion: completed ? true : nil,
                duration: duration, publicationEdition: work.publicationEdition
            )
        } else {
            guard let item = items.first(where: { $0.id == work.id && $0.articleID == work.articleID }),
                  item.readOwnerKey == owner, item.contentVersion == work.version,
                  item.readRevision == work.revision else { return }
            command = ReadingIntent(
                ownerKey: owner, itemID: item.id, articleID: item.articleID,
                contentVersion: item.contentVersion, observedRevision: item.readRevision,
                desiredCompletion: completed && !item.isCompleted ? true : nil, duration: duration
            )
        }
        guard let command else { return }
        do {
            try libraryStore.enqueueReading([command])
            readingSyncPending = true
            Task { [weak self] in await self?.flushReading() }
        } catch {
            bannerMessage = "Reading history not confirmed. Check your library."
        }
    }

    func flushReading() async {
        guard let lease = discoverSignalSession, let owner = ReadingProjection.ownerKey(lease.ownerID),
              let apiClient, let libraryStore, readingDeliveryEpoch == nil else { return }
        readingDeliveryEpoch = lease.epoch
        defer { if readingDeliveryEpoch == lease.epoch { readingDeliveryEpoch = nil } }
        func current() -> Bool { !Task.isCancelled && lease == discoverSignalSession }
        var after: Int64 = 0
        var pending = false
        var rejected: [ReadingIntent] = []
        var waitingForAuthority = false
        var heldLegacy = false
        var changed = false
        do {
            while current() {
                let rows = try libraryStore.pendingReading(owner: owner, after: after)
                if rows.isEmpty { break }
                readingSyncPending = true
                let deviceID = try libraryStore.readingDeviceID(owner: owner)
                let pinned = try await apiClient.authorizedSnapshot()
                let editionAuthority: ReadingEditionAuthority?
                if rows.contains(where: { $0.1.requiresReadEdition == true && !$0.1.isAwaitingStatusRefresh }) {
                    editionAuthority = try? await pinned.readEditionAuthority(owner: owner) { [weak self] in
                        self?.discoverSignalSession == lease && !Task.isCancelled
                    }
                    guard current() else { return }
                } else {
                    editionAuthority = nil
                }
                for (seq, command) in rows {
                    guard current() else { return }
                    after = seq
                    if command.isUnboundLegacyStatus {
                        heldLegacy = true
                        continue
                    }
                    if command.isAwaitingStatusRefresh {
                        rejected.append(command)
                        continue
                    }
                    if command.requiresReadEdition == true {
                        guard editionAuthority != nil else {
                            // Preserve the original UUID and status. Unrelated
                            // history-only visits can still be acknowledged.
                            waitingForAuthority = true
                            pending = true
                            continue
                        }
                    }
                    do {
                        try await pinned.submitReading(
                            command, deviceID: deviceID, editionAuthority: editionAuthority
                        ) { [weak self] in
                            self?.discoverSignalSession == lease && !Task.isCancelled
                        }
                    } catch let receipt as ReadingStatusRejection {
                        guard current() else { return }
                        rejected.append(try libraryStore.holdRejectedReading(command, receipt: receipt))
                        changed = changed || command.duration != nil
                        continue
                    } catch let error as ReaderPodAPIError {
                        guard current() else { return }
                        // A held incompatible receipt can't starve unrelated later visits.
                        if case .decodingFailed = error { pending = true; continue }
                        if case .unexpectedStatusCode(let code, _) = error, [409, 422].contains(code) {
                            pending = true
                            continue
                        }
                        if case .serverError(let code, _) = error, [409, 422].contains(code) {
                            pending = true
                            continue
                        }
                        throw error
                    }
                    guard current() else { return }
                    let local = try libraryStore.acceptReading(command)
                    if let row = local, let index = items.firstIndex(where: {
                        $0.id == row.id && $0.articleID == row.articleID &&
                        $0.contentVersion == row.contentVersion && row.contentVersion == command.contentVersion &&
                        $0.readOwnerKey == owner && $0.readRevision == command.observedRevision
                    }) {
                        items[index].readRevision = row.readRevision
                        items[index].readCompleted = row.readCompleted
                        items[index].progressLocatorID = row.progressLocatorID
                        items[index].progressRatio = row.progressRatio
                        if command.archiveAfter { items[index].state = row.libraryState }
                        if let key = DiscoverProjection.storyKey(items[index].canonicalURL) {
                            completedPreviews[key] = nil
                        }
                        scheduleSpotlightUpsert(for: items[index])
                    }
                    // We have a verified, matching history receipt and local commit.
                    // An exposure, percentage, or mere appearance in Recently read
                    // must never mint a new reading or alter completion.
                    discoverReadWindow.accept(command, owner: owner, epoch: lease.epoch, items: items)
                    if command.desiredCompletion == true, let url = command.canonicalURL,
                       let key = DiscoverProjection.storyKey(url) {
                        completedPreviews[key] = command.id
                    }
                    changed = changed || command.duration != nil || command.desiredCompletion != nil
                }
                await Task.yield()
            }
        } catch {
            pending = true
        }
        guard current() else { return }
        if !rejected.isEmpty {
            await refreshLibrary(forceInventory: true, reconcilingReadStatuses: rejected)
            guard current() else { return }
            let remains = (try? libraryStore.pendingReading(owner: owner, after: 0)
                .contains { !$0.1.isUnboundLegacyStatus }) ?? true
            pending = pending || remains
            if !pending { bannerMessage = "Read status changed elsewhere. Review the updated item and try again." }
        }
        readingSyncPending = pending
        readingConfirmationNeeded = heldLegacy
        if waitingForAuthority {
            bannerMessage = "Read changes are waiting for an updated library. Refresh to try again."
        } else if pending { bannerMessage = "Some reading changes haven’t synced. Check Recently read." }
        if changed { queueLibraryDelivery() }
        if changed && recentlyReadOwner == owner { await reloadRecentReading() }
    }

    private func dispatchReadStatus(
        _ selected: [LibraryItemViewModel], owner: String, completed: Bool, archiveAfter: Bool
    ) -> Bool {
        guard let libraryStore else { return false }
        let commands = selected.compactMap { item -> ReadingIntent? in
            guard item.readOwnerKey == owner else { return nil }
            return ReadingIntent(
                ownerKey: owner, itemID: item.id, articleID: item.articleID, contentVersion: item.contentVersion,
                observedRevision: item.readRevision, desiredCompletion: completed, archiveAfter: archiveAfter
            )
        }
        guard !commands.isEmpty, commands.count == selected.count else {
            bannerMessage = "Refresh your library to confirm this item first."
            return false
        }
        do {
            try libraryStore.enqueueReading(commands)
            readingSyncPending = true
            bannerMessage = "Syncing read status…"
            Task { [weak self] in await self?.flushReading() }
            return true
        } catch {
            bannerMessage = "The change is awaiting confirmation. Check Recently read."
            return false
        }
    }


    /// A saved timestamp and a reading position are not activity.
    public func lastReadDate(for item: LibraryItemViewModel) -> Date? {
        guard let owner = signedReadingOwner, item.readOwnerKey == owner else { return nil }
        return recentReadingRows.first { $0.articleID == item.articleID && $0.libraryItemID == item.id }?.occurredAt
    }

    private func makeViewModel(from dto: LibraryItemDTO, blocks: [ContentBlock], fallbackSummary: String? = nil, ownerKey: String? = nil) -> LibraryItemViewModel {
        let art = dto.article
        let estMin: Int = {
            if let durationSeconds = art.durationSeconds, durationSeconds > 0 {
                return max(1, Int(ceil(Double(durationSeconds) / 60.0)))
            }
            if art.wordCount > 0 {
                return max(1, Int(ceil(Double(art.wordCount) / 225.0)))
            }
            return 5
        }()
        let rawSummaryText = blocks.first(where: { $0.blockType == "paragraph" })?.plainText
            ?? fallbackSummary
            ?? art.sourceDomain
        let cleanedSummary = rawSummaryText
            .replacing(/^\[[\d:]+\]\s*/, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let summaryText = cleanedSummary.isEmpty ? (fallbackSummary ?? art.sourceDomain) : cleanedSummary
        let vm = LibraryItemViewModel(
            id: dto.id,
            articleID: dto.articleID,
            sourceType: art.sourceType,
            canonicalURL: art.canonicalURL,
            sourceDomain: art.sourceDomain,
            title: art.title,
            authors: art.authors,
            summary: summaryText,
            state: dto.state,
            queueOrder: dto.queueOrder,
            isPinned: dto.isPinned,
            isFavorite: dto.isFavorite,
            tags: dto.tags,
            note: dto.note,
            accessState: art.accessState,
            fallbackReason: art.fallbackReason,
            importStatus: dto.importStatus.rawValue,
            estimatedMinutes: estMin,
            publishedAt: art.publishedAt,
            savedAt: dto.savedAt,
            progressLocatorID: dto.progressLocatorID,
            progressRatio: dto.progressRatio,
            readCompleted: dto.readCompleted,
            readRevision: dto.readRevision,
            readOwnerKey: ownerKey,
            noteLineage: .confirmed(dto.note),
            blocks: blocks,
            transcriptMetadata: nil,
            transcriptSegments: [],
            savedVia: dto.savedVia, contentVersion: art.contentVersion,
            audioEnclosureURL: art.sourceType == .podcast &&
                (art.accessState == .publicFull || art.accessState == .authorizedFull) ? art.audioEnclosureURL : nil
        )
        return normalizeAuthors(for: vm)
    }

    @discardableResult
    func startProductAccount(retrying: Bool = false) async -> Bool {
        guard let identity = productAccount, await initializeProductAccount(retrying: retrying),
              !Task.isCancelled, identity == productAccount, canUseCurrentProductAccount else { return false }
        await LiveServicesManager.syncAuthenticatedIdentity()
        reconcileAuthenticationState()
        guard !Task.isCancelled, identity == productAccount, canUseCurrentProductAccount else { return false }
        // Local pending Share is independent of a slow or failed Discover read.
        ingestSharedPendingImports()
        await refreshFromCloud(retryDiscoverSaves: false)
        return !Task.isCancelled && identity == productAccount && canUseCurrentProductAccount
    }

    public func refreshFromCloud() async {
        await refreshFromCloud(retryDiscoverSaves: false)
    }

    func refreshFromCloud(retryDiscoverSaves: Bool) async {
        reconcileDiscoverAccount()
        async let restored = refreshLibrary(forceInventory: true, retryDiscoverSaves: retryDiscoverSaves)
        await fetchDiscoverFromCloud()
        _ = await restored
    }

    @ObservationIgnored private(set) var discoverSignalTasks: [UUID: Task<Void, Never>] = [:]
    private var discoverSessionEpoch = UUID()
    var relatedSession: DiscoverRelatedSession? {
        let scope = discoverScope
        guard !discoverSessionClosing, discoverAccountID == scope.ownerID,
              isAuthenticated == (scope.ownerID != nil) else { return nil }
        return DiscoverRelatedSession(scope: scope, epoch: discoverSessionEpoch)
    }


    /// Never attach tags inferred from an unscoped local library. The authenticated
    /// ranking service already owns this user's interests. Explicit topic views
    /// can set their own scope; general Discover has no active topic filter.
    private var discoverScope: DiscoverScope {
        #if DEBUG
        // Isolated in-memory harness only. A real client or signed principal
        // never receives this synthetic scope or a simulated credential.
        if discoverWireProbe != nil, apiClient == nil, LiveServicesManager.currentUserID == nil {
            return DiscoverScope(ownerID: discoverWireSubject, personalization: discoverPreference)
        }
        #endif
        return DiscoverScope(ownerID: LiveServicesManager.currentUserID, personalization: discoverPreference)
    }

    private func clearDiscoverPresentation() {
        stopFindingDiscoverSelection()
        nextDiscoverSelection = nil
        discoverScanTokens.removeAll()
        failedDiscoverAdvance = nil
        pendingDiscoverFeed = nil
        activePresentation = nil
        discoverTrialSnapshot = nil
        unacknowledgedViewport = nil
        liveDiscoverSections.removeAll()
        discoverCatalog.removeAll()
        discoverReserve.removeAll()
        discoverRankingEngine = nil
        discoverAvailability = .normal
        discoverReloadIssue = nil
        isLoadingDiscover = false
    }

    func forgetRestrictedDiscover(expired: Bool) {
        resetDiscoverSession()
        discoverAvailability = expired ? .signInRequired : .accessRestricted
        discoverReloadIssue = expired ? .signIn : .access
    }

    func resetDiscoverSession() {
        for task in discoverSignalTasks.values { task.cancel() }
        discoverSignalTasks.removeAll()
        invalidateLibraryRequests()
        clearReadingPresentation()
        discoverSessionEpoch = UUID()
        discoverCommandTask?.cancel()
        discoverCommandTask = nil
        discoverHidden = DiscoverHiddenItems()
        pendingDiscoverPreference = nil
        discoverPreference = nil
        discoverPreferenceError = nil
        clearDiscoverPresentation()
    }

    private func reconcileDiscoverAccount() {
        guard !discoverSessionClosing else { return }
        let current = LiveServicesManager.currentUserID
        guard current != discoverAccountID || annotationScope != localLibraryScope else { return }
        resetDiscoverSession()
        clearLibraryPresentation()
        discoverAccountID = current
        try? publishSignedShareOpening()
        reloadFromDatabase()
    }

    public func fetchDiscoverFromCloud(forceRefresh: Bool = false) async {
        guard apiClient == nil || hasCurrentProductAccount else { return }
        if apiClient != nil, !isOfflineMode, !(await initializeProductAccount()) { return }
        if findingDiscoverSelection {
            guard forceRefresh else { return }
            // The previous window had no visible cards. Start a new scan, not
            // an implicit retry of an old continuation or a reused receipt.
            clearDiscoverPresentation()
        }
        await loadDiscover(forceRefresh: forceRefresh, after: nil)
    }

    func retryDiscoverSelection() async {
        reconcileDiscoverAccount()
        guard !requestingDiscover else { return }
        if let failed = failedDiscoverAdvance, failed.epoch == discoverSessionEpoch,
           failed.advance == nextDiscoverSelection, canAdvanceDiscover {
            await loadDiscover(forceRefresh: failed.advance.forceRefresh, after: failed.advance)
        } else {
            await fetchDiscoverFromCloud(forceRefresh: true)
        }
    }

    func stopFindingDiscoverSelection() {
        guard findingDiscoverSelection else { return }
        discoverScanID = nil
        discoverScanTask?.cancel()
        discoverScanTask = nil
        pendingDiscoverFeed = nil
        isLoadingDiscover = false
    }

    /// Empty windows with a verified continuation are not exhaustion. Follow a
    /// bounded sequence in order, without generating visibility or read events.
    /// Never prefetch beyond the first visible selection. Stop retains the
    /// last verified continuation for the explicit Check Next Selection action.
    private func findDiscoverSelection() async {
        guard !findingDiscoverSelection, let lease = traversalLease,
              !Task.isCancelled else { return }
        let id = UUID()
        discoverScanID = id
        let budget = ContinuousClock.now.advanced(by: .seconds(7))
        let search = Task { @MainActor [weak self] in
            var used = Set<String>()
            for _ in 0..<3 {
                guard let self, self.discoverScanID == id, !Task.isCancelled,
                      self.traversalLease == lease, self.discoverErrorMessage == nil,
                      self.visibleLiveDiscoverSections.isEmpty, self.canAdvanceDiscover,
                      self.pendingDiscoverFeed == nil, self.pendingDiscoverPreference == nil,
                      let after = self.nextDiscoverSelection, !after.requiresExplicitAdvance,
                      used.insert(after.token).inserted,
                      ContinuousClock.now < budget else { break }
                await self.loadDiscover(forceRefresh: after.forceRefresh, after: after, requiredLease: lease)
            }
        }
        discoverScanTask = search
        let stopAtDeadline = Task { @MainActor [weak self] in
            do { try await Task.sleep(until: budget, clock: .continuous) } catch { return }
            guard self?.discoverScanID == id else { return }
            self?.stopFindingDiscoverSelection()
        }
        defer { stopAtDeadline.cancel() }
        await withTaskCancellationHandler { await search.value } onCancel: { search.cancel() }
        if discoverScanID == id {
            discoverScanID = nil
            discoverScanTask = nil
        }
    }

    func advanceDiscoverSelection() async {
        reconcileDiscoverAccount()
        guard let next = nextDiscoverSelection, canAdvanceDiscover, !requestingDiscover else { return }
        await loadDiscover(forceRefresh: next.forceRefresh, after: next)
    }

    private var traversalLease: DiscoverRelatedSession? {
        #if DEBUG
        if discoverWireProbe != nil, discoverScope.ownerID != nil {
            guard apiClient == nil, LiveServicesManager.currentUserID == nil,
                  !discoverSessionClosing, isAuthenticated,
                  let lease = discoverProbeLease?(), lease.scope == discoverScope else { return nil }
            return lease
        }
        #endif
        return relatedSession
    }

    private func loadDiscover(
        forceRefresh: Bool, after: DiscoverAdvance?, requiredLease: DiscoverRelatedSession? = nil
    ) async {
        guard !discoverSessionClosing, apiClient == nil || hasCurrentProductAccount else { return }
        reconcileDiscoverAccount()
        guard requiredLease == nil || traversalLease == requiredLease else { return }
        let scope = discoverScope
        if let after {
            guard after == nextDiscoverSelection, after.scope == scope else { return }
        }
        guard isAuthenticated == (scope.ownerID != nil) else {
            resetDiscoverSession()
            return
        }
        // A preference mutation refreshes the feed itself after confirmation.
        guard pendingDiscoverPreference == nil, pendingDiscoverFeed?.scope != scope else { return }
        // Take at most once, before constructing a new *start* request. A
        // failure of the fresh request never restores a rejected old ticket.
        let restart = unacknowledgedViewport.flatMap { prior -> DiscoverTrialPull? in
            guard after == nil, activePresentation == nil, prior.session == discoverSessionEpoch,
                  prior.pull.scope == scope, scope.ownerID != nil else { return nil }
            return prior.pull
        }
        unacknowledgedViewport = nil
        if after == nil, activePresentation?.scope != scope { clearDiscoverPresentation() }
        let exactRetry = failedDiscoverAdvance.flatMap { failure in
            failure.epoch == discoverSessionEpoch && failure.advance == after ? failure : nil
        }
        let ticket = DiscoverTicket(scope: scope)
        pendingDiscoverFeed = ticket
        let issuedBeforeRequest = completedPreviews
        let historyBeforeRequest = discoverReadWindow.snapshot
        let hiddenBeforeRequest = discoverHidden.confirmed
        let presented = discoverTrialSnapshot.flatMap { $0.scope == scope ? $0 : nil }
        let trialMode = trialFixtureMatches(scope) || presented != nil || restart != nil || exactRetry?.trial != nil
        let offerViewport = !trialMode && scope.ownerID != nil && after == nil
        let echoPresented = trialMode && presented != nil && (forceRefresh || after != nil)
        let visibleWindow = presented.flatMap { frame -> DiscoverPresentation.Window? in
            guard echoPresented, !frame.visible.isEmpty else { return nil }
            return .init(epoch: discoverSessionEpoch, generation: frame.generation)
        }
        // A pull / Refresh always starts a fresh Home. A prior signed
        // visibility receipt may accompany it, but never the old cursor.
        let requestRefresh = after?.forceRefresh ?? (trialMode ? false : forceRefresh)
        let trial: DiscoverTrialPull?
        if let exactRetry {
            trial = exactRetry.trial
        } else {
            trial = restart ?? (trialMode ? DiscoverTrialPull(
                scope: scope, ticket: echoPresented ? presented?.issued.ticket : nil,
                visibleTags: echoPresented ? presented?.visible.sorted() ?? [] : []
            ) : nil)
        }
        isLoadingDiscover = liveDiscoverSections.isEmpty
        discoverReloadIssue = nil
        defer {
            if pendingDiscoverFeed == ticket {
                pendingDiscoverFeed = nil
                isLoadingDiscover = false
            }
        }
        #if DEBUG
        let result: DiscoverResult<LiveDiscoverFeedResponse>
        if let discoverWireProbe {
            guard apiClient == nil, LiveServicesManager.currentUserID == nil,
                  let request = try? LiveDiscoverService.feedRequest(
                    scope: scope, forceRefresh: requestRefresh, after: after,
                    trial: trial, offerViewport: offerViewport
                  ) else { return }
            result = discoverWireProbe(request)
        } else if let discoverFeedProbe {
            result = discoverFeedProbe(forceRefresh)
        } else {
            result = await LiveDiscoverService.shared.fetchFeed(scope: scope, forceRefresh: requestRefresh, after: after, trial: trial, offerViewport: offerViewport)
        }
        #else
        let result = await LiveDiscoverService.shared.fetchFeed(scope: scope, forceRefresh: requestRefresh, after: after, trial: trial, offerViewport: offerViewport)
        #endif
        reconcileDiscoverAccount()
        guard ticket.remainsCurrent(pendingDiscoverFeed, scope: discoverScope),
              requiredLease == nil || traversalLease == requiredLease,
              !Task.isCancelled else { return }

        switch result {
        case let .loaded(feed, lifetime):
            let signedHome = scope.ownerID != nil && feed.isPrivateLivePresentation &&
                feed.privateReadPolicy == "completed-v3" && feed.privateHistoryPolicy == "meaningful-v1"
            guard let scan = feed.homeScan, signedHome, feed.topPickRefill == nil else {
                clearDiscoverPresentation()
                discoverReloadIssue = after == nil ? .invalid : .invalidNext
                return
            }
            if after == nil { discoverScanTokens.removeAll() }
            if let next = scan.continuation, !discoverScanTokens.insert(next.token).inserted {
                clearDiscoverPresentation()
                discoverReloadIssue = .invalidNext
                return
            }
            failedDiscoverAdvance = nil
            if scope.ownerID != nil && feed.personalizationState == "personalization_disabled" {
                discoverPreference = false
            }
            let isOpeningSelection = after == nil || after?.awaitingFirstHistory == true
            if isOpeningSelection, scope.ownerID != nil {
                for (key, id) in issuedBeforeRequest where completedPreviews[key] == id {
                    completedPreviews[key] = nil
                }
            }
            discoverReadWindow.install(
                first: isOpeningSelection,
                verified: signedHome,
                observed: historyBeforeRequest
            )
            if signedHome {
                discoverHidden.replacePublishedWindow(preceding: hiddenBeforeRequest)
                checkHiddenItemSupport()
            }
            applyLiveDiscoverResponse(feed)
            discoverAvailability = scan == .end ? .selectionEnded : .normal
            if (trialMode || offerViewport), let issued = feed.issuedViewport,
               let acceptedViewportScope = scope.viewportReceiptScope(
                   current: discoverScope,
                   serverPersonalizationDisabled: feed.personalizationState == "personalization_disabled",
                   isInitialCohort: after == nil
               ) {
                discoverTrialSnapshot = TrialSnapshot(
                    scope: acceptedViewportScope, generation: ticket.generation, issued: issued
                )
            } else {
                discoverTrialSnapshot = nil
            }
            let acceptedViewport = discoverTrialSnapshot?.generation == ticket.generation
            let verifiedWindow: DiscoverPresentation.Window?
            if signedHome, acceptedViewport, feed.issuedViewport?.valid == true {
                verifiedWindow = .init(epoch: discoverSessionEpoch, generation: ticket.generation)
            } else {
                verifiedWindow = nil
            }
            activePresentation = DiscoverPresentation(
                scope: discoverScope, received: Date(), lifetime: lifetime, window: verifiedWindow
            )
            nextDiscoverSelection = nil
            if let next = scan.continuation, scope.ownerID == discoverScope.ownerID,
               feed.issuedViewport == nil || acceptedViewport {
                nextDiscoverSelection = .continuation(
                    scope: discoverScope, requestedRefresh: requestRefresh,
                    token: next.token, acceptedViewport: acceptedViewport,
                    awaitingFirstHistory: signedHome && isOpeningSelection && visibleLiveDiscoverSections.isEmpty,
                    requiresExplicitAdvance: next.manual
                )
            }
            if !findingDiscoverSelection, !discoverContinuationIsManual,
               after?.requiresExplicitAdvance != true, canAdvanceDiscover, visibleLiveDiscoverSections.isEmpty {
                pendingDiscoverFeed = nil
                isLoadingDiscover = false
                await findDiscoverSelection()
            }
        case .signInRequired:
            forgetRestrictedDiscover(expired: true)
        case .accessDenied:
            forgetRestrictedDiscover(expired: false)
        case .timedOut, .offline, .transportUnavailable, .serviceUnavailable:
            // No replay, new exposure receipt or suppression reset on failure.
            // The existing view still projects live read and dismissal changes.
            let resumable = after.flatMap { cursor -> FailedDiscoverAdvance? in
                guard cursor == nextDiscoverSelection, cursor.scope == scope else { return nil }
                return .init(advance: cursor, trial: trial, epoch: discoverSessionEpoch)
            }
            let tokens = discoverScanTokens
            if activePresentation?.mayKeepOnScreen(for: scope, echoing: visibleWindow) != true {
                clearDiscoverPresentation()
            }
            // A proven availability failure authorizes neither rows nor a
            // successor. An explicit Retry may retransmit only this exact
            // scope-bound cursor and previously submitted visibility subset.
            if let resumable {
                nextDiscoverSelection = resumable.advance
                discoverScanTokens = tokens
            }
            failedDiscoverAdvance = resumable
            discoverReloadIssue = result.reloadIssue
        case .selectionChanged:
            let interrupted: UnacknowledgedViewport?
            if let after, after == nextDiscoverSelection, let visibleWindow,
               activePresentation?.window == visibleWindow, activePresentation?.scope == scope,
               discoverTrialSnapshot?.generation == visibleWindow.generation,
               visibleWindow.epoch == discoverSessionEpoch, let trial, trial.ticket != nil,
               trial.scope == scope, !trial.visibleTags.isEmpty {
                interrupted = .init(session: discoverSessionEpoch, pull: trial)
            } else {
                interrupted = nil
            }
            clearDiscoverPresentation()
            unacknowledgedViewport = interrupted
            discoverReloadIssue = result.reloadIssue
        case .insufficientDiversity:
            // The service may already have acknowledged the view. It
            // supplied no new cursor, so don't replay this request or ticket.
            clearDiscoverPresentation()
            discoverAvailability = .insufficientDiversity
        case .invalidResponse:
            clearDiscoverPresentation()
            discoverReloadIssue = after == nil ? .invalid : .invalidNext
        case .cancelled:
            break
        }
    }

    func confirmDiscoverPreference(setting: Bool? = nil) async {
        guard !discoverSessionClosing else { return }
        reconcileDiscoverAccount()
        let scope = discoverScope
        guard isAuthenticated, let ownerID = scope.ownerID, pendingDiscoverPreference == nil else { return }
        guard setting == nil || discoverPreference != nil else { return }
        let ticket = DiscoverTicket(scope: scope)
        pendingDiscoverPreference = ticket
        discoverPreferenceError = nil
        let pendingOrEmpty = pendingDiscoverFeed != nil || liveDiscoverSections.isEmpty
        stopFindingDiscoverSelection()
        pendingDiscoverFeed = nil
        isLoadingDiscover = false
        defer {
            if pendingDiscoverPreference == ticket { pendingDiscoverPreference = nil }
        }
        let result = await LiveDiscoverService.shared.preference(ownerID: ownerID, setting: setting)
        reconcileDiscoverAccount()
        guard ticket.remainsCurrent(pendingDiscoverPreference, scope: discoverScope) else { return }
        pendingDiscoverPreference = nil
        switch result {
        case let .loaded(enabled, _):
            guard !Task.isCancelled else { return }
            let changed = enabled != discoverPreference
            discoverPreference = enabled
            if changed || pendingOrEmpty {
                clearDiscoverPresentation()
                await fetchDiscoverFromCloud()
            }
        case .signInRequired, .accessDenied:
            resetDiscoverSession()
            discoverAvailability = .signInRequired
            discoverReloadIssue = .signIn
            discoverPreferenceError = "Sign in again to see your preference."
        case .offline, .transportUnavailable, .serviceUnavailable, .timedOut, .invalidResponse, .selectionChanged, .insufficientDiversity, .cancelled:
            // A lost PATCH acknowledgement is not evidence of either value.
            // Re-read before allowing another write, and do not reuse old rows.
            if setting != nil {
                resetDiscoverSession()
                discoverReloadIssue = .preferences
            }
            if !Task.isCancelled || setting != nil {
                discoverPreferenceError = "Couldn't confirm this preference. Please try again."
            }
        }
    }

    var discoverSignalSession: DiscoverSignalSession? {
        guard let session = relatedSession else { return nil }
        return DiscoverSignalSession(ownerID: session.scope.ownerID, epoch: session.epoch)
    }

    public func sendDiscoverSignal(itemURL: String, signal: String, section: String? = nil) {
        let trimmed = itemURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        #if DEBUG
        if let discoverSignalProbe {
            discoverSignalProbe(trimmed, signal, section)
            return
        }
        #endif
        guard let expected = discoverSignalSession else { return }
        let eventTime = Date()
        let current: @MainActor @Sendable () -> DiscoverSignalSession? = { [weak self] in
            self?.discoverSignalSession
        }
        LiveServicesManager.track(
            "discover_signal_sent",
            properties: [
                "signal": signal,
                "section": section ?? "unknown"
            ]
        )
        let id = UUID()
        discoverSignalTasks[id] = Task { [weak self] in
            defer { self?.discoverSignalTasks[id] = nil }
            guard !Task.isCancelled else { return }
            await LiveDiscoverService.shared.sendSignal(
                itemURL: trimmed, signal: signal, section: section,
                occurredAt: eventTime, expected: expected, current: current
            )
        }
    }

    private func applyLiveDiscoverResponse(_ response: LiveDiscoverFeedResponse) {
        let mapped = LiveDiscoverService.mapSections(from: response)
        discoverReserve = DiscoverProjection.alternatives(response)
        let allCards = mapped.liveSections.flatMap(\.items)
        // Immediately hydrate Frame-0 author avatars & registry IDs for every Discover card.
        AuthorDirectory.hydrateDiscoverCards(allCards)
        // Immediately hydrate Frame-0 permanent R2 publisher brand metadata & warm R2 logo assets.
        hydrateDiscoverPublisherBrands(allCards)
        liveDiscoverSections = mapped.liveSections
        discoverCatalog = mapped.catalogSections
        discoverRankingEngine = response.rankingEngine
        discoverReloadIssue = nil
    }

    private func hydrateDiscoverPublisherBrands(_ cards: [DiscoverCardItem]) {
        var domainsToWarm: [String] = []
        var seenDomains = Set<String>()
        for card in cards {
            let hasBrandMetadata = card.publisherSiteName != nil
                || card.publisherBrandColor != nil
                || card.publisherDarkSurfaceColor != nil
                || card.publisherLogoURL != nil
                || card.publisherLogoDarkURL != nil
                || card.publisherLogoSVGURL != nil
                || card.publisherIconURL != nil
            guard hasBrandMetadata else { continue }
            EditorialBrandMetadataCache.recordBrandProfile(
                domain: card.sourceDomain,
                siteName: card.publisherSiteName,
                brandColorHex: card.publisherBrandColor,
                darkSurfaceColorHex: card.publisherDarkSurfaceColor,
                brandColorSource: card.publisherBrandColor != nil ? "discover_r2" : nil,
                logoLightURL: card.publisherLogoURL,
                logoDarkURL: card.publisherLogoDarkURL,
                logoLightSVGURL: card.publisherLogoSVGURL,
                iconURL: card.publisherIconURL
            )
            let normalizedDomain = AuthorIdentityMatcher.normalizedDomain(from: card.sourceDomain)
            if !normalizedDomain.isEmpty,
               (card.publisherLogoURL != nil || card.publisherLogoDarkURL != nil || card.publisherIconURL != nil),
               seenDomains.insert(normalizedDomain).inserted {
                domainsToWarm.append(normalizedDomain)
            }
        }
        #if canImport(UIKit)
        if !domainsToWarm.isEmpty {
            PublisherWordmarkService.warmPermanentR2Assets(forDomains: domainsToWarm)
        }
        #endif
    }

    public func replayOnboarding() {
        isPresentingProfileSheet = false
        isPresentingOnboardingReplay = true
    }

    private let sharedInbox = SharedImportInbox()

    private var currentPairedShareScope: (owner: String, scope: UUID, expiry: Date)? {
        guard hasCurrentProductAccount, let account = productAccount, let apiClient,
              let owner = ReadingProjection.ownerKey(account.subject),
              let expiry = LiveServicesManager.accountSessionExpires,
              let scope = LiveServicesManager.pairedShareScope(for: account, apiURL: apiClient.baseURL, expiry: expiry)
        else { return nil }
        return (owner, scope, expiry)
    }

    private var currentPairedShareScopeMatchesPrevious: Bool {
        guard let current = currentPairedShareScope, let previousPairedShareOpening else { return false }
        return current.owner == previousPairedShareOpening.ownerKey && current.scope == previousPairedShareOpening.pairedScope
    }

    func publishSignedShareOpening() throws {
        guard apiClient != nil, let database else { return }
        guard let current = currentPairedShareScope,
              accountSetupState == .ready || (isOfflineMode && currentPairedShareScopeMatchesPrevious)
        else { try database.setShareRecipient(nil); return }
        let existing = currentPairedShareScopeMatchesPrevious ? previousPairedShareOpening?.session : nil
        previousPairedShareOpening = try database.setSignedShareOpening(
            ownerKey: current.owner, session: existing ?? shareOpeningSession, pairedScope: current.scope,
            validThrough: current.expiry
        )
    }

    var shareRecipient: String? {
        guard let lease = discoverSignalSession else { return nil }
        if let principal = lease.ownerID, apiClient == nil || canUseCurrentProductAccount {
            return ReadingProjection.ownerKey(principal)
        }
        // Offline unit fixtures can exercise legacy local-store compatibility,
        // but an installed app never routes a system Share as a guest.
        return apiClient == nil && !isAuthenticated ? "guest-v1" : nil
    }

    public func flushPendingImports() async -> OfflineFlushReport {
        ingestSharedPendingImports()
        if let report = await sharedInbox.finishLocalWork() { return report }
        return await flushSharedDeliveries()
    }

    private func refreshPausedSharedLinks() {
        guard let owner = signedReadingOwner, localLibraryScope == .account(owner), let syncEngine else {
            pausedSharedLinks = [:]
            return
        }
        pausedSharedLinks = (try? syncEngine.exhaustedShareRetries(owner: owner)) ?? [:]
    }

    struct SharedLinkRetry {
        let delivery: RetryableSharedLink
        let lease: LocalImportScope
    }

    func sharedLinkRetry(_ item: LibraryItemViewModel) -> SharedLinkRetry? {
        guard let delivery = pausedSharedLinks[item.id], delivery.articleID == item.articleID,
              let owner = signedReadingOwner, item.readOwnerKey == owner, item.readRevision == nil,
              item.savedVia == .shareExtension, item.importStatus == ImportStatus.queued.rawValue,
              let lease = LocalImportScope(self), lease.audience == .account(owner) else { return nil }
        return .init(delivery: delivery, lease: lease)
    }

    func retrySharedLink(_ choice: SharedLinkRetry) async {
        let id = choice.delivery.itemID
        guard !isOfflineMode, choice.lease.current(self), let item = item(for: id),
              sharedLinkRetry(item)?.delivery == choice.delivery, retryingSharedLinks.insert(id).inserted else { return }
        defer {
            if choice.lease.epoch == relatedSession?.epoch { retryingSharedLinks.remove(id) }
        }
        let result = await flushSharedDeliveries(retryShare: choice.delivery)
        guard choice.lease.current(self) else { return }
        if result.resolvedShareIDs[id] != nil {
            bannerMessage = "Cloud save confirmed."
        } else if pausedSharedLinks[id] != nil {
            bannerMessage = "Cloud save is still paused. Your shared link is on this device."
        }
    }

    func flushSharedDeliveries(
        manualItemID: String? = nil, retryShare: RetryableSharedLink? = nil
    ) async -> OfflineFlushReport {
        // Foreground and reconnect must drain the outbox even with no imports.
        // Status and library cursors are independent; neither consumes the other.
        if retryShare == nil {
            queueFeedDelivery()
            Task { [weak self] in await self?.flushReading() }
        }
        defer { if retryShare == nil { queueLibraryDelivery() } }
        guard !isOfflineMode, !Task.isCancelled,
              let syncEngine, let lease = discoverSignalSession, let owner = signedReadingOwner,
              localLibraryScope == .account(owner),
              let apiClient, let pinned = try? await apiClient.authorizedSnapshot(),
              discoverSignalSession == lease, localLibraryScope == .account(owner) else { return OfflineFlushReport() }
        let report = await syncEngine.flushPendingImports(
            ownerKey: owner, pinned: pinned, retryShare: retryShare, manualItemID: manualItemID
        ) { [weak self] in
            !Task.isCancelled && self?.discoverSignalSession == lease &&
                self?.isOfflineMode == false && self?.localLibraryScope == .account(owner)
        }
        guard discoverSignalSession == lease, localLibraryScope == .account(owner),
              !Task.isCancelled else { return OfflineFlushReport() }
        if !report.succeeded.isEmpty {
            let resolved = report.resolvedShareIDs
            let previousIDs = items.filter { $0.readOwnerKey == owner && resolved[$0.id] != nil }
                .flatMap { [$0.id, $0.articleID] }
            sharedInbox.remap(resolved, session: lease.epoch)
            let replacement = selectedArticleID.flatMap { resolved[$0] }
            reloadFromDatabase()
            let orphans = previousIDs.filter { key in
                !items.contains { $0.id == key || $0.articleID == key }
            }
            if !orphans.isEmpty { scheduleSpotlightDelete(canonicalIDs: orphans) }
            if let replacement, item(for: replacement)?.readOwnerKey == owner {
                selectedArticleID = replacement
            }
            for targetID in Set(resolved.values) {
                guard let target = item(for: targetID), target.readOwnerKey == owner else { continue }
                scheduleSpotlightUpsert(for: target)
                guard targetID == replacement || manualItemID.flatMap({ resolved[$0] }) == targetID else { continue }
                Task { [weak self] in
                    guard let self, self.discoverSignalSession == lease, self.localLibraryScope == .account(owner)
                    else { return }
                    await self.loadSavedBody(target)
                }
            }
        }
        // Re-read the committed retry count: attempt five can exhaust the
        // automatic budget on this exact flush, even before a reconnect.
        refreshPausedSharedLinks()
        if report.permanentlyFailedKeys.contains(where: { $0.hasPrefix("ios-save-") }) {
            bannerMessage = "Cloud save was rejected. Your link and edits are still on this device."
        } else if report.skippedMaxRetriesKeys.contains(where: { $0.hasPrefix("ios-save-") }) {
            bannerMessage = "Your link is on this device. Save the link again to retry a connection error."
        } else if report.deferredKeys.contains(where: { $0.hasPrefix("ios-save-") }) {
            bannerMessage = "Your link is on this device. Cloud save is pending."
        } else if report.permanentlyFailedKeys.contains(where: { $0.hasPrefix("ios-share-") }) {
            bannerMessage = "The shared link couldn’t sync. Its local copy is still here."
        } else if !pausedSharedLinks.isEmpty && (report.skippedMaxRetriesKeys + report.deferredKeys).contains(
            where: { $0.hasPrefix("ios-share-") && pausedSharedLinks[String($0.dropFirst("ios-share-".count))] != nil }
        ) {
            bannerMessage = "Cloud save paused. Open the shared link in your library to retry."
        } else if report.skippedMaxRetriesKeys.contains(where: { $0.hasPrefix("ios-share-") }) {
            bannerMessage = "The shared link couldn’t sync. Its local copy is still here."
        } else if report.deferredKeys.contains(where: { $0.hasPrefix("ios-share-") }) {
            bannerMessage = "Your shared link is on this device. Cloud save is pending."
        }
        return report
    }

    /// Returns the number scheduled, not the number saved. Read Now never
    /// supplies metadata and cannot make an unverified row eligible.
    @discardableResult
    public func ingestSharedPendingImports(read key: String? = nil) -> Int {
        guard let database, let recipient = shareRecipient, let session = relatedSession else { return 0 }
        return sharedInbox.schedule(store: self, database: database, recipient: recipient, session: session.epoch, read: key)
    }

    // MARK: - Filtered Queries

    public var allTags: [String] {
        Array(Set(items.flatMap(\.tags))).sorted()
    }

    public func filteredItems(
        for state: LibraryState,
        filter: LibraryFilterCriteria,
        sort: LibrarySortOption = .manual
    ) -> [LibraryItemViewModel] {
        let matching = items.filter { item in
            guard item.state == state else { return false }
            if filter.favoritesOnly && !item.isFavorite { return false }
            if let category = filter.contentCategory, !category.matches(item) { return false }
            if let maxMinutes = filter.maxMinutes, item.estimatedMinutes > maxMinutes { return false }
            if filter.oldieOnly {
                let referenceDate = item.publishedAt ?? item.savedAt
                let oneYearAgo = Date().addingTimeInterval(-86_400 * 365)
                if referenceDate > oneYearAgo { return false }
            }
            if filter.noTagsOnly && !item.tags.isEmpty { return false }
            if let tag = filter.tag, !item.tags.contains(tag) { return false }
            switch filter.readStatus {
            case .all:
                break
            case .unread:
                if item.readingStatus != .unread { return false }
            case .inProgress:
                if item.readingStatus != .inProgress { return false }
            case .read:
                if !item.isCompleted { return false }
            }
            return true
        }

        if sort == .shuffle {
            let seed = shuffleSeed
            return matching.sorted { lhs, rhs in
                let lh = lhs.id.unicodeScalars.reduce(seed) { ($0 &* 1_099_511_628_211) ^ UInt64($1.value) }
                let rh = rhs.id.unicodeScalars.reduce(seed) { ($0 &* 1_099_511_628_211) ^ UInt64($1.value) }
                return lh < rh
            }
        }

        return matching.sorted { lhs, rhs in
            if lhs.isPinned != rhs.isPinned {
                return lhs.isPinned && !rhs.isPinned
            }
            switch sort {
            case .manual:
                if UserDefaults.standard.bool(forKey: "readerpod.queue.hasManualOrder") {
                    if lhs.queueOrder != rhs.queueOrder {
                        return lhs.queueOrder < rhs.queueOrder
                    }
                }
                return lhs.savedAt > rhs.savedAt
            case .dateAdded:
                return lhs.savedAt > rhs.savedAt
            case .length:
                return lhs.estimatedMinutes < rhs.estimatedMinutes
            case .publishDate:
                return LibraryItemViewModel.publicationComesFirst(lhs, rhs)
            case .shuffle:
                return lhs.id < rhs.id
            }
        }
    }

    public func searchResults(for query: String) -> [LibraryItemViewModel] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let scope = localLibraryScope else { return [] }

        let records = (try? libraryStore?.searchOffline(query: trimmed, owner: scope.owner)) ?? []
        let order = Dictionary(records.enumerated().map { ($0.element.id, $0.offset) },
                               uniquingKeysWith: min)
        // FTS5 may find one title and miss another record's note, CJK substring
        // or transcript. An index hit is additive, never an early return.
        let matches = items.filter { item in
            guard scope.permits(item.readOwnerKey, revision: item.readRevision) else { return false }
            return order[item.id] != nil || item.title.localizedCaseInsensitiveContains(trimmed)
                || item.authorsDisplay.localizedCaseInsensitiveContains(trimmed)
                || item.tags.contains { $0.localizedCaseInsensitiveContains(trimmed) }
                || item.note.localizedCaseInsensitiveContains(trimmed)
                || annotations(for: item.id).contains { entry in
                    entry.itemID == item.id && entry.articleID == item.articleID &&
                    (entry.noteBody.localizedCaseInsensitiveContains(trimmed)
                        || entry.quotedText.localizedCaseInsensitiveContains(trimmed))
                }
                || item.blocks.contains { $0.plainText.localizedCaseInsensitiveContains(trimmed) }
                || item.transcriptSegments.contains { $0.text.localizedCaseInsensitiveContains(trimmed) }
        }
        return matches.sorted {
            let left = order[$0.id] ?? Int.max, right = order[$1.id] ?? Int.max
            if left != right { return left < right }
            if $0.savedAt != $1.savedAt { return $0.savedAt > $1.savedAt }
            return $0.id < $1.id
        }
    }

    public func item(for id: String?) -> LibraryItemViewModel? {
        guard let id else { return nil }
        return items.first(where: { $0.id == id })
    }

    // MARK: - Save & Import

    private func amendLibrarySave(
        at index: Int, with updated: LibraryItemViewModel, consumingShare: PendingShare? = nil
    ) -> Bool {
        do {
            guard let libraryStore, items.indices.contains(index),
                  isVisibleLibraryItem(updated), isVisibleLibraryItem(items[index]) else {
                throw LibrarySyncError.staleCommit
            }
            try libraryStore.amendLibrarySave(
                expected: items[index].toLocalRecord, proposed: updated.toLocalRecord, consumingShare: consumingShare
            )
            items[index] = updated
            scheduleSpotlightUpsert(for: updated)
            queueLibraryDelivery()
            return true
        } catch {
            bannerMessage = "Your saved item changed. Refresh the library and try again."
            return false
        }
    }

    @discardableResult
    public func saveURL(
        _ rawURL: String,
        tags: [String] = [],
        note: String = "",
        xSaveMode: XSaveMode? = nil,
        savedVia: SavedVia = .manual,
        silentDuplicateBanner: Bool = false,
        consumingShare: PendingShare? = nil
    ) -> (item: LibraryItemViewModel, deduplicated: Bool)? {
        guard savedVia != .authorizedWeb,
              let lease = discoverSignalSession, let scope = localLibraryScope,
              scope.owner == ReadingProjection.ownerKey(lease.ownerID),
              consumingShare == nil || (consumingShare?.capturedHTML == nil &&
                  consumingShare?.record.ownerKey == shareRecipient && savedVia == .shareExtension) else {
            bannerMessage = "The current library changed. Try again."
            return nil
        }
        guard let parsed = normalizedWebURL(from: rawURL),
              let host = parsed.host?.lowercased(),
              !host.isEmpty else {
            bannerMessage = "Enter a valid web URL (e.g. https://example.com/article)."
            return nil
        }

        let normalizedURL = canonicalizeURLString(parsed)
        let cleanTags = tags
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        let cleanNote = note.trimmingCharacters(in: .whitespacesAndNewlines)

        if let existingIndex = matchingLibraryItemIndex(forCanonicalURL: normalizedURL, articleID: ""),
           isVisibleLibraryItem(items[existingIndex]),
           consumingShare == nil || URL(string: items[existingIndex].canonicalURL).map({ canonicalizeURLString($0) }) == normalizedURL {
            var updated = items[existingIndex]
            let wasInQueue = updated.state == .queue
            var changed = false
            // If a previously archived/inbox article is re-saved, surface it back at the top of Queue.
            if updated.state != .queue {
                updated.state = .queue
                updated.queueOrder = (items.map(\.queueOrder).min() ?? 1000.0) - 100.0
                updated.savedAt = Date()
                changed = true
            }
            for tag in cleanTags where !updated.tags.contains(tag) {
                updated.tags.append(tag)
                changed = true
            }
            if !cleanNote.isEmpty && updated.note != cleanNote {
                updated.noteLineage = updated.toLocalRecord.lineageAfterEditing(cleanNote)
                updated.note = cleanNote
                changed = true
            }
            if consumingShare?.record.isFavorite == true { updated.isFavorite = true }
            if consumingShare?.record.isArchived == true { updated.state = .archive }
            if changed || consumingShare != nil {
                guard amendLibrarySave(at: existingIndex, with: updated, consumingShare: consumingShare) else { return nil }
            }
            if consumingShare == nil, updated.savedVia == .manual,
               let owner = updated.readOwnerKey, updated.readRevision == nil,
               updated.importStatus == "queued" {
                let canRetry = (try? libraryStore?.retryManualLink(itemID: updated.id, owner: owner)) == true
                if canRetry {
                    scheduleManualLinkDelivery(updated.id)
                } else {
                    bannerMessage = "Your link is on this device. Its cloud copy couldn’t be verified."
                }
                return (updated, true)
            }
            let existingTextBlocks = updated.blocks.filter { $0.blockType != "image" }.count
            let needsReExtract = Self.permitsAutomaticHydration(updated) && (
                updated.accessState != .publicFull || existingTextBlocks < 2 || updated.importStatus != "ready"
            )
            if needsReExtract || updated.readRevision != nil {
                let targetID = updated.id
                Task { [weak self] in
                    guard let self, self.discoverSignalSession == lease else { return }
                    await self.ensureExtractedIfPlaceholder(for: targetID)
                }
            }
            if !silentDuplicateBanner {
                if needsReExtract {
                    bannerMessage = "Re-extracting article in Queue…"
                } else if wasInQueue {
                    bannerMessage = "Already in your Queue."
                } else {
                    bannerMessage = "Already in your library — moved back to Queue."
                }
            }
            return (updated, true)
        }

        let sourceType = detectSourceType(host: host, path: parsed.path, xSaveMode: xSaveMode)
        let isPaywallHandoffHost = LiveWebArticleExtractor.isNonAllowlistedPaywallURL(parsed)
        let nextOrder = (items.map(\.queueOrder).min() ?? 1000.0) - 100.0
        let articleID = UUID().uuidString
        let placeholderText = isPaywallHandoffHost
            ? ""
            : "Queued for extraction from \(host)."
        let locator = LocatorBuilder.blockLocator(position: 0, plainText: placeholderText)

        let newItem = normalizeAuthors(for: LibraryItemViewModel(
            id: UUID().uuidString,
            articleID: articleID,
            sourceType: sourceType,
            canonicalURL: normalizedURL,
            sourceDomain: host,
            title: LiveWebArticleExtractor.cleanFallbackTitle(for: parsed),
            authors: isPaywallHandoffHost ? [LiveWebArticleExtractor.publisherDisplayName(for: host)] : [],
            summary: placeholderText,
            state: consumingShare?.record.isArchived == true ? .archive : .queue,
            queueOrder: nextOrder,
            isPinned: false,
            isFavorite: consumingShare?.record.isFavorite == true,
            tags: cleanTags,
            note: note.trimmingCharacters(in: .whitespacesAndNewlines),
            accessState: isPaywallHandoffHost ? .paywallPreview : .publicFull,
            fallbackReason: nil,
            importStatus: "queued",
            estimatedMinutes: isPaywallHandoffHost ? 1 : 5,
            publishedAt: nil,
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            readOwnerKey: ReadingProjection.ownerKey(lease.ownerID),
            blocks: isPaywallHandoffHost ? [] : [
                ContentBlock(
                    locatorID: locator,
                    position: 0,
                    blockType: "paragraph",
                    plainText: placeholderText
                )
            ],
            transcriptMetadata: nil,
            transcriptSegments: [],
            savedVia: savedVia
        ))

        if let consumingShare {
            guard let libraryStore else { return nil }
            do {
                try libraryStore.cacheLibraryBody(
                    for: newItem.toLocalRecord, blocks: newItem.blocks, transcript: [], consumingShare: consumingShare
                )
            } catch { return nil }
            items.insert(newItem, at: 0)
            if newItem.readOwnerKey != nil {
                // The signed URL lives in a durable outbox now; only its
                // exact acknowledged save may replace the provisional ID.
                return (newItem, false)
            }
        } else if let owner = newItem.readOwnerKey {
            guard savedVia == .manual, let libraryStore, localLibraryScope == .account(owner) else {
                bannerMessage = "Your library changed. Keep this draft and try again."
                return nil
            }
            do {
                let mode = xSaveMode.flatMap { ReaderPodCore.XSaveMode(rawValue: $0.rawValue) }
                try libraryStore.queueManualLink(newItem.toLocalRecord, xSaveMode: mode)
            } catch {
                bannerMessage = "Couldn’t save the link on this device. Your draft is unchanged."
                return nil
            }
            items.insert(newItem, at: 0)
            scheduleManualLinkDelivery(newItem.id)
            return (newItem, false)
        } else {
            // A visible save acknowledges local durability, not a successful
            // network fetch. Do not dismiss the editor for a rejected write.
            guard persist(newItem, includeContent: true) else { return nil }
            items.insert(newItem, at: 0)
        }
        let localID = newItem.id
        activeSaveCount += 1
        Task { [weak self] in
            guard let self else { return }
            defer { self.activeSaveCount = max(0, self.activeSaveCount - 1) }
            guard !Task.isCancelled, self.discoverSignalSession == lease else { return }
            let result = await LiveWebArticleExtractor.fetchAndExtractResult(
                url: parsed, expectedOwnerKey: newItem.readOwnerKey
            )
            guard !Task.isCancelled, self.discoverSignalSession == lease else { return }
            switch result {
            case .success(let extracted):
                self.applyExtractedWebArticle(extracted, targetID: localID, fallbackLocalID: localID, showSavedBanner: true)
            case .failure(let error):
                self.markExtractionFailed(targetID: localID, fallbackLocalID: localID, error: error, showBanner: true)
            }
        }
        let resolvedItem = items.first(where: { $0.id == localID }) ?? newItem
        bannerMessage = "Saved to your Queue."
        return (resolvedItem, false)
    }

    /// Automatically re-extracts an item when opened in Reader if it is still holding a queued placeholder,
    /// an empty/stub block list (e.g. tapped from AuthorDetailView index), or a truncated preview snippet,
    /// and resolves raw-domain authors (like `oliverburkeman.com`) via Cloudflare Edge `/v1/entities/resolve`.
    @MainActor
    /// Coalesce repeated presentations of one LibraryItem only. A shared title,
    /// URL or episode name cannot authorize a merge, a delete, or a transfer of
    /// a reader's annotations, position or completion to a different item.
    public func deduplicateLibraryItems() {
        guard items.count > 1 else { return }
        var seen = Set<String>()
        let distinct = items.filter { seen.insert($0.id).inserted }
        if distinct.count != items.count { items = distinct }
    }

    /// Returns `true` for Gmail or forwarded newsletter items that MUST NEVER be scraped
    /// via `LiveWebArticleExtractor` (scraping `mail.google.com` redirects to `accounts.google.com`
    /// and poisons the item with Google's "Sign in to continue to Gmail" page).
    public nonisolated static func isEmailNewsletterItem(_ item: LibraryItemViewModel) -> Bool {
        let articleIDLower = item.articleID.lowercased()
        let itemIDLower = item.id.lowercased()
        let domainLower = item.sourceDomain.lowercased()
        let urlLower = item.canonicalURL.lowercased()
        return item.sourceType == .newsletter || item.savedVia == .newsletterForwarding || item.savedVia == .gmailOAuth
            || articleIDLower.hasPrefix("gmail-")
            || articleIDLower.hasPrefix("fwd-")
            || itemIDLower.hasPrefix("gmail-")
            || itemIDLower.hasPrefix("fwd-")
            || domainLower.contains("mail.google.com")
            || domainLower.contains("accounts.google.com")
            || urlLower.contains("mail.google.com")
            || urlLower.contains("accounts.google.com")
            || urlLower.hasPrefix("readerpod-mail://")
    }

    /// Identifies items previously poisoned by scraping an unauthenticated Gmail login wall.
    public nonisolated static func isPoisonedGmailLoginItem(_ item: LibraryItemViewModel) -> Bool {
        let domainLower = item.sourceDomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if domainLower == "accounts.google.com" || domainLower.hasSuffix(".accounts.google.com") {
            return true
        }
        let titleTrimmed = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let containsSignInPrompt = item.blocks.contains { block in
            block.plainText.localizedCaseInsensitiveContains("Sign in to continue to Gmail")
        } || item.summary.localizedCaseInsensitiveContains("Sign in to continue to Gmail")
        if titleTrimmed.caseInsensitiveCompare("Gmail") == .orderedSame && containsSignInPrompt {
            return true
        }
        if Self.isEmailNewsletterItem(item) && containsSignInPrompt {
            return true
        }
        return false
    }

    /// A suspect login page is not a delete instruction. Preserve the save,
    /// tags, and annotations. Existing Spotlight policy handles indexing.
    nonisolated static func permitsAutomaticHydration(_ item: LibraryItemViewModel) -> Bool {
        // A server-issued revision is never a licence to rescrape, even when
        // the owner is missing (legacy, corrupt or signed-out projection).
        item.readRevision == nil && !item.articleID.hasPrefix("saved.v1:")
            && item.accessState != .metadataOnly && item.accessState != .authorizedFull
            && item.savedVia != .authorizedWeb && !Self.isEmailNewsletterItem(item)
            && item.savedVia != .fileImport && item.sourceType != .pdf && item.sourceType != .epub
            && !Self.isPoisonedGmailLoginItem(item)
    }

    private func scheduleManualLinkDelivery(_ itemID: String) {
        bannerMessage = "Saved on this device. Cloud save is pending."
        guard !isOfflineMode, let lease = discoverSignalSession, let owner = signedReadingOwner,
              localLibraryScope == .account(owner) else { return }
        Task { [weak self] in
            guard let self, self.discoverSignalSession == lease, self.localLibraryScope == .account(owner)
            else { return }
            _ = await self.flushSharedDeliveries(manualItemID: itemID)
        }
    }

    func canHydrateOwner(_ item: LibraryItemViewModel) -> Bool {
        guard shareRecipient != nil, item.readOwnerKey == signedReadingOwner else { return false }
        // An unconfirmed signed URL cannot be replaced by an independent
        // best-effort scrape while its authorized import is pending.
        return !(item.readOwnerKey != nil && item.readRevision == nil &&
            (item.savedVia == .shareExtension || (item.savedVia == .manual && item.importStatus == "queued")))
    }

    private func stillHydratable(_ original: LibraryItemViewModel, session: UUID) -> Bool {
        guard !Task.isCancelled, relatedSession?.epoch == session,
              let current = item(for: original.id), current.articleID == original.articleID,
              current.readOwnerKey == original.readOwnerKey, current.contentVersion == original.contentVersion,
              current.canonicalURL == original.canonicalURL else { return false }
        return canHydrateOwner(current) && Self.permitsAutomaticHydration(current)
    }

    @MainActor
    /// Automatically self-heals any existing Queue/Inbox items that still have numeric fallback titles
    /// (e.g. `Id1674008350`), `"Queued for extraction..."` placeholders, duplicates, or missing podcast artwork.
    public func healIncompleteQueueItems() async {
        guard !isHealingIncompleteQueueItems, let session = relatedSession?.epoch else { return }
        isHealingIncompleteQueueItems = true
        defer { isHealingIncompleteQueueItems = false }

        deduplicateLibraryItems()

        let candidates = items.filter { item in
            guard Self.permitsAutomaticHydration(item) else { return false }
            guard canHydrateOwner(item), !healQueueAttemptedItemIDs.contains(item.id) else { return false }
            let hasNumericTitle = item.title.lowercased().hasPrefix("id")
                && item.title.count > 2
                && item.title.dropFirst(2).allSatisfy(\.isNumber)
            let hasPlaceholder = item.blocks.first?.plainText.hasPrefix("Queued for extraction") == true
            let isLegacyXScrape = (item.sourceDomain.contains("x.com") || item.sourceDomain.contains("twitter.com"))
                && (item.title.hasSuffix(" / X")
                    || item.authorsDisplay.hasPrefix("http")
                    || item.authorsDisplay.localizedCaseInsensitiveContains("formerly Twitter")
                    || item.authorsDisplay.lowercased() == "x.com"
                    || item.blocks.first?.mediaRef?.contains("profile_images") == true)
            let isVideoArticleMissingVideoBlock = ArticleHeroVideoDescriptor.isKnownVideoArticleURL(item.canonicalURL)
                && ArticleHeroVideoDescriptor.resolve(for: item) == nil
            return hasNumericTitle || hasPlaceholder || item.importStatus == "queued" || isLegacyXScrape || isVideoArticleMissingVideoBlock
        }
        for candidate in candidates.prefix(6) {
            guard stillHydratable(candidate, session: session) else { continue }
            healQueueAttemptedItemIDs.insert(candidate.id)
            await ensureExtractedIfPlaceholder(for: candidate.id)
        }

        guard relatedSession?.epoch == session, !Task.isCancelled else { return }
        // Coalesce repeated in-memory presentations after extraction only.
        deduplicateLibraryItems()

        // Backfill real podcast show artwork (`artworkUrl600`) for existing podcast items missing cover art
        let podcastsMissingArtwork = items.filter { item in
            Self.permitsAutomaticHydration(item) && canHydrateOwner(item)
                && !podcastArtworkAttemptedItemIDs.contains(item.id)
                && (item.sourceType == .podcast || item.sourceDomain.contains("podcasts.apple.com"))
                && ArticleEditorialMetadata.heroImageURL(for: item) == nil
        }
        var didUpdateArtwork = false
        for pod in podcastsMissingArtwork.prefix(12) {
            guard stillHydratable(pod, session: session) else { continue }
            podcastArtworkAttemptedItemIDs.insert(pod.id)
            if let artworkURL = await LiveWebArticleExtractor.fetchPodcastArtworkURL(
                title: pod.title,
                author: pod.authorsDisplay,
                canonicalURL: pod.canonicalURL
            ) {
                guard stillHydratable(pod, session: session) else { continue }
                PodcastArtworkCache.store(
                    url: artworkURL,
                    itemID: pod.id,
                    canonicalURL: pod.canonicalURL,
                    title: pod.title
                )
                didUpdateArtwork = true
            }
        }
        // Universal avatar hydration (zero domain whitelists): works for ANY independent site,
        // newsroom, blog, or multi-author platform whose author/publication avatar isn't cached yet.
        let itemsMissingAvatar = items.filter { item in
            !avatarHydrationAttemptedItemIDs.contains(item.id)
                && item.sourceType != .podcast
                && Self.permitsAutomaticHydration(item) && canHydrateOwner(item)
                && !item.canonicalURL.isEmpty
                && item.authorAvatarURL == nil
                && AuthorAvatarCache.url(authorID: item.authorID, itemID: item.id, authorName: item.authorsDisplay, domain: item.sourceDomain) == nil
                && AuthorDirectory.curatedSeedProfile(forDomain: item.sourceDomain)?.avatarURL == nil
        }
        for candidate in itemsMissingAvatar.prefix(8) {
            guard stillHydratable(candidate, session: session) else { continue }
            avatarHydrationAttemptedItemIDs.insert(candidate.id)
            var resolvedAvatar: URL?
            var resolvedAuthorID = candidate.authorID
            var resolvedAuthor = candidate.authorsDisplay
            if let remoteProfile = await AuthorDirectory.resolveRemote(
                domain: candidate.sourceDomain,
                sampleTitle: candidate.authorsDisplay,
                authorID: candidate.authorID,
                articleURL: candidate.canonicalURL
            ), AuthorRegistryCacheStore.isAuthorNameCompatible(requested: candidate.authorsDisplay, candidate: remoteProfile.displayName),
               let rawAvatar = remoteProfile.avatarURL, let url = URL(string: rawAvatar) {
                resolvedAvatar = url
                if resolvedAuthorID == nil { resolvedAuthorID = remoteProfile.authorID }
                if !remoteProfile.displayName.isEmpty && (candidate.authorsDisplay.isEmpty || candidate.authorsDisplay.contains(".")) {
                    resolvedAuthor = remoteProfile.displayName
                }
            } else if stillHydratable(candidate, session: session), !Self.isEmailNewsletterItem(candidate),
                      let url = URL(string: candidate.canonicalURL),
                      let scheme = url.scheme?.lowercased(),
                      scheme == "http" || scheme == "https",
                      let extracted = await LiveWebArticleExtractor.fetchAndExtract(
                          url: url, expectedOwnerKey: candidate.readOwnerKey
                      ),
                      let avatarURL = extracted.authorAvatarURL {
                resolvedAvatar = avatarURL
                if resolvedAuthorID == nil { resolvedAuthorID = extracted.authorID }
                if let firstAuthor = extracted.authors.first, !firstAuthor.isEmpty {
                    resolvedAuthor = firstAuthor
                }
            }
            guard stillHydratable(candidate, session: session) else { continue }
            if let resolvedAvatar {
                AuthorAvatarCache.store(
                    url: resolvedAvatar,
                    authorID: resolvedAuthorID,
                    itemID: candidate.id,
                    authorName: resolvedAuthor,
                    domain: candidate.sourceDomain
                )
                if let idx = items.firstIndex(where: { $0.id == candidate.id }) {
                    items[idx].authorAvatarURL = resolvedAvatar.absoluteString
                    if items[idx].authorID == nil { items[idx].authorID = resolvedAuthorID }
                }
                didUpdateArtwork = true
            }
        }
        if didUpdateArtwork {
            artworkRevision &+= 1
        }
    }

    // Never replay a local reader's text for automatic classification.
    // Preserve existing Discover topic tags and public-extraction suggestions.
    // Manual tag edits remain explicit; an empty tag set may be intentional.

    public func ensureExtractedIfPlaceholder(for itemID: String) async {
        if let item = item(for: itemID), item.readOwnerKey != nil, item.readRevision != nil {
            await loadSavedBody(item)
            return
        }
        #if DEBUG && targetEnvironment(simulator)
        // The local QA library must not initiate publisher lookups.
        if ReaderPodIsolatedAcceptance.requested { return }
        #endif
        guard let item = items.first(where: { $0.id == itemID }),
              Self.permitsAutomaticHydration(item) else { return }
        guard let session = relatedSession?.epoch, canHydrateOwner(item) else { return }
        let totalTextLength = item.blocks.reduce(0) { $0 + $1.plainText.count }
        let hasSubstantialContent = item.blocks.count > 3 && totalTextLength >= 600
        let hasNumericFallbackTitle = item.title.lowercased().hasPrefix("id")
            && item.title.count > 2
            && item.title.dropFirst(2).allSatisfy(\.isNumber)
        let isLegacyXScrape = (item.sourceDomain.contains("x.com") || item.sourceDomain.contains("twitter.com"))
            && (item.title.hasSuffix(" / X")
                || item.authorsDisplay.hasPrefix("http")
                || item.authorsDisplay.localizedCaseInsensitiveContains("formerly Twitter")
                || item.authorsDisplay.lowercased() == "x.com"
                || item.blocks.first?.mediaRef?.contains("profile_images") == true)
        let isXArticleMissingEmbeddedTweets = (item.sourceDomain.contains("x.com") || item.sourceDomain.contains("twitter.com"))
            && (
                (!item.blocks.contains(where: { $0.blockType == "tweet" })
                    && item.blocks.filter({
                        $0.blockType == "paragraph" && $0.plainText.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(":")
                    }).count >= 2)
                || item.blocks.contains(where: {
                    $0.blockType == "tweet" && (EmbeddedTweetPayload.decode(from: $0.mediaRef)?.schemaVersion ?? 1) < 3
                })
            )
        let hasNoiseAvatarBlock = item.blocks.contains(where: {
            $0.blockType == "image" && ($0.plainText == "作者头像" || $0.plainText.lowercased() == "avatar")
        })
        let isLegacyWeChatScrape = item.sourceDomain.lowercased().contains("weixin.qq.com")
            && (AuthorAvatarCache.url(itemID: item.id, authorName: item.authorsDisplay) == nil
                || hasNoiseAvatarBlock
                || item.blocks.contains(where: { $0.blockType == "paragraph" && $0.plainText.contains(/[\p{Han}]\s+[\p{Han}]/) }))
        let isVideoArticleMissingVideoBlock = ArticleHeroVideoDescriptor.isKnownVideoArticleURL(item.canonicalURL)
            && ArticleHeroVideoDescriptor.resolve(for: item) == nil
        // Legacy YouTube rows use timestamp prefixes. Podcast show notes may
        // contain chapter headings; only typed cue timing is a transcript.
        if (item.sourceType == .youtube ||
            (item.sourceType == .podcast && item.blocks.contains { $0.podcastCueTiming != nil })),
           item.transcriptSegments.isEmpty {
            let parsedExisting = Self.parseTranscriptSegments(from: item.blocks)
            if !parsedExisting.isEmpty,
               let idx = items.firstIndex(where: { $0.id == itemID }) {
                var updated = items[idx]
                updated.transcriptSegments = parsedExisting
                // Timestamps alone do not identify the source of a transcript.
                items[idx] = updated
                persist(updated, includeContent: true)
            }
        }

        let refreshedItemForCheck = items.first(where: { $0.id == itemID }) ?? item
        let hasLegacyInterstitialBlocks = refreshedItemForCheck.blocks.contains(where: {
            LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate($0.plainText)
        })
        let canonicalHost = URL(string: refreshedItemForCheck.canonicalURL)?.host ?? refreshedItemForCheck.sourceDomain
        let isUnresolvedAppleNewsWrapper = LiveWebArticleExtractor.isAggregatorWrapperHost(canonicalHost)
        let isLegacyPaywallNeedingHeal = refreshedItemForCheck.accessState == .paywallPreview
            && !mediaHealAttemptedItemIDs.contains(itemID)
            && (
                hasLegacyInterstitialBlocks
                    || isUnresolvedAppleNewsWrapper
                    || LiveWebArticleExtractor.hasOpaqueTrailingSlugHash(refreshedItemForCheck.title)
                    || (ArticleEditorialMetadata.heroImageURL(for: refreshedItemForCheck) == nil
                        && LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate(refreshedItemForCheck.summary))
            )
        let isReadyPaywallHandoff = refreshedItemForCheck.accessState == .paywallPreview
            && refreshedItemForCheck.importStatus == "ready"
            && !isLegacyPaywallNeedingHeal
        let proseBlockCount = refreshedItemForCheck.blocks.filter {
            $0.blockType != "image" && $0.blockType != "video" && $0.blockType != "cover"
                && !$0.plainText.hasPrefix("Queued for extraction")
        }.count
        let effectiveBodyCompleteness = BodyCompletenessPolicy.resolveEffectiveCompleteness(
            stored: refreshedItemForCheck.bodyCompleteness,
            accessState: refreshedItemForCheck.accessState,
            importStatus: refreshedItemForCheck.importStatus,
            blocks: refreshedItemForCheck.blocks,
            savedVia: refreshedItemForCheck.savedVia.rawValue
        )
        let openAction = BodyCompletenessPolicy.decideReaderOpenAction(
            accessState: refreshedItemForCheck.accessState,
            bodyCompleteness: effectiveBodyCompleteness,
            importStatus: refreshedItemForCheck.importStatus,
            proseBlockCount: proseBlockCount,
            isTranscriptOrMedia: refreshedItemForCheck.isTranscriptItem
        )
        let needsPodcastTranscript = (refreshedItemForCheck.sourceType == .podcast || refreshedItemForCheck.sourceType == .youtube)
            && refreshedItemForCheck.transcriptSegments.isEmpty
            && !hasSubstantialContent
        // Issue #49: NEVER trigger full-article refetch solely because an inline image failed or is missing.
        let needsExtraction = !isReadyPaywallHandoff && (
            openAction == .showSkeletonAndFetchFull
                || isLegacyPaywallNeedingHeal
                || isLegacyXScrape
                || isXArticleMissingEmbeddedTweets
                || isLegacyWeChatScrape
                || hasNoiseAvatarBlock
                || isVideoArticleMissingVideoBlock
                || hasNumericFallbackTitle
                || needsPodcastTranscript
        )
        if needsExtraction,
           let targetURL = isLegacyPaywallNeedingHeal
            ? (refreshedItemForCheck.appleNewsURL ?? URL(string: item.canonicalURL))
            : URL(string: item.canonicalURL),
           let scheme = targetURL.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            if isLegacyPaywallNeedingHeal {
                mediaHealAttemptedItemIDs.insert(itemID)
            }
            let result = await LiveWebArticleExtractor.fetchAndExtractResult(url: targetURL, expectedOwnerKey: item.readOwnerKey)
            guard stillHydratable(refreshedItemForCheck, session: session) else { return }
            switch result {
            case .success(let extracted) where !extracted.blocks.isEmpty || extracted.accessState == .paywallPreview:
                applyExtractedWebArticle(extracted, targetID: itemID, fallbackLocalID: itemID, showSavedBanner: false)
            case .success:
                markExtractionFailed(targetID: itemID, fallbackLocalID: itemID, error: .unreadableContent, showBanner: false)
            case .failure(let error):
                markExtractionFailed(targetID: itemID, fallbackLocalID: itemID, error: error, showBanner: false)
            }
        }

        // Self-healing re-hydration for already-saved articles whose embedded X tweet blocks fell
        // back to the "View post on X" placeholder (e.g. from prior unthrottled bursts).
        if let currentItem = items.first(where: { $0.id == itemID }),
           stillHydratable(currentItem, session: session), LiveWebArticleExtractor.hasPlaceholderTweetBlocks(currentItem.blocks) {
            let healedBlocks = await LiveWebArticleExtractor.rehydratePlaceholderTweetBlocks(currentItem.blocks)
            guard stillHydratable(currentItem, session: session) else { return }
            if healedBlocks != currentItem.blocks,
               let idx = items.firstIndex(where: { $0.id == itemID }) {
                var updated = items[idx]
                updated.blocks = healedBlocks
                items[idx] = updated
                persist(updated, includeContent: true)
            }
        }

        // If a podcast episode still only has a short iTunes summary, pull only the official RSS
        // <podcast:transcript>. Automatic save/open/refresh/sync self-healing MUST NEVER invoke Cloud STT;
        // users can still explicitly request transcription inside Reader/Audio controls.
        if let refreshedPod = items.first(where: { $0.id == itemID }),
           stillHydratable(refreshedPod, session: session), refreshedPod.sourceType == .podcast,
           !refreshedPod.hasUsableTranscript, refreshedPod.accessState == .publicFull,
           refreshedPod.blocks.count <= 3 || refreshedPod.blocks.reduce(0, { $0 + $1.plainText.count }) < 600 {
            let transcriptBlocks = await LiveWebArticleExtractor.fetchPodcastTranscriptBySearch(
                title: refreshedPod.title,
                author: refreshedPod.authorsDisplay,
                episodeAudioURL: refreshedPod.audioEnclosureURL
                    ?? AudioPlayerController.directAudioStreamURL(for: refreshedPod)?.absoluteString
            )
            guard stillHydratable(refreshedPod, session: session) else { return }
            if let idx = items.firstIndex(where: { $0.sameEpisode(as: refreshedPod) }) {
                var updated = items[idx]
                if Self.installPublisherTranscript(transcriptBlocks, into: &updated) {
                    // Keep the existing episode notes and edition. The transcript
                    // has its own durable, owner-scoped rows; it isn't a new article.
                    if persist(updated, includeContent: true) { items[idx] = updated }
                }
            }
        }

        // Also resolve raw-domain authors (e.g. "oliverburkeman.com") via AuthorDirectory + Edge /v1/authors/resolve
        guard let refreshed = items.first(where: { $0.id == itemID }), stillHydratable(refreshed, session: session) else { return }
        let rawAuthor = refreshed.authorsDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
        let domain = AuthorDirectory.normalizedDomain(from: refreshed.sourceDomain)
        if !domain.isEmpty,
           rawAuthor.isEmpty || rawAuthor.contains(".") || rawAuthor.caseInsensitiveCompare(domain) == .orderedSame {
            var resolved = AuthorDirectory.profile(forAuthorID: refreshed.authorID, authorName: nil, domain: domain)
            if resolved == nil || resolved?.avatarURL == nil {
                resolved = await AuthorDirectory.resolveRemote(
                    domain: domain,
                    sampleTitle: nil,
                    authorID: refreshed.authorID,
                    articleURL: refreshed.canonicalURL
                )
            }
            guard stillHydratable(refreshed, session: session) else { return }
            if let resolved,
               resolved.isPersonalSite || AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: resolved.displayName, domain: domain),
               !resolved.displayName.isEmpty,
               let idx = items.firstIndex(where: { $0.id == itemID }) {
                var updated = items[idx]
                updated.authors = [resolved.displayName]
                if updated.authorID == nil { updated.authorID = resolved.authorID }
                if updated.authorAvatarURL == nil { updated.authorAvatarURL = resolved.avatarURL }
                items[idx] = updated
                persist(updated, includeContent: false)
            }
        }
    }

    private func markExtractionFailed(
        targetID: String,
        fallbackLocalID: String,
        error: ExtractionError,
        showBanner: Bool
    ) {
        guard let idx = items.firstIndex(where: { $0.id == targetID || $0.id == fallbackLocalID }) else {
            return
        }
        guard items[idx].readRevision == nil else { return }
        var updated = items[idx]
        let reason = error.localizedDescription
        let hasOnlyPlaceholder = updated.blocks.isEmpty
            || (updated.blocks.count <= 1 && (updated.blocks.first?.plainText.hasPrefix("Queued for extraction") == true || updated.blocks.first?.plainText.hasPrefix("Extraction failed") == true))
        guard hasOnlyPlaceholder || updated.importStatus != "ready" else {
            if showBanner {
                bannerMessage = "Couldn't extract article: \(reason)"
            }
            return
        }
        updated.importStatus = "failed"
        updated.fallbackReason = reason
        if hasOnlyPlaceholder {
            let message = "Extraction failed: \(reason) Open the original link in Safari or retry later."
            updated.summary = message
            updated.blocks = [
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: 0, plainText: message),
                    position: 0,
                    blockType: "paragraph",
                    plainText: message
                )
            ]
        }
        items[idx] = updated
        persist(updated, includeContent: true)
        if showBanner {
            bannerMessage = "Couldn't extract article: \(reason)"
        }
    }

    private func applyExtractedWebArticle(
        _ extracted: ExtractedWebArticle,
        targetID: String,
        fallbackLocalID: String,
        showSavedBanner: Bool = false
    ) {
        guard let idx = items.firstIndex(where: { $0.id == targetID || $0.id == fallbackLocalID }) else {
            return
        }
        guard items[idx].readRevision == nil else { return }
        var updated = items[idx]
        let existingTitle = updated.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidateTitle = extracted.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidateURLForSlugCheck = extracted.canonicalURL ?? URL(string: updated.canonicalURL)
        let candidateIsSlugFallback = LiveWebArticleExtractor.hasOpaqueTrailingSlugHash(candidateTitle)
            || (candidateURLForSlugCheck.map {
                candidateTitle.caseInsensitiveCompare(LiveWebArticleExtractor.cleanFallbackTitle(for: $0)) == .orderedSame
            } ?? false)
        let existingTitleIsReal = !existingTitle.isEmpty
            && !LiveWebArticleExtractor.hasOpaqueTrailingSlugHash(existingTitle)
            && !(candidateURLForSlugCheck.map {
                existingTitle.caseInsensitiveCompare(LiveWebArticleExtractor.cleanFallbackTitle(for: $0)) == .orderedSame
            } ?? false)
        if !candidateTitle.isEmpty && !(candidateIsSlugFallback && existingTitleIsReal) {
            updated.title = candidateTitle
        }
        if !extracted.authors.isEmpty {
            updated.authors = extracted.authors
        }
        if let extractedAuthorID = extracted.authorID, !extractedAuthorID.isEmpty {
            updated.authorID = extractedAuthorID
        }
        if let extractedAvatar = extracted.authorAvatarURL?.absoluteString, !extractedAvatar.isEmpty {
            updated.authorAvatarURL = extractedAvatar
        }
        if let extractedOriginalURL = extracted.originalURL {
            updated.originalURL = extractedOriginalURL.absoluteString
        }
        if let resolvedCanonicalURL = extracted.canonicalURL,
           resolvedCanonicalURL.absoluteString != updated.canonicalURL {
            if updated.originalURL == nil {
                updated.originalURL = updated.canonicalURL
            }
            updated.canonicalURL = resolvedCanonicalURL.absoluteString
            if let resolvedHost = resolvedCanonicalURL.host?.lowercased() {
                updated.sourceDomain = resolvedHost.hasPrefix("www.")
                    ? String(resolvedHost.dropFirst(4))
                    : resolvedHost
            }
        }
        let effectiveRecordDomain = updated.effectivePublisherDomain
        let primaryExtractedAuthor = extracted.authors.first?.trimmingCharacters(in: .whitespacesAndNewlines)
        let existingPersonalSite = AuthorDirectory.profile(forDomain: effectiveRecordDomain)
        let isVerifiedPersonalSite = (existingPersonalSite?.isPersonalSite == true)
            && (primaryExtractedAuthor == nil
                || AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: primaryExtractedAuthor!, domain: effectiveRecordDomain)
                || AuthorRegistryCacheStore.isAuthorNameCompatible(requested: primaryExtractedAuthor!, candidate: existingPersonalSite?.displayName ?? ""))
        if isVerifiedPersonalSite {
            AuthorDirectory.recordDiscovered(
                domain: effectiveRecordDomain,
                displayName: primaryExtractedAuthor,
                avatarURL: extracted.authorAvatarURL?.absoluteString,
                feedURL: extracted.discoveredFeedURL?.absoluteString,
                isPersonalSite: true,
                authorID: extracted.authorID
            )
        } else if let authorName = primaryExtractedAuthor,
                  !authorName.isEmpty,
                  !LiveWebArticleExtractor.isAggregatorWrapperHost(effectiveRecordDomain) {
            let cleanDomain = AuthorDirectory.normalizedDomain(from: effectiveRecordDomain)
            if !cleanDomain.isEmpty {
                AuthorDirectory.recordWriterProfile(
                    domain: cleanDomain,
                    authorName: authorName,
                    authorID: extracted.authorID,
                    profile: AuthorEntityProfile(
                        authorID: extracted.authorID,
                        domain: cleanDomain,
                        displayName: authorName,
                        isPersonalSite: false,
                        avatarURL: extracted.authorAvatarURL?.absoluteString,
                        feedURL: extracted.discoveredFeedURL?.absoluteString
                    )
                )
            }
        }
        updated = normalizeAuthors(for: updated)
        let cleanedExtractedSummary = extracted.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanedExtractedSummary.isEmpty
            && !LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate(cleanedExtractedSummary) {
            updated.summary = cleanedExtractedSummary
        } else if LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate(updated.summary) {
            updated.summary = ""
        }
        let isPaywallHandoff = extracted.accessState == .paywallPreview
            || extracted.paywallPolicy == "allowlist_handoff"
            || LiveWebArticleExtractor.isNonAllowlistedPaywallHost(updated.sourceDomain)
        let previousTextCount = updated.blocks.filter { $0.blockType != "image" && $0.blockType != "video" }.count
        let previousChars = updated.blocks.reduce(0) { $0 + $1.plainText.count }
        let extractedTextBlocks = extracted.blocks.filter { $0.blockType != "image" && $0.blockType != "video" && $0.blockType != "cover" }
        let extractedChars = extractedTextBlocks.reduce(0) { $0 + $1.plainText.count }
        let incomingCompleteness: BodyCompleteness = {
            if isPaywallHandoff { return .partial }
            if extracted.accessState == .fetchFailed { return .empty }
            if extracted.accessState == .partialExtraction { return .partial }
            if extracted.isPodcast || extractedTextBlocks.count >= 2 || extractedChars >= 240 {
                return .full
            }
            return extractedTextBlocks.isEmpty ? .empty : .partial
        }()
        let updateDecision = BodyCompletenessPolicy.evaluateUpdate(
            currentCompleteness: updated.bodyCompleteness,
            currentBlockCount: updated.blocks.count,
            currentCharCount: previousChars,
            currentContentVersion: updated.contentVersion,
            hasRenderedNonPlaceholderBody: updated.bodyCompleteness == .full && previousTextCount > 0,
            incomingCompleteness: incomingCompleteness,
            incomingBlockCount: extracted.blocks.count,
            incomingCharCount: extractedChars,
            incomingIsPaywall: isPaywallHandoff
        )
        if updateDecision.blockedShorterOverwrite {
            LiveServicesManager.reliabilityTelemetry.recordReaderUnexpectedContentReplace(
                operationID: UUID().uuidString.lowercased(),
                sourceType: ReliabilitySourceType(sourceType: updated.sourceType, isRSS: updated.savedVia == .rss),
                previousCompleteness: updated.bodyCompleteness,
                newCompleteness: incomingCompleteness,
                previousBlockCount: updated.blocks.count,
                newBlockCount: extracted.blocks.count,
                contentVersion: updated.contentVersion,
                preservedScrollAnchor: true,
                blockedDowngrade: true,
                networkState: ReliabilityNetworkState(isOffline: isOfflineMode)
            )
            return
        }
        if isPaywallHandoff {
            let existingCover = updated.blocks.first(where: { $0.blockType == "cover" })
            let existingCleanPreview = updated.blocks.filter {
                $0.blockType != "image" && $0.blockType != "video" && $0.blockType != "cover"
                    && !LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate($0.plainText)
            }
            var mergedPaywallBlocks = extracted.blocks
            if !mergedPaywallBlocks.contains(where: { $0.blockType == "cover" }), let existingCover {
                mergedPaywallBlocks.insert(existingCover, at: 0)
            }
            let extractedCleanPreview = mergedPaywallBlocks.filter {
                $0.blockType != "image" && $0.blockType != "video" && $0.blockType != "cover"
                    && !LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate($0.plainText)
            }
            if extractedCleanPreview.isEmpty && !existingCleanPreview.isEmpty {
                mergedPaywallBlocks.append(contentsOf: existingCleanPreview)
            }
            updated.blocks = mergedPaywallBlocks
            updated.accessState = .paywallPreview
            updated.fallbackReason = extracted.fallbackReason
            updated.bodyCompleteness = .partial
            updated.contentVersion = updateDecision.nextContentVersion
        } else if extracted.accessState == .fetchFailed {
            updated.blocks = []
            updated.accessState = .fetchFailed
            updated.fallbackReason = extracted.fallbackReason ?? "fetch_failed"
            updated.bodyCompleteness = .empty
        } else if extracted.accessState == .partialExtraction {
            updated.blocks = extracted.blocks
            updated.accessState = .partialExtraction
            updated.fallbackReason = extracted.fallbackReason ?? "http200_incomplete"
            updated.bodyCompleteness = .partial
            updated.contentVersion = updateDecision.nextContentVersion
        } else {
            if !extracted.blocks.isEmpty {
                updated.blocks = extracted.blocks
                updated.bodyCompleteness = updateDecision.nextCompleteness
                updated.contentVersion = updateDecision.nextContentVersion
                ArticleDocumentProjectionCache.shared.cacheExtracted(
                    articleID: updated.articleID, contentVersion: updated.contentVersion,
                    blocks: extracted.blocks,
                    markdownBody: extracted.markdownBody,
                    contentSha256: extracted.contentSha256,
                    tables: extracted.projectedTables,
                    codeLanguages: extracted.projectedCodeLanguages,
                    locatorAliases: extracted.sidecar?.locatorAliases ?? [:]
                )
                if previousTextCount <= 2 && updated.progressRatio >= 0.95 {
                    updated.readCompleted = updated.isCompleted
                    updated.progressRatio = 0
                    updated.progressLocatorID = nil
                }
            }
            if extracted.isPodcast || extractedTextBlocks.count >= 2 || extractedChars >= 240 {
                updated.accessState = .publicFull
                updated.fallbackReason = nil
            }
        }
        updated.estimatedMinutes = max(1, extracted.estimatedReadingMinutes)
        if let publishedAt = extracted.publishedAt {
            updated.publishedAt = publishedAt
        }
        if updated.tags.isEmpty, !extracted.suggestedTags.isEmpty {
            var seenSuggestedTags = Set<String>()
            updated.tags = extracted.suggestedTags
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && seenSuggestedTags.insert($0).inserted }
        }
        updated.importStatus = updated.accessState == .fetchFailed
            ? "failed"
            : (updated.accessState == .paywallPreview || updated.accessState == .partialExtraction ? "fallback" : "ready")
        if extracted.isPodcast {
            updated.sourceType = .podcast
            if let audioStreamURL = extracted.audioStreamURL {
                updated.audioEnclosureURL = audioStreamURL.absoluteString
            }
            if extracted.isPublisherTranscript {
                Self.installPublisherTranscript(extracted.blocks, into: &updated)
            }
        } else if updated.sourceType == .youtube && !updated.hasUsableTranscript {
            let parsedSegments = Self.parseTranscriptSegments(from: extracted.blocks)
            if !parsedSegments.isEmpty {
                updated.transcriptSegments = parsedSegments
                // Timestamps alone do not identify the source of a transcript.
                updated.transcriptMetadata = nil
            }
        }
        if let authorAvatarURL = extracted.authorAvatarURL {
            AuthorAvatarCache.store(
                url: authorAvatarURL,
                authorID: updated.authorID,
                itemID: updated.id,
                authorName: updated.authorsDisplay,
                domain: updated.sourceDomain
            )
            artworkRevision &+= 1
        }
        if let heroImageURL = extracted.heroImageURL ?? extracted.authorAvatarURL {
            PodcastArtworkCache.store(
                url: heroImageURL,
                itemID: updated.id,
                canonicalURL: updated.canonicalURL,
                title: updated.title
            )
            artworkRevision &+= 1
        }
        items[idx] = updated
        let document = extracted.markdownBody.flatMap { text -> LocalArticleDocumentRecord? in
            guard updated.accessState == .publicFull, updated.blocks == extracted.blocks,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return LocalArticleDocumentRecord(
                articleID: updated.articleID, contentVersion: updated.contentVersion,
                contentFormat: MarkdownBlockProjector.canonicalContentFormat, markdownBody: text,
                contentSha256: extracted.contentSha256, sidecarJSON: LocalArticleDocumentRecord.encodeSidecar(extracted.sidecar)
            )
        }
        persist(updated, includeContent: true, document: document)
        deduplicateLibraryItems()
        if showSavedBanner {
            bannerMessage = "Saved: \(updated.title)"
        }
    }

    /// Parses timestamped `[MM:SS]` or `[H:MM:SS]` caption/transcript blocks into structured `TranscriptSegment`s.
    internal nonisolated static func parseTranscriptSegments(
        from blocks: [ContentBlock]
    ) -> [TranscriptSegment] {
        // Publisher-timed RSS cues retain the exact interval; do not infer the
        // end from the next cue or coerce milliseconds to seconds.
        let timed = blocks.sorted { $0.position < $1.position }.compactMap { block -> TranscriptSegment? in
            guard let timing = block.podcastCueTiming, timing.startMS >= 0, timing.endMS > timing.startMS,
                  !block.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return TranscriptSegment(
                locatorID: LocatorBuilder.transcriptLocator(position: block.position, startMS: timing.startMS, text: block.plainText),
                startMS: timing.startMS,
                endMS: timing.endMS,
                speaker: nil,
                text: block.plainText
            )
        }
        if !timed.isEmpty { return timed }


        let timestampRegex = #/^\[\s*(\d{1,2}):(\d{2})(?::(\d{2}))?\s*\]\s*(.+)$/#
        var parsedEntries: [(startMS: Int, text: String)] = []

        for block in blocks {
            guard block.blockType != "image", block.blockType != "video", block.blockType != "divider" else { continue }
            let trimmed = block.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let match = trimmed.firstMatch(of: timestampRegex) {
                let first = Int(match.output.1) ?? 0
                let second = Int(match.output.2) ?? 0
                let startSeconds: Int
                if let thirdRaw = match.output.3, let third = Int(thirdRaw) {
                    startSeconds = first * 3600 + second * 60 + third
                } else {
                    startSeconds = first * 60 + second
                }
                let body = String(match.output.4).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !body.isEmpty else { continue }
                parsedEntries.append((max(0, startSeconds * 1000), body))
            }
        }

        guard !parsedEntries.isEmpty else { return [] }
        return parsedEntries.enumerated().map { idx, entry in
            let fallbackEnd = entry.startMS + max(4_000, min(30_000, entry.text.count * 60))
            let endMS: Int
            if idx + 1 < parsedEntries.count, parsedEntries[idx + 1].startMS > entry.startMS {
                endMS = parsedEntries[idx + 1].startMS
            } else {
                endMS = fallbackEnd
            }
            return TranscriptSegment(
                locatorID: LocatorBuilder.transcriptLocator(position: idx, startMS: entry.startMS, text: entry.text),
                startMS: entry.startMS,
                endMS: endMS,
                speaker: nil,
                text: entry.text
            )
        }
    }

    // MARK: - Single-Item Triage & Reader Progress

    private func selectedLibraryRows(_ ids: Set<String>) throws -> [LocalLibraryRecord] {
        let selected = items.filter { ids.contains($0.id) }
        guard !discoverSessionClosing, selected.count == ids.count, Set(selected.map(\.id)) == ids,
              selected.allSatisfy({ isVisibleLibraryItem($0) }) else {
            throw LibrarySyncError.staleCommit
        }
        return selected.map(\.toLocalRecord)
    }

    private func applyBulkLibraryEdit(_ action: BulkLibraryAction, ids: Set<String>) throws {
        let expected = try selectedLibraryRows(ids)
        let result = try libraryStore?.performBulkAction(action, itemIDs: Array(ids), expected: expected)
        if case .delete = action, let result { undoPlan?.cancelledLinks = result.undoSnapshot.cancelledLinks }
    }

    public func moveItem(_ id: String, to newState: LibraryState) {
        recordUndo(actionLabel: "Moved to \(newState.rawValue.capitalized)", ids: [id], field: .placement)
        defer { finishRecordingUndo() }
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let previous = items[index]
        guard isVisibleLibraryItem(previous) else {
            dismissUndo()
            return
        }
        var moved = previous
        moved.state = newState
        if newState == .queue {
            let topOrder = items.filter { $0.state == .queue }.map(\.queueOrder).min() ?? 1000.0
            moved.queueOrder = topOrder - 100.0
        }
        do {
            _ = try libraryStore?.triage(itemID: id, to: newState, queueOrder: moved.queueOrder,
                                          expected: previous.toLocalRecord)
            items[index] = moved
            scheduleSpotlightUpsert(for: moved)
            queueLibraryDelivery()
        } catch {
            // A single failed move cannot replace the entire in-memory list.
            dismissUndo()
            bannerMessage = "Couldn’t move this item."
        }
    }

    public func togglePin(_ id: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        do {
            guard let previous = try selectedLibraryRows([id]).first else { return }
            _ = try libraryStore?.setPinned(itemID: id, isPinned: !previous.isPinned, expected: previous)
            items[index].isPinned = !previous.isPinned
            queueLibraryDelivery()
        } catch {
            bannerMessage = "Couldn’t save this change."
        }
    }

    public func toggleFavorite(_ id: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        do {
            guard let previous = try selectedLibraryRows([id]).first else { return }
            _ = try libraryStore?.setFavorite(itemID: id, isFavorite: !previous.isFavorite, expected: previous)
            items[index].isFavorite = !previous.isFavorite
            queueLibraryDelivery()
        } catch {
            bannerMessage = "Couldn’t save this change."
        }
    }

    private func orphanedSaveKeys(_ keys: Set<String>) -> Set<String> {
        keys.subtracting(items.flatMap { [$0.id, $0.articleID] })
    }

    public func deleteItem(_ id: String) {
        recordUndo(actionLabel: "Deleted item", ids: [id], field: .deletion)
        defer { finishRecordingUndo() }
        let removedArticleID: String
        do {
            guard let previous = try selectedLibraryRows([id]).first else { dismissUndo(); return }
            if let cancelled = try libraryStore?.deleteItem(id: id, enqueueDeletion: true, expected: previous) {
                undoPlan?.cancelledLinks = cancelled
            }
            removedArticleID = previous.articleID
        } catch {
            dismissUndo()
            bannerMessage = "Couldn’t delete this item. Check the latest version and try again."
            return
        }
        items.removeAll { $0.id == id }
        let orphaned = orphanedSaveKeys([id, removedArticleID])
        for key in orphaned { lastReadTimestamps.removeValue(forKey: key) }
        annotations.removeAll { $0.itemID == id }
        if selectedArticleID == id {
            selectedArticleID = nil
        }
        scheduleSpotlightDelete(canonicalIDs: Array(orphaned))
        if undoPlan == nil { queueLibraryDelivery() }
    }

    public func reorderQueueItems(visibleIDs: [String], from source: IndexSet, to destination: Int) {
        guard !source.isEmpty, !visibleIDs.isEmpty, Set(visibleIDs).count == visibleIDs.count,
              source.allSatisfy({ visibleIDs.indices.contains($0) }), (0...visibleIDs.count).contains(destination) else {
            return
        }
        var reordered = visibleIDs
        reordered.move(fromOffsets: source, toOffset: destination)
        let orders = Dictionary(reordered.enumerated().map { ($0.element, Double(($0.offset + 1) * 1000)) },
                                uniquingKeysWith: { first, _ in first })
        do {
            let expected = try selectedLibraryRows(Set(visibleIDs))
            try libraryStore?.saveLibraryOrders(orders, owner: signedReadingOwner, expected: expected)
            UserDefaults.standard.set(true, forKey: "readerpod.queue.hasManualOrder")
            var next = items
            for index in next.indices {
                if let order = orders[next[index].id] { next[index].queueOrder = order }
            }
            items = next
            queueLibraryDelivery()
        } catch {
            bannerMessage = "Couldn’t save this order."
        }
    }

    public func updateReadingProgress(itemID: String, locatorID: String, ratio: Double) {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        let current = items[index]
        guard ratio.isFinite, isVisibleLibraryItem(current), current.sourceType != .podcast,
              current.sourceType != .youtube else { return }
        let canComplete = BodyCompletenessPolicy.canRecordCompletionOrAutoArchive(
            bodyCompleteness: current.bodyCompleteness,
            accessState: current.accessState,
            isTranscriptItem: current.isTranscriptItem
        )
        let maxAllowedRatio = canComplete ? 1.0 : 0.85
        let clamped = min(max(ratio, 0), maxAllowedRatio)
        do {
            _ = try libraryStore?.updateProgress(itemID: itemID, locatorID: locatorID, ratio: clamped,
                                                  expected: current.toLocalRecord)
            items[index].progressLocatorID = locatorID
            items[index].progressRatio = clamped
            items[index].readCompleted = current.isCompleted
            queueLibraryDelivery()
        } catch {
            bannerMessage = "Couldn’t save your position."
        }
    }

    /// A menu can survive an account or edition change. Never issue an intent
    /// against whichever row happens to occupy an old selection's identifier.
    struct ReadSelection: Equatable {
        struct Edition: Equatable {
            let itemID: String
            let articleID: String
            let contentVersion: Int
            let owner: String?
            let epoch: UUID
        }
        let edition: Edition
        let revision: Int?
        let completed: Bool

        init?(_ item: LibraryItemViewModel, epoch: UUID?) {
            guard let epoch else { return nil }
            edition = .init(itemID: item.id, articleID: item.articleID,
                            contentVersion: item.contentVersion, owner: item.readOwnerKey, epoch: epoch)
            revision = item.readRevision
            completed = item.isCompleted
        }
    }

    func readSelection(_ item: LibraryItemViewModel) -> ReadSelection? {
        guard isVisibleLibraryItem(item),
              !isAuthenticated || (item.readOwnerKey == signedReadingOwner && item.readRevision != nil)
        else { return nil }
        return .init(item, epoch: relatedSession?.epoch)
    }

    /// A confirmation belongs to a single rendered inbox cohort. A filter,
    /// new arrival, account change or replacement invalidates the whole choice.
    struct InboxReadSelection: Equatable {
        fileprivate let rows: [String: ReadSelection]
        var count: Int { rows.count }
    }

    func inboxReadSelection(_ rows: [LibraryItemViewModel]) -> InboxReadSelection? {
        guard !rows.isEmpty else { return nil }
        var selected: [String: ReadSelection] = [:]
        for item in rows {
            guard item.state == .inbox, !item.isCompleted,
                  selected[item.id] == nil, let snapshot = readSelection(item) else { return nil }
            selected[item.id] = snapshot
        }
        return .init(rows: selected)
    }

    func confirmInboxRead(
        _ approved: InboxReadSelection, visibleUnread: [LibraryItemViewModel], archiveAfter: Bool
    ) -> Bool {
        let current = items.filter { approved.rows[$0.id] != nil }
        guard inboxReadSelection(visibleUnread) == approved, inboxReadSelection(current) == approved else {
            bannerMessage = "The Inbox changed. Review the current list before marking it as read."
            return false
        }
        return applyReadStatus(ids: Set(approved.rows.keys), isRead: true, archiveAfter: archiveAfter)
    }

    @discardableResult
    func toggleReadStatus(_ selection: ReadSelection?) -> Bool {
        guard let selection,
              let item = items.first(where: { $0.id == selection.edition.itemID }),
              readSelection(item) == selection else {
            bannerMessage = "This item changed. Refresh your library and try again."
            return false
        }
        return applyReadStatus(ids: [item.id], isRead: !selection.completed, archiveAfter: false)
    }

    public func setReadStatus(itemID: String, isRead: Bool) {
        _ = applyReadStatus(ids: [itemID], isRead: isRead, archiveAfter: false)
    }

    @discardableResult
    func applyReadStatus(ids: Set<String>, isRead: Bool, archiveAfter: Bool) -> Bool {
        let selected = items.filter { ids.contains($0.id) }
        let owner = ReadingProjection.ownerKey(LiveServicesManager.currentUserID)
        guard !ids.isEmpty, selected.count == ids.count, let libraryStore,
              !discoverSessionClosing,
              selected.allSatisfy({ isVisibleLibraryItem($0) }) else {
            return false
        }
        if isAuthenticated {
            guard let owner, owner == signedReadingOwner else { return false }
            return dispatchReadStatus(selected, owner: owner, completed: isRead, archiveAfter: archiveAfter)
        }
        let field: LibraryStore.UndoField = archiveAfter ? .progressWithPlacement : .progress
        let label = isRead ? (archiveAfter ? "Marked as read and archived" : "Marked as read") : "Marked as unread"
        recordUndo(actionLabel: label, ids: ids, field: field)
        do {
            let changed = try libraryStore.setLocalReadStatus(
                targets: selected.map(\.toLocalRecord), isRead: isRead, archiveAfter: archiveAfter
            )
            let updated = Dictionary(changed.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            var next = items
            for index in next.indices {
                guard let row = updated[next[index].id] else { continue }
                next[index].readCompleted = row.readCompleted
                next[index].progressRatio = row.progressRatio
                next[index].progressLocatorID = row.progressLocatorID
                if archiveAfter { next[index].state = .archive }
            }
            items = next
            finishRecordingUndo()
            for item in items where ids.contains(item.id) { scheduleSpotlightUpsert(for: item) }
            return true
        } catch {
            dismissUndo()
            bannerMessage = "Couldn’t save the read status."
            return false
        }
    }

    public func setTags(_ tags: [String], for itemID: String) {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        var seen = Set<String>()
        let normalized = tags
            .map { raw -> String in
                var clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                while clean.hasPrefix("#") { clean.removeFirst() }
                return clean.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        do {
            guard let previous = try selectedLibraryRows([itemID]).first else { return }
            _ = try libraryStore?.setTags(itemID: itemID, tags: normalized, expected: previous)
            items[index].tags = normalized
            scheduleSpotlightUpsert(for: items[index])
            queueLibraryDelivery()
        } catch {
            bannerMessage = "Couldn’t save the tags."
        }
    }

    public func updateNote(_ note: String, for itemID: String) {
        guard !discoverSessionClosing, let index = items.firstIndex(where: { $0.id == itemID }),
              let libraryStore else { return }
        let existing = items[index]
        guard isVisibleLibraryItem(existing) else { return }
        let value = note.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let result = try libraryStore.setNote(itemID: itemID, note: value, expected: existing.toLocalRecord)
            items[index].note = result.note
            items[index].noteLineage = result.noteLineage
            if !NoteLineage.canSynchronize(value) && existing.readRevision != nil {
                bannerMessage = "Draft saved on this device. Shorten the note to sync it."
            }
            queueLibraryDelivery()
            scheduleSpotlightUpsert(for: items[index])
        } catch {
            bannerMessage = "Couldn’t save the note. Your draft is still here."
        }
    }

    // MARK: - Bulk Actions with Undo

    public func bulkArchive(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let label = ids.count == 1 ? "1 item" : "\(ids.count) items"
        recordUndo(actionLabel: "Archived \(label)", ids: ids, field: .placement)
        defer { finishRecordingUndo() }
        do { try applyBulkLibraryEdit(.archive, ids: ids) }
        catch { dismissUndo(); bannerMessage = "Couldn’t move these items."; return }
        for idx in items.indices where ids.contains(items[idx].id) {
            items[idx].state = .archive
        }
        queueLibraryDelivery()
    }

    public func bulkMoveToQueue(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let label = ids.count == 1 ? "1 item" : "\(ids.count) items"
        recordUndo(actionLabel: "Queued \(label)", ids: ids, field: .placement)
        defer { finishRecordingUndo() }
        do { try applyBulkLibraryEdit(.queue, ids: ids) }
        catch { dismissUndo(); bannerMessage = "Couldn’t move these items."; return }
        for idx in items.indices where ids.contains(items[idx].id) {
            items[idx].state = .queue
        }
        queueLibraryDelivery()
    }

    public func bulkAddTag(_ tag: String, to ids: Set<String>) {
        var clean = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        while clean.hasPrefix("#") { clean.removeFirst() }
        let normalized = clean.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !ids.isEmpty, !normalized.isEmpty else { return }
        let label = ids.count == 1 ? "1 item" : "\(ids.count) items"
        recordUndo(actionLabel: "Tagged \(label) with #\(normalized)", ids: ids, field: .tags)
        defer { finishRecordingUndo() }
        do { try applyBulkLibraryEdit(.addTags([normalized]), ids: ids) }
        catch { dismissUndo(); bannerMessage = "Couldn’t add the tag."; return }
        for idx in items.indices where ids.contains(items[idx].id) {
            items[idx].tags = LocalLibraryRecord.normalizeTags(items[idx].tags + [normalized])
            scheduleSpotlightUpsert(for: items[idx])
        }
        queueLibraryDelivery()
    }

    public func bulkDelete(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let label = ids.count == 1 ? "1 item" : "\(ids.count) items"
        recordUndo(actionLabel: "Deleted \(label)", ids: ids, field: .deletion)
        defer { finishRecordingUndo() }
        do { try applyBulkLibraryEdit(.delete, ids: ids) }
        catch { dismissUndo(); bannerMessage = "Couldn’t delete these items."; return }
        let removedArticleIDs = Set(items.filter { ids.contains($0.id) }.map(\.articleID))
        items.removeAll { ids.contains($0.id) }
        let orphaned = orphanedSaveKeys(ids.union(removedArticleIDs))
        for key in orphaned { lastReadTimestamps.removeValue(forKey: key) }
        annotations.removeAll { ids.contains($0.itemID) }
        if let selected = selectedArticleID, ids.contains(selected) {
            selectedArticleID = nil
        }
        scheduleSpotlightDelete(canonicalIDs: Array(orphaned))
        if undoPlan == nil { queueLibraryDelivery() }
    }

    public func performUndo() {
        defer { dismissUndo() }
        guard let snapshot = undoSnapshot, let plan = undoPlan,
              LiveServicesManager.currentUserID == plan.owner, !discoverSessionClosing else { return }
        let current = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let targets = Dictionary(snapshot.previousItems.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let eligible = plan.rows.filter { row in
            guard let prior = targets[row.id], prior.articleID == row.articleID else { return false }
            if plan.field == .deletion {
                return current[row.id] == nil
            }
            guard let now = current[row.id], let expected = plan.applied[row.id] else { return false }
            return plan.field.matches(row, prior.toLocalRecord)
                && plan.field.matches(now.toLocalRecord, expected)
        }
        let restored: Set<String>
        do {
            restored = try libraryStore?.restoreLocalChange(
                field: plan.field, before: eligible, applied: plan.applied,
                cancelledLinks: plan.cancelledLinks
            ) ?? Set(eligible.map(\.id))
        } catch {
            bannerMessage = "Couldn’t undo this change."
            return
        }
        if restored.count < targets.count {
            bannerMessage = "Some items changed. Their latest changes were kept."
        }
        var next = items
        var dateKeys = Set<String>()
        let indices = Dictionary(next.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { a, _ in a })
        for prior in snapshot.previousItems where restored.contains(prior.id) {
            if plan.field == .deletion {
                next.insert(prior, at: min(plan.offsets[prior.id] ?? next.count, next.count))
                scheduleSpotlightUpsert(for: prior)
            } else if let index = indices[prior.id] {
                switch plan.field {
                case .placement:
                    next[index].state = prior.state
                    next[index].queueOrder = prior.queueOrder
                case .tags:
                    next[index].tags = prior.tags
                case .progress, .progressWithPlacement:
                    next[index].progressRatio = prior.progressRatio
                    next[index].progressLocatorID = prior.progressLocatorID
                    next[index].readCompleted = prior.readCompleted
                    if plan.field == .progressWithPlacement {
                        next[index].state = prior.state
                        next[index].queueOrder = prior.queueOrder
                    }
                case .deletion: continue
                }
                scheduleSpotlightUpsert(for: next[index])
            }
            if plan.field == .deletion {
                dateKeys.formUnion([prior.id, prior.articleID])
            }
        }
        items = next
        if plan.field == .deletion {
            var existing = Set(annotations.map(\.id))
            let recovered = plan.removedAnnotations.filter {
                restored.contains($0.itemID) && existing.insert($0.id).inserted
            }
            if !recovered.isEmpty { annotations.append(contentsOf: recovered) }
            if !plan.cancelledLinks.isEmpty, !restored.isEmpty, !isOfflineMode,
               let lease = discoverSignalSession {
                Task { [weak self] in
                    guard let self, self.discoverSignalSession == lease else { return }
                    _ = await self.flushSharedDeliveries()
                }
            }
        }
        if !dateKeys.isEmpty {
            // A shared key still belongs to another save. Undo cannot rewind its history.
            dateKeys.subtract(current.values.flatMap { [$0.id, $0.articleID] })
            var dates = lastReadTimestamps
            for key in dateKeys where dates[key] == plan.expectedDates[key] {
                dates[key] = plan.previousDates[key]
            }
            lastReadTimestamps = dates
        }
    }

    public func dismissUndo() {
        if undoPlan != nil { queueLibraryDelivery() }
        undoAutoDismissTask?.cancel()
        undoAutoDismissTask = nil
        undoSnapshot = nil
        undoPlan = nil
    }

    // MARK: - RSS Subscriptions & Live Feed Fetching

    public static func friendlyFeedErrorMessage(for error: Error) -> String {
        if let feedError = error as? RSSFeedFetcherError {
            return feedError.errorCategory.feedUserFacingMessage
                ?? "Couldn't refresh this feed right now. Tap Retry to try again."
        }
        let category = FeedRefreshErrorCategory.classify(error)
        return category.feedUserFacingMessage
            ?? "Couldn't refresh this feed right now. Tap Retry to try again."
    }

    public func validateAndSubscribeFeed(
        urlString: String,
        title: String? = nil
    ) async -> Result<FeedSubscriptionItem, Error> {
        guard let lease = currentFeedLease else { return .failure(LibrarySyncError.staleCommit) }
        let timer = ReliabilityOperationTimer()
        let networkState = ReliabilityNetworkState(isOffline: isOfflineMode)
        LiveServicesManager.reliabilityTelemetry.recordSourceAddStarted(
            operationID: timer.operationID,
            sourceType: .rss,
            networkState: networkState
        )
        guard let inputURL = normalizedWebURL(from: urlString) else {
            LiveServicesManager.reliabilityTelemetry.recordSourceAddFailed(
                operationID: timer.operationID,
                sourceType: .rss,
                errorCategory: .invalidInput,
                durationMS: timer.elapsedMilliseconds(),
                networkState: networkState
            )
            return .failure(RSSFeedFetcherError.invalidURL)
        }
        do {
            let (parsed, resolvedURL) = try await RSSFeedFetcher.shared.fetchFeedWithDiscovery(
                from: inputURL.absoluteString,
                maxEntries: 12
            )
            guard lease == currentFeedLease, !Task.isCancelled else { return .failure(CancellationError()) }
            let normalizedFeedURL = resolvedURL.absoluteString
            let cleanHost = (resolvedURL.host ?? inputURL.host ?? "")
                .lowercased()
                .replacingOccurrences(of: "www.", with: "")
            let customTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let parsedTitle = parsed.feedTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTitle = (parsedTitle?.isEmpty == false ? parsedTitle : nil)
                ?? (customTitle?.isEmpty == false ? customTitle : nil)
                ?? cleanHost

            var rows = subscriptions
            let subscription: FeedSubscriptionItem
            if let idx = rows.firstIndex(where: {
                FollowActionIdentity.same($0.feedURL, normalizedFeedURL)
            }) {
                rows[idx].status = .active
                rows[idx].consecutiveFailures = 0
                rows[idx].lastErrorCode = nil
                subscription = rows[idx]
            } else {
                let newSub = FeedSubscriptionItem(
                    feedURL: normalizedFeedURL,
                    title: resolvedTitle,
                    siteDomain: cleanHost,
                    status: .active
                )
                rows.insert(newSub, at: 0)
                subscription = newSub
            }
            guard updateFeedRows(rows, follow: subscription) != nil else {
                return .failure(LibrarySyncError.staleCommit)
            }

            let inserted = ingestParsedFeed(
                parsed,
                subscriptionID: subscription.id,
                fallbackDomain: cleanHost,
                fallbackTitle: resolvedTitle,
                allowTitleUpdate: false
            )
            if inserted > 0 {
                bannerMessage = "Added \(inserted) \(inserted == 1 ? "article" : "articles") to Inbox from \(resolvedTitle)."
            }

            LiveServicesManager.reliabilityTelemetry.recordSourceAddCompleted(
                operationID: timer.operationID,
                sourceType: .rss,
                durationMS: timer.elapsedMilliseconds(),
                itemsAdded: inserted,
                networkState: ReliabilityNetworkState(isOffline: isOfflineMode)
            )
            let updatedSub = subscriptions.first(where: { $0.id == subscription.id }) ?? subscription
            return .success(updatedSub)
        } catch {
            guard lease == currentFeedLease, !Task.isCancelled else { return .failure(CancellationError()) }
            let errCategory: ReliabilityErrorCategory = {
                if let rssErr = error as? RSSFeedFetcherError, case .httpError(let code) = rssErr {
                    return .fromHTTPStatus(code)
                }
                return ReliabilityErrorCategory.classify(error)
            }()
            LiveServicesManager.reliabilityTelemetry.recordSourceAddFailed(
                operationID: timer.operationID,
                sourceType: .rss,
                errorCategory: errCategory,
                durationMS: timer.elapsedMilliseconds(),
                networkState: ReliabilityNetworkState(isOffline: isOfflineMode)
            )
            return .failure(error)
        }
    }

    /// Targeted single-feed refresh returning `nil` on success or a user-friendly error message on failure.
    @discardableResult
    public func refreshRSSFeed(id: String) async -> String? {
        guard let lease = currentFeedLease, let sub = subscriptions.first(where: { $0.id == id }) else {
            return "This subscription could not be found."
        }
        do {
            let (parsed, resolvedURL) = try await RSSFeedFetcher.shared.fetchFeedWithDiscovery(
                from: sub.feedURL,
                maxEntries: 12
            )
            guard stillFollowing(sub.id, url: sub.feedURL, lease: lease) else { return nil }
            let resolvedFeedURL = resolvedURL.absoluteString
            if let idx = subscriptions.firstIndex(where: { $0.id == sub.id }),
               !resolvedFeedURL.isEmpty, sub.feedURL != resolvedFeedURL {
                var next = subscriptions
                next[idx].feedURL = resolvedFeedURL
                guard updateFeedRows(next) != nil else { return "Couldn’t save the refreshed feed." }
            }
            let inserted = ingestParsedFeed(
                parsed,
                subscriptionID: sub.id,
                fallbackDomain: sub.siteDomain,
                fallbackTitle: sub.title,
                allowTitleUpdate: false
            )
            if inserted > 0 {
                bannerMessage = "Added \(inserted) \(inserted == 1 ? "article" : "articles") from \(sub.title)."
            }
            return nil
        } catch {
            guard stillFollowing(sub.id, url: sub.feedURL, lease: lease) else { return nil }
            let friendly = Self.friendlyFeedErrorMessage(for: error)
            if let idx = subscriptions.firstIndex(where: { $0.id == sub.id }) {
                var next = subscriptions
                next[idx].consecutiveFailures += 1
                next[idx].lastErrorCode = friendly
                if next[idx].consecutiveFailures >= 3 {
                    next[idx].status = .error
                }
                updateFeedRows(next)
            }
            return friendly
        }
    }

    /// Restores a previously unfollowed subscription in place without triggering a network re-fetch
    /// (prevents offline Undo from mutating feed status into `.error`).
    public func restoreSubscription(_ sub: FeedSubscriptionItem) {
        guard feedWorkspace.undo == sub, !subscriptions.contains(where: {
            $0.id == sub.id || FollowActionIdentity.same($0.feedURL, sub.feedURL)
        }) else {
            return
        }
        updateFeedRows([sub] + subscriptions, follow: sub)
    }

    public func subscribeFeed(
        urlString: String,
        title: String? = nil,
        sourceKind: FollowedSourceKind? = nil,
        authorID: String? = nil,
        authorAvatarURL: String? = nil,
        telemetryTimer: ReliabilityOperationTimer? = nil
    ) -> Bool {
        guard let lease = currentFeedLease else { return false }
        let timer = telemetryTimer ?? ReliabilityOperationTimer()
        let networkState = ReliabilityNetworkState(isOffline: isOfflineMode)
        let telemetrySourceType: ReliabilitySourceType = (sourceKind == .newsletter) ? .newsletter : .rss
        if telemetryTimer == nil {
            LiveServicesManager.reliabilityTelemetry.recordSourceAddStarted(
                operationID: timer.operationID,
                sourceType: telemetrySourceType,
                networkState: networkState
            )
        }
        guard let url = normalizedWebURL(from: urlString),
              let host = url.host?.lowercased() else {
            LiveServicesManager.reliabilityTelemetry.recordSourceAddFailed(
                operationID: timer.operationID,
                sourceType: telemetrySourceType,
                errorCategory: .invalidInput,
                durationMS: timer.elapsedMilliseconds(),
                networkState: networkState
            )
            bannerMessage = "Enter a valid feed URL."
            return false
        }
        let normalizedFeedURL = url.absoluteString
        guard FollowActionIdentity.key(normalizedFeedURL) != nil else { return false }
        let cleanHost = host.replacingOccurrences(of: "www.", with: "")
        let customTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = customTitle.flatMap { $0.isEmpty ? nil : $0 } ?? cleanHost
        let cleanAuthorID = authorID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let effectiveAuthorID = (cleanAuthorID?.isEmpty == false) ? cleanAuthorID : nil
        let resolvedKind = sourceKind ?? AuthorIdentityMatcher.inferSourceKind(
            feedURL: normalizedFeedURL,
            siteDomain: cleanHost,
            title: resolvedTitle,
            authorID: effectiveAuthorID
        )

        var next = subscriptions
        let subscriptionID: String
        if let target = FollowActionIdentity.match(next, urls: [normalizedFeedURL], author: effectiveAuthorID),
           let existingIdx = next.firstIndex(where: { $0.id == target.id }) {
            subscriptionID = next[existingIdx].id
            if next[existingIdx].authorID == nil, let effectiveAuthorID {
                next[existingIdx].authorID = effectiveAuthorID
                next[existingIdx].sourceKind = resolvedKind
            }
            if next[existingIdx].authorAvatarURL == nil, let authorAvatarURL, !authorAvatarURL.isEmpty {
                next[existingIdx].authorAvatarURL = authorAvatarURL
            }
        } else {
            let newSub = FeedSubscriptionItem(
                feedURL: normalizedFeedURL,
                title: resolvedTitle,
                siteDomain: cleanHost,
                status: .active,
                sourceKind: resolvedKind,
                authorID: effectiveAuthorID,
                authorAvatarURL: authorAvatarURL
            )
            next.insert(newSub, at: 0)
            subscriptionID = newSub.id
        }
        guard let followed = next.first(where: { $0.id == subscriptionID }),
              updateFeedRows(next, follow: followed) != nil else { return false }

        // Asynchronously fetch the live RSS/Atom XML feed and ingest entries into Inbox + sync backend.
        let usedHostAsTitle = (customTitle == nil || customTitle?.isEmpty == true || customTitle?.caseInsensitiveCompare(host) == .orderedSame || customTitle?.caseInsensitiveCompare(cleanHost) == .orderedSame)
        Task { [weak self] in
            guard let self, self.stillFollowing(subscriptionID, url: followed.feedURL, lease: lease) else { return }
            let countBefore = self.items.count
            await self.fetchAndIngestFeed(
                subscriptionID: subscriptionID,
                feedURL: followed.feedURL,
                fallbackDomain: cleanHost,
                fallbackTitle: resolvedTitle,
                allowTitleUpdate: usedHostAsTitle
            )
            guard self.currentFeedLease == lease, !Task.isCancelled else { return }
            let addedCount = max(0, self.items.count - countBefore)
            LiveServicesManager.reliabilityTelemetry.recordSourceAddCompleted(
                operationID: timer.operationID,
                sourceType: telemetrySourceType,
                durationMS: timer.elapsedMilliseconds(),
                itemsAdded: addedCount,
                networkState: ReliabilityNetworkState(isOffline: self.isOfflineMode)
            )

        }
        return true
    }

    /// Pull-to-refresh entry point that fetches live RSS/Atom entries from all active subscriptions
    /// and inserts deduplicated articles into Inbox (persisted to GRDB).
    @discardableResult
    public func refreshAllRSSFeeds() async -> Int {
        guard !isRefreshingFeeds, let lease = currentFeedLease else { return 0 }
        queueFeedDelivery()
        isRefreshingFeeds = true
        defer { if feedWorkspace.lease == lease { isRefreshingFeeds = false } }

        let activeSubs = subscriptions.filter { $0.status != .paused }
        guard !activeSubs.isEmpty else { return 0 }

        var fetchedResults: [(FeedSubscriptionItem, Result<ParsedRSSFeed, Error>)] = []
        await withTaskGroup(of: (FeedSubscriptionItem, Result<ParsedRSSFeed, Error>).self) { group in
            for sub in activeSubs {
                group.addTask {
                    do {
                        let parsed = try await RSSFeedFetcher.shared.fetchFeed(from: sub.feedURL, maxEntries: 10)
                        return (sub, .success(parsed))
                    } catch {
                        return (sub, .failure(error))
                    }
                }
            }
            for await result in group {
                fetchedResults.append(result)
            }
        }

        var totalInserted = 0
        for (sub, result) in fetchedResults {
            guard stillFollowing(sub.id, url: sub.feedURL, lease: lease) else { continue }
            switch result {
            case .success(let parsed):
                let inserted = ingestParsedFeed(
                    parsed,
                    subscriptionID: sub.id,
                    fallbackDomain: sub.siteDomain,
                    fallbackTitle: sub.title,
                    allowTitleUpdate: false
                )
                totalInserted += inserted
            case .failure(let error):
                if let idx = subscriptions.firstIndex(where: { $0.id == sub.id }) {
                    var next = subscriptions
                    next[idx].consecutiveFailures += 1
                    next[idx].lastErrorCode = Self.friendlyFeedErrorMessage(for: error)
                    if next[idx].consecutiveFailures >= 3 {
                        next[idx].status = .error
                    }
                    updateFeedRows(next)
                }
            }
        }

        if totalInserted > 0 {
            bannerMessage = "Fetched \(totalInserted) new \(totalInserted == 1 ? "article" : "articles") from your feeds."
        }
        return totalInserted
    }

    private func fetchAndIngestFeed(
        subscriptionID: String,
        feedURL: String,
        fallbackDomain: String,
        fallbackTitle: String,
        allowTitleUpdate: Bool
    ) async {
        guard let lease = currentFeedLease, stillFollowing(subscriptionID, url: feedURL, lease: lease) else { return }
        do {
            let parsed = try await RSSFeedFetcher.shared.fetchFeed(from: feedURL, maxEntries: 12)
            guard stillFollowing(subscriptionID, url: feedURL, lease: lease) else { return }
            let inserted = ingestParsedFeed(
                parsed,
                subscriptionID: subscriptionID,
                fallbackDomain: fallbackDomain,
                fallbackTitle: fallbackTitle,
                allowTitleUpdate: allowTitleUpdate
            )
            if inserted > 0 {
                bannerMessage = "Added \(inserted) \(inserted == 1 ? "article" : "articles") to Inbox from \(parsed.feedTitle ?? fallbackTitle)."
            }
        } catch {
            guard stillFollowing(subscriptionID, url: feedURL, lease: lease) else { return }
            let friendly = Self.friendlyFeedErrorMessage(for: error)
            if let idx = subscriptions.firstIndex(where: { $0.id == subscriptionID }) {
                var next = subscriptions
                next[idx].consecutiveFailures += 1
                next[idx].lastErrorCode = friendly
                updateFeedRows(next)
            }
            bannerMessage = friendly
        }
    }

    public func clearSubscriptionFeedError(id subscriptionID: String) {
        guard let idx = subscriptions.firstIndex(where: { $0.id == subscriptionID }) else { return }
        var next = subscriptions
        next[idx].status = .active
        next[idx].consecutiveFailures = 0
        next[idx].lastErrorCode = nil
        updateFeedRows(next)
    }

    /// Reuses an already-fetched `ParsedRSSFeed` from `FeedDetailView` so pulling to refresh or retrying
    /// never triggers duplicate network fetches while still updating Inbox items and clearing stale errors.
    @discardableResult
    public func ingestAlreadyParsedFeed(
        _ parsed: ParsedRSSFeed,
        subscriptionID: String,
        resolvedFeedURL: String? = nil
    ) -> Int {
        guard let lease = currentFeedLease, let idx = subscriptions.firstIndex(where: { $0.id == subscriptionID }) else {
            return 0
        }
        if let resolvedFeedURL, !resolvedFeedURL.isEmpty {
            var next = subscriptions
            next[idx].feedURL = resolvedFeedURL
            guard updateFeedRows(next) != nil else { return 0 }
        }
        guard currentFeedLease == lease, let sub = subscriptions.first(where: { $0.id == subscriptionID }) else { return 0 }
        return ingestParsedFeed(
            parsed,
            subscriptionID: sub.id,
            fallbackDomain: sub.siteDomain,
            fallbackTitle: sub.title,
            allowTitleUpdate: false
        )
    }

    @discardableResult
    private func ingestParsedFeed(
        _ parsed: ParsedRSSFeed,
        subscriptionID: String,
        fallbackDomain: String,
        fallbackTitle: String,
        allowTitleUpdate: Bool
    ) -> Int {
        guard let lease = currentFeedLease, let generation = feedWorkspace.generation,
              let store = libraryStore, subscriptions.contains(where: { $0.id == subscriptionID && $0.status != .paused })
        else { return 0 }
        let origin = FeedEntryOrigin(scope: lease.scope, generation: generation, subscriptionID: subscriptionID)
        var existingCanonicalURLs = Set(items.map { $0.canonicalURL.lowercased() })
        let existingDedupCandidates: [InboxDedupCandidate] = items.map { existing in
            InboxDedupCandidate(
                id: existing.id,
                title: existing.title,
                sourceDomain: existing.sourceDomain,
                authors: existing.authors,
                publishedAt: existing.publishedAt ?? existing.savedAt,
                isAuthorizedNewsletter: Self.isEmailNewsletterItem(existing),
                isUnreadInboxOnly: existing.state == .inbox && existing.readingStatus == .unread && existing.note.isEmpty
            )
        }
        var insertedCount = 0
        let feedDisplayName = (parsed.feedTitle?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackTitle
        var nextInboxOrder = (items.filter { $0.state == .inbox }.map(\.queueOrder).min() ?? 1000.0) - 100.0

        for entry in parsed.entries {
            guard let entryURL = URL(string: entry.link) else { continue }
            let canonical = canonicalizeURLString(entryURL)
            guard !existingCanonicalURLs.contains(canonical.lowercased()) else { continue }

            let entryDomain = (entryURL.host?.lowercased().replacingOccurrences(of: "www.", with: "")) ?? fallbackDomain
            let authorName = entry.author ?? feedDisplayName
            let incomingCandidate = InboxDedupCandidate(
                id: canonical,
                title: entry.title,
                sourceDomain: entryDomain,
                authors: [authorName],
                publishedAt: entry.publishedAt ?? Date(),
                isAuthorizedNewsletter: false,
                isUnreadInboxOnly: true
            )
            // Zone B/C private dedup: if user already owns an authorized email newsletter for this exact issue, skip duplicate RSS copy.
            if InboxNewsletterDeduplicator.shouldSkipPublicFeedEntry(incomingCandidate, existingItems: existingDedupCandidates) {
                continue
            }
            existingCanonicalURLs.insert(canonical.lowercased())
            let stableID = "rss-\(UUID().uuidString)"
            let isVerifiedFull = entry.bodyCompleteness == .full
            let blocks = isVerifiedFull ? entry.contentBlocks(idPrefix: stableID) : []
            let wordCount = blocks.reduce(0) { $0 + $1.plainText.split(whereSeparator: \.isWhitespace).count }
            let estimatedMinutes = isVerifiedFull ? max(2, min(45, max(1, wordCount / 220))) : 3

            let newItem = normalizeAuthors(for: LibraryItemViewModel(
                id: stableID,
                articleID: "art-\(stableID)",
                sourceType: .web,
                canonicalURL: canonical,
                sourceDomain: entryDomain,
                title: entry.title,
                authors: [authorName],
                summary: entry.summary,
                state: .inbox,
                queueOrder: nextInboxOrder,
                isPinned: false,
                isFavorite: false,
                tags: [],
                note: "",
                accessState: isVerifiedFull ? .publicFull : .partialExtraction,
                fallbackReason: nil,
                importStatus: isVerifiedFull ? "ready" : "queued",
                estimatedMinutes: estimatedMinutes,
                publishedAt: entry.publishedAt ?? Date(),
                savedAt: Date(),
                progressLocatorID: nil,
                progressRatio: 0,
                readOwnerKey: lease.scope.owner,
                blocks: blocks,
                transcriptMetadata: nil,
                transcriptSegments: [],
                savedVia: .rss,
                bodyCompleteness: entry.bodyCompleteness,
                feedPreview: FeedLinkPreview(entry: entry), contentVersion: entry.contentVersion
            ))
            do {
                try store.cacheLibraryBody(for: newItem.toLocalRecord, blocks: blocks, transcript: [], feedOrigin: origin)
            } catch {
                bannerMessage = "Some feed items couldn’t be saved. Refresh to try again."
                break
            }
            nextInboxOrder -= 10.0
            items.insert(newItem, at: 0)
            scheduleSpotlightUpsert(for: newItem)
            insertedCount += 1
        }

        if let idx = subscriptions.firstIndex(where: { $0.id == subscriptionID }) {
            var next = subscriptions
            if allowTitleUpdate, let realTitle = parsed.feedTitle, !realTitle.isEmpty {
                next[idx].title = realTitle
            }
            next[idx].status = .active
            next[idx].consecutiveFailures = 0
            next[idx].lastErrorCode = nil
            if let count = try? store.database.unreadFeedCount(origin) {
                next[idx].unreadInboxCount = count
            }
            updateFeedRows(next)
        }
        return insertedCount
    }

    public func unsubscribeFeed(_ id: String, clearUnreadInbox: Bool = false) {
        _ = removeFollow(id, clearUnreadInbox: clearUnreadInbox)
    }

    func removeFollow(_ id: String, clearUnreadInbox: Bool) -> Bool {
        guard let sub = subscriptions.first(where: { $0.id == id }) else { return false }
        let notes = Set((annotations + hiddenLibraryAnnotations).map(\.itemID))
        let selected: [LocalLibraryRecord]? = clearUnreadInbox ? items.compactMap { item in
            guard item.state == .inbox, item.savedVia == .rss, item.readingStatus == .unread,
                  !notes.contains(item.id), lastReadTimestamps[item.id] == nil,
                  lastReadTimestamps[item.articleID] == nil, item.id != selectedArticleID
            else { return nil }
            return item.toLocalRecord
        } : nil
        guard let commit = updateFeedRows(subscriptions.filter { $0.id != id }, removing: sub, clear: selected)
        else { return false }
        if !commit.removed.isEmpty {
            let keys = Set(items.filter { commit.removed.contains($0.id) }.flatMap { [$0.id, $0.articleID] })
            items.removeAll { commit.removed.contains($0.id) }
            scheduleSpotlightDelete(canonicalIDs: Array(orphanedSaveKeys(keys)))
        }
        return true
    }

    // MARK: - Helpers

    private func loadOrSeedFromDatabase(seedItems: [LibraryItemViewModel]) {
        guard let scope = localLibraryScope else { items = []; return }
        let seeds = seedItems.filter { scope.permits($0.readOwnerKey, revision: $0.readRevision) }
        guard let store = libraryStore, let database else { items = seeds; return }
        if apiClient != nil { try? publishSignedShareOpening() }
        guard let inventory = try? database.scopedLibrary(scope) else { items = []; return }
        hasUnverifiedDeviceSaves = inventory.hasUnverifiedDeviceSaves
        let account = scope.owner
        let persisted = inventory.rows
        let legacyStubArticleIDs: Set<String> = [
            "art-yt-cs61a",
            "art-paywall-example",
            "art-rss-stratechery",
            "art-pg-great-work",
            "art-pg-need-to-read",
            "art-pg-writes-and-write-nots",
            "art-matuschak-books",
            "art-quanta-world-models",
            "art-aeon-deep-attention",
            "art-burkeman-river",
            "art-willison-llms",
            "art-stratechery-ai"
        ]
        let savedSeedVersion = UserDefaults.standard.integer(forKey: Self.seedVersionKey)
        let hasLegacyStubs = persisted.contains { legacyStubArticleIDs.contains($0.articleID) }

        if savedSeedVersion < Self.currentSeedVersion || hasLegacyStubs {
            // Ignore old sample rows without deleting an unverified save.
            let userSaved = persisted.filter { !legacyStubArticleIDs.contains($0.articleID) }
            let hydratedUserSaved = loadedLibraryItems(userSaved, store: store, owner: account)
            self.items = hydratedUserSaved + seeds
            if !seeds.isEmpty {
                persistAllToLocalDatabase(includeContent: true)
            }
            UserDefaults.standard.set(Self.currentSeedVersion, forKey: Self.seedVersionKey)
        } else {
            let hydratedPersisted = loadedLibraryItems(persisted, store: store, owner: account)
            if hydratedPersisted.isEmpty && !seeds.isEmpty {
                self.items = seeds
                persistAllToLocalDatabase(includeContent: true)
            } else {
                self.items = hydratedPersisted
            }
        }
    }

    public func reloadFromDatabase() {
        guard let scope = localLibraryScope, let store = libraryStore, let database,
              let inventory = try? database.scopedLibrary(scope) else {
            clearLibraryPresentation()
            return
        }
        if let annotationScope, annotationScope != scope { clearLibraryPresentation() }
        hasUnverifiedDeviceSaves = inventory.hasUnverifiedDeviceSaves
        items = loadedLibraryItems(inventory.rows, store: store, owner: scope.owner)
        loadFeedWorkspace()
        scopeLibraryAnnotations()
        normalizePersistedAuthors()
    }

    private func loadedLibraryItems(
        _ records: [LocalLibraryRecord], store: LibraryStore, owner: String?
    ) -> [LibraryItemViewModel] {
        let markdown = LiveServicesManager.isFeatureEnabled(.markdownFirstReader)
        let guarded = owner.flatMap { try? store.libraryReplica(owner: $0) }
            .map { Set($0.items.values.filter(\.guardedPublishedBody).map(\.id)) } ?? []
        func isProtected(_ row: LocalLibraryRecord) -> Bool {
            guarded.contains(row.id) || (row.id.hasPrefix("discover-pending-") && row.sourceType == SourceType.web.rawValue)
        }
        let bodies = (try? store.cachedLibraryBodies(
            for: records.filter { !isProtected($0) }, owner: owner, includeMarkdown: markdown
        )) ?? [:]
        return records.map { source in
            if isProtected(source) {
                return LibraryItemViewModel(from: source, blocks: [], transcriptSegments: []).withoutPublishedBody()
            }
            var record = source
            let body = bodies[record.id]
            var blocks = body?.blocks ?? []
            if let doc = body?.document, doc.contentVersion == record.contentVersion,
               doc.contentFormat == MarkdownBlockProjector.canonicalContentFormat,
               let text = doc.markdownBody, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let projected = ArticleDocumentProjectionCache.shared.projectAndCache(
                    articleID: record.articleID, contentVersion: doc.contentVersion, markdown: text,
                    contentSha256: doc.contentSha256, sidecar: doc.decodedSidecar()
                )
                if !projected.blocks.isEmpty { blocks = projected.blocks }
            }
            let transcript = body?.transcript ?? []
            if record.readOwnerKey != nil && record.readRevision != nil && blocks.isEmpty && transcript.isEmpty {
                record.bodyCompleteness = BodyCompleteness.empty.rawValue
            }
            return LibraryItemViewModel(from: record, blocks: blocks, transcriptSegments: transcript)
        }
    }

    func storedDocument(_ content: ArticleContentPayload) -> LocalArticleDocumentRecord? {
        guard content.contentFormat == MarkdownBlockProjector.canonicalContentFormat,
              let text = content.markdownBody, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return LocalArticleDocumentRecord(
            articleID: content.articleID, contentVersion: content.contentVersion,
            contentFormat: MarkdownBlockProjector.canonicalContentFormat, markdownBody: text,
            contentSha256: content.contentSha256, sidecarJSON: LocalArticleDocumentRecord.encodeSidecar(content.sidecar)
        )
    }

    private func normalizeAuthors(for item: LibraryItemViewModel) -> LibraryItemViewModel {
        let normalizedDomain = AuthorDirectory.normalizedDomain(from: item.sourceDomain)
        guard !normalizedDomain.isEmpty else { return item }

        let cleanedAuthors = item.authors
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let matchesRawDomain = cleanedAuthors.count == 1
            && AuthorDirectory.normalizedDomain(from: cleanedAuthors[0]) == normalizedDomain

        guard cleanedAuthors.isEmpty || matchesRawDomain,
              let resolvedProfile = AuthorDirectory.profile(forDomain: item.sourceDomain),
              resolvedProfile.isPersonalSite,
              !resolvedProfile.displayName.isEmpty,
              AuthorDirectory.normalizedDomain(from: resolvedProfile.displayName) != normalizedDomain else {
            return item
        }

        var updated = item
        updated.authors = [resolvedProfile.displayName]
        return updated
    }

    private func normalizePersistedAuthors() {
        for idx in items.indices {
            let normalized = normalizeAuthors(for: items[idx])
            if normalized.authors != items[idx].authors {
                items[idx] = normalized
                persist(normalized)
            }
        }
    }

    private func recordUndo(actionLabel: String, ids: Set<String>, field: LibraryStore.UndoField) {
        dismissUndo()
        let previous = items.filter { ids.contains($0.id) }
        guard !previous.isEmpty else { return }
        let rows: [LocalLibraryRecord]
        do {
            let persisted = try libraryStore?.undoRows(for: ids) ?? previous.map(\.toLocalRecord)
            if field == .placement || field == .tags {
                let existing = Set(persisted.map(\.id))
                rows = persisted + previous.compactMap {
                    !existing.contains($0.id) && $0.readRevision == nil ? $0.toLocalRecord : nil
                }
            } else { rows = persisted }
        } catch {
            // Never offer an undo we cannot safely persist.
            return
        }
        let keys = Set(previous.flatMap { [$0.id, $0.articleID] })
        let positions = items.enumerated().filter { ids.contains($0.element.id) }
        undoPlan = UndoPlan(
            owner: LiveServicesManager.currentUserID, field: field, rows: rows,
            offsets: Dictionary(positions.map { ($0.element.id, $0.offset) }, uniquingKeysWith: { a, _ in a }),
            removedAnnotations: field == .deletion ? annotations.filter {
                ids.contains($0.itemID)
            } : [],
            previousDates: lastReadTimestamps.filter { keys.contains($0.key) }
        )
        undoSnapshot = LibraryUndoSnapshot(
            actionLabel: actionLabel,
            previousItems: previous
        )
        undoAutoDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.dismissUndo()
        }
    }

    private func finishRecordingUndo() {
        guard var plan = undoPlan, let snapshot = undoSnapshot else { return }
        let keys = Set(snapshot.previousItems.flatMap { [$0.id, $0.articleID] })
        plan.expectedDates = lastReadTimestamps.filter { keys.contains($0.key) }
        for item in items where plan.offsets[item.id] != nil { plan.applied[item.id] = item.toLocalRecord }
        undoPlan = plan
    }

    @discardableResult
    internal func persistImportedItem(_ item: LibraryItemViewModel, includeContent: Bool = true) -> Bool {
        persist(item, includeContent: includeContent)
    }

    /// Import is not a user edit of a previously existing annotation.
    /// Prove this account still owns the local save and persist new rows
    /// before adding them to the Notebook projection or reporting a count.
    internal func persistImportedAnnotations(_ additions: [ReaderAnnotation], scope: LibraryScope) -> Bool {
        guard !additions.isEmpty, scope == localLibraryScope, annotationScope == scope,
              let database, let first = additions.first, additions.allSatisfy({
                  $0.itemID == first.itemID && $0.articleID == first.articleID
              }), let libraryStore,
              let record = try? libraryStore.fetchItem(id: first.itemID),
              record.articleID == first.articleID && record.readOwnerKey == scope.owner,
              items.contains(where: {
                  $0.id == first.itemID && $0.articleID == first.articleID &&
                  $0.readOwnerKey == scope.owner && isVisibleLibraryItem($0)
              }) else { return false }
        let visible = additions + annotations
        do {
            let payload = try JSONEncoder().encode((visible + hiddenLibraryAnnotations).map(PersistedAnnotationDTO.init(from:)))
            try database.storeAnnotations(payload, scope: scope)
        } catch { return false }
        let wasHydrating = isHydratingPersistedState
        isHydratingPersistedState = true
        defer { isHydratingPersistedState = wasHydrating }
        annotations = visible
        return true
    }

    @discardableResult
    func persist(
        _ item: LibraryItemViewModel, includeContent: Bool = false, document: LocalArticleDocumentRecord? = nil
    ) -> Bool {
        guard isVisibleLibraryItem(item), let store = libraryStore else { return false }
        var record = item.toLocalRecord
        let blocksWordCount = item.blocks.reduce(0) { count, block in
            guard block.blockType != "image" else { return count }
            return count + block.plainText.split(whereSeparator: \.isWhitespace).count
        }
        if item.sourceType == .podcast || item.sourceType == .youtube {
            record.durationSeconds = max(60, item.estimatedMinutes * 60)
            record.wordCount = max(blocksWordCount, item.estimatedMinutes * 225)
        } else {
            record.wordCount = max(blocksWordCount, item.estimatedMinutes * 225)
        }
        do {
            if includeContent, !needsGuardedPublishedBody(item),
               !(item.isPendingDiscoverSave && !item.isTranscriptItem),
               record.acceptsLibraryBody, !item.blocks.isEmpty || !item.transcriptSegments.isEmpty {
                try store.cacheLibraryBody(
                    for: record, blocks: item.blocks, transcript: item.transcriptSegments, document: document
                )
            } else {
                try store.upsert(record)
            }
        } catch {
            if !isHydratingPersistedState {
                bannerMessage = "The offline copy couldn’t be saved. Try again."
            }
            return false
        }
        if !isHydratingPersistedState {
            scheduleSpotlightUpsert(for: item)
        }
        return true
    }


    private func scopeLibraryAnnotations() {
        let hydrating = isHydratingPersistedState
        isHydratingPersistedState = true
        defer { isHydratingPersistedState = hydrating }
        guard let scope = localLibraryScope, let database else {
            annotationScope = nil
            annotations = []
            hiddenLibraryAnnotations = []
            return
        }
        if annotationScope != scope {
            annotationScope = nil
            annotations = []
            hiddenLibraryAnnotations = []
            do {
                if let data = try database.scopedAnnotations(scope) {
                    annotations = try JSONDecoder().decode([PersistedAnnotationDTO].self, from: data)
                        .map { $0.toModel() }
                } else if case .account = scope {
                    let owners = try database.legacyAnnotationOwners(scope)
                    let legacy = Self.loadPersistedAnnotations()
                    let proven = legacy.filter { owners[$0.itemID] == $0.articleID }
                    if !proven.isEmpty {
                        let payload = try JSONEncoder().encode(proven.map(PersistedAnnotationDTO.init(from:)))
                        try database.storeAnnotations(payload, scope: scope)
                        let other = legacy.filter { owners[$0.itemID] != $0.articleID }
                        let remainder = try JSONEncoder().encode(other.map(PersistedAnnotationDTO.init(from:)))
                        UserDefaults.standard.set(remainder, forKey: Self.annotationsDefaultsKey)
                        annotations = proven
                    }
                }
                annotationScope = scope
            } catch {
                bannerMessage = "Annotations couldn’t be loaded. Reopen the library to try again."
                return
            }
        }
        let active = Dictionary(items.filter { isVisibleLibraryItem($0) }.map { ($0.id, $0.articleID) },
                                uniquingKeysWith: { first, _ in first })
        discoverSaveBindings = [:]
        discoverBookmarkIDs = []
        discoverGuardedBodyIDs = []
        refreshPausedSharedLinks()
        if let owner = signedReadingOwner, let libraryStore,
           let replica = try? libraryStore.libraryReplica(owner: owner) {
            discoverSaveBindings = replica.discoverBindings ?? [:]
            discoverBookmarkIDs = Set(replica.items.values.filter(\.isDiscoverLink).map(\.id))
            discoverGuardedBodyIDs = Set(replica.items.values.filter(\.guardedPublishedBody).map(\.id))
        }
        let all = applyDiscoverBindings(discoverSaveBindings, to: annotations + hiddenLibraryAnnotations, items: items)
        hiddenLibraryAnnotations = all.filter { active[$0.itemID] != $0.articleID }
        annotations = all.filter { active[$0.itemID] == $0.articleID }
        if let owner = signedReadingOwner, let libraryStore,
           let drafts = try? libraryStore.pendingLibraryAnchors(owner: owner) {
            libraryAnchorConflicts = drafts.filter(\.conflict)
            annotations = Self.overlayLibraryDrafts(drafts, on: annotations, items: items)
        } else { libraryAnchorConflicts = [] }
    }

    private func persistAnnotations() {
        guard let scope = annotationScope, scope == localLibraryScope, let database else { return }
        let dtos = (annotations + hiddenLibraryAnnotations).map(PersistedAnnotationDTO.init(from:))
        do {
            try database.storeAnnotations(JSONEncoder().encode(dtos), scope: scope)
        } catch {
            bannerMessage = "Your latest annotation changes haven’t been saved on this device."
        }
    }

    private static func loadPersistedAnnotations() -> [ReaderAnnotation] {
        guard let data = UserDefaults.standard.data(forKey: annotationsDefaultsKey),
              let dtos = try? JSONDecoder().decode([PersistedAnnotationDTO].self, from: data) else {
            return []
        }
        return dtos.map { $0.toModel() }
    }

    private func persistAllToLocalDatabase(includeContent: Bool = false) {
        for item in items {
            persist(item, includeContent: includeContent)
        }
    }

    private func persistLanguagePreferences() {
        LanguagePreferences.shared.preferredReadingLanguage = languagePreferences.preferredReadLanguage
        let dto = PersistedLanguagePreferencesDTO(from: languagePreferences)
        if let data = try? JSONEncoder().encode(dto) {
            UserDefaults.standard.set(data, forKey: Self.languagePreferencesDefaultsKey)
        }
    }

    private static func loadPersistedLanguagePreferences() -> LanguageAudioPreferences? {
        guard let data = UserDefaults.standard.data(forKey: languagePreferencesDefaultsKey),
              let dto = try? JSONDecoder().decode(PersistedLanguagePreferencesDTO.self, from: data) else {
            return nil
        }
        return dto.toModel()
    }

    private static func loadPersistedAppearance() -> ReaderAppearanceSettings {
        let defaults = UserDefaults.standard
        var loaded = ReaderAppearanceSettings()
        if let savedThemeRaw = defaults.string(forKey: readerThemeDefaultsKey)
            ?? defaults.string(forKey: legacyReaderThemeDefaultsKey),
           let savedTheme = ReaderTheme(rawValue: savedThemeRaw) {
            loaded.theme = savedTheme
        }
        if let savedFontRaw = defaults.string(forKey: readerFontFamilyDefaultsKey),
           let savedFont = ReaderFontFamily(rawValue: savedFontRaw) {
            if let migratedChinese = savedFont.migratedChineseFont {
                loaded.chineseFontFamily = migratedChinese
                loaded.fontFamily = .newsreader
            } else if savedFont.isLatinScript {
                loaded.fontFamily = savedFont
            }
        }
        if let savedChineseRaw = defaults.string(forKey: readerChineseFontFamilyDefaultsKey),
           let savedChinese = ReaderChineseFontFamily(rawValue: savedChineseRaw) {
            loaded.chineseFontFamily = savedChinese
        }
        if defaults.object(forKey: readerFontSizeDefaultsKey) != nil {
            let size = defaults.double(forKey: readerFontSizeDefaultsKey)
            if size >= 12 && size <= 36 {
                loaded.fontSize = size
            }
        }
        if defaults.object(forKey: readerLineSpacingDefaultsKey) != nil {
            let spacing = defaults.double(forKey: readerLineSpacingDefaultsKey)
            if spacing >= 0 && spacing <= 24 {
                loaded.lineSpacing = spacing
            }
        }
        if let savedMarginRaw = defaults.string(forKey: readerMarginWidthDefaultsKey),
           let savedMargin = ReaderMarginWidth(rawValue: savedMarginRaw) {
            loaded.marginWidth = savedMargin
        }
        return loaded
    }

    private func persistReadingActivityTimestamps() {
        var payload = lastReadTimestamps
        if payload.count > 250 {
            let newest = payload.sorted { $0.value > $1.value }.prefix(250)
            payload = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
        UserDefaults.standard.set(payload, forKey: Self.readingActivityTimestampsDefaultsKey)
    }

    private static func loadPersistedReadingActivityTimestamps() -> [String: TimeInterval] {
        guard let raw = UserDefaults.standard.dictionary(forKey: readingActivityTimestampsDefaultsKey) else {
            return [:]
        }
        var result: [String: TimeInterval] = [:]
        for (key, value) in raw {
            if let ts = value as? TimeInterval {
                result[key] = ts
            } else if let intVal = value as? Int {
                result[key] = TimeInterval(intVal)
            }
        }
        return result
    }

    private func normalizedWebURL(from rawURL: String) -> URL? {
        QueueLinkAddress.parse(rawURL)
    }

    private func canonicalizeURLString(_ url: URL) -> String {
        ShareHandoff.libraryURL(url)
    }

    private func detectSourceType(host: String, path: String, xSaveMode: XSaveMode?) -> SourceType {
        if host.contains("x.com") || host.contains("twitter.com") {
            if xSaveMode == .linkedArticle { return .web }
            return path.contains("/article/") ? .xArticle : .xPost
        }
        if host.contains("mp.weixin.qq.com") {
            return .wechat
        }
        if host.contains("youtube.com") || host.contains("youtu.be") {
            return .youtube
        }
        if host.contains("podcasts.apple.com") || host.contains("open.spotify.com") {
            return .podcast
        }
        let lowerPath = path.lowercased()
        if lowerPath.hasSuffix(".mp3") || lowerPath.hasSuffix(".m4a") || lowerPath.hasSuffix(".wav") || lowerPath.hasSuffix(".aac") {
            return .podcast
        }
        return .web
    }
}


// MARK: - UserDefaults Persistence DTOs

struct PersistedSubscriptionDTO: Codable {
    let id: String
    let feedURL: String
    let title: String
    let siteDomain: String
    let statusRaw: String
    let lastErrorCode: String?
    let consecutiveFailures: Int
    let unreadInboxCount: Int
    let sourceKindRaw: String?
    let authorID: String?
    let feedID: String?
    let authorAvatarURL: String?

    init(from item: FeedSubscriptionItem) {
        self.id = item.id
        self.feedURL = item.feedURL
        self.title = item.title
        self.siteDomain = item.siteDomain
        self.statusRaw = item.status.rawValue
        self.lastErrorCode = item.lastErrorCode
        self.consecutiveFailures = item.consecutiveFailures
        self.unreadInboxCount = item.unreadInboxCount
        self.sourceKindRaw = item.sourceKind.rawValue
        self.authorID = item.authorID
        self.feedID = item.feedID
        self.authorAvatarURL = item.authorAvatarURL
    }

    func toModel() -> FeedSubscriptionItem {
        FeedSubscriptionItem(
            id: id,
            feedURL: feedURL,
            title: title,
            siteDomain: siteDomain,
            status: FeedSubscriptionStatus(rawValue: statusRaw) ?? .active,
            lastErrorCode: lastErrorCode,
            consecutiveFailures: consecutiveFailures,
            unreadInboxCount: unreadInboxCount,
            sourceKind: sourceKindRaw.flatMap(FollowedSourceKind.init(rawValue:)),
            authorID: authorID,
            feedID: feedID,
            authorAvatarURL: authorAvatarURL
        )
    }
}

private struct PersistedAnnotationDTO: Codable {
    let id: String
    let itemID: String
    let articleID: String
    let articleTitle: String
    let sourceDomain: String
    let locatorID: String
    let utf16Start: Int?
    let utf16Length: Int?
    let quotedText: String
    let prefixContext: String?
    let suffixContext: String?
    let trackRaw: String?
    let contentVersion: Int?
    let presentationStyleRaw: String?
    let noteBody: String
    let colorRaw: String
    let viewLanguage: String
    let createdAt: Date
    let updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case id, itemID, articleID, articleTitle, sourceDomain, locatorID
        case utf16Start, utf16Length, quotedText, prefixContext, suffixContext
        case trackRaw, contentVersion, presentationStyleRaw
        case noteBody, colorRaw, viewLanguage, createdAt, updatedAt
    }

    init(from item: ReaderAnnotation) {
        self.id = item.id
        self.itemID = item.itemID
        self.articleID = item.articleID
        self.articleTitle = item.articleTitle
        self.sourceDomain = item.sourceDomain
        self.locatorID = item.locatorID
        self.utf16Start = item.utf16Start
        self.utf16Length = item.utf16Length
        self.quotedText = item.quotedText
        self.prefixContext = item.prefixContext
        self.suffixContext = item.suffixContext
        self.trackRaw = item.isLegacyTrackInferred ? nil : item.track.rawValue
        self.contentVersion = item.contentVersion
        self.presentationStyleRaw = item.presentationStyle.rawValue
        self.noteBody = item.noteBody
        self.colorRaw = item.color.rawValue
        self.viewLanguage = item.viewLanguage
        self.createdAt = item.createdAt
        self.updatedAt = item.updatedAt
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.itemID = try c.decode(String.self, forKey: .itemID)
        self.articleID = try c.decode(String.self, forKey: .articleID)
        self.articleTitle = try c.decode(String.self, forKey: .articleTitle)
        self.sourceDomain = try c.decode(String.self, forKey: .sourceDomain)
        self.locatorID = try c.decode(String.self, forKey: .locatorID)
        self.utf16Start = try c.decodeIfPresent(Int.self, forKey: .utf16Start)
        self.utf16Length = try c.decodeIfPresent(Int.self, forKey: .utf16Length)
        self.quotedText = try c.decode(String.self, forKey: .quotedText)
        self.prefixContext = try c.decodeIfPresent(String.self, forKey: .prefixContext)
        self.suffixContext = try c.decodeIfPresent(String.self, forKey: .suffixContext)
        self.trackRaw = try c.decodeIfPresent(String.self, forKey: .trackRaw)
        self.contentVersion = try c.decodeIfPresent(Int.self, forKey: .contentVersion)
        self.presentationStyleRaw = try c.decodeIfPresent(String.self, forKey: .presentationStyleRaw)
        self.noteBody = try c.decode(String.self, forKey: .noteBody)
        self.colorRaw = try c.decode(String.self, forKey: .colorRaw)
        self.viewLanguage = try c.decode(String.self, forKey: .viewLanguage)
        self.createdAt = try c.decode(Date.self, forKey: .createdAt)
        self.updatedAt = try c.decode(Date.self, forKey: .updatedAt)
    }

    func toModel() -> ReaderAnnotation {
        let explicitTrack = trackRaw.flatMap(HighlightTrack.init(rawValue:))
        return ReaderAnnotation(
            id: id,
            itemID: itemID,
            articleID: articleID,
            articleTitle: articleTitle,
            sourceDomain: sourceDomain,
            locatorID: locatorID,
            utf16Start: utf16Start,
            utf16Length: utf16Length,
            quotedText: quotedText,
            prefixContext: prefixContext,
            suffixContext: suffixContext,
            track: explicitTrack ?? .original,
            isLegacyTrackInferred: explicitTrack == nil,
            contentVersion: contentVersion ?? 1,
            presentationStyle: presentationStyleRaw.flatMap(HighlightPresentationStyle.init(rawValue:)) ?? .highlight,
            noteBody: noteBody,
            color: HighlightColor(rawValue: colorRaw) ?? .yellow,
            viewLanguage: viewLanguage,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }
}

private struct PersistedLanguagePreferencesDTO: Codable {
    let preferredReadLanguageRaw: String
    let autoTranslateArticles: Bool
    let translateDiscoverCards: Bool
    let ttsFollowsReadingLanguage: Bool
    let preferredAudioLanguageRaw: String

    init(from prefs: LanguageAudioPreferences) {
        self.preferredReadLanguageRaw = prefs.preferredReadLanguage.rawValue
        self.autoTranslateArticles = prefs.autoTranslateArticles
        self.translateDiscoverCards = prefs.translateDiscoverCards
        self.ttsFollowsReadingLanguage = prefs.ttsFollowsReadingLanguage
        self.preferredAudioLanguageRaw = prefs.preferredAudioLanguage.rawValue
    }

    func toModel() -> LanguageAudioPreferences {
        let fallback = LanguagePreferences.defaultPreferredLanguage()
        var prefs = LanguageAudioPreferences()
        prefs.preferredReadLanguage = SupportedLanguage(rawValue: preferredReadLanguageRaw) ?? fallback
        prefs.autoTranslateArticles = autoTranslateArticles
        prefs.translateDiscoverCards = translateDiscoverCards
        prefs.ttsFollowsReadingLanguage = ttsFollowsReadingLanguage
        prefs.preferredAudioLanguage = SupportedLanguage(rawValue: preferredAudioLanguageRaw) ?? fallback
        return prefs
    }
}
