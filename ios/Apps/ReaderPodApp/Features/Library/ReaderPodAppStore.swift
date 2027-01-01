import Foundation
import Observation
import ReaderPodCore
import SwiftUI
import UserNotifications

// MARK: - Main App Store

@MainActor
@Observable
public final class ReaderPodAppStore {
    public static let appGroupIdentifier = Bundle.main.object(forInfoDictionaryKey: "READERPOD_APP_GROUP") as? String ?? ""
    public static weak var current: ReaderPodAppStore?
    private static let seedVersionKey = "readerpod.seedVersion"
    private static let kindleEmailDefaultsKey = "readerpod.connections.kindleEmail"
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
    private static let personalizationEnabledDefaultsKey = "readerpod.discover.personalizationEnabled"
    private static let dismissedDiscoverTargetsDefaultsKey = "readerpod.discover.dismissedTargets.v1"
    public static let preferredDiscoverTopicsDefaultsKey = "readerpod.discover.preferredTopics"
    private static let legacyDiscoverFeedbackKeyPrefix = "readerpod.discover.feedback."
    private static let readingActivityTimestampsDefaultsKey = "readerpod.readingActivity.lastReadAt.v1"
    private static let getStartedDismissedDefaultsKey = "readerpod.getStartedDismissed"
    private static let saveFromPhoneDefaultsKey = "readerpod.hasEnabledSaveFromPhone"
    private static let subscriptionsDefaultsKey = "readerpod.persisted.subscriptions.v1"
    private static let annotationsDefaultsKey = "readerpod.persisted.annotations.v1"
    private static let languagePreferencesDefaultsKey = "readerpod.persisted.languagePreferences.v1"
    internal nonisolated static let forwardingAliasDefaultsKey = "readerpod.forwarding.inboxAlias"
    internal nonisolated static let forwardingAliasOwnerDefaultsKey = "readerpod.forwarding.inboxAliasOwnerID"
    private nonisolated static let cloudRefreshMaxPages = 25
    private nonisolated static let cloudRefreshMaxItems = 500
    private nonisolated static let cloudRefreshMaxEagerContentFetches = 50
    private nonisolated static let maxCloudNoteLength = 4_000
    private nonisolated static let maxCloudLocatorLength = 48
    private nonisolated static let maxBulkActionBatchSize = 200
    private static let currentSeedVersion = 5

    private var isHydratingPersistedState: Bool = true

    private var complimentaryTrial = AccountComplimentaryTrial<LiveServicesManager.ProductReadLease>()

    public var isAuthenticated: Bool = LiveServicesManager.isSignedIn
    private var privateDocumentLease: LiveServicesManager.ProductReadLease?
    private var privateDocumentVersions: [String: Int] = [:]
    private var privateDocumentRefreshSequence: UInt64 = 0
    private var accountOnboarding = AccountOnboarding<LiveServicesManager.ProductReadLease>()
    var onboardingOwner: LiveServicesManager.ProductReadLease? { accountOnboarding.owner }
    private var previewOnboarding: Bool?
    var onboardingRoute: AccountOnboarding<LiveServicesManager.ProductReadLease>.Route {
        #if DEBUG
        if let previewOnboarding { return previewOnboarding ? .completed : .required }
        #endif
        return accountOnboarding.route(for: LiveServicesManager.productReadLease)
    }
    public var hasCompletedOnboarding: Bool { onboardingRoute == .completed || onboardingRoute == .cachedCompleted }
    #if DEBUG
    func markOnboardedForPreview() { previewOnboarding = true }
    #endif
    private var subscriptionStatus = AccountSubscriptionStatus<LiveServicesManager.ProductReadLease>()
    @ObservationIgnored private var subscriptionCheckID: UInt64 = 0

    var subscriptionAccount: LiveServicesManager.ProductReadLease? { subscriptionStatus.account }

    var subscriptionVerification: LiveServicesManager.SubscriptionVerification? {
        #if DEBUG
        if isDebugProOverrideEnabled {
            return .init(tier: .pro, checkedAt: .distantPast)
        }
        #endif
        guard subscriptionAccount != nil, subscriptionAccount == LiveServicesManager.productReadLease else { return nil }
        return subscriptionStatus.verification()
    }

    var isSubscriptionStatusUnavailable: Bool {
        guard let account = subscriptionAccount, account == LiveServicesManager.productReadLease else { return false }
        return subscriptionStatus.isUnavailable || (subscriptionVerification?.tier == .free && complimentaryTrial.isUnavailable)
    }

    var isConfirmedFree: Bool {
        subscriptionVerification?.tier == .free
            && complimentaryTrial.confirmsFree(for: LiveServicesManager.productReadLease, at: Date())
    }

    var canCheckOutSubscription: Bool {
        subscriptionAccount != nil && subscriptionAccount == LiveServicesManager.productReadLease
            && subscriptionStatus.canCheckOut()
    }

    /// Fail closed for paid features. UI must use subscriptionVerification to distinguish unknown from Free.
    public var paidSubscriptionTier: SubscriptionTier { subscriptionVerification?.tier ?? .free }

    /// Preferred tier tab to pre-select when opening the subscription paywall (e.g., `.pro` from Frontier TTS).
    public var paywallPreferredTier: SubscriptionTier = .pro
    public var isProEntitled: Bool { paidSubscriptionTier.isPaid }
    /// Days remaining in the user's silent 7-day complimentary reverse trial (0 when expired, inactive, or paid).
    public var trialDaysRemaining: Int {
        guard !paidSubscriptionTier.isPaid else { return 0 }
        return complimentaryTrial.daysRemaining(for: LiveServicesManager.productReadLease, at: Date())
    }
    /// Expiration timestamp of the active silent 7-day complimentary reverse trial (nil when not in reverse trial).
    public var reverseTrialExpiresAt: Date? {
        guard !paidSubscriptionTier.isPaid else { return nil }
        return complimentaryTrial.end(for: LiveServicesManager.productReadLease, at: Date())
    }
    /// Whether the user's silent 7-day complimentary trial is currently active.
    public var isReverseTrialActive: Bool {
        trialDaysRemaining > 0
    }
    /// Unlocks Plus features: Discover, newsletter forwarding & Gmail sync, unlimited Standard AI voices,
    /// and expanded feed/AI/translation/MCP limits (Queue & up to 50 RSS feeds are Free).
    public var hasPlusAccess: Bool {
        paidSubscriptionTier >= .plus || isReverseTrialActive
    }
    /// Unlocks unlimited Standard AI voices — Plus, Pro, or active 7-day complimentary trial (removed on Free).
    public var hasStandardTTSAccess: Bool {
        hasPlusAccess
    }
    /// Unlocks Frontier AI voices (5h/mo with automatic fallback to unlimited Standard AI voices) — Pro or active 7-day trial.
    public var hasFrontierTTSAccess: Bool {
        paidSubscriptionTier == .pro || isReverseTrialActive
    }
    /// Effective paid/trial feature access for Discover and newsletter surfaces.
    public var hasProAccess: Bool {
        hasPlusAccess
    }

    /// Presents the subscription paywall pre-selected to the requested tier (`.plus` or `.pro`).
    public func openSubscriptionPaywall(preferredTier: SubscriptionTier = .pro) {
        paywallPreferredTier = preferredTier == .free ? .plus : preferredTier
        isPresentingProPaywall = true
    }

    #if DEBUG
    /// Debug-only override used during App Store marketing capture to keep Pro unlocked across live RevenueCat stream ticks.
    public var isDebugProOverrideEnabled: Bool = false
    #endif

    /// A purchase callback may refresh the display, but the callback tier alone is not account proof.
    public func applyPaidSubscriptionTier(_ tier: SubscriptionTier) {
        guard let account = subscriptionAccount,
              let verified = LiveServicesManager.cachedPaidSubscription(for: account),
              verified.tier == tier else { return }
        applySubscriptionCheck(.verified(verified), for: account)
    }

    func applySubscriptionCheck(
        _ result: LiveServicesManager.SubscriptionCheck, for account: LiveServicesManager.ProductReadLease
    ) {
        guard !Task.isCancelled, LiveServicesManager.productReadLease == account, subscriptionAccount == account
        else { return }
        let previous = subscriptionStatus.verification()?.tier
        subscriptionStatus.apply(result, for: account)
        if let previous, case .verified(let verified) = result,
           subscriptionStatus.verification() == verified, verified.tier > previous {
            LiveTranslationCache.shared.releaseTranslationDenialsAfterUpgrade(from: previous, to: verified.tier)
        }
    }

    func refreshSubscriptionStatus(for expectedAccount: LiveServicesManager.ProductReadLease? = nil) async {
        guard let account = subscriptionAccount, expectedAccount == nil || expectedAccount == account,
              LiveServicesManager.productReadLease == account else { return }
        subscriptionCheckID &+= 1
        let checkID = subscriptionCheckID
        async let trialRefresh: Void = refreshComplimentaryTrial(for: account, checkID: checkID)
        await LiveServicesManager.syncRevenueCatIdentity(userID: account.subject)
        let result = await LiveServicesManager.checkSubscriptionStatus(for: account)
        guard checkID == subscriptionCheckID else { return }
        if result == .unavailable, let cached = LiveServicesManager.cachedPaidSubscription(for: account) {
            // A previously confirmed, still-valid paid tier may remain visible during an outage.
            applySubscriptionCheck(.verified(cached), for: account)
        }
        applySubscriptionCheck(result, for: account)
        await trialRefresh
    }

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
    public var kindleDeliveryEmail: String = "kindle@getreaderpod.app"
    public var userKindleEmail: String = UserDefaults.standard.string(forKey: "readerpod.connections.kindleEmail") ?? "" {
        didSet {
            UserDefaults.standard.set(userKindleEmail, forKey: Self.kindleEmailDefaultsKey)
        }
    }
    public var shuffleSeed: UInt64 = 1

    /// Stable navigation identity for a Reader presentation session so reconciling a provisional
    /// local item ID to its canonical cloud ID updates `selectedArticleID` without tearing down
    /// SwiftUI's `ArticleReaderView` / `TranscriptReaderView` view tree.
    public struct ReaderNavigationSession: Identifiable, Hashable, Sendable {
        public let id: UUID
        public let initialItemID: String

        public init(id: UUID = UUID(), initialItemID: String) {
            self.id = id
            self.initialItemID = initialItemID
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(id)
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id
        }
    }

    internal struct OpenReaderSessionRecord {
        var itemID: String
        var articleID: String
        var canonicalURLKey: String
    }

    public var selectedPrimaryTab: PrimaryDestination = .queue
    public var activeReaderDepth: Int = 0
    public var selectedSidebarDestination: SidebarDestination? = .primary(.queue)
    public internal(set) var selectedReaderSession: ReaderNavigationSession? = nil
    public var selectedArticleID: String? = nil {
        didSet {
            guard let newID = selectedArticleID else {
                selectedReaderSession = nil
                return
            }
            if isReconcilingSelectedArticleID {
                if selectedReaderSession == nil {
                    selectedReaderSession = ReaderNavigationSession(initialItemID: newID)
                }
                return
            }
            if let oldID = oldValue, isSameReconciledItem(oldID, newID) {
                if selectedReaderSession == nil {
                    selectedReaderSession = ReaderNavigationSession(initialItemID: newID)
                }
                return
            }
            selectedReaderSession = ReaderNavigationSession(initialItemID: newID)
        }
    }
    @ObservationIgnored internal var reconciledItemIDAliases: [String: String] = [:]
    @ObservationIgnored internal var reconciledArticleIDAliases: [String: String] = [:]
    @ObservationIgnored internal var isReconcilingSelectedArticleID: Bool = false
    @ObservationIgnored internal var inFlightSaveURLKeys: Set<String> = []
    @ObservationIgnored internal var provisionalLocalItemIDs: Set<String> = []
    @ObservationIgnored internal var openReaderSessionsByLease: [UUID: OpenReaderSessionRecord] = [:]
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

    /// Tracked generation counter bumped on every `items` mutation so O(1) index readers
    /// retain SwiftUI `@Observable` invalidation without linearly scanning `items`.
    internal var itemsRevision: Int = 0
    @ObservationIgnored internal var indexedItemsRevision: Int? = nil
    @ObservationIgnored internal var savedCanonicalURLKeys: Set<String> = []
    @ObservationIgnored internal var savedItemIDs: Set<String> = []
    @ObservationIgnored internal var savedArticleIDs: Set<String> = []
    @ObservationIgnored internal var itemIndexByID: [String: Int] = [:]
    @ObservationIgnored internal var itemIndexByCanonicalURLKey: [String: Int] = [:]
    @ObservationIgnored internal var itemIndexByArticleID: [String: Int] = [:]
    @ObservationIgnored internal var itemIDsByArticleID: [String: [String]] = [:]
    @ObservationIgnored private var transientTimeoutSubscriptionIDs: Set<String> = []

    public var items: [LibraryItemViewModel] {
        didSet {
            itemsRevision &+= 1
        }
    }
    public var subscriptions: [FeedSubscriptionItem] {
        didSet {
            guard !isHydratingPersistedState else { return }
            persistSubscriptions()
        }
    }
    public var isRefreshingFeeds: Bool = false
    // One owner serializes pull, merge and cursor commit across manual and
    // automatic cloud inbox opportunities. This is not the feed UI spinner.
    @ObservationIgnored internal var cloudInboxDrainInFlight = false
    @ObservationIgnored internal var deferredCorrectionAccountID: String? = nil
    @ObservationIgnored internal var correctionCloseRetryRequested = false
    /// Timestamp of the latest successful pure cloud-sync Feeds pull (`syncFeedsFromCloud()`).
    public var lastFeedsCloudSyncedAt: Date? = nil
    public var undoSnapshot: LibraryUndoSnapshot?
    private var undoPreviousAnnotations: [ReaderAnnotation]?
    @ObservationIgnored private var undoPreviousProvisionalLocalItemIDs: Set<String>?
    private var undoAutoDismissTask: Task<Void, Never>?
    public var bannerMessage: String?

    // MARK: - 002–007 Feature State (Live Edge/Cloud Discover + Bounded Disk Cache)
    public var discoverCatalog: [DiscoverSectionModel] = []
    public var liveDiscoverSections: [LiveDiscoverSectionModel] = []
    public var discoverRankingEngine: String? = nil
    public var isLoadingDiscover: Bool = false
    public var discoverErrorMessage: String? = nil
    public var discoverErrorCategory: AppNetworkErrorCategory? = nil
    public var discoverInteractiveErrorRevision: Int = 0
    public var personalizationEnabled: Bool = true {
        didSet {
            guard !isHydratingPersistedState else { return }
            UserDefaults.standard.set(personalizationEnabled, forKey: Self.personalizationEnabledDefaultsKey)
            if visibleLiveDiscoverSections.isEmpty {
                discoverErrorMessage = nil
                discoverErrorCategory = nil
            }
        }
    }
    public var dismissedDiscoverTargets: [NotInterestedTarget] = [] {
        didSet {
            guard !isHydratingPersistedState else { return }
            persistDismissedDiscoverTargets()
        }
    }
    public var lastDismissedTarget: NotInterestedTarget? = nil
    public var lastDismissedItemURL: String? = nil
    @ObservationIgnored internal var lastDismissedSourceDomain: String? = nil
    public var discoverTabReselectionRevision: Int = 0
    @ObservationIgnored internal var lastDismissedFeedBackup: (
        liveSections: [LiveDiscoverSectionModel],
        catalog: [DiscoverSectionModel],
        cachedResponse: LiveDiscoverFeedResponse?
    )? = nil
    @ObservationIgnored internal var openedDiscoverCardMetadataByURLKey: [String: (
        section: String?,
        topics: [String],
        sourceDomain: String
    )] = [:]
    @MainActor
    private final class ManagedDiscoverFetch {
        let id: UInt64
        let sessionGeneration: UInt64
        let isForceRefresh: Bool
        var task: Task<Void, Never>?
        private var isFinished: Bool = false
        private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

        init(id: UInt64, sessionGeneration: UInt64, isForceRefresh: Bool) {
            self.id = id
            self.sessionGeneration = sessionGeneration
            self.isForceRefresh = isForceRefresh
        }

        func finish() {
            guard !isFinished else { return }
            isFinished = true
            task = nil
            let pending = waiters.values
            waiters.removeAll()
            for continuation in pending {
                continuation.resume()
            }
        }

        func waitRespectingCallerCancellation() async {
            guard !isFinished, !Task.isCancelled else { return }
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if self.isFinished || Task.isCancelled {
                        continuation.resume()
                    } else {
                        self.waiters[waiterID] = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor in
                    self.cancelWaiter(id: waiterID)
                }
            }
        }

        private func cancelWaiter(id: UUID) {
            if let continuation = waiters.removeValue(forKey: id) {
                continuation.resume()
            }
        }
    }

    @ObservationIgnored private var discoverSessionGeneration: UInt64 = 0
    @ObservationIgnored private var nextDiscoverFetchID: UInt64 = 0
    @ObservationIgnored private var lastAppliedDiscoverFetchID: UInt64 = 0
    @ObservationIgnored private var activePassiveDiscoverFetch: ManagedDiscoverFetch? = nil
    @ObservationIgnored private var activeForceDiscoverFetch: ManagedDiscoverFetch? = nil
    @ObservationIgnored private var pendingDiscoverSignalTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastReconciledDiscoverLease: LiveServicesManager.ProductReadLease? = nil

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
    public var audioPlayer = AudioPlayerController()
    public var growthCoordinator = GrowthEngagementCoordinator()
    public var folioThreads: [String: [FolioMessage]] = [:]
    public var isOfflineMode: Bool = false
    public var pendingJumpLocatorID: String? = nil

    public var newsletterForwardingAddress: String = ReaderPodAppStore.loadOrCreateForwardingAddress()
    public var lastExportStatusMessage: String? = nil
    public var isSpotlightIndexingEnabled: Bool = false
    public var includePrivateSpotlightContent: Bool = false
    public var isUpdatingSpotlightIndex: Bool = false
    public var spotlightStatusMessage: String? = nil

    /// Validates that a cached forwarding address is a real server-provisioned `rp-*@<domain>`
    /// alias from `/v1/extended/newsletters/alias` (rejecting legacy local `reader-*` fabrications).
    internal nonisolated static func validatedServerForwardingAddress(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed.count <= 254, !trimmed.contains(where: \.isWhitespace) else {
            return nil
        }
        let parts = trimmed.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let localPart = String(parts[0])
        let domain = String(parts[1])
        guard localPart.wholeMatch(of: /^rp-[a-z0-9][a-z0-9_-]{1,60}$/) != nil,
              !domain.isEmpty,
              domain.contains("."),
              !domain.hasPrefix("."),
              !domain.hasSuffix("."),
              !domain.contains("/"),
              !domain.contains("\\") else {
            return nil
        }
        return "\(localPart)@\(domain)"
    }

    /// Returns ONLY a previously cached server-provisioned `rp-*` forwarding address from
    /// `UserDefaults` (never fabricating a local `reader-*` address). Returns `""` until
    /// `/v1/extended/newsletters/alias` has been fetched for the signed-in account.
    public nonisolated static func loadOrCreateForwardingAddress() -> String {
        guard let existing = UserDefaults.standard.string(forKey: forwardingAliasDefaultsKey),
              let valid = validatedServerForwardingAddress(existing) else {
            return ""
        }
        return valid
    }

    private let database: ReaderPodDatabase?
    private let libraryStore: LibraryStore?
    private let apiBaseURL: URL?
    private let authTokenProvider: (any AuthTokenProvider)?
    private let baseAPIClient: ReaderPodAPIClient?
    private let interactiveAPIClient: ReaderPodAPIClient?
    private let syncEngine: OfflineImportSyncEngine?
    internal var cloudFeedDatabase: ReaderPodDatabase? { database }
    internal var cloudFeedLibraryStore: LibraryStore? { libraryStore }
    internal var cloudFeedDefaultAPIClient: ReaderPodAPIClient? { interactiveAPIClient ?? baseAPIClient }
    @ObservationIgnored internal var cloudLibraryAPIClientOverride: ReaderPodAPIClient? = nil
    private var apiClient: ReaderPodAPIClient? { cloudLibraryAPIClientOverride ?? baseAPIClient }
    @ObservationIgnored internal var cloudFeedAPIClientOverride: ReaderPodAPIClient? = nil
    @ObservationIgnored internal var cloudFeedSessionAdmissionOverride: (@MainActor () async -> CloudFeedSessionAdmission?)? = nil
    @ObservationIgnored internal var discoverAdmissionOverride: (@MainActor () async -> Bool)? = nil
    @ObservationIgnored private var backgroundQueueHydrationTask: Task<Void, Never>? = nil
    @ObservationIgnored private var articleReadingStatesByKey: [String: ArticleReadingStateRecord] = [:]
    internal let spotlightIndexService: CoreSpotlightIndexService
    internal let discoverService: LiveDiscoverService
    @ObservationIgnored internal let spotlightAccountIDProvider: @MainActor () -> String?
    @ObservationIgnored internal var lastReconciledSpotlightAccountID: String? = nil
    @ObservationIgnored internal var activeSpotlightOperationCount: Int = 0
    @ObservationIgnored internal var spotlightPreferenceMutationVersion: Int = 0
    @ObservationIgnored private var pendingProgressSyncTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingNoteSyncTasks: [String: Task<Void, Never>] = [:]
    private var isHealingIncompleteQueueItems: Bool = false
    private var healQueueAttemptedItemIDs: Set<String> = []
    private var mediaHealAttemptedItemIDs: Set<String> = []
    internal var legacyHealAttemptedItemIDs: Set<String> = []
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
        spotlightAccountIDProvider: (@MainActor () -> String?)? = nil,
        discoverService: LiveDiscoverService = .shared
    ) {
        let resolvedDatabase = database ?? Self.openPersistentDatabase()
        self.database = resolvedDatabase
        self.libraryStore = resolvedDatabase.map { LibraryStore(database: $0) }
        self.apiBaseURL = apiBaseURL
        self.authTokenProvider = authTokenProvider
        self.spotlightIndexService = spotlightIndexService
        self.discoverService = discoverService
        self.spotlightAccountIDProvider = spotlightAccountIDProvider ?? { LiveServicesManager.currentUserID }
        if spotlightIndexService === CoreSpotlightIndexService.shared {
            let settings = UserDefaultsSpotlightSettingsStore().loadSettings()
            self.isSpotlightIndexingEnabled = settings.isSpotlightIndexingEnabled
            self.includePrivateSpotlightContent = settings.includePrivateNewslettersAndDocs
        }
        if let apiBaseURL {
            let resolvedTokenProvider = authTokenProvider ?? StaticAuthTokenProvider(token: nil)
            let client = ReaderPodAPIClient(
                baseURL: apiBaseURL,
                tokenProvider: resolvedTokenProvider,
                requireAuthToken: true
            )
            let interactiveClient = ReaderPodAPIClient(
                baseURL: apiBaseURL,
                tokenProvider: resolvedTokenProvider,
                transport: ResilientHTTPClient.interactive,
                requireAuthToken: true
            )
            self.baseAPIClient = client
            self.interactiveAPIClient = interactiveClient
            self.syncEngine = resolvedDatabase.map { OfflineImportSyncEngine(database: $0, apiClient: client) }
        } else {
            self.baseAPIClient = nil
            self.interactiveAPIClient = nil
            self.syncEngine = nil
        }
        self.previewOnboarding = overrideOnboardingCompleted
        if !subscriptions.isEmpty {
            self.subscriptions = subscriptions
            try? self.libraryStore?.replaceAllFeedSubscriptions(subscriptions.map { $0.toRecord() })
        } else {
            self.subscriptions = Self.loadPersistedSubscriptions(from: self.libraryStore)
        }
        self.annotations = Self.loadPersistedAnnotations()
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
        if UserDefaults.standard.object(forKey: Self.personalizationEnabledDefaultsKey) != nil {
            self.personalizationEnabled = UserDefaults.standard.bool(forKey: Self.personalizationEnabledDefaultsKey)
        }
        self.dismissedDiscoverTargets = Self.loadPersistedDismissedDiscoverTargets()
        self.lastReadTimestamps = Self.loadPersistedReadingActivityTimestamps()

        loadOrSeedFromDatabase(seedItems: seedItems)
        loadPersistedArticleReadingStates()
        purgePoisonedGmailItems()
        normalizePersistedAuthors()
        deduplicateLibraryItems(trigger: "hydration")
        self.isHydratingPersistedState = false
        self.lastReconciledDiscoverLease = LiveServicesManager.productReadLease
        if let cachedDiscover = discoverService.loadCachedFeedSnapshot(allowExpired: true) {
            applyLiveDiscoverResponse(cachedDiscover)
        }
        if apiBaseURL != nil {
            if database == nil {
                Self.current = self
            } else if Self.current == nil {
                Self.current = self
            }
            Task { [weak self] in
                await self?.refreshFromCloud()
            }
            Task { [weak self] in
                await self?.fetchDiscoverFromCloud()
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
                && item.progressRatio < 0.95
                && !item.isTranscriptItem
                && item.importStatus == "ready"
                && item.blocks.count >= 4
        }
        guard !hasReadyUnreadQueueItem,
              var fallback = Self.sampleItems.first(where: {
                  $0.state == .queue && $0.progressRatio < 0.95 && !$0.isTranscriptItem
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

    public func reconcileAuthenticationState() {
        LiveServicesManager.configureIfNeeded()
        let signedIn = LiveServicesManager.isSignedIn
        let previousAccountID = lastReconciledSpotlightAccountID
        isAuthenticated = signedIn
        let lease = LiveServicesManager.productReadLease
        if accountOnboarding.owner != lease {
            onboardingRequestID = nil
            LiveTranslationCache.shared.clearAccountTranslationRequests()
        }
        accountOnboarding.select(lease, cachedCompletion: lease.map { onboardingReceipt(for: $0).matches() } ?? false)
        subscriptionStatus.switchAccount(to: lease)
        complimentaryTrial.switchAccount(to: lease)
        reconcilePrivateDocuments(with: lease)
        if signedIn {
            if let email = LiveServicesManager.currentUserEmail?.trimmingCharacters(in: .whitespacesAndNewlines),
               !email.isEmpty {
                UserDefaults.standard.set(email, forKey: "readerpod.account.email")
            }
            let defaults = UserDefaults.standard
            let cachedOwner = defaults.string(forKey: Self.forwardingAliasOwnerDefaultsKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let currentUserID = LiveServicesManager.currentUserID?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let cachedOwner, !cachedOwner.isEmpty,
               let currentUserID, !currentUserID.isEmpty,
               cachedOwner != currentUserID {
                defaults.removeObject(forKey: Self.forwardingAliasDefaultsKey)
                defaults.removeObject(forKey: Self.forwardingAliasOwnerDefaultsKey)
                newsletterForwardingAddress = ""
            } else {
                newsletterForwardingAddress = Self.loadOrCreateForwardingAddress()
            }
        } else {
            UserDefaults.standard.removeObject(forKey: "readerpod.account.email")
            newsletterForwardingAddress = ""
        }
        reconcileDiscoverAuthenticationLease(lease, isSignedIn: signedIn)
        let currentAccountID = signedIn ? activeSpotlightAccountID : nil
        lastReconciledSpotlightAccountID = currentAccountID
        scheduleSpotlightAccountReconciliation(
            previousAccountID: previousAccountID,
            currentAccountID: currentAccountID,
            isAuthorized: isAuthorizedForSpotlight
        )
    }

    private func refreshComplimentaryTrial(for account: LiveServicesManager.ProductReadLease, checkID: UInt64) async {
        guard LiveServicesManager.productReadLease == account, !Task.isCancelled else { return }
        let snapshot = await LiveServicesManager.fetchQuotaStatus()
        guard LiveServicesManager.productReadLease == account, subscriptionCheckID == checkID, !Task.isCancelled else { return }
        complimentaryTrial.apply(snapshot, for: account)
    }

    public func completeSignIn() {
        let previousAccount = accountOnboarding.owner
        reconcileAuthenticationState()
        if isAuthenticated, let previousAccount, previousAccount == LiveServicesManager.productReadLease {
            LiveTranslationCache.shared.releaseTranslationSignInDenials()
        }
        NotificationCenter.default.post(
            name: Notification.Name("app.readerpod.authDidChange"),
            object: nil
        )
        Task { [weak self] in
            await self?.refreshFromCloud()
        }
        discoverService.markFeedCacheStaleImmediately()
        Task { [weak self] in
            await self?.fetchDiscoverFromCloud()
        }
    }

    private func onboardingReceipt(for account: LiveServicesManager.ProductReadLease) -> CloudOnboardingCompletion {
        CloudOnboardingCompletion(service: LiveServicesManager.apiBaseURL.absoluteString,
                                  subject: account.subject, session: account.session)
    }

    @ObservationIgnored private var onboardingRequestID: UUID?

    func resolveOnboarding(for account: LiveServicesManager.ProductReadLease?, completing: Bool = false) async {
        guard let account, !Task.isCancelled, account == LiveServicesManager.productReadLease,
              onboardingRequestID == nil, accountOnboarding.begin(for: account, completing: completing) else { return }
        let requestID = UUID()
        onboardingRequestID = requestID
        defer { if onboardingRequestID == requestID { onboardingRequestID = nil } }
        if !completing && isOfflineMode {
            accountOnboarding.receive(required: nil, for: account, completing: false)
            return
        }
        var request = URLRequest(url: LiveServicesManager.apiBaseURL.appendingPathComponent("users/me/onboarding"))
        request.httpMethod = completing ? "POST" : "GET"
        request.timeoutInterval = 12
        var required: Bool?
        var authorizationRejected = false
        do {
            struct Status: Decodable { let required: Bool }
            let (data, response) = try await LiveServicesManager.dataForProductRead(
                request, purpose: .onboarding, expectedLease: account
            )
            let status = (response as? HTTPURLResponse)?.statusCode
            if status == 200 {
                required = try JSONDecoder().decode(Status.self, from: data).required
            } else {
                authorizationRejected = status == 401 || status == 403
            }
        } catch { /* Transport and account-initialization failures are not cloud onboarding decisions. */ }
        guard !Task.isCancelled, LiveServicesManager.productReadLease == account,
              onboardingRequestID == requestID else { return }
        let receipt = onboardingReceipt(for: account)
        if required == false {
            receipt.save()
        } else if required == true || authorizationRejected {
            receipt.revoke()
        }
        accountOnboarding.receive(required: required, for: account, completing: completing,
                                  authorizationRejected: authorizationRejected)
    }

    public func completeOnboarding() {
        isPresentingOnboardingReplay = false
        #if DEBUG
        if previewOnboarding != nil { markOnboardedForPreview(); return }
        #endif
    }

    func finishAccountOnboarding(for account: LiveServicesManager.ProductReadLease?) {
        Task { [weak self] in await self?.resolveOnboarding(for: account, completing: true) }
    }

    public func signOut() async {
        let previousAccountID = lastReconciledSpotlightAccountID ?? activeSpotlightAccountID
        lastReconciledSpotlightAccountID = nil
        audioPlayer.stop()
        subscriptionStatus.switchAccount(to: nil)
        complimentaryTrial.switchAccount(to: nil)
        dismissUndo()
        cancelPendingMutationSyncTasks()
        invalidateInFlightDiscoverFetches()
        await LiveServicesManager.signOut()
        isAuthenticated = false
        accountOnboarding.select(nil)
        CloudOnboardingCompletion.clear()
        previewOnboarding = nil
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
        _ = await spotlightIndexService.handleSignOut(previousAccountID: previousAccountID)
        try? database?.wipeAllTables()
        items = []
        subscriptions = []
        annotations = []
        folioThreads = [:]
        lastReadTimestamps = [:]
        articleReadingStatesByKey = [:]
        dismissedDiscoverTargets = []
        lastDismissedTarget = nil
        lastDismissedItemURL = nil
        lastDismissedSourceDomain = nil
        lastDismissedFeedBackup = nil
        lastReconciledDiscoverLease = nil
        invalidateInFlightDiscoverFetches()
        openedDiscoverCardMetadataByURLKey.removeAll()
        liveDiscoverSections.removeAll()
        discoverCatalog.removeAll()
        discoverErrorMessage = nil
        discoverErrorCategory = nil
        personalizationEnabled = true
        discoverService.clearCachedFeed()
        selectedArticleID = nil
        reconciledItemIDAliases.removeAll()
        reconciledArticleIDAliases.removeAll()
        inFlightSaveURLKeys.removeAll()
        activeSaveCount = 0
        clearAllProvisionalLocalItems()
        openReaderSessionsByLease.removeAll()
        userKindleEmail = ""

        let credentialKeys: [IntegrationCredentialKey] = [
            .gmailAccessToken,
            .gmailRefreshToken,
            .gmailAccountEmail,
            .gmailTokenExpiresAt,
            .notionAPIKey,
            .notionDatabaseID,
            .readwiseToken
        ]
        for key in credentialKeys {
            IntegrationCredentialStore.delete(key)
        }
        IntegrationsService.setGmailSessionExpired(false)
        IntegrationsService.setNotionAuthInvalid(false)
        IntegrationsService.setReadwiseAuthInvalid(false)
        IntegrationsService.setKindleVerified(false)

        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: Self.subscriptionsDefaultsKey)
        lastFeedsCloudSyncedAt = nil
        defaults.removeObject(forKey: Self.annotationsDefaultsKey)
        defaults.removeObject(forKey: Self.readingActivityTimestampsDefaultsKey)
        defaults.removeObject(forKey: Self.dismissedDiscoverTargetsDefaultsKey)
        defaults.removeObject(forKey: Self.preferredDiscoverTopicsDefaultsKey)
        defaults.removeObject(forKey: Self.personalizationEnabledDefaultsKey)
        Self.clearLegacyDiscoverFeedbackDefaults(in: defaults)
        defaults.removeObject(forKey: "readerpod.gmail.followedSendersJSON")
        defaults.removeObject(forKey: "readerpod.gmail.lastSyncTimestamp")
        defaults.removeObject(forKey: "readerpod.gmail.lastSyncCount")
        defaults.removeObject(forKey: Self.forwardingAliasDefaultsKey)
        defaults.removeObject(forKey: Self.forwardingAliasOwnerDefaultsKey)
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

    internal func wipeAllPersistedLocalDataForAccountDeletion() {
        isHydratingPersistedState = true
        defer { isHydratingPersistedState = false }

        cancelPendingMutationSyncTasks()
        invalidateInFlightDiscoverFetches()
        try? database?.wipeAllTables()

        items.removeAll()
        annotations.removeAll()
        folioThreads.removeAll()
        subscriptions.removeAll()
        articleReadingStatesByKey.removeAll()
        dismissedDiscoverTargets.removeAll()
        lastDismissedTarget = nil
        lastDismissedItemURL = nil
        lastDismissedSourceDomain = nil
        lastDismissedFeedBackup = nil
        lastReconciledDiscoverLease = nil
        openedDiscoverCardMetadataByURLKey.removeAll()
        liveDiscoverSections.removeAll()
        discoverCatalog.removeAll()
        discoverErrorMessage = nil
        discoverErrorCategory = nil
        discoverService.clearCachedFeed()
        UserDefaults.standard.removeObject(forKey: Self.preferredDiscoverTopicsDefaultsKey)
        UserDefaults.standard.removeObject(forKey: Self.personalizationEnabledDefaultsKey)
        Self.clearLegacyDiscoverFeedbackDefaults(in: UserDefaults.standard)
        lastReadTimestamps.removeAll()
        selectedArticleID = nil
        reconciledItemIDAliases.removeAll()
        reconciledArticleIDAliases.removeAll()
        inFlightSaveURLKeys.removeAll()
        activeSaveCount = 0
        clearAllProvisionalLocalItems()
        openReaderSessionsByLease.removeAll()
        appearance = ReaderAppearanceSettings()
        var resetLangPrefs = LanguageAudioPreferences()
        let defaultLang = LanguagePreferences.defaultPreferredLanguage()
        resetLangPrefs.preferredReadLanguage = defaultLang
        resetLangPrefs.preferredAudioLanguage = defaultLang
        languagePreferences = resetLangPrefs
        previewStyle = .summary
        queueSort = .manual
        personalizationEnabled = true
        userKindleEmail = ""
        isGetStartedDismissed = false
        hasEnabledSaveFromPhone = false
        accountOnboarding.select(nil)
        CloudOnboardingCompletion.clear()
        previewOnboarding = nil
        subscriptionStatus.switchAccount(to: nil)
        complimentaryTrial.switchAccount(to: nil)
        UserDefaults.standard.removeObject(forKey: Self.forwardingAliasDefaultsKey)
        UserDefaults.standard.removeObject(forKey: Self.forwardingAliasOwnerDefaultsKey)
        newsletterForwardingAddress = ""
        isAuthenticated = false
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

    /// Returns the actual reading activity date for an item, falling back to `savedAt` only for
    /// historical completed items that predate reading-timestamp tracking.
    public func lastReadDate(for item: LibraryItemViewModel) -> Date? {
        if let ts = lastReadTimestamps[item.id] ?? lastReadTimestamps[item.articleID] {
            return Date(timeIntervalSince1970: ts)
        }
        if item.progressRatio >= 0.95 {
            return item.savedAt
        }
        return nil
    }

    internal func makeViewModel(from dto: LibraryItemDTO, blocks: [ContentBlock], fallbackSummary: String? = nil) -> LibraryItemViewModel {
        let art = dto.article
        let estMin: Int = {
            if let durationSeconds = art.durationSeconds, durationSeconds > 0 {
                return max(1, Int(ceil(Double(durationSeconds) / 60.0)))
            }
            if art.wordCount > 0 {
                return max(1, Int(ceil(Double(art.wordCount) / 225.0)))
            }
            return 0
        }()
        let rawSummaryText = blocks.first(where: { $0.blockType == "paragraph" })?.plainText
            ?? fallbackSummary
            ?? art.sourceDomain
        let cleanedSummary = rawSummaryText
            .replacing(/^\[[\d:]+\]\s*/, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let summaryText = cleanedSummary.isEmpty ? (fallbackSummary ?? art.sourceDomain) : cleanedSummary
        var vm = LibraryItemViewModel(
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
            blocks: blocks,
            transcriptMetadata: nil,
            transcriptSegments: []
        )
        vm.savedVia = dto.savedVia
        vm.contentVersion = max(1, art.contentVersion)
        if dto.savedVia == .fileImport {
            vm.bodyCompleteness = blocks.contains { !$0.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                ? .full : .empty
        } else if (art.accessState == .publicFull || art.accessState == .authorizedFull),
                  Self.hasSubstantialBlocks(blocks) {
            vm.bodyCompleteness = .full
        } else if (art.accessState == .partialExtraction || art.accessState == .paywallPreview),
                  !blocks.isEmpty {
            vm.bodyCompleteness = .partial
        }
        return normalizeAuthors(for: vm)
    }

    private func reconcilePrivateDocuments(with lease: LiveServicesManager.ProductReadLease?) {
        if privateDocumentLease != lease {
            items.removeAll { $0.savedVia == .fileImport }
            privateDocumentVersions.removeAll()
            privateDocumentRefreshSequence &+= 1
            privateDocumentLease = lease
        }
    }

    func canReadPrivateDocument(_ item: LibraryItemViewModel) -> Bool {
        guard isAuthenticated, let lease = privateDocumentLease,
              LiveServicesManager.hasProductAdmission(lease) else { return false }
        return items.contains {
            $0.id == item.id && $0.articleID == item.articleID && $0.canonicalURL == item.canonicalURL
                && $0.sourceType == item.sourceType && $0.savedVia == .fileImport && $0.accessState == .authorizedFull
        }
    }

    private func makePrivateDocumentItem(
        _ dto: LibraryItemDTO, lease: LiveServicesManager.ProductReadLease
    ) async throws -> LibraryItemViewModel {
        let content = try await PrivateFileTransfer.content(for: dto.id, lease: lease)
        guard content.articleID == dto.articleID, content.contentVersion == dto.article.contentVersion,
              LiveServicesManager.hasProductAdmission(lease),
              !Task.isCancelled else { throw CancellationError() }
        return makeViewModel(from: dto, blocks: content.blocks)
    }

    func loadPrivateDocumentBody(for item: LibraryItemViewModel) async throws {
        guard canReadPrivateDocument(item), let lease = privateDocumentLease,
              let version = privateDocumentVersions[item.id] else { throw CancellationError() }
        guard item.blocks.isEmpty else { return }
        let content = try await PrivateFileTransfer.content(for: item.id, lease: lease)
        guard canReadPrivateDocument(item), !Task.isCancelled, privateDocumentVersions[item.id] == version,
              let index = items.firstIndex(where: { $0.id == item.id && $0.articleID == item.articleID })
        else { throw CancellationError() }
        guard content.articleID == item.articleID, content.contentVersion == version else {
            throw URLError(.cannotDecodeContentData)
        }
        if item.sourceType == .epub,
           !content.blocks.contains(where: { !$0.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            throw URLError(.cannotDecodeContentData)
        }
        items[index].blocks = content.blocks
        items[index].bodyCompleteness = content.blocks.isEmpty ? .empty : .full
    }

    private func refreshPrivateDocumentRows(lease: LiveServicesManager.ProductReadLease?) async {
        guard let lease, LiveServicesManager.hasProductAdmission(lease) else { return }
        privateDocumentRefreshSequence &+= 1
        let sequence = privateDocumentRefreshSequence
        let initialIDs = Set(items.lazy.filter { $0.savedVia == .fileImport }.map(\.id))
        guard let files = try? await PrivateFileTransfer.libraryFiles(lease: lease),
              LiveServicesManager.hasProductAdmission(lease), !Task.isCancelled,
              sequence == privateDocumentRefreshSequence,
              initialIDs == Set(items.lazy.filter { $0.savedVia == .fileImport }.map(\.id))
        else { return }
        let existing = Dictionary(items.filter { $0.savedVia == .fileImport }.map { ($0.id, $0) },
                                  uniquingKeysWith: { first, _ in first })
        var versions: [String: Int] = [:]
        let restored = files.compactMap { dto -> LibraryItemViewModel? in
            guard versions[dto.id] == nil else { return nil }
            let version = dto.article.contentVersion
            versions[dto.id] = version
            let old = existing[dto.id]
            let currentEdition = old?.articleID == dto.articleID && old?.canonicalURL == dto.article.canonicalURL
                && privateDocumentVersions[dto.id] == version
            return makeViewModel(from: dto, blocks: currentEdition ? old?.blocks ?? [] : [])
        }
        privateDocumentVersions = versions
        items.removeAll { $0.savedVia == .fileImport }
        items.append(contentsOf: restored)
    }

    func importSelectedFile(at url: URL) async throws -> FileImportSummary {
        guard let format = PrivateFileTransfer.format(for: url) else {
            let inspection = try await FileImportService.inspectFileAsync(at: url)
            try Task.checkCancellation()
            return importParsedEntries(inspection.entries, detectedSource: inspection.detectedSource)
        }
        let lease = try await LiveServicesManager.requireProductAdmission()
        let saved = try await PrivateFileTransfer.save(url, format: format, lease: lease)
        let dto = try await PrivateFileTransfer.libraryItem(for: saved, format: format, lease: lease)
        guard LibraryFileDocument(canonicalURL: dto.article.canonicalURL,
            sourceType: dto.article.sourceType, savedVia: dto.savedVia, access: dto.article.accessState) != nil
        else { throw URLError(.cannotDecodeContentData) }
        let item = try await makePrivateDocumentItem(dto, lease: lease)
        if format == .epub, !item.blocks.contains(where: { !$0.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            throw FileImportError.emptyFile(url.lastPathComponent)
        }
        guard LiveServicesManager.hasProductAdmission(lease), !Task.isCancelled else { throw CancellationError() }
        reconcilePrivateDocuments(with: lease)
        privateDocumentRefreshSequence &+= 1
        privateDocumentVersions[item.id] = dto.article.contentVersion
        items.removeAll { $0.id == item.id || $0.canonicalURL == item.canonicalURL }
        items.append(item)
        return FileImportSummary(itemsAdded: saved.newlySaved ? 1 : 0, highlightsAdded: 0)
    }

    private var libraryRefreshCount = 0
    var isLoadingEmptyLibrary: Bool { libraryRefreshCount > 0 && items.isEmpty }

    private nonisolated static func fetchRemoteLibraryPages(
        using client: ReaderPodAPIClient,
        isAdmitted: @escaping @Sendable () async -> Bool
    ) async throws -> [LibraryItemDTO] {
        var remoteDTOs: [LibraryItemDTO] = []
        var seenDTOIDs = Set<String>()
        var seenCursors = Set<String>()
        var nextCursor: String?
        var pageCount = 0

        while pageCount < Self.cloudRefreshMaxPages, remoteDTOs.count < Self.cloudRefreshMaxItems {
            try Task.checkCancellation()
            let page: LibraryItemListResponseDTO
            do {
                page = try await client.listLibraryItems(
                    query: LibraryItemsQuery(cursor: nextCursor)
                )
                guard await isAdmitted() else { throw CancellationError() }
            } catch {
                if pageCount == 0 {
                    throw error
                }
                break
            }
            pageCount += 1
            for dto in page.items {
                guard remoteDTOs.count < Self.cloudRefreshMaxItems else { break }
                if seenDTOIDs.insert(dto.id).inserted {
                    remoteDTOs.append(dto)
                }
            }
            guard let cursor = page.nextCursor?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !cursor.isEmpty,
                  seenCursors.insert(cursor).inserted else {
                break
            }
            nextCursor = cursor
        }
        return remoteDTOs
    }

    public func refreshFromCloud() async {
        guard let fileOwnerLease = try? await LiveServicesManager.requireProductAdmission() else { return }
        libraryRefreshCount += 1
        defer {
            libraryRefreshCount -= 1
            // Startup/sign-in use this same refresh owner. Correction replay
            // is independent of metadata/body hydration and never blocks UI.
            if LiveServicesManager.hasProductAdmission(fileOwnerLease), !Task.isCancelled {
                Task { [weak self] in
                    guard LiveServicesManager.hasProductAdmission(fileOwnerLease) else { return }
                    await self?.syncCloudInboxAutomatically()
                }
            }
        }
        reconcilePrivateDocuments(with: fileOwnerLease)
        guard let listClient = interactiveAPIClient ?? apiClient,
              let contentClient = apiClient,
              LiveServicesManager.hasProductAdmission(fileOwnerLease) else { return }

        // Run library metadata pagination and private document rows concurrently with interactive
        // timeouts; NEVER wait on Discover, eager article body downloads, or queue healing inside
        // pull-to-refresh so the Queue spinner completes in < 1–2 seconds.
        async let privateRowsTask: Void = refreshPrivateDocumentRows(lease: fileOwnerLease)
        async let remotePagesTask: [LibraryItemDTO] = Self.fetchRemoteLibraryPages(
            using: listClient,
            isAdmitted: { await MainActor.run { LiveServicesManager.hasProductAdmission(fileOwnerLease) } }
        )

        do {
            let remoteDTOs = try await remotePagesTask
            await privateRowsTask
            guard LiveServicesManager.hasProductAdmission(fileOwnerLease), !Task.isCancelled else { return }

            var dtosNeedingBackgroundContent: [LibraryItemDTO] = []
            let didMerge = applyFetchedCloudLibraryDTOs(
                remoteDTOs,
                dtosNeedingBackgroundContent: &dtosNeedingBackgroundContent
            )
            _ = didMerge

            // Launch eager body hydration and queue healing strictly off the blocking `.refreshable` path.
            scheduleBackgroundQueueHydration(
                dtos: dtosNeedingBackgroundContent,
                apiClient: contentClient,
                lease: fileOwnerLease
            )
        } catch {
            await privateRowsTask
            // Stay gracefully on local cache when offline, cancelled, or unauthenticated
        }
    }

    @discardableResult
    internal func applyFetchedCloudLibraryDTOs(
        _ remoteDTOs: [LibraryItemDTO],
        dtosNeedingBackgroundContent: inout [LibraryItemDTO],
        telemetry: ReliabilityTelemetryEmitter = LiveServicesManager.reliabilityTelemetry
    ) -> Bool {
        var existingByID: [String: LibraryItemViewModel] = [:]
        var existingByArticleID: [String: LibraryItemViewModel] = [:]
        var existingByURL: [String: LibraryItemViewModel] = [:]
        existingByID.reserveCapacity(items.count)
        existingByArticleID.reserveCapacity(items.count)
        existingByURL.reserveCapacity(items.count)
        for existing in items {
            existingByID[existing.id] = existing
            // Never index Zone C / private newsletter / file-import rows into URL or articleID maps
            // so public DTOs cannot borrow protected bodies or overwrite protected entries.
            guard !Self.isProtectedPrivateOrAuthorizedItem(existing) else { continue }
            if !existing.articleID.isEmpty, existingByArticleID[existing.articleID] == nil {
                existingByArticleID[existing.articleID] = existing
            }
            let urlKey = Self.normalizedCanonicalURLKey(existing.canonicalURL)
            if !urlKey.isEmpty, existingByURL[urlKey] == nil {
                existingByURL[urlKey] = existing
            }
            if let orig = existing.originalURL {
                let origKey = Self.normalizedCanonicalURLKey(orig)
                if !origKey.isEmpty, existingByURL[origKey] == nil {
                    existingByURL[origKey] = existing
                }
            }
        }

        var hydrated: [LibraryItemViewModel] = []
        hydrated.reserveCapacity(remoteDTOs.count)
        for dto in remoteDTOs {
            if Task.isCancelled { return false }
            // Owned file records use their independently authenticated typed pages.
            if dto.savedVia == .fileImport || dto.article.sourceType == .pdf || dto.article.sourceType == .epub { continue }
            let dtoIsProtected = dto.savedVia == .authorizedWeb
                || dto.article.accessState == .authorizedFull
                || dto.savedVia == .fileImport
                || FeedSubscriptionArticleMatcher.isEmailNewsletterItem(
                    itemID: dto.id,
                    articleID: dto.articleID,
                    sourceDomain: dto.article.sourceDomain,
                    canonicalURL: dto.article.canonicalURL
                )
            let dtoURLKey = Self.normalizedCanonicalURLKey(dto.article.canonicalURL)
            let existing: LibraryItemViewModel? = {
                if let exact = existingByID[dto.id] {
                    return Self.canMatchProtectedBoundary(
                        existing: exact,
                        incomingProtected: dtoIsProtected,
                        incomingSavedVia: dto.savedVia
                    ) ? exact : nil
                }
                guard !dtoIsProtected else { return nil }
                if !dtoURLKey.isEmpty, let byURL = existingByURL[dtoURLKey] {
                    return byURL
                }
                return existingByArticleID[dto.articleID].flatMap { candidate in
                    candidate.savedVia == dto.savedVia && candidate.accessState == dto.article.accessState
                        ? candidate
                        : nil
                }
            }()
            let existingHasHydratedBlocks: Bool = {
                if dto.article.sourceType == .web {
                    guard let existing else { return false }
                    return existing.canReuseWebBody(for: dto) && existing.contentVersion == dto.article.contentVersion
                }
                guard let existing, !existing.blocks.isEmpty else { return false }
                let firstPlain = existing.blocks.first?.plainText ?? ""
                let isPlaceholder = firstPlain.hasPrefix("Queued for extraction")
                    || firstPlain.hasPrefix("Extraction failed")
                let hasSubstantialBody = existing.bodyCompleteness == .full || existing.blocks.count >= 3
                return !isPlaceholder && hasSubstantialBody && existing.contentVersion >= dto.article.contentVersion
            }()
            let blocks: [ContentBlock]
            if existingHasHydratedBlocks, let existing {
                blocks = existing.blocks
            } else {
                let acceptedPublicEdition = existing.map { previous in
                    previous.id == dto.id && previous.articleID == dto.articleID &&
                    previous.sourceType == .web && dto.article.sourceType == .web &&
                    previous.accessState == .publicFull && dto.article.accessState == .publicFull &&
                    previous.savedVia == dto.savedVia &&
                    !Self.isProtectedPrivateOrAuthorizedItem(previous) &&
                    Self.hasSubstantialExtractedBody(previous)
                } ?? false
                // A changed metadata version is not a correction approval.
                // Existing accepted public editions are updated by the
                // server-owned hint consumer, not eager body hydration.
                if !acceptedPublicEdition && dtosNeedingBackgroundContent.count < Self.cloudRefreshMaxEagerContentFetches {
                    dtosNeedingBackgroundContent.append(dto)
                }
                blocks = (dto.article.sourceType != .web ? existing?.blocks : nil) ?? []
            }
            var vm = makeViewModel(from: dto, blocks: blocks, fallbackSummary: existing?.summary)
            if dto.article.sourceType != .web, let existing, !blocks.isEmpty {
                vm.bodyCompleteness = Self.resolvedStoredOrInferredCompleteness(for: existing)
                vm.contentVersion = existing.contentVersion
            }
            hydrated.append(vm)
        }
        guard !hydrated.isEmpty else { return false }

        var merged = items
        var failedWebInvalidations: Set<String> = []
        var reconciledWebContentItemIDs: Set<String> = []
        var replacedLocalIDsToDelete: [String] = []
        var replacedSpotlightCandidates: [String] = []
        let tagSyncClient = apiClient
        for remote in hydrated {
            if Self.isPoisonedGmailLoginItem(remote) {
                continue
            }
            if let idx = Self.findCloudSyncMergeMatchIndex(for: remote, in: merged) {
                let existing = merged[idx]
                let isDirtyRemoteX = (remote.sourceDomain.contains("x.com") || remote.sourceDomain.contains("twitter.com"))
                    && (remote.title.hasSuffix(" / X")
                        || remote.authorsDisplay.hasPrefix("http")
                        || remote.authorsDisplay.localizedCaseInsensitiveContains("formerly Twitter")
                        || remote.blocks.first?.mediaRef?.contains("profile_images") == true)
                let existingHasCover = existing.blocks.contains(where: { $0.blockType == "cover" || $0.blockType == "video" })
                let remoteHasCover = remote.blocks.contains(where: { $0.blockType == "cover" || $0.blockType == "video" })
                let existingImageCount = existing.blocks.filter { $0.blockType == "image" || $0.blockType == "cover" }.count
                let remoteImageCount = remote.blocks.filter { $0.blockType == "image" || $0.blockType == "cover" }.count
                let keepLocalContent = isDirtyRemoteX
                    || existing.sourceType == .podcast
                    || existing.sourceType == .youtube
                    || (existingHasCover && !remoteHasCover && existing.blocks.count > 3)
                    || (existingImageCount > remoteImageCount && existing.blocks.count > 3)
                    || (existing.blocks.count > remote.blocks.count && existing.blocks.count > 3)

                var updated = remote
                if updated.originalURL == nil {
                    updated.originalURL = existing.originalURL
                }
                if remote.sourceType == .web {
                    updated.keepPreviousWebBody(existing)
                    // When reconciling a currently-open or provisional local unsynced item (`localID -> serverID`)
                    // that already has a client-extracted full public body before background hydration finishes,
                    // preserve its readable body so an active Reader does not wipe back to skeleton.
                    if updated.blocks.isEmpty,
                       (existing.id != updated.id || existing.articleID != updated.articleID || existing.sourceType != updated.sourceType),
                       (isArticleCurrentlyOpen(id: existing.id, articleID: existing.articleID, canonicalURL: existing.canonicalURL)
                           || !isSyncedCloudLibraryItemID(existing.id)),
                        !Self.isProtectedPrivateOrAuthorizedItem(existing),
                        !Self.isProtectedPrivateOrAuthorizedItem(updated),
                        Self.canMatchProtectedBoundary(
                            existing: existing,
                            incomingProtected: Self.isProtectedPrivateOrAuthorizedItem(updated),
                            incomingSavedVia: updated.savedVia
                        ),
                        (existing.sourceType == .web || existing.sourceType == .xArticle),
                        existing.accessState == .publicFull,
                       updated.accessState == .publicFull,
                       Self.hasSubstantialExtractedBody(existing) {
                        updated.blocks = existing.blocks
                        updated.contentVersion = existing.contentVersion
                        updated.bodyCompleteness = .full
                        reconciledWebContentItemIDs.insert(updated.id)
                    }
                    if !updated.blocks.isEmpty, existing.id != updated.id || existing.articleID != updated.articleID {
                        reconciledWebContentItemIDs.insert(updated.id)
                    }
                } else {
                    Self.applyNonWebCloudContentMerge(
                        existing: existing,
                        into: &updated,
                        keepLocalContent: keepLocalContent
                    )
                }
                if remote.sourceType != .web,
                   !Self.isProtectedPrivateOrAuthorizedItem(existing),
                   updated.accessState != .authorizedFull,
                   updated.blocks.filter({ $0.blockType != "image" }).count >= 5 {
                    updated.accessState = .publicFull
                    updated.fallbackReason = nil
                }
                // Preserve local tags (union with remote) and local user metadata so cloud refresh never wipes tags
                var seenTags = Set<String>()
                let mergedTags = (existing.tags + updated.tags)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                    .filter { !$0.isEmpty && seenTags.insert($0).inserted }
                let shouldPushLocalTags = !existing.tags.isEmpty && remote.tags.isEmpty
                updated.tags = mergedTags
                updated.isFavorite = existing.isFavorite || updated.isFavorite
                updated.isPinned = existing.isPinned || updated.isPinned
                if !existing.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && updated.note.isEmpty {
                    updated.note = existing.note
                }
                if existing.progressRatio > updated.progressRatio {
                    updated.progressRatio = existing.progressRatio
                    updated.progressLocatorID = existing.progressLocatorID
                }
                updated.queueOrder = existing.queueOrder
                updated.savedAt = max(updated.savedAt, existing.savedAt)
                if remote.sourceType == .web, updated.blocks.isEmpty, existing.articleID == remote.articleID,
                   existing.id != remote.id || existing.accessState != remote.accessState
                    || existing.savedVia != remote.savedVia {
                    // An access change cannot leave an older readable body on disk under the new row.
                    do {
                        try libraryStore?.database.saveLibraryEdition(updated.toLocalRecord, blocks: [], document: nil)
                    } catch {
                        failedWebInvalidations.insert(existing.id)
                        var unresolved = existing
                        unresolved.blocks = []
                        merged[idx] = unresolved
                        continue
                    }
                }
                let retainedEdition = !updated.blocks.isEmpty && updated.blocks == existing.blocks
                    && updated.contentVersion == existing.contentVersion
                if retainedEdition && existing.articleID != updated.articleID {
                    do { try persistRetainedBodyEdition(from: existing.articleID, to: updated) }
                    catch { continue }
                }
                unmarkProvisionalLocalItem(updated.id)
                if existing.id != updated.id || existing.articleID != updated.articleID || existing.canonicalURL != updated.canonicalURL {
                    reconcileItemIdentity(from: existing, to: &updated)
                    if existing.id != updated.id {
                        replacedLocalIDsToDelete.append(existing.id)
                        replacedSpotlightCandidates.append(contentsOf: [existing.id, existing.articleID])
                    }
                }
                if retainedEdition {
                    ArticleDocumentProjectionCache.shared.rekeyArticle(from: existing.articleID, to: updated.articleID, overwrite: true)
                    ArticleDocumentProjectionCache.shared.retainMatchingEdition(
                        articleID: updated.articleID, contentVersion: updated.contentVersion, blocks: updated.blocks
                    )
                }
                merged[idx] = updated
                if shouldPushLocalTags, Self.isCloudLibraryItemID(updated.id), let tagSyncClient {
                    let itemID = updated.id
                    Task {
                        _ = try? await tagSyncClient.updateLibraryItem(
                            itemID: itemID,
                            patch: UpdateLibraryItemPatch(tags: mergedTags)
                        )
                    }
                }
            } else {
                merged.append(remote)
            }
        }
        items = merged
        for staleLocalID in replacedLocalIDsToDelete {
            deletePersistedItem(id: staleLocalID)
        }
        if !replacedSpotlightCandidates.isEmpty {
            let keptIDs = Set(items.flatMap { [$0.id, $0.articleID] })
            let staleSpotlightIDs = replacedSpotlightCandidates.filter { !keptIDs.contains($0) }
            if !staleSpotlightIDs.isEmpty {
                scheduleSpotlightDelete(canonicalIDs: staleSpotlightIDs)
            }
        }
        deduplicateLibraryItems(trigger: "cloud_sync", telemetry: telemetry)
        let canonicalReconciledWebIDs = Set(reconciledWebContentItemIDs.map { canonicalItemID(for: $0) })
        for item in items where !failedWebInvalidations.contains(item.id) {
            let shouldPersistReconciledWebBody = item.sourceType == .web
                && (reconciledWebContentItemIDs.contains(item.id) || canonicalReconciledWebIDs.contains(item.id))
            persist(item, includeContent: (item.sourceType != .web || shouldPersistReconciledWebBody) && !item.blocks.isEmpty)
        }
        return true
    }

    private func scheduleBackgroundQueueHydration(
        dtos: [LibraryItemDTO],
        apiClient: ReaderPodAPIClient,
        lease: LiveServicesManager.ProductReadLease
    ) {
        backgroundQueueHydrationTask?.cancel()
        let preferMarkdown = LiveServicesManager.isFeatureEnabled(.markdownFirstReader)
        backgroundQueueHydrationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if !dtos.isEmpty {
                let maxConcurrency = 4
                await withTaskGroup(of: (LibraryItemDTO, ArticleContentPayload?).self) { group in
                    var nextIndex = 0
                    while nextIndex < min(maxConcurrency, dtos.count), !Task.isCancelled {
                        let dto = dtos[nextIndex]
                        nextIndex += 1
                        group.addTask {
                            let content = try? await apiClient.getArticleContent(
                                itemID: dto.id,
                                preferMarkdown: preferMarkdown
                            )
                            return (dto, content)
                        }
                    }

                    for await (dto, content) in group {
                        guard LiveServicesManager.hasProductAdmission(lease), !Task.isCancelled else {
                            group.cancelAll()
                            return
                        }
                        if let content {
                            self.applyBackgroundHydratedContent(
                                content,
                                for: dto,
                                preferMarkdown: preferMarkdown
                            )
                        }
                        if nextIndex < dtos.count, !Task.isCancelled {
                            let nextDTO = dtos[nextIndex]
                            nextIndex += 1
                            group.addTask {
                                let nextContent = try? await apiClient.getArticleContent(
                                    itemID: nextDTO.id,
                                    preferMarkdown: preferMarkdown
                                )
                                return (nextDTO, nextContent)
                            }
                        }
                    }
                }
            }
            guard LiveServicesManager.hasProductAdmission(lease), !Task.isCancelled else { return }
            await self.healIncompleteQueueItems()
        }
    }

    internal func applyBackgroundHydratedContent(
        _ content: ArticleContentPayload,
        for dto: LibraryItemDTO,
        preferMarkdown: Bool
    ) {
        guard content.articleID == dto.articleID, content.contentVersion == dto.article.contentVersion,
              let idx = items.firstIndex(where: { $0.id == dto.id && $0.articleID == dto.articleID }) else { return }
        let existing = items[idx]
        guard existing.contentVersion <= content.contentVersion else { return }
        let dtoIsProtected = dto.savedVia == .authorizedWeb
            || dto.article.accessState == .authorizedFull
            || dto.savedVia == .fileImport
            || FeedSubscriptionArticleMatcher.isEmailNewsletterItem(
                itemID: dto.id,
                articleID: dto.articleID,
                sourceDomain: dto.article.sourceDomain,
                canonicalURL: dto.article.canonicalURL
            )
        // Constitution IV/V (Zone C): never overwrite or downgrade a protected/authorized row.
        guard Self.canMatchProtectedBoundary(
            existing: existing,
            incomingProtected: dtoIsProtected,
            incomingSavedVia: dto.savedVia
        ) else {
            return
        }
        let existingHasFullBody = Self.hasSubstantialExtractedBody(existing)
        if existing.accessState == .authorizedFull && existingHasFullBody && dto.article.accessState != .authorizedFull {
            return
        }
        let isCurrentlyOpen = isArticleCurrentlyOpen(
            id: existing.id,
            articleID: existing.articleID,
            canonicalURL: existing.canonicalURL
        )
        // Protect a substantial full body from being wiped while open, or downgraded by a stale
        // non-publicFull hydration DTO (.partialExtraction/.paywallPreview/.fetchFailed).
        if existingHasFullBody {
            // An already accepted version cannot be replaced by another payload with
            // the same version; only a later stored cloud edition is eligible.
            if existing.contentVersion == content.contentVersion { return }
            if isCurrentlyOpen {
                return
            }
            if dto.article.accessState != .authorizedFull && dto.article.accessState != .publicFull {
                return
            }
        }
        if dto.article.sourceType == .web {
            publishStoredWebEdition(content, at: idx, access: dto.article.accessState, preferMarkdown: preferMarkdown)
        } else {
            let readOnlyProjected = MarkdownBlockProjector.resolveBlocks(from: content, preferMarkdown: preferMarkdown)
            guard !readOnlyProjected.blocks.isEmpty else { return }
            var updated = existing
            if updated.blocks.count < readOnlyProjected.blocks.count {
                let projected = ArticleDocumentProjectionCache.shared.projectAndCache(
                    payload: content,
                    preferMarkdown: preferMarkdown
                )
                persistArticleDocumentIfMarkdown(content)
                updated.blocks = projected.blocks
                updated.contentVersion = content.contentVersion
                if !Self.isProtectedPrivateOrAuthorizedItem(existing),
                   updated.accessState != .authorizedFull,
                   updated.blocks.filter({ $0.blockType != "image" }).count >= 5 {
                    updated.accessState = .publicFull
                    updated.fallbackReason = nil
                }
                items[idx] = updated
                persist(updated, includeContent: true)
            }
        }
    }

    // The single stored-edition publication seam is shared by queue hydration and a
    // reader downloading the already accepted edition missing from this device.
    private func publishStoredWebEdition(
        _ content: ArticleContentPayload, at index: Int, access: AccessState, preferMarkdown: Bool
    ) {
        guard items.indices.contains(index), items[index].articleID == content.articleID else { return }
        let readOnlyProjected = MarkdownBlockProjector.resolveBlocks(from: content, preferMarkdown: preferMarkdown)
        guard LibraryItemViewModel.hasReadableWebBody(readOnlyProjected.blocks) else { return }
        var updated = items[index]
        updated.blocks = readOnlyProjected.blocks
        updated.contentVersion = content.contentVersion
        updated.bodyCompleteness = [.publicFull, .authorizedFull].contains(access) ? .full : .partial
        do {
            try persistSyncedWebEdition(updated, edition: content)
            _ = ArticleDocumentProjectionCache.shared.projectAndCache(payload: content, preferMarkdown: preferMarkdown)
            items[index] = updated
        } catch {
            // Neither the in-memory edition nor its projection may precede the disk commit.
        }
    }

    internal func persistSyncedWebEdition(_ item: LibraryItemViewModel, edition: ArticleContentPayload) throws {
        guard item.savedVia != .fileImport, let store = libraryStore else { return }
        let document: LocalArticleDocumentRecord?
        if edition.contentFormat == MarkdownBlockProjector.canonicalContentFormat, let markdown = edition.markdownBody,
           !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            document = LocalArticleDocumentRecord(
                articleID: item.articleID, contentVersion: edition.contentVersion,
                contentFormat: MarkdownBlockProjector.canonicalContentFormat, markdownBody: markdown,
                contentSha256: edition.contentSha256, sidecarJSON: LocalArticleDocumentRecord.encodeSidecar(edition.sidecar)
            )
        } else {
            document = nil
        }
        try store.database.saveLibraryEdition(item.toLocalRecord, blocks: item.blocks, document: document)
    }

    private func hasDiscoverProductAdmission() async -> Bool {
        if let discoverAdmissionOverride {
            return await discoverAdmissionOverride()
        }
        guard authTokenProvider is ClerkAuthTokenProvider else {
            return true
        }
        return (try? await LiveServicesManager.requireProductAdmission()) != nil
    }

    public func fetchDiscoverFromCloud(forceRefresh: Bool = false) async {
        guard !Task.isCancelled else { return }

        if !forceRefresh {
            guard await hasDiscoverProductAdmission(), !Task.isCancelled else {
                return
            }
        }

        // Hydrate instantaneously from bounded disk cache if memory is empty.
        if liveDiscoverSections.isEmpty,
           let cached = discoverService.loadCachedFeedSnapshot(allowExpired: true) {
            applyLiveDiscoverResponse(cached)
        }

        let targetFetch: ManagedDiscoverFetch
        if forceRefresh {
            if let existingForce = activeForceDiscoverFetch,
               existingForce.sessionGeneration == discoverSessionGeneration {
                targetFetch = existingForce
            } else {
                targetFetch = startManagedDiscoverFetch(forceRefresh: true)
            }
        } else {
            if let existingForce = activeForceDiscoverFetch,
               existingForce.sessionGeneration == discoverSessionGeneration {
                targetFetch = existingForce
            } else if let existingPassive = activePassiveDiscoverFetch,
                      existingPassive.sessionGeneration == discoverSessionGeneration {
                targetFetch = existingPassive
            } else {
                targetFetch = startManagedDiscoverFetch(forceRefresh: false)
            }
        }

        // Wait for completion while decoupling caller cancellation (e.g. SwiftUI `.refreshable` bounce-back)
        // from the managed network task so the in-flight refresh completes and updates the store.
        await targetFetch.waitRespectingCallerCancellation()
    }

    private func startManagedDiscoverFetch(forceRefresh: Bool) -> ManagedDiscoverFetch {
        nextDiscoverFetchID &+= 1
        let fetchID = nextDiscoverFetchID
        let sessionGeneration = discoverSessionGeneration
        let managedFetch = ManagedDiscoverFetch(
            id: fetchID,
            sessionGeneration: sessionGeneration,
            isForceRefresh: forceRefresh
        )

        if forceRefresh {
            activeForceDiscoverFetch = managedFetch
        } else {
            activePassiveDiscoverFetch = managedFetch
        }
        updateDiscoverLoadingState()
        if forceRefresh || liveDiscoverSections.isEmpty {
            discoverErrorMessage = nil
            discoverErrorCategory = nil
        }

        let topics = preferredDiscoverTopics()
        let offline = isOfflineMode
        let service = discoverService

        managedFetch.task = Task { [weak self] in
            let result = await service.fetchFeedResult(
                topics: topics,
                forceRefresh: forceRefresh,
                isDeviceOffline: offline
            )
            guard let self else {
                managedFetch.finish()
                return
            }
            self.completeManagedDiscoverFetch(managedFetch, result: result)
        }
        return managedFetch
    }

    private func completeManagedDiscoverFetch(
        _ fetch: ManagedDiscoverFetch,
        result: Result<LiveDiscoverFeedResponse, AppNetworkErrorCategory>
    ) {
        if fetch.isForceRefresh {
            if activeForceDiscoverFetch === fetch {
                activeForceDiscoverFetch = nil
            }
        } else {
            if activePassiveDiscoverFetch === fetch {
                activePassiveDiscoverFetch = nil
            }
        }

        defer {
            updateDiscoverLoadingState()
            fetch.finish()
        }

        guard !Task.isCancelled, discoverSessionGeneration == fetch.sessionGeneration else {
            return
        }

        switch result {
        case .success(let liveResponse):
            guard fetch.id > lastAppliedDiscoverFetchID else { return }
            lastAppliedDiscoverFetchID = fetch.id
            applyLiveDiscoverResponse(liveResponse)
        case .failure(let category):
            guard category.shouldPresentToUser else { return }
            if fetch.id < lastAppliedDiscoverFetchID { return }
            if !fetch.isForceRefresh && activeForceDiscoverFetch != nil { return }
            discoverErrorCategory = category
            let presentation = category.presentation(context: .discover)
            if visibleLiveDiscoverSections.isEmpty {
                discoverErrorMessage = presentation.message
            } else if fetch.isForceRefresh {
                discoverErrorMessage = presentation.cachedNotice
                discoverInteractiveErrorRevision &+= 1
            }
        }
    }

    private func updateDiscoverLoadingState() {
        let hasActiveFetch = activePassiveDiscoverFetch != nil || activeForceDiscoverFetch != nil
        isLoadingDiscover = hasActiveFetch && liveDiscoverSections.isEmpty && discoverCatalog.isEmpty
    }

    internal func invalidateInFlightDiscoverFetches() {
        discoverSessionGeneration &+= 1
        lastAppliedDiscoverFetchID = 0
        if let passive = activePassiveDiscoverFetch {
            activePassiveDiscoverFetch = nil
            passive.task?.cancel()
            passive.finish()
        }
        if let force = activeForceDiscoverFetch {
            activeForceDiscoverFetch = nil
            force.task?.cancel()
            force.finish()
        }
        isLoadingDiscover = false
    }

    internal func reconcileDiscoverAuthenticationLease(
        _ lease: LiveServicesManager.ProductReadLease?,
        isSignedIn: Bool
    ) {
        let previousLease = lastReconciledDiscoverLease
        lastReconciledDiscoverLease = lease
        if lease != previousLease {
            invalidateInFlightDiscoverFetches()
            if previousLease != nil {
                liveDiscoverSections.removeAll()
                discoverCatalog.removeAll()
                lastDismissedFeedBackup = nil
                discoverErrorMessage = nil
                discoverErrorCategory = nil
                discoverService.clearCachedFeed()
            }
        }
        if isSignedIn, let lease, lease != previousLease || discoverErrorCategory == .unauthorized {
            discoverService.markFeedCacheStaleImmediately()
            Task { [weak self] in
                await self?.refreshDiscoverIfStale()
            }
        }
    }

    internal func waitForActiveDiscoverFetches() async {
        while activePassiveDiscoverFetch != nil || activeForceDiscoverFetch != nil {
            let fetches = [activePassiveDiscoverFetch, activeForceDiscoverFetch].compactMap { $0 }
            for fetch in fetches {
                await fetch.waitRespectingCallerCancellation()
            }
        }
    }

    /// Triggers a non-blocking background refresh when Discover's cache is stale (after
    /// `.open`/`.save`/`.dismiss`) or past its passive TTL (> 600s), without flashing a
    /// loading skeleton or dropping offline cached cards.
    public func refreshDiscoverIfStale() async {
        guard await hasDiscoverProductAdmission(), !Task.isCancelled else { return }
        if liveDiscoverSections.isEmpty,
           let cached = discoverService.loadCachedFeedSnapshot(allowExpired: true) {
            applyLiveDiscoverResponse(cached)
        }
        guard !isOfflineMode else { return }
        let topics = preferredDiscoverTopics()
        guard liveDiscoverSections.isEmpty || discoverService.isFeedCacheStaleOrExpired(topics: topics) else {
            return
        }
        await fetchDiscoverFromCloud(forceRefresh: false)
    }

    /// Canonical Discover user-signal handler used across all Discover surfaces.
    /// Synchronously marks the local feed cache stale (preserving offline fallback) before
    /// firing the non-blocking `POST /v1/discover/signals` request.
    public func recordDiscoverSignal(
        _ signal: DiscoverSignalKind,
        itemURL: String,
        section: String? = nil,
        topics: [String] = [],
        sourceDomain: String? = nil,
        skipImmediateCacheMutation: Bool = false,
        expectedCacheGeneration: UInt64? = nil
    ) {
        let trimmed = itemURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if !skipImmediateCacheMutation {
            if signal.removesItemFromFeedCache {
                let normalizedTarget = LiveDiscoverService.normalizedCanonicalURLKey(trimmed)
                _ = discoverService.pruneCachedFeedImmediately { card in
                    !normalizedTarget.isEmpty
                        && LiveDiscoverService.normalizedCanonicalURLKey(card.canonicalURL) == normalizedTarget
                }
            } else if signal.invalidatesFeedFreshness {
                discoverService.markFeedCacheStaleImmediately()
            }
        }

        let capturedGeneration = expectedCacheGeneration ?? discoverService.currentCacheGeneration()

        LiveServicesManager.track(
            "discover_signal_sent",
            properties: [
                "signal": signal.rawValue,
                "section": section ?? "unknown"
            ]
        )
        let service = discoverService
        trackPendingDiscoverSignal {
            await service.recordSignal(
                signal,
                itemURL: trimmed,
                section: section,
                topics: topics,
                sourceDomain: sourceDomain,
                expectedCacheGeneration: capturedGeneration
            )
        }
    }

    public func recordDiscoverSignal(
        _ signal: DiscoverSignalKind,
        card: DiscoverCardItem,
        section: String? = nil
    ) {
        recordDiscoverSignal(
            signal,
            itemURL: card.canonicalURL,
            section: section,
            topics: card.topics,
            sourceDomain: card.sourceDomain
        )
    }

    public func sendDiscoverSignal(
        itemURL: String,
        signal: String,
        section: String? = nil,
        topics: [String] = [],
        sourceDomain: String? = nil
    ) {
        let normalized = signal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let kind = DiscoverSignalKind(rawValue: normalized) {
            recordDiscoverSignal(
                kind,
                itemURL: itemURL,
                section: section,
                topics: topics,
                sourceDomain: sourceDomain
            )
            return
        }
        let trimmed = itemURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !normalized.isEmpty else { return }
        discoverService.markFeedCacheStaleImmediately()
        LiveServicesManager.track(
            "discover_signal_sent",
            properties: [
                "signal": normalized,
                "section": section ?? "unknown"
            ]
        )
        let service = discoverService
        trackPendingDiscoverSignal {
            await service.sendSignal(
                itemURL: trimmed,
                signal: normalized,
                section: section,
                topics: topics,
                sourceDomain: sourceDomain
            )
        }
    }

    internal func trackPendingDiscoverSignal(_ operation: @escaping @Sendable () async -> Void) {
        let taskID = UUID()
        let task = Task { [weak self] in
            await operation()
            await MainActor.run {
                _ = self?.pendingDiscoverSignalTasks.removeValue(forKey: taskID)
            }
        }
        pendingDiscoverSignalTasks[taskID] = task
    }

    internal func waitForPendingDiscoverSignals() async {
        while !pendingDiscoverSignalTasks.isEmpty {
            let tasks = Array(pendingDiscoverSignalTasks.values)
            for task in tasks {
                await task.value
            }
        }
    }

    @discardableResult
    public func resetDiscoverHiddenPreferences(scope: String = "dismissals") async -> Bool {
        await discoverService.resetHiddenPreferences(scope: scope)
    }

    private func applyLiveDiscoverResponse(_ response: LiveDiscoverFeedResponse) {
        let mapped = LiveDiscoverService.mapSections(from: response)
        guard !mapped.liveSections.isEmpty else {
            discoverErrorMessage = nil
            discoverErrorCategory = nil
            return
        }
        let filteredLiveSections = mapped.liveSections.compactMap { section -> LiveDiscoverSectionModel? in
            let remaining = section.items.filter { !isCardDismissed($0) }
            guard !remaining.isEmpty else { return nil }
            return LiveDiscoverSectionModel(
                slug: section.slug,
                title: section.title,
                subtitle: section.subtitle,
                isPersonalized: section.isPersonalized,
                hasMore: section.hasMore,
                items: remaining
            )
        }
        let filteredCatalogSections = mapped.catalogSections.compactMap { section -> DiscoverSectionModel? in
            let remaining = section.items.filter { !isCardDismissed($0) }
            guard !remaining.isEmpty else { return nil }
            return DiscoverSectionModel(key: section.key, items: remaining)
        }
        let allCards = filteredLiveSections.flatMap(\.items)
        // Immediately hydrate Frame-0 author avatars & registry IDs for every Discover card.
        AuthorDirectory.hydrateDiscoverCards(allCards)
        // Immediately hydrate Frame-0 permanent R2 publisher brand metadata & warm R2 logo assets.
        hydrateDiscoverPublisherBrands(allCards)
        liveDiscoverSections = filteredLiveSections
        discoverCatalog = filteredCatalogSections
        lastDismissedFeedBackup = nil
        discoverRankingEngine = response.rankingEngine
        discoverErrorMessage = nil
        discoverErrorCategory = nil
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

    internal func preferredDiscoverTopics() -> [String] {
        if let onboardingTopics = UserDefaults.standard.stringArray(forKey: Self.preferredDiscoverTopicsDefaultsKey) {
            var seen: Set<String> = []
            let normalizedOnboarding = onboardingTopics
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty && seen.insert($0).inserted }
            if !normalizedOnboarding.isEmpty {
                return Array(normalizedOnboarding.prefix(8))
            }
        }
        var counts: [String: Int] = [:]
        for item in items.prefix(30) {
            for tag in item.tags {
                let normalized = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !normalized.isEmpty else { continue }
                counts[normalized, default: 0] += 1
            }
        }
        return counts
            .sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                return lhs.key < rhs.key
            }
            .prefix(8)
            .map(\.key)
    }

    private static func clearLegacyDiscoverFeedbackDefaults(in defaults: UserDefaults) {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(legacyDiscoverFeedbackKeyPrefix) {
            defaults.removeObject(forKey: key)
        }
    }

    public func replayOnboarding() {
        isPresentingProfileSheet = false
        isPresentingOnboardingReplay = true
    }

    public func flushPendingImports() async -> OfflineFlushReport {
        ingestSharedPendingImports()
        guard let syncEngine else { return OfflineFlushReport() }
        let report = await syncEngine.flushPendingImports()
        if !report.succeeded.isEmpty {
            reloadFromDatabase()
        }
        return report
    }

    /// Immediately drains links saved via Share Extension from the shared App Group SQLite
    /// `pending_import_queue` into the user's Queue while preserving main-app offline sync records.
    @discardableResult
    public func ingestSharedPendingImports() -> Int {
        guard let database else { return 0 }
        let pending = (try? database.fetchPendingImports()) ?? []
        var ingestedCount = 0
        for record in pending where record.savedVia == SavedVia.shareExtension.rawValue {
            guard let parsed = URL(string: record.submittedURL.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let scheme = parsed.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = parsed.host, !host.isEmpty else {
                // Purge invalid/poison non-HTTP records so they never loop forever on foreground.
                try? database.deletePendingImport(idempotencyKey: record.idempotencyKey)
                continue
            }
            if let (saved, _) = saveURL(
                record.submittedURL,
                tags: record.tags,
                note: record.note,
                savedVia: .shareExtension,
                silentDuplicateBanner: true
            ) {
                if let idx = items.firstIndex(where: { $0.id == saved.id }) {
                    var updated = items[idx]
                    var needsPersist = false
                    if record.isFavorite && !updated.isFavorite {
                        updated.isFavorite = true
                        needsPersist = true
                    }
                    if record.isArchived && updated.state != .archive {
                        updated.state = .archive
                        needsPersist = true
                    }
                    if needsPersist {
                        items[idx] = updated
                        persist(updated, includeContent: false)
                        syncLibraryItemPatch(
                            UpdateLibraryItemPatch(
                                state: record.isArchived ? .archive : nil,
                                isFavorite: record.isFavorite ? true : nil
                            ),
                            for: updated.id
                        )
                    }
                }
                try? database.deletePendingImport(idempotencyKey: record.idempotencyKey)
                ingestedCount += 1
            }
        }
        return ingestedCount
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
            if let maxMinutes = filter.maxMinutes, item.estimatedMinutes == 0 || item.estimatedMinutes > maxMinutes { return false }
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
                if item.progressRatio > 0.05 { return false }
            case .inProgress:
                if item.progressRatio <= 0.05 || item.progressRatio >= 0.95 { return false }
            case .read:
                if item.progressRatio < 0.95 { return false }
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
                return lhs.readingLengthSortKey < rhs.readingLengthSortKey
            case .publishDate:
                return (lhs.publishedAt ?? lhs.savedAt) > (rhs.publishedAt ?? rhs.savedAt)
            case .shuffle:
                return lhs.id < rhs.id
            }
        }
    }

    public func searchResults(for query: String) -> [LibraryItemViewModel] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        if let store = libraryStore, let records = try? store.searchOffline(query: trimmed), !records.isEmpty {
            let orderByID = Dictionary(uniqueKeysWithValues: records.enumerated().map { ($0.element.id, $0.offset) })
            return items
                .filter { orderByID[$0.id] != nil }
                .sorted { (orderByID[$0.id] ?? .max) < (orderByID[$1.id] ?? .max) }
        }

        let needle = trimmed.lowercased()
        return items.filter { item in
            item.title.lowercased().contains(needle) ||
                item.authorsDisplay.lowercased().contains(needle) ||
                item.tags.contains(where: { $0.lowercased().contains(needle) }) ||
                item.note.lowercased().contains(needle) ||
                item.blocks.contains(where: { $0.plainText.lowercased().contains(needle) }) ||
                item.transcriptSegments.contains(where: { $0.text.lowercased().contains(needle) })
        }
    }

    public func item(for id: String?) -> LibraryItemViewModel? {
        guard let id else { return nil }
        if let direct = items.first(where: { $0.id == id }) {
            return direct
        }
        let canonical = canonicalItemID(for: id)
        if canonical != id {
            return items.first(where: { $0.id == canonical })
        }
        return nil
    }

    // MARK: - Save & Import

    @discardableResult
    public func saveURL(
        _ rawURL: String,
        tags: [String] = [],
        note: String = "",
        xSaveMode: XSaveMode? = nil,
        savedVia: SavedVia = .manual,
        silentDuplicateBanner: Bool = false
    ) -> (item: LibraryItemViewModel, deduplicated: Bool)? {
        guard let parsed = normalizedWebURL(from: rawURL),
              let host = parsed.host?.lowercased(),
              !host.isEmpty else {
            bannerMessage = String(localized: "Enter a valid web URL (e.g. https://example.com/article).")
            return nil
        }

        let account = LiveServicesManager.productReadLease
        let incomingProtected = savedVia == .authorizedWeb || savedVia == .fileImport
        let normalizedURL = canonicalizeURLString(parsed)
        let normalizedURLKey = Self.normalizedCanonicalURLKey(normalizedURL)
        let cleanTags = tags
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        let cleanNote = note.trimmingCharacters(in: .whitespacesAndNewlines)

        let sameURLIndices = items.indices.filter {
            !normalizedURLKey.isEmpty && Self.normalizedCanonicalURLKey(items[$0].canonicalURL) == normalizedURLKey
        }
        let exactScopeIndex = sameURLIndices.first {
            Self.canMatchProtectedBoundary(existing: items[$0], incomingProtected: incomingProtected, incomingSavedVia: savedVia)
        }
        // A user's explicit Save of the exact URL can acknowledge their already-saved,
        // unique authorized web edition. This is not URL-based authorization: only an
        // existing in-account row is reused; public preview/identity matching remains
        // scope-isolated. Never choose a private document, newsletter, or another scope.
        let alreadySavedAuthorizedIndex: Int? = {
            guard exactScopeIndex == nil, savedVia == .manual, sameURLIndices.count == 1,
                  let index = sameURLIndices.first else { return nil }
            let existing = items[index]
            guard existing.state == .queue, existing.accessState == .authorizedFull,
                  [.web, .xArticle].contains(existing.sourceType),
                  existing.savedVia != .fileImport, !Self.isEmailNewsletterItem(existing),
                  Self.hasSubstantialExtractedBody(existing) else { return nil }
            return index
        }()
        if let existingIndex = exactScopeIndex ?? alreadySavedAuthorizedIndex {
            var updated = items[existingIndex]
            if exactScopeIndex == nil {
                if !silentDuplicateBanner { bannerMessage = String(localized: "Already in your Queue.") }
                return (updated, true)
            }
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
                updated.note = cleanNote
                changed = true
            }
            if changed {
                items[existingIndex] = updated
                persist(updated, includeContent: false)
                syncLibraryItemPatch(
                    UpdateLibraryItemPatch(
                        state: updated.state,
                        queueOrder: updated.queueOrder,
                        tags: updated.tags,
                        note: Self.sanitizedCloudNote(updated.note)
                    ),
                    for: updated.id
                )
            }
            let isAlreadyInFlight = !normalizedURLKey.isEmpty && inFlightSaveURLKeys.contains(normalizedURLKey)
            let needsReExtract = !isAlreadyInFlight && !isAcceptedCloudTextEdition(updated) && Self.shouldAnonymouslyReExtractDuplicate(updated)
            if needsReExtract {
                let targetID = updated.id
                if !normalizedURLKey.isEmpty {
                    inFlightSaveURLKeys.insert(normalizedURLKey)
                }
                Task { [weak self] in
                    guard let self else { return }
                    defer {
                        if LiveServicesManager.productReadLease == account, !normalizedURLKey.isEmpty {
                            self.inFlightSaveURLKeys.remove(normalizedURLKey)
                        }
                    }
                    let extraction = await LiveWebArticleExtractor.fetchAndExtractResult(url: parsed)
                    guard !Task.isCancelled, LiveServicesManager.productReadLease == account else { return }
                    switch extraction {
                    case .success(let extracted):
                        self.applyExtractedWebArticle(extracted, targetID: targetID, fallbackLocalID: targetID, showSavedBanner: true)
                    case .failure(let error):
                        self.markExtractionFailed(targetID: targetID, fallbackLocalID: targetID, error: error, showBanner: true)
                    }
                }
            }
            if !silentDuplicateBanner {
                if needsReExtract {
                    bannerMessage = String(localized: "Re-extracting article in Queue…")
                } else if wasInQueue {
                    bannerMessage = String(localized: "Already in your Queue.")
                } else {
                    bannerMessage = String(localized: "Already in your library — moved back to Queue.")
                }
            }
            return (updated, true)
        }

        let sourceType = detectSourceType(host: host, path: parsed.path, xSaveMode: xSaveMode)
        let nextOrder = (items.map(\.queueOrder).min() ?? 1000.0) - 100.0
        let articleID = UUID().uuidString
        let placeholderText = "Queued for extraction from \(host). Offline copy will sync automatically."
        let locator = LocatorBuilder.blockLocator(position: 0, plainText: placeholderText)

        let newItem = normalizeAuthors(for: LibraryItemViewModel(
            id: UUID().uuidString,
            articleID: articleID,
            sourceType: sourceType,
            canonicalURL: normalizedURL,
            sourceDomain: host,
            title: LiveWebArticleExtractor.cleanFallbackTitle(for: parsed),
            authors: [],
            summary: placeholderText,
            state: .queue,
            queueOrder: nextOrder,
            isPinned: false,
            isFavorite: false,
            tags: cleanTags,
            note: note.trimmingCharacters(in: .whitespacesAndNewlines),
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "queued",
            estimatedMinutes: 0,
            publishedAt: nil,
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [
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

        items.insert(newItem, at: 0)
        persist(newItem, includeContent: true)
        growthCoordinator.recordArticleSaved()
        let localID = newItem.id
        markProvisionalLocalItem(localID)
        activeSaveCount += 1
        if !normalizedURLKey.isEmpty {
            inFlightSaveURLKeys.insert(normalizedURLKey)
        }
        let coreXSaveMode: ReaderPodCore.XSaveMode? = xSaveMode.flatMap {
            ReaderPodCore.XSaveMode(rawValue: $0.rawValue)
        }
        if let apiClient {
            Task { [weak self] in
                guard let self else { return }
                defer {
                    if LiveServicesManager.productReadLease == account {
                        self.activeSaveCount = max(0, self.activeSaveCount - 1)
                        if !normalizedURLKey.isEmpty { self.inFlightSaveURLKeys.remove(normalizedURLKey) }
                    }
                }
                do {
                    let response = try await apiClient.importContentUrl(
                        ImportContentRequest(
                            url: normalizedURL,
                            savedVia: savedVia,
                            tags: cleanTags,
                            note: newItem.note,
                            xSaveMode: coreXSaveMode
                        ),
                        idempotencyKey: "ios-save-\(UUID().uuidString)"
                    )
                    guard !Task.isCancelled, LiveServicesManager.productReadLease == account else { return }
                    let dto = response.libraryItem
                    let preferMarkdown = LiveServicesManager.isFeatureEnabled(.markdownFirstReader)
                    let content = try? await apiClient.getArticleContent(itemID: dto.id, preferMarkdown: preferMarkdown)
                    guard !Task.isCancelled, LiveServicesManager.productReadLease == account else { return }
                    let applied = self.applyImportedCloudLibraryItem(
                        dto: dto,
                        content: content,
                        localID: localID,
                        fallbackItem: newItem,
                        preferMarkdown: preferMarkdown
                    )
                    let synced = applied.synced
                    let syncedNeedsAccessUpgrade = synced.accessState != .publicFull && synced.accessState != .authorizedFull
                    if !applied.preservedExistingBody,
                       !self.isAcceptedCloudTextEdition(synced),
                       Self.shouldAnonymouslySupplementSyncedItem(
                           synced,
                           backendTextCount: applied.backendTextCount,
                           backendHasCover: applied.backendHasCover
                       ) {
                        let extraction = await LiveWebArticleExtractor.fetchAndExtractResult(url: parsed)
                        guard !Task.isCancelled, LiveServicesManager.productReadLease == account else { return }
                        switch extraction {
                        case .success(let extracted):
                            let extractedHasCover = extracted.blocks.contains(where: { $0.blockType == "cover" || $0.blockType == "video" })
                            let extractedImageCount = extracted.blocks.filter { $0.blockType == "image" || $0.blockType == "cover" }.count
                            let extractedTextCount = extracted.blocks.filter { $0.blockType != "image" && $0.blockType != "cover" && $0.blockType != "video" }.count
                            let improvesMedia = (extractedHasCover && !applied.backendHasCover)
                                || (extractedImageCount > applied.backendImageCount && extractedTextCount >= max(2, applied.backendTextCount / 2))
                            if applied.backendTextCount < 2 || syncedNeedsAccessUpgrade || improvesMedia {
                                self.applyExtractedWebArticle(extracted, targetID: synced.id, fallbackLocalID: localID, showSavedBanner: true)
                            }
                        case .failure(let error):
                            if applied.backendTextCount == 0 {
                                self.markExtractionFailed(targetID: synced.id, fallbackLocalID: localID, error: error, showBanner: true)
                            }
                        }
                    }
                } catch {
                    guard !Task.isCancelled, LiveServicesManager.productReadLease == account else { return }
                    if let syncEngine = self.syncEngine {
                        _ = try? syncEngine.enqueueSave(
                            url: normalizedURL,
                            savedVia: .manual,
                            tags: cleanTags,
                            note: newItem.note,
                            xSaveMode: coreXSaveMode
                        )
                    }
                    // The native extractor separately checks the same active product account before any fallback.
                    let extraction = await LiveWebArticleExtractor.fetchAndExtractResult(url: parsed)
                    guard !Task.isCancelled, LiveServicesManager.productReadLease == account else { return }
                    switch extraction {
                    case .success(let extracted):
                        self.applyExtractedWebArticle(extracted, targetID: localID, fallbackLocalID: localID, showSavedBanner: true)
                    case .failure(let error):
                        self.markExtractionFailed(targetID: localID, fallbackLocalID: localID, error: error, showBanner: true)
                    }
                }
            }
        } else {
            if let syncEngine {
                _ = try? syncEngine.enqueueSave(
                    url: normalizedURL,
                    savedVia: .manual,
                    tags: cleanTags,
                    note: newItem.note,
                    xSaveMode: coreXSaveMode
                )
            }
            Task { [weak self] in
                guard let self else { return }
                defer {
                    if LiveServicesManager.productReadLease == account {
                        self.activeSaveCount = max(0, self.activeSaveCount - 1)
                        if !normalizedURLKey.isEmpty { self.inFlightSaveURLKeys.remove(normalizedURLKey) }
                    }
                }
                let extraction = await LiveWebArticleExtractor.fetchAndExtractResult(url: parsed)
                guard !Task.isCancelled, LiveServicesManager.productReadLease == account else { return }
                switch extraction {
                case .success(let extracted):
                    self.applyExtractedWebArticle(extracted, targetID: localID, fallbackLocalID: localID, showSavedBanner: true)
                case .failure(let error):
                    self.markExtractionFailed(targetID: localID, fallbackLocalID: localID, error: error, showBanner: true)
                }
            }
        }
        let resolvedItem = items.first(where: { $0.id == localID }) ?? newItem
        bannerMessage = String(localized: "Saved to your Queue.")
        return (resolvedItem, false)
    }

    /// Automatically re-extracts an item when opened in Reader if it is still holding a queued placeholder,
    /// an empty/stub block list (e.g. tapped from AuthorDetailView index), or a truncated preview snippet,
    /// and resolves raw-domain authors (like `oliverburkeman.com`) via Cloudflare Edge `/v1/entities/resolve`.
    /// Maximum publication-date separation allowed for `(domain, title)` deduplication when canonical
    /// URLs differ (matches `InboxNewsletterDeduplicator`'s 7-day window) so recurring series titles
    /// published weeks apart (e.g. `"每日科技早报"`, `"Weekly Roundup"`) are never dropped or deleted.
    public nonisolated static let titleDedupMaxWindowSeconds: TimeInterval = FeedSubscriptionArticleMatcher.titleMatchMaxWindowSeconds

    public nonisolated static func areDatesWithinTitleDedupWindow(
        lhsPublishedAt: Date?,
        lhsFallbackDate: Date? = nil,
        rhsPublishedAt: Date?,
        rhsFallbackDate: Date? = nil
    ) -> Bool {
        FeedSubscriptionArticleMatcher.areDatesWithinTitleWindow(
            lhsPublishedAt: lhsPublishedAt,
            lhsFallbackDate: lhsFallbackDate,
            rhsPublishedAt: rhsPublishedAt,
            rhsFallbackDate: rhsFallbackDate
        )
    }

    /// Returns `true` for Zone C authorized content, private email newsletters, and user-imported
    /// documents (`fileImport` / `.pdf` / `.epub`) that MUST NEVER be overwritten, downgraded,
    /// or deleted by public web/RSS ingestion or library deduplication.
    public nonisolated static func isProtectedPrivateOrAuthorizedItem(_ item: LibraryItemViewModel) -> Bool {
        Self.isEmailNewsletterItem(item)
            || item.accessState == .authorizedFull
            || item.savedVia == .authorizedWeb
            || item.savedVia == .fileImport
            || item.sourceType == .pdf
            || item.sourceType == .epub
    }

    /// Shared normalized `(domain, title)` deduplication key used across `ingestParsedFeed`,
    /// `deduplicateLibraryItems`, and `FeedDetailView` so overlapping feeds never create side-by-side duplicates.
    public nonisolated static func normalizedTitleDedupKey(
        title raw: String,
        domain: String,
        sourceType: SourceType
    ) -> String? {
        FeedSubscriptionArticleMatcher.normalizedTitleKey(
            title: raw,
            domain: domain,
            sourceType: sourceType
        )
    }

    @MainActor
    /// Removes duplicate public web/RSS items that share the same normalized canonical URL or (when within
    /// the 7-day publication window) the same normalized `(domain, title)` — keeping the richest version
    /// (verified full body, most blocks, real author over generic host domain, longest duration, newest save)
    /// and merging reading progress, curated state, flags, notes, and tags cleanly.
    /// Zone C authorized items, private email newsletters, and imported files (`fileImport`/`.pdf`/`.epub`)
    /// are strictly preserved intact and NEVER overwritten, downgraded, or deleted.
    public func deduplicateLibraryItems(
        trigger: String = "deduplicate_library_items",
        telemetry: ReliabilityTelemetryEmitter = LiveServicesManager.reliabilityTelemetry
    ) {
        guard items.count > 1 else { return }

        func richnessScore(_ item: LibraryItemViewModel) -> (Int, Int, Int, Int, Int, TimeInterval) {
            let effectiveCompleteness = BodyCompletenessPolicy.resolveEffectiveCompleteness(
                stored: item.bodyCompleteness,
                accessState: item.accessState,
                importStatus: item.importStatus,
                blocks: item.blocks,
                savedVia: item.savedVia.rawValue
            )
            let bodyTier: Int = {
                if effectiveCompleteness == .full && !item.blocks.isEmpty {
                    return item.blocks.count > 3 ? 3 : 2
                }
                return item.blocks.count > 3 ? 1 : 0
            }()
            let totalChars = item.blocks.reduce(0) { $0 + $1.plainText.count }
            let authorClean = item.authorsDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasRealAuthor = (!authorClean.isEmpty && !authorClean.contains(".")) ? 1 : 0
            return (
                bodyTier,
                item.blocks.count,
                hasRealAuthor,
                totalChars,
                item.estimatedMinutes,
                item.savedAt.timeIntervalSince1970
            )
        }

        var kept: [LibraryItemViewModel] = []
        var urlIndex: [String: Int] = [:]
        var titleIndices: [String: [Int]] = [:]
        var deletedIDs: [String] = []
        var syncedDeletedIDs: Set<String> = []
        var modifiedWinnerIDs: Set<String> = []

        for candidate in items {
            // Zone C / authorized content, email newsletters, and imported documents are strictly isolated.
            if Self.isProtectedPrivateOrAuthorizedItem(candidate) {
                kept.append(candidate)
                continue
            }

            let urlKey = Self.normalizedCanonicalURLKey(candidate.canonicalURL)
            let titleKey = Self.normalizedTitleDedupKey(
                title: candidate.title,
                domain: candidate.sourceDomain,
                sourceType: candidate.sourceType
            )
            let urlMatchIdx = !urlKey.isEmpty ? urlIndex[urlKey] : nil
            let titleMatchIdx: Int? = titleKey.flatMap { key in
                titleIndices[key]?.first(where: { idx in
                    let existing = kept[idx]
                    return Self.areDatesWithinTitleDedupWindow(
                        lhsPublishedAt: candidate.publishedAt,
                        lhsFallbackDate: candidate.savedAt,
                        rhsPublishedAt: existing.publishedAt,
                        rhsFallbackDate: existing.savedAt
                    )
                })
            }
            let existingIdx = urlMatchIdx ?? titleMatchIdx

            if let idx = existingIdx {
                let existing = kept[idx]
                let winner: LibraryItemViewModel
                let loser: LibraryItemViewModel
                if richnessScore(candidate) > richnessScore(existing) {
                    winner = candidate
                    loser = existing
                } else {
                    winner = existing
                    loser = candidate
                }
                var merged = winner
                // Preserve user-curated state (`.queue` / `.archive`) over uncurated `.inbox` feed intake.
                if winner.state == .inbox && loser.state != .inbox {
                    merged.state = loser.state
                    merged.queueOrder = loser.queueOrder
                }
                merged.isPinned = winner.isPinned || loser.isPinned
                merged.isFavorite = winner.isFavorite || loser.isFavorite
                if loser.progressRatio > winner.progressRatio {
                    merged.progressRatio = loser.progressRatio
                    merged.progressLocatorID = loser.progressLocatorID
                } else if loser.progressRatio == winner.progressRatio, merged.progressLocatorID == nil {
                    merged.progressLocatorID = loser.progressLocatorID
                }
                if merged.note.isEmpty && !loser.note.isEmpty { merged.note = loser.note }
                if merged.discoveryCoverURL == nil { merged.discoveryCoverURL = loser.discoveryCoverURL }
                if merged.publishedAt == nil { merged.publishedAt = loser.publishedAt }
                if !loser.tags.isEmpty {
                    var seen = Set<String>()
                    let combined = (winner.tags + loser.tags).filter { seen.insert($0).inserted }
                    merged.tags = combined
                }
                if let art = ArticleEditorialMetadata.heroImageURL(for: loser) {
                    PodcastArtworkCache.store(url: art, itemID: merged.id, canonicalURL: merged.canonicalURL, title: merged.title)
                }
                if isSyncedCloudLibraryItemID(loser.id) {
                    syncedDeletedIDs.insert(loser.id)
                }
                reconcileItemIdentity(from: loser, to: &merged)
                kept[idx] = merged
                modifiedWinnerIDs.insert(merged.id)
                deletedIDs.append(loser.id)
                if !urlKey.isEmpty { urlIndex[urlKey] = idx }
                let mergedURLKey = Self.normalizedCanonicalURLKey(merged.canonicalURL)
                if !mergedURLKey.isEmpty { urlIndex[mergedURLKey] = idx }
                if let t = titleKey, !(titleIndices[t]?.contains(idx) ?? false) {
                    titleIndices[t, default: []].append(idx)
                }
                if let mt = Self.normalizedTitleDedupKey(
                    title: merged.title,
                    domain: merged.sourceDomain,
                    sourceType: merged.sourceType
                ), !(titleIndices[mt]?.contains(idx) ?? false) {
                    titleIndices[mt, default: []].append(idx)
                }
            } else {
                let newIdx = kept.count
                kept.append(candidate)
                if !urlKey.isEmpty { urlIndex[urlKey] = newIdx }
                if let t = titleKey { titleIndices[t, default: []].append(newIdx) }
            }
        }

        guard !deletedIDs.isEmpty else { return }
        telemetry.recordLibraryDuplicateDetected(
            duplicatesRemoved: deletedIDs.count,
            trigger: trigger,
            itemCount: kept.count
        )
        let keptCanonicalIDs = Set(kept.flatMap { [$0.id, $0.articleID] })
        let deletedIDSet = Set(deletedIDs)
        let loserSpotlightIDs = items
            .filter { deletedIDSet.contains($0.id) }
            .flatMap { [$0.id, $0.articleID] }
            .filter { !keptCanonicalIDs.contains($0) }
        items = kept
        for id in deletedIDs {
            try? libraryStore?.deleteItem(id: id)
            if let apiClient, syncedDeletedIDs.contains(id) {
                Task { try? await apiClient.deleteLibraryItem(itemID: id) }
            }
            unmarkProvisionalLocalItem(id)
        }
        if !loserSpotlightIDs.isEmpty {
            scheduleSpotlightDelete(canonicalIDs: loserSpotlightIDs)
        }
        for winner in kept where modifiedWinnerIDs.contains(winner.id) {
            persist(winner, includeContent: !winner.blocks.isEmpty)
        }
    }

    internal static func normalizedURLKeys(for item: LibraryItemViewModel) -> Set<String> {
        var keys: Set<String> = []
        let canonicalKey = normalizedCanonicalURLKey(item.canonicalURL)
        if !canonicalKey.isEmpty { keys.insert(canonicalKey) }
        if let orig = item.originalURL {
            let origKey = normalizedCanonicalURLKey(orig)
            if !origKey.isEmpty { keys.insert(origKey) }
        }
        return keys
    }

    internal static func canMatchProtectedBoundary(
        existing: LibraryItemViewModel,
        incomingProtected: Bool,
        incomingSavedVia: SavedVia
    ) -> Bool {
        let existingProtected = isProtectedPrivateOrAuthorizedItem(existing)
        if existingProtected || incomingProtected {
            return existingProtected == incomingProtected && existing.savedVia == incomingSavedVia
        }
        return true
    }

    internal static func findCloudSyncMergeMatchIndex(
        for remote: LibraryItemViewModel,
        in candidates: [LibraryItemViewModel]
    ) -> Int? {
        let remoteProtected = isProtectedPrivateOrAuthorizedItem(remote)
        if let exactIDIdx = candidates.firstIndex(where: { candidate in
            candidate.id == remote.id && canMatchProtectedBoundary(
                existing: candidate,
                incomingProtected: remoteProtected,
                incomingSavedVia: remote.savedVia
            )
        }) {
            return exactIDIdx
        }
        guard !remoteProtected else { return nil }
        let remoteURLKeys = normalizedURLKeys(for: remote)
        if !remoteURLKeys.isEmpty,
           let urlIdx = candidates.firstIndex(where: {
               !isProtectedPrivateOrAuthorizedItem($0)
                   && !normalizedURLKeys(for: $0).isDisjoint(with: remoteURLKeys)
           }) {
            return urlIdx
        }
        if !remote.articleID.isEmpty,
           let articleIdx = candidates.firstIndex(where: {
               !isProtectedPrivateOrAuthorizedItem($0)
                   && $0.articleID == remote.articleID
                   && $0.savedVia == remote.savedVia
                   && $0.accessState == remote.accessState
           }) {
            return articleIdx
        }
        if let remoteTitleKey = normalizedTitleDedupKey(
               title: remote.title,
               domain: remote.sourceDomain,
               sourceType: remote.sourceType
           ),
           let localTitleIdx = candidates.firstIndex(where: { candidate in
               guard !isCloudLibraryItemID(candidate.id),
                     !isProtectedPrivateOrAuthorizedItem(candidate),
                     let candidateTitleKey = normalizedTitleDedupKey(
                         title: candidate.title,
                         domain: candidate.sourceDomain,
                         sourceType: candidate.sourceType
                     ) else {
                   return false
               }
               return candidateTitleKey == remoteTitleKey
                   && areDatesWithinTitleDedupWindow(
                       lhsPublishedAt: remote.publishedAt,
                       lhsFallbackDate: remote.savedAt,
                       rhsPublishedAt: candidate.publishedAt,
                       rhsFallbackDate: candidate.savedAt
                   )
           }) {
            return localTitleIdx
        }
        return nil
    }

    internal static func resolvedStoredOrInferredCompleteness(for item: LibraryItemViewModel) -> BodyCompleteness {
        if item.bodyCompleteness != .unknown {
            return item.bodyCompleteness
        }
        return BodyCompletenessPolicy.inferLegacyCompleteness(
            accessState: item.accessState,
            importStatus: item.importStatus,
            blocks: item.blocks,
            savedVia: item.savedVia.rawValue
        )
    }

    internal static func areContentBlocksEquivalent(
        _ lhs: [ContentBlock],
        _ rhs: [ContentBlock]
    ) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { left, right in
            left.blockType == right.blockType
                && left.level == right.level
                && left.plainText == right.plainText
                && left.mediaRef == right.mediaRef
                && left.richSpans == right.richSpans
        }
    }

    internal static func applyNonWebCloudContentMerge(
        existing: LibraryItemViewModel,
        into updated: inout LibraryItemViewModel,
        keepLocalContent: Bool
    ) {
        let resolvedExistingCompleteness = resolvedStoredOrInferredCompleteness(for: existing)
        if keepLocalContent {
            updated.title = existing.title
            updated.authors = existing.authors
            updated.summary = existing.summary
            updated.blocks = existing.blocks
            updated.transcriptSegments = existing.transcriptSegments
            updated.transcriptMetadata = existing.transcriptMetadata
            updated.estimatedMinutes = existing.estimatedMinutes
            updated.sourceType = existing.sourceType
            updated.canonicalURL = existing.canonicalURL
            updated.sourceDomain = existing.sourceDomain
            updated.originalURL = updated.originalURL ?? existing.originalURL
            updated.accessState = existing.accessState
            updated.fallbackReason = existing.fallbackReason
            updated.importStatus = existing.importStatus
            updated.bodyCompleteness = resolvedExistingCompleteness
            updated.contentVersion = existing.contentVersion
            return
        }
        if updated.blocks.isEmpty && !existing.blocks.isEmpty {
            updated.blocks = existing.blocks
        }
        if let existingOrig = existing.originalURL,
           normalizedCanonicalURLKey(existingOrig) == normalizedCanonicalURLKey(updated.canonicalURL),
           normalizedCanonicalURLKey(existing.canonicalURL) != normalizedCanonicalURLKey(updated.canonicalURL) {
            updated.canonicalURL = existing.canonicalURL
            updated.sourceDomain = existing.sourceDomain
        }
        if !existing.blocks.isEmpty && areContentBlocksEquivalent(updated.blocks, existing.blocks) {
            if updated.bodyCompleteness == .unknown || resolvedExistingCompleteness == .full {
                updated.bodyCompleteness = resolvedExistingCompleteness
            }
            updated.contentVersion = existing.contentVersion
        }
        if TranscriptReusePolicy.shouldPreserveExistingTranscript(
            existingSegmentCount: existing.transcriptSegments.count
        ) {
            updated.transcriptSegments = existing.transcriptSegments
            if let existingMetadata = existing.transcriptMetadata {
                updated.transcriptMetadata = existingMetadata
            }
        }
        if updated.estimatedMinutes == 0 && resolvedExistingCompleteness == .full && existing.estimatedMinutes > 0 {
            updated.estimatedMinutes = existing.estimatedMinutes
        }
        if (updated.authors.isEmpty || updated.authorsDisplay.hasPrefix("http")) && !existing.authors.isEmpty {
            updated.authors = existing.authors
        }
    }

    /// Returns `true` for Gmail or forwarded newsletter items (`gmail-`, `fwd-`, `mail.google.com`,
    /// `accounts.google.com`, `readerpod-mail://`) that MUST NEVER be scraped via `LiveWebArticleExtractor`
    /// (scraping `mail.google.com` redirects to `accounts.google.com` and poisons the item with Google's
    /// "Sign in to continue to Gmail" page). Delegates to `FeedSubscriptionArticleMatcher` as single source of truth.
    public nonisolated static func isEmailNewsletterItem(_ item: LibraryItemViewModel) -> Bool {
        FeedSubscriptionArticleMatcher.isEmailNewsletterItem(
            itemID: item.id,
            articleID: item.articleID,
            sourceDomain: item.sourceDomain,
            canonicalURL: item.canonicalURL
        )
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

    /// Automatically removes any previously poisoned Gmail login-wall records from memory and GRDB.
    @MainActor
    @discardableResult
    public func purgePoisonedGmailItems() -> Int {
        let poisoned = items.filter { Self.isPoisonedGmailLoginItem($0) }
        guard !poisoned.isEmpty else { return 0 }
        let poisonedIDs = Set(poisoned.map(\.id))
        let poisonedArticleIDs = Set(poisoned.map(\.articleID))
        items.removeAll { poisonedIDs.contains($0.id) }
        annotations.removeAll { poisonedIDs.contains($0.itemID) || poisonedArticleIDs.contains($0.articleID) }
        if let selectedArticleID, poisonedIDs.contains(selectedArticleID) {
            self.selectedArticleID = nil
        }
        for id in poisonedIDs {
            try? libraryStore?.deleteItem(id: id)
        }
        scheduleSpotlightDelete(canonicalIDs: Array(poisonedIDs) + Array(poisonedArticleIDs))
        return poisonedIDs.count
    }

    @MainActor
    /// Automatically self-heals any existing Queue/Inbox items that still have numeric fallback titles
    /// (e.g. `Id1674008350`), `"Queued for extraction..."` placeholders, duplicates, or missing podcast artwork.
    public func healIncompleteQueueItems() async {
        guard !isHealingIncompleteQueueItems else { return }
        isHealingIncompleteQueueItems = true
        defer { isHealingIncompleteQueueItems = false }
        guard let lease = try? await LiveServicesManager.requireProductAdmission() else { return }

        purgePoisonedGmailItems()
        deduplicateLibraryItems(trigger: "maintenance")

        let candidates = items.filter { item in
            guard !Self.isEmailNewsletterItem(item) else { return false }
            guard !healQueueAttemptedItemIDs.contains(item.id) else { return false }
            if isArticleCurrentlyOpen(id: item.id, articleID: item.articleID, canonicalURL: item.canonicalURL),
               Self.hasSubstantialExtractedBody(item) {
                return false
            }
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
            guard LiveServicesManager.hasProductAdmission(lease), !Task.isCancelled else { return }
            healQueueAttemptedItemIDs.insert(candidate.id)
            await ensureExtractedIfPlaceholder(for: candidate.id)
        }

        // Re-run deduplication in case healing a numeric-ID item resolved it to an existing episode
        deduplicateLibraryItems(trigger: "post_heal")

        // Backfill real podcast show artwork (`artworkUrl600`) for existing podcast items missing cover art
        let podcastsMissingArtwork = items.filter { item in
            !podcastArtworkAttemptedItemIDs.contains(item.id)
                && (item.sourceType == .podcast || item.sourceDomain.contains("podcasts.apple.com"))
                && ArticleEditorialMetadata.heroImageURL(for: item) == nil
        }
        var didUpdateArtwork = false
        for pod in podcastsMissingArtwork.prefix(12) {
            guard LiveServicesManager.hasProductAdmission(lease), !Task.isCancelled else { return }
            podcastArtworkAttemptedItemIDs.insert(pod.id)
            if let artworkURL = await LiveWebArticleExtractor.fetchPodcastArtworkURL(
                title: pod.title,
                author: pod.authorsDisplay,
                canonicalURL: pod.canonicalURL
            ) {
                guard LiveServicesManager.hasProductAdmission(lease), !Task.isCancelled else { return }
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
                && !Self.isEmailNewsletterItem(item)
                && !item.canonicalURL.isEmpty
                && item.authorAvatarURL == nil
                && AuthorAvatarCache.url(authorID: item.authorID, itemID: item.id, authorName: item.authorsDisplay, domain: item.sourceDomain) == nil
        }
        for candidate in itemsMissingAvatar.prefix(8) {
            guard LiveServicesManager.hasProductAdmission(lease), !Task.isCancelled else { return }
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
            } else if !Self.isEmailNewsletterItem(candidate),
                      let url = URL(string: candidate.canonicalURL),
                      let scheme = url.scheme?.lowercased(),
                      scheme == "http" || scheme == "https",
                      let extracted = await LiveWebArticleExtractor.fetchAndExtract(url: url),
                      let avatarURL = extracted.authorAvatarURL {
                resolvedAvatar = avatarURL
                if resolvedAuthorID == nil { resolvedAuthorID = extracted.authorID }
                if let firstAuthor = extracted.authors.first, !firstAuthor.isEmpty {
                    resolvedAuthor = firstAuthor
                }
            }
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

    /// Retained as a public no-op for caller compatibility.
    /// `POST /v1/articles/classify` was permanently retired (`410 RAW_CLASSIFICATION_RETIRED`);
    /// do not issue background classification requests from the client.
    public func backfillMissingAutoTagsIfNeeded() async {
        // Intentionally empty: server classification endpoint was permanently retired (HTTP 410).
    }

    internal struct OpenExtractionPlan {
        let needsExtraction: Bool
        let isLegacyPaywallNeedingHeal: Bool
        let hasLegacySelfHealTrigger: Bool
        let targetURL: URL?
    }

    internal func itemIndex(matching id: String) -> Int? {
        if let exact = items.firstIndex(where: { $0.id == id }) {
            return exact
        }
        let canonical = canonicalItemID(for: id)
        if canonical != id, let aliased = items.firstIndex(where: { $0.id == canonical }) {
            return aliased
        }
        return items.firstIndex(where: { isSameReconciledItem($0.id, id) })
    }

    private func isAcceptedCloudTextEdition(_ item: LibraryItemViewModel) -> Bool {
        isSyncedCloudLibraryItemID(item.id) && !item.isTranscriptItem && item.importStatus == "ready"
            && [.publicFull, .authorizedFull].contains(item.accessState)
    }

    internal func openExtractionPlan(for itemID: String) -> OpenExtractionPlan? {
        guard let idx = itemIndex(matching: itemID) else { return nil }
        let item = items[idx]
        if Self.isEmailNewsletterItem(item) || item.savedVia == .fileImport || isAcceptedCloudTextEdition(item) {
            return OpenExtractionPlan(
                needsExtraction: false,
                isLegacyPaywallNeedingHeal: false,
                hasLegacySelfHealTrigger: false,
                targetURL: nil
            )
        }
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

        let hasLegacyInterstitialBlocks = item.blocks.contains(where: {
            LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate($0.plainText)
        })
        let canonicalHost = URL(string: item.canonicalURL)?.host ?? item.sourceDomain
        let isUnresolvedAppleNewsWrapper = LiveWebArticleExtractor.isAggregatorWrapperHost(canonicalHost)
        let hasAttemptedMediaHeal = mediaHealAttemptedItemIDs.contains(itemID)
            || mediaHealAttemptedItemIDs.contains(item.id)
        let isLegacyPaywallNeedingHeal = item.accessState == .paywallPreview
            && !hasAttemptedMediaHeal
            && (
                hasLegacyInterstitialBlocks
                    || isUnresolvedAppleNewsWrapper
                    || LiveWebArticleExtractor.hasOpaqueTrailingSlugHash(item.title)
                    || (ArticleEditorialMetadata.heroImageURL(for: item) == nil
                        && LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate(item.summary))
            )
        let isReadyPaywallHandoff = item.accessState == .paywallPreview
            && item.importStatus == "ready"
            && !isLegacyPaywallNeedingHeal
        let proseBlockCount = item.blocks.filter {
            $0.blockType != "image" && $0.blockType != "video" && $0.blockType != "cover"
                && !$0.plainText.hasPrefix("Queued for extraction")
        }.count
        let effectiveBodyCompleteness = BodyCompletenessPolicy.resolveEffectiveCompleteness(
            stored: item.bodyCompleteness,
            accessState: item.accessState,
            importStatus: item.importStatus,
            blocks: item.blocks,
            savedVia: item.savedVia.rawValue
        )
        let openAction = BodyCompletenessPolicy.decideReaderOpenAction(
            accessState: item.accessState,
            bodyCompleteness: effectiveBodyCompleteness,
            importStatus: item.importStatus,
            proseBlockCount: proseBlockCount,
            isTranscriptOrMedia: item.isTranscriptItem,
            transcriptSegmentCount: item.transcriptSegments.count
        )
        let isMediaOrTranscript = item.sourceType == .podcast
            || item.sourceType == .youtube
            || item.isTranscriptItem
        let hasCompletedTranscript = isMediaOrTranscript
            && TranscriptReusePolicy.hasCompletedTranscript(
                segmentCount: item.transcriptSegments.count
            )
        let needsPodcastTranscript = TranscriptReusePolicy.shouldRefetchOriginOnOpen(
            isMediaOrTranscript: item.sourceType == .podcast
                || item.sourceType == .youtube,
            existingSegmentCount: item.transcriptSegments.count,
            openAction: openAction,
            hasSubstantialContent: hasSubstantialContent
        )
        // Issue #7 & #49: NEVER refetch origin for completed transcripts or solely for missing inline images.
        // Additionally, once an already-readable item has attempted a legacy/X self-heal in this session,
        // do not repeatedly re-extract it on every reopen.
        let hasLegacySelfHealTrigger = isLegacyPaywallNeedingHeal
            || isLegacyXScrape
            || isXArticleMissingEmbeddedTweets
            || isLegacyWeChatScrape
            || hasNoiseAvatarBlock
            || isVideoArticleMissingVideoBlock
            || hasNumericFallbackTitle
        let hasAttemptedLegacyHeal = legacyHealAttemptedItemIDs.contains(itemID)
            || legacyHealAttemptedItemIDs.contains(item.id)
        let allowLegacySelfHeal = openAction == .showSkeletonAndFetchFull
            || (!Self.hasSubstantialExtractedBody(item) && !hasAttemptedLegacyHeal)
        let needsExtraction = !isReadyPaywallHandoff && !hasCompletedTranscript && (
            openAction == .showSkeletonAndFetchFull
                || needsPodcastTranscript
                || (allowLegacySelfHeal && hasLegacySelfHealTrigger)
        )
        let rawTarget = isLegacyPaywallNeedingHeal
            ? (item.appleNewsURL ?? URL(string: item.canonicalURL))
            : URL(string: item.canonicalURL)
        let targetURL: URL? = if let rawTarget, let scheme = rawTarget.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            rawTarget
        } else {
            nil
        }
        return OpenExtractionPlan(
            needsExtraction: needsExtraction,
            isLegacyPaywallNeedingHeal: isLegacyPaywallNeedingHeal,
            hasLegacySelfHealTrigger: hasLegacySelfHealTrigger,
            targetURL: targetURL
        )
    }

    public func ensureExtractedIfPlaceholder(for itemID: String) async {
        guard let initialIdx = itemIndex(matching: itemID) else { return }
        let item = items[initialIdx]
        if Self.isEmailNewsletterItem(item) || item.savedVia == .fileImport {
            return
        }
        // A verified text edition is immutable on reader open. Only an approved cloud edition
        // or initial incomplete extraction may publish another body.
        if Self.hasSubstantialExtractedBody(item) && !item.isTranscriptItem { return }
        let account = LiveServicesManager.productReadLease
        if isAcceptedCloudTextEdition(item) {
            // This device lacks the body, not the cloud edition. Download the stored
            // body using its exact item ID; do not re-fetch the publisher or probe for a version.
            guard let apiClient, let account else { return }
            let preferMarkdown = LiveServicesManager.isFeatureEnabled(.markdownFirstReader)
            guard let content = try? await apiClient.getArticleContent(itemID: item.id, preferMarkdown: preferMarkdown),
                  LiveServicesManager.hasProductAdmission(account), !Task.isCancelled,
                  let index = itemIndex(matching: item.id),
                  items[index].id == item.id, items[index].articleID == item.articleID,
                  items[index].contentVersion == item.contentVersion,
                  items[index].accessState == item.accessState, items[index].savedVia == item.savedVia,
                  !Self.hasSubstantialExtractedBody(items[index]),
                  content.articleID == item.articleID, content.contentVersion == item.contentVersion else { return }
            publishStoredWebEdition(content, at: index, access: item.accessState, preferMarkdown: preferMarkdown)
            return
        }
        // Backfill structured transcriptSegments immediately when an existing YouTube/podcast item
        // already has timestamped `[MM:SS]` blocks from an earlier extraction.
        if (item.sourceType == .youtube || item.sourceType == .podcast),
           item.transcriptSegments.isEmpty {
            let parsedExisting = Self.parseTranscriptSegments(from: item.blocks)
            if !parsedExisting.isEmpty,
               let idx = itemIndex(matching: itemID) {
                var updated = items[idx]
                updated.transcriptSegments = parsedExisting
                if updated.transcriptMetadata == nil {
                    let detectedLang = LanguagePreferences.detectArticleLanguage(title: updated.title, blocks: updated.blocks)
                    updated.transcriptMetadata = TranscriptMetadata(
                        audioLanguage: detectedLang,
                        transcriptLanguage: detectedLang,
                        sourceKind: updated.sourceType == .youtube ? .manualCaption : .rssTranscript,
                        isTranslatedTrack: false
                    )
                }
                items[idx] = updated
                persist(updated, includeContent: true)
            }
        }

        if let plan = openExtractionPlan(for: itemID),
           plan.needsExtraction,
           let targetURL = plan.targetURL {
            let currentID = itemIndex(matching: itemID).map { items[$0].id } ?? canonicalItemID(for: itemID)
            if plan.isLegacyPaywallNeedingHeal {
                mediaHealAttemptedItemIDs.insert(itemID)
                mediaHealAttemptedItemIDs.insert(currentID)
            }
            if plan.hasLegacySelfHealTrigger {
                legacyHealAttemptedItemIDs.insert(itemID)
                legacyHealAttemptedItemIDs.insert(currentID)
            }
            let extraction = await LiveWebArticleExtractor.fetchAndExtractResult(url: targetURL)
            guard !Task.isCancelled, LiveServicesManager.productReadLease == account else { return }
            switch extraction {
            case .success(let extracted) where !extracted.blocks.isEmpty || extracted.accessState == .paywallPreview || extracted.accessState == .fetchFailed:
                let resolvedTargetID = itemIndex(matching: itemID).map { items[$0].id } ?? canonicalItemID(for: itemID)
                applyExtractedWebArticle(extracted, targetID: resolvedTargetID, fallbackLocalID: itemID, showSavedBanner: false)
            case .success:
                let resolvedTargetID = itemIndex(matching: itemID).map { items[$0].id } ?? canonicalItemID(for: itemID)
                markExtractionFailed(targetID: resolvedTargetID, fallbackLocalID: itemID, error: .unreadableContent, showBanner: false)
            case .failure(let error):
                let resolvedTargetID = itemIndex(matching: itemID).map { items[$0].id } ?? canonicalItemID(for: itemID)
                markExtractionFailed(targetID: resolvedTargetID, fallbackLocalID: itemID, error: error, showBanner: false)
            }
        }

        // Self-healing re-hydration for already-saved articles whose embedded X tweet blocks fell
        // back to the "View post on X" placeholder (e.g. from prior unthrottled bursts).
        if let currentIdx = itemIndex(matching: itemID),
           LiveWebArticleExtractor.hasPlaceholderTweetBlocks(items[currentIdx].blocks) {
            let currentItem = items[currentIdx]
            let healedBlocks = await LiveWebArticleExtractor.rehydratePlaceholderTweetBlocks(currentItem.blocks)
            guard !Task.isCancelled, LiveServicesManager.productReadLease == account else { return }
            if healedBlocks != currentItem.blocks,
               let idx = itemIndex(matching: itemID) {
                var updated = items[idx]
                updated.blocks = healedBlocks
                items[idx] = updated
                persist(updated, includeContent: true)
            }
        }

        // If a podcast episode still only has a short iTunes summary, pull only the official RSS
        // <podcast:transcript>. Automatic save/open/refresh/sync self-healing MUST NEVER invoke Cloud STT;
        // users can still explicitly request transcription inside Reader/Audio controls.
        if let podIdx = itemIndex(matching: itemID) {
            let refreshedPod = items[podIdx]
            if refreshedPod.sourceType == .podcast,
               refreshedPod.transcriptSegments.isEmpty,
               refreshedPod.blocks.count <= 3 || refreshedPod.blocks.reduce(0, { $0 + $1.plainText.count }) < 600 {
                let transcriptBlocks = await LiveWebArticleExtractor.fetchPodcastTranscriptBySearch(
                    title: refreshedPod.title,
                    author: refreshedPod.authorsDisplay
                )
                if !transcriptBlocks.isEmpty,
                   let idx = itemIndex(matching: itemID) {
                    var updated = items[idx]
                    updated.blocks = transcriptBlocks
                    let parsedSegments = Self.parseTranscriptSegments(
                        from: transcriptBlocks,
                        synthesizeIfPlainText: false
                    )
                    if !parsedSegments.isEmpty {
                        updated.transcriptSegments = parsedSegments
                        if updated.transcriptMetadata == nil {
                            let detectedLang = LanguagePreferences.detectArticleLanguage(title: updated.title, blocks: transcriptBlocks)
                            updated.transcriptMetadata = TranscriptMetadata(
                                audioLanguage: detectedLang,
                                transcriptLanguage: detectedLang,
                                sourceKind: .rssTranscript,
                                isTranslatedTrack: false
                            )
                        }
                    }
                    updated.accessState = .publicFull
                    updated.fallbackReason = nil
                    items[idx] = updated
                    persist(updated, includeContent: true)
                }
            }
        }

        // Also resolve raw-domain authors (e.g. "oliverburkeman.com") via AuthorDirectory + Edge /v1/authors/resolve
        guard let refreshedIdx = itemIndex(matching: itemID) else { return }
        let refreshed = items[refreshedIdx]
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
            if let resolved,
               resolved.isPersonalSite || AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: resolved.displayName, domain: domain),
               !resolved.displayName.isEmpty,
               let idx = itemIndex(matching: itemID) {
                var updated = items[idx]
                updated.authors = [resolved.displayName]
                if updated.authorID == nil { updated.authorID = resolved.authorID }
                if updated.authorAvatarURL == nil { updated.authorAvatarURL = resolved.avatarURL }
                items[idx] = updated
                persist(updated, includeContent: false)
            }
        }
    }

    internal func markExtractionFailed(
        targetID: String,
        fallbackLocalID: String,
        error: ExtractionError,
        showBanner: Bool
    ) {
        guard let idx = itemIndex(matching: targetID) ?? itemIndex(matching: fallbackLocalID) else {
            return
        }
        var updated = items[idx]
        guard (!Self.hasSubstantialExtractedBody(updated) || updated.isTranscriptItem),
              !isAcceptedCloudTextEdition(updated) else { return }
        let reason = error.localizedDescription
        let hasOnlyPlaceholder = updated.blocks.isEmpty
            || (updated.blocks.count <= 1 && (updated.blocks.first?.plainText.hasPrefix("Queued for extraction") == true || updated.blocks.first?.plainText.hasPrefix("Extraction failed") == true))
        guard hasOnlyPlaceholder || updated.importStatus != "ready" else {
            if showBanner {
                bannerMessage = String(localized: "Couldn't extract article: \(reason)")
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
            bannerMessage = String(localized: "Couldn't extract article: \(reason)")
        }
    }

    internal static func shouldAnonymouslyReExtractDuplicate(_ item: LibraryItemViewModel) -> Bool {
        guard item.accessState != .authorizedFull,
              item.isTranscriptItem || !Self.hasSubstantialExtractedBody(item) else { return false }
        let existingTextBlocks = item.blocks.filter { $0.blockType != "image" }.count
        return item.accessState != .publicFull
            || existingTextBlocks < 2
            || item.importStatus != "ready"
    }

    internal static func shouldAnonymouslySupplementSyncedItem(
        _ item: LibraryItemViewModel,
        backendTextCount: Int,
        backendHasCover: Bool
    ) -> Bool {
        guard item.accessState != .authorizedFull,
              item.isTranscriptItem || !Self.hasSubstantialExtractedBody(item) else { return false }
        let syncedNeedsAccessUpgrade = item.accessState != .publicFull
        return backendTextCount < 2
            || syncedNeedsAccessUpgrade
            || (item.sourceType == .web && !backendHasCover)
    }

    internal func applyExtractedWebArticle(
        _ extracted: ExtractedWebArticle,
        targetID: String,
        fallbackLocalID: String,
        showSavedBanner: Bool = false
    ) {
        guard let idx = itemIndex(matching: targetID) ?? itemIndex(matching: fallbackLocalID) else {
            return
        }
        let previousItemSnapshot = items[idx]
        // A late anonymous extraction result can race the first accepted edition.
        // Only the authoritative stored cloud edition path may replace that body.
        if (Self.hasSubstantialExtractedBody(previousItemSnapshot) && !previousItemSnapshot.isTranscriptItem)
            || isAcceptedCloudTextEdition(previousItemSnapshot) {
            return
        }
        var updated = previousItemSnapshot
        // Constitution IV/V (Zone C): never allow an anonymous extraction (.paywallPreview, .fetchFailed,
        // .partialExtraction, or anonymous .publicFull) to strip/downgrade an existing .authorizedFull item
        // or mutate its authors / AuthorDirectory metadata.
        let existingHasSubstantialProse = updated.blocks.contains {
            $0.blockType != "image" && $0.blockType != "video" && $0.blockType != "cover"
                && !$0.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !$0.plainText.hasPrefix("Queued for extraction")
        }
        if updated.accessState == .authorizedFull && existingHasSubstantialProse && extracted.accessState != .authorizedFull {
            return
        }
        if extracted.accessState == .fetchFailed {
            let previousChars = updated.blocks.reduce(0) { $0 + $1.plainText.count }
            let updateDecision = BodyCompletenessPolicy.evaluateUpdate(
                currentCompleteness: updated.bodyCompleteness,
                currentBlockCount: updated.blocks.count,
                currentCharCount: previousChars,
                currentContentVersion: updated.contentVersion,
                hasRenderedNonPlaceholderBody: updated.bodyCompleteness == .full && existingHasSubstantialProse,
                incomingCompleteness: .empty,
                incomingBlockCount: 0,
                incomingCharCount: 0,
                incomingIsPaywall: false
            )
            if updateDecision.blockedShorterOverwrite || (updated.bodyCompleteness == .full && existingHasSubstantialProse) {
                return
            }
            updated.blocks = []
            updated.accessState = .fetchFailed
            updated.fallbackReason = extracted.fallbackReason ?? "fetch_failed"
            updated.bodyCompleteness = .empty
            updated.estimatedMinutes = 0
            updated.importStatus = "failed"
            items[idx] = updated
            persist(updated, includeContent: true)
            deduplicateLibraryItems(trigger: "article_save")
            return
        }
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
            || (extracted.accessState != .publicFull
                && extracted.accessState != .authorizedFull
                && extracted.accessState != .fetchFailed
                && extracted.accessState != .partialExtraction
                && extracted.paywallPolicy == "allowlist_handoff")
        let previousTextCount = updated.blocks.filter { $0.blockType != "image" && $0.blockType != "video" }.count
        let previousChars = updated.blocks.reduce(0) { $0 + $1.plainText.count }
        let extractedTextBlocks = extracted.blocks.filter { $0.blockType != "image" && $0.blockType != "video" && $0.blockType != "cover" }
        let extractedChars = extractedTextBlocks.reduce(0) { $0 + $1.plainText.count }
        let effectiveCurrentCompleteness = BodyCompletenessPolicy.resolveEffectiveCompleteness(
            stored: updated.bodyCompleteness,
            accessState: updated.accessState,
            importStatus: updated.importStatus,
            blocks: updated.blocks,
            savedVia: updated.savedVia.rawValue
        )
        let incomingCompleteness: BodyCompleteness = {
            if isPaywallHandoff { return .partial }
            if extracted.accessState == .fetchFailed { return .empty }
            if extracted.accessState == .partialExtraction { return .partial }
            if extracted.isPodcast || extractedTextBlocks.count >= 2 || extractedChars >= 240 {
                return .full
            }
            return extractedTextBlocks.isEmpty ? .empty : .partial
        }()
        let hasEquivalentFullBody = effectiveCurrentCompleteness == .full
            && !updated.blocks.isEmpty
            && !isPaywallHandoff
            && extracted.accessState != .fetchFailed
            && extracted.accessState != .partialExtraction
            && incomingCompleteness == .full
            && Self.areContentBlocksEquivalent(updated.blocks, extracted.blocks)
        let updateDecision = BodyCompletenessPolicy.evaluateUpdate(
            currentCompleteness: effectiveCurrentCompleteness,
            currentBlockCount: updated.blocks.count,
            currentCharCount: previousChars,
            currentContentVersion: updated.contentVersion,
            hasRenderedNonPlaceholderBody: effectiveCurrentCompleteness == .full && previousTextCount > 0,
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
        let isOpenWithFullBodyDuringBackgroundSave = showSavedBanner
            && isArticleCurrentlyOpen(id: updated.id, articleID: updated.articleID, canonicalURL: updated.canonicalURL)
            && effectiveCurrentCompleteness == .full
            && previousTextCount > 0
            && !isPaywallHandoff
            && extracted.accessState != .fetchFailed
            && extracted.accessState != .partialExtraction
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
                if hasEquivalentFullBody || isOpenWithFullBodyDuringBackgroundSave {
                    // Self-heal extraction returned an equivalent body, or a background save/supplement
                    // completed while the user is actively reading/translating an already-full article:
                    // preserve existing rendered blocks, locators, and contentVersion untouched.
                    updated.bodyCompleteness = .full
                } else {
                    updated.blocks = extracted.blocks
                    updated.bodyCompleteness = updateDecision.nextCompleteness
                    updated.contentVersion = updateDecision.nextContentVersion
                    ArticleDocumentProjectionCache.shared.cacheExtracted(
                        articleID: updated.articleID,
                        blocks: extracted.blocks,
                        markdownBody: extracted.markdownBody,
                        contentSha256: extracted.contentSha256,
                        tables: extracted.projectedTables,
                        codeLanguages: extracted.projectedCodeLanguages,
                        locatorAliases: extracted.sidecar?.locatorAliases ?? [:]
                    )
                    persistExtractedMarkdownDocument(articleID: updated.articleID, extracted: extracted)
                    if previousTextCount <= 2 && updated.progressRatio >= 0.95 {
                        updated.progressRatio = 0
                        updated.progressLocatorID = nil
                    }
                }
            }
            if !extracted.blocks.isEmpty {
                updated.accessState = extracted.accessState == .authorizedFull ? .authorizedFull : .publicFull
                updated.fallbackReason = nil
            }
        }
        updated.estimatedMinutes = max(0, extracted.estimatedReadingMinutes)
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
        if extracted.isPodcast, let audioStreamURL = extracted.audioStreamURL {
            updated.sourceType = .podcast
            updated.canonicalURL = audioStreamURL.absoluteString
            if updated.transcriptMetadata == nil {
                updated.transcriptMetadata = TranscriptMetadata(
                    audioLanguage: "en",
                    transcriptLanguage: "en",
                    sourceKind: .rssTranscript,
                    isTranslatedTrack: false
                )
            }
        }
        if (updated.sourceType == .youtube || updated.sourceType == .podcast || extracted.isPodcast),
           !TranscriptReusePolicy.shouldPreserveExistingTranscript(
               existingSegmentCount: updated.transcriptSegments.count
           ) {
            let parsedSegments = Self.parseTranscriptSegments(from: extracted.blocks)
            if !parsedSegments.isEmpty {
                updated.transcriptSegments = parsedSegments
                if updated.transcriptMetadata == nil {
                    let detectedLang = LanguagePreferences.detectArticleLanguage(title: updated.title, blocks: extracted.blocks)
                    updated.transcriptMetadata = TranscriptMetadata(
                        audioLanguage: detectedLang,
                        transcriptLanguage: detectedLang,
                        sourceKind: updated.sourceType == .youtube ? .manualCaption : .rssTranscript,
                        isTranslatedTrack: false
                    )
                }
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
        if previousItemSnapshot.canonicalURL != updated.canonicalURL {
            reconcileItemIdentity(from: previousItemSnapshot, to: &updated)
        }
        items[idx] = updated
        persist(updated, includeContent: true)
        deduplicateLibraryItems(trigger: "article_save")
        if showSavedBanner && updated.accessState != .fetchFailed {
            bannerMessage = String(localized: "Saved: \(updated.title)")
        }
    }

    /// Parses timestamped `[MM:SS]` or `[H:MM:SS]` caption/transcript blocks into structured `TranscriptSegment`s.
    internal nonisolated static func parseTranscriptSegments(
        from blocks: [ContentBlock],
        synthesizeIfPlainText: Bool = false
    ) -> [TranscriptSegment] {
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

        if parsedEntries.isEmpty && synthesizeIfPlainText {
            var cursorMS = 0
            for block in blocks {
                guard block.blockType != "image", block.blockType != "video", block.blockType != "divider" else { continue }
                let body = block.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !body.isEmpty else { continue }
                parsedEntries.append((cursorMS, body))
                cursorMS += max(8_000, min(30_000, body.count * 60))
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

    private nonisolated static func isCloudLibraryItemID(_ id: String) -> Bool {
        UUID(uuidString: id) != nil
    }

    internal func isSyncedCloudLibraryItemID(_ id: String) -> Bool {
        Self.isCloudLibraryItemID(id) && !provisionalLocalItemIDs.contains(id)
    }

    internal func markProvisionalLocalItem(_ id: String) {
        guard !id.isEmpty else { return }
        provisionalLocalItemIDs.insert(id)
        try? database?.markProvisionalLocalItemID(id)
    }

    internal func unmarkProvisionalLocalItem(_ id: String) {
        guard !id.isEmpty else { return }
        provisionalLocalItemIDs.remove(id)
        try? database?.clearProvisionalLocalItemID(id)
    }

    private func clearAllProvisionalLocalItems() {
        provisionalLocalItemIDs.removeAll()
        try? database?.clearAllProvisionalLocalItemIDs()
    }

    private func hydrateProvisionalLocalItemsFromDatabase() {
        guard let database, let persistedIDs = try? database.fetchProvisionalLocalItemIDs() else { return }
        let liveIDs = Set(items.map(\.id))
        let surviving = persistedIDs.intersection(liveIDs)
        provisionalLocalItemIDs.formUnion(surviving)
        let syncedSet = provisionalLocalItemIDs.intersection(liveIDs)
        if persistedIDs != syncedSet {
            try? database.replaceProvisionalLocalItemIDs(syncedSet)
        }
    }

    private nonisolated static func sanitizedCloudLocatorID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxCloudLocatorLength else { return nil }
        return trimmed
    }

    private nonisolated static func sanitizedCloudNote(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= maxCloudNoteLength {
            return trimmed
        }
        return String(trimmed.prefix(maxCloudNoteLength))
    }

    private func cancelPendingMutationSyncTasks() {
        for task in pendingProgressSyncTasks.values {
            task.cancel()
        }
        pendingProgressSyncTasks.removeAll()
        for task in pendingNoteSyncTasks.values {
            task.cancel()
        }
        pendingNoteSyncTasks.removeAll()
    }

    private func syncLibraryItemPatch(_ patch: UpdateLibraryItemPatch, for itemID: String) {
        guard let apiClient, isSyncedCloudLibraryItemID(itemID) else { return }
        Task {
            _ = try? await apiClient.updateLibraryItem(itemID: itemID, patch: patch)
        }
    }

    private func syncBulkLibraryAction(_ action: BulkActionKind, itemIDs: Set<String>, tags: [String]? = nil) {
        guard let apiClient else { return }
        let cloudIDs = itemIDs.filter { isSyncedCloudLibraryItemID($0) }.sorted()
        guard !cloudIDs.isEmpty else { return }
        let batchSize = Self.maxBulkActionBatchSize
        Task {
            var offset = 0
            while offset < cloudIDs.count {
                let end = min(offset + batchSize, cloudIDs.count)
                let chunk = Array(cloudIDs[offset..<end])
                _ = try? await apiClient.bulkUpdateLibraryItems(
                    BulkUpdateLibraryItemsRequest(itemIDs: chunk, action: action, tags: tags)
                )
                offset = end
            }
        }
    }

    private func scheduleProgressCloudSync(
        itemID: String,
        locatorID: String?,
        clearProgressLocator: Bool = false,
        ratio: Double,
        immediate: Bool
    ) {
        pendingProgressSyncTasks.removeValue(forKey: itemID)?.cancel()
        guard let apiClient, isSyncedCloudLibraryItemID(itemID) else { return }
        let clampedRatio = min(max(ratio, 0.0), 1.0)
        let validLocator = clearProgressLocator ? nil : Self.sanitizedCloudLocatorID(locatorID)
        let patch = UpdateLibraryItemPatch(
            progressLocatorID: validLocator,
            clearProgressLocator: clearProgressLocator,
            progressRatio: clampedRatio
        )
        if immediate {
            Task {
                _ = try? await apiClient.updateLibraryItem(itemID: itemID, patch: patch)
            }
            return
        }
        pendingProgressSyncTasks[itemID] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, !Task.isCancelled else { return }
            self.pendingProgressSyncTasks.removeValue(forKey: itemID)
            _ = try? await apiClient.updateLibraryItem(itemID: itemID, patch: patch)
        }
    }

    private func scheduleNoteCloudSync(itemID: String, note: String) {
        pendingNoteSyncTasks.removeValue(forKey: itemID)?.cancel()
        guard let apiClient, isSyncedCloudLibraryItemID(itemID) else { return }
        let patch = UpdateLibraryItemPatch(note: Self.sanitizedCloudNote(note))
        pendingNoteSyncTasks[itemID] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, !Task.isCancelled else { return }
            self.pendingNoteSyncTasks.removeValue(forKey: itemID)
            _ = try? await apiClient.updateLibraryItem(itemID: itemID, patch: patch)
        }
    }

    public func moveItem(_ id: String, to newState: LibraryState) {
        let moveLabel: String = switch newState {
        case .inbox: String(localized: "Moved to Feeds")
        case .queue: String(localized: "Moved to Queue")
        case .archive: String(localized: "Moved to Archive")
        }
        recordUndo(actionLabel: moveLabel)
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].state = newState
        var updatedQueueOrder: Double?
        if newState == .queue {
            let topOrder = items.filter { $0.state == .queue }.map(\.queueOrder).min() ?? 1000.0
            let nextOrder = topOrder - 100.0
            items[index].queueOrder = nextOrder
            updatedQueueOrder = nextOrder
        }
        _ = try? libraryStore?.triage(itemID: id, to: newState)
        persist(items[index])
        syncLibraryItemPatch(
            UpdateLibraryItemPatch(state: newState, queueOrder: updatedQueueOrder),
            for: id
        )
    }

    public func togglePin(_ id: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].isPinned.toggle()
        let newPinned = items[index].isPinned
        _ = try? libraryStore?.setPinned(itemID: id, isPinned: newPinned)
        syncLibraryItemPatch(UpdateLibraryItemPatch(isPinned: newPinned), for: id)
    }

    public func toggleFavorite(_ id: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].isFavorite.toggle()
        let newFavorite = items[index].isFavorite
        _ = try? libraryStore?.setFavorite(itemID: id, isFavorite: newFavorite)
        syncLibraryItemPatch(UpdateLibraryItemPatch(isFavorite: newFavorite), for: id)
    }

    public func deleteItem(_ id: String) {
        recordUndo(actionLabel: String(localized: "Deleted item"))
        let matchedItem = itemIndex(matching: id).map { items[$0] }
        let resolvedID = matchedItem?.id ?? canonicalItemID(for: id)
        let targetItemIDs = Array(Set([id, resolvedID].filter { !$0.isEmpty }))
        let removedArticleID = matchedItem?.articleID
        for targetID in targetItemIDs {
            pendingProgressSyncTasks.removeValue(forKey: targetID)?.cancel()
            pendingNoteSyncTasks.removeValue(forKey: targetID)?.cancel()
            lastReadTimestamps.removeValue(forKey: targetID)
            folioThreads.removeValue(forKey: targetID)
        }
        items.removeAll { item in
            targetItemIDs.contains(item.id) || isSameReconciledItem(item.id, id)
        }
        if let removedArticleID, !removedArticleID.isEmpty {
            lastReadTimestamps.removeValue(forKey: removedArticleID)
            let canonicalArt = canonicalArticleID(for: removedArticleID)
            if canonicalArt != removedArticleID {
                lastReadTimestamps.removeValue(forKey: canonicalArt)
            }
        }
        let canonicalRemovedArticleID = removedArticleID.flatMap { $0.isEmpty ? nil : canonicalArticleID(for: $0) }
        annotations.removeAll { annotation in
            targetItemIDs.contains(annotation.itemID)
                || isSameReconciledItem(annotation.itemID, id)
                || (canonicalRemovedArticleID != nil
                    && !annotation.articleID.isEmpty
                    && canonicalArticleID(for: annotation.articleID) == canonicalRemovedArticleID)
        }
        if let selected = selectedArticleID, isSameReconciledItem(selected, id) {
            selectedArticleID = nil
        }
        for targetID in targetItemIDs {
            try? libraryStore?.deleteItem(id: targetID)
        }
        scheduleSpotlightDelete(canonicalIDs: targetItemIDs + [removedArticleID].compactMap { $0 })
        if let apiClient {
            let cloudIDs = targetItemIDs.filter { isSyncedCloudLibraryItemID($0) }
            let serverDeleteID = isSyncedCloudLibraryItemID(resolvedID) ? resolvedID : cloudIDs.first
            if let serverDeleteID {
                Task {
                    try? await apiClient.deleteLibraryItem(itemID: serverDeleteID)
                }
            }
        }
        for targetID in targetItemIDs {
            unmarkProvisionalLocalItem(targetID)
        }
    }

    public func reorderQueueItems(visibleIDs: [String], from source: IndexSet, to destination: Int) {
        UserDefaults.standard.set(true, forKey: "readerpod.queue.hasManualOrder")
        var reordered = visibleIDs
        reordered.move(fromOffsets: source, toOffset: destination)
        var changedCloudOrders: [(String, Double)] = []
        for (offset, id) in reordered.enumerated() {
            if let idx = items.firstIndex(where: { $0.id == id }) {
                let newOrder = Double((offset + 1) * 1000)
                if items[idx].queueOrder != newOrder {
                    items[idx].queueOrder = newOrder
                    persist(items[idx])
                    if isSyncedCloudLibraryItemID(id) {
                        changedCloudOrders.append((id, newOrder))
                    }
                }
            }
        }
        if let apiClient, !changedCloudOrders.isEmpty {
            let ordersToSync = changedCloudOrders
            Task {
                for (itemID, queueOrder) in ordersToSync {
                    _ = try? await apiClient.updateLibraryItem(
                        itemID: itemID,
                        patch: UpdateLibraryItemPatch(queueOrder: queueOrder)
                    )
                }
            }
        }
    }

    public func updateReadingProgress(itemID: String, locatorID: String, ratio: Double) {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        let current = items[index]
        let canComplete = BodyCompletenessPolicy.canRecordCompletionOrAutoArchive(
            bodyCompleteness: current.bodyCompleteness,
            accessState: current.accessState,
            isTranscriptItem: current.isTranscriptItem
        )
        let previousRatio = current.progressRatio
        let maxAllowedRatio = canComplete ? 1.0 : 0.85
        let clamped = min(max(ratio, 0), maxAllowedRatio)
        if current.progressLocatorID == locatorID && abs(previousRatio - clamped) < 0.001 {
            return
        }
        items[index].progressLocatorID = locatorID
        items[index].progressRatio = clamped
        if clamped > previousRatio || (clamped > 0 && lastReadTimestamps[itemID] == nil) {
            lastReadTimestamps[itemID] = Date().timeIntervalSince1970
        }
        if previousRatio < 0.90 && clamped >= 0.90 {
            growthCoordinator.recordArticleCompleted(itemID: itemID)
        }
        _ = try? libraryStore?.updateProgress(itemID: itemID, locatorID: locatorID, ratio: clamped)
        saveArticleReadingProgress(for: items[index], locatorID: locatorID, ratio: clamped)
        scheduleProgressCloudSync(
            itemID: itemID,
            locatorID: locatorID,
            ratio: clamped,
            immediate: clamped >= 0.99
        )
    }

    // MARK: - Per-Article Reading Continuity (Language Mode + Semantic Position)

    private func loadPersistedArticleReadingStates() {
        guard let records = try? database?.fetchAllArticleReadingStates() else { return }
        var map: [String: ArticleReadingStateRecord] = Dictionary(minimumCapacity: records.count)
        for record in records {
            map[record.articleKey] = record
        }
        articleReadingStatesByKey = map
    }

    public static func canonicalReadingStateKey(for item: LibraryItemViewModel) -> String {
        ArticleReadingStateRecord.canonicalKey(
            articleID: item.articleID,
            canonicalURL: isProtectedPrivateOrAuthorizedItem(item) ? "" : item.canonicalURL,
            itemID: item.id
        )
    }

    private func readingStateKey(for item: LibraryItemViewModel) -> String {
        let key = Self.canonicalReadingStateKey(for: item)
        guard key.hasPrefix("url:"), !canMirrorReadingStateByURL(for: item) else { return key }
        return ArticleReadingStateRecord.canonicalKey(articleID: item.articleID, canonicalURL: "", itemID: item.id)
    }

    private func readingStateCandidateKeys(for item: LibraryItemViewModel) -> [String] {
        var keys: [String] = []
        var seen = Set<String>()
        func appendKey(_ candidate: String) {
            guard !candidate.isEmpty, seen.insert(candidate).inserted else { return }
            keys.append(candidate)
        }

        appendKey(readingStateKey(for: item))
        if canMirrorReadingStateByURL(for: item) {
            appendKey(ArticleReadingStateRecord.canonicalKey(
                articleID: "", canonicalURL: item.canonicalURL, itemID: ""
            ))
        }

        let trimmedArticleID = item.articleID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedArticleID.isEmpty {
            appendKey("art:\(trimmedArticleID)")
            appendKey("item:\(trimmedArticleID)")
        }

        let trimmedItemID = item.id.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedItemID.isEmpty {
            appendKey("item:\(trimmedItemID)")
            appendKey("art:\(trimmedItemID)")
        }
        return keys
    }

    private func canMirrorReadingStateByURL(for item: LibraryItemViewModel) -> Bool {
        guard !Self.isProtectedPrivateOrAuthorizedItem(item) else { return false }
        let key = Self.normalizedCanonicalURLKey(item.canonicalURL)
        return !key.isEmpty && !items.contains {
            Self.isProtectedPrivateOrAuthorizedItem($0) && Self.normalizedCanonicalURLKey($0.canonicalURL) == key
        }
    }

    private func persistReadingState(_ record: ArticleReadingStateRecord, mirroringFor item: LibraryItemViewModel) {
        let primaryKey = record.articleKey
        guard !primaryKey.isEmpty else { return }
        articleReadingStatesByKey[primaryKey] = record
        try? database?.saveArticleReadingState(record)

        let urlKey = ArticleReadingStateRecord.canonicalKey(
            articleID: "",
            canonicalURL: item.canonicalURL,
            itemID: ""
        )
        if canMirrorReadingStateByURL(for: item), !urlKey.isEmpty, urlKey != primaryKey {
            var mirrored = record
            mirrored.articleKey = urlKey
            articleReadingStatesByKey[urlKey] = mirrored
            try? database?.saveArticleReadingState(mirrored)
        }
    }

    public func savedReadingState(for item: LibraryItemViewModel) -> ArticleReadingStateRecord? {
        let candidates = readingStateCandidateKeys(for: item)
        var best: ArticleReadingStateRecord?
        for key in candidates {
            guard let hit = articleReadingStatesByKey[key] else { continue }
            if var currentBest = best {
                if currentBest.languageMode == nil, let mode = hit.languageMode {
                    currentBest.languageMode = mode
                    currentBest.targetLanguage = currentBest.targetLanguage ?? hit.targetLanguage
                }
                if hit.updatedAt > currentBest.updatedAt {
                    currentBest.progressRatio = hit.progressRatio
                    currentBest.progressLocatorID = hit.progressLocatorID
                    currentBest.updatedAt = hit.updatedAt
                }
                best = currentBest
            } else {
                best = hit
            }
        }
        return best
    }

    internal func syncReadingStateAndProgress(
        from source: LibraryItemViewModel,
        into target: inout LibraryItemViewModel
    ) {
        guard Self.canMatchProtectedBoundary(
            existing: source, incomingProtected: Self.isProtectedPrivateOrAuthorizedItem(target), incomingSavedVia: target.savedVia
        ) else { return }
        let sourceState = savedReadingState(for: source)
        let targetState = savedReadingState(for: target)

        // Historical library merges preserve the greatest reading progress, while
        // an explicit position from the currently open reader owns its live location.
        // A URL mirror alone is not evidence of a user moving the active viewport.
        let activePosition = [source, target].compactMap { item -> ArticleReadingStateRecord? in
            guard isArticleCurrentlyOpen(id: item.id, articleID: item.articleID),
                  let record = articleReadingStatesByKey[readingStateKey(for: item)],
                  let locator = record.progressLocatorID,
                  item.blocks.contains(where: { $0.locatorID == locator }) else { return nil }
            return record
        }.max { $0.updatedAt < $1.updatedAt }
        if let activePosition {
            target.progressRatio = activePosition.progressRatio
            target.progressLocatorID = activePosition.progressLocatorID
        } else {
            let positions: [(ratio: Double, locator: String?)] = [
                (source.progressRatio, source.progressLocatorID),
                (sourceState?.progressRatio ?? 0, sourceState?.progressLocatorID),
                (targetState?.progressRatio ?? 0, targetState?.progressLocatorID)
            ]
            for position in positions {
                if position.ratio > target.progressRatio
                    || (position.ratio == target.progressRatio && target.progressLocatorID == nil && position.locator != nil) {
                    target.progressRatio = position.ratio
                    target.progressLocatorID = position.locator
                }
            }
        }

        let targetKey = readingStateKey(for: target)
        guard !targetKey.isEmpty else { return }

        let (preferredLangState, fallbackLangState): (ArticleReadingStateRecord?, ArticleReadingStateRecord?) = {
            if let s = sourceState, let t = targetState {
                return s.updatedAt >= t.updatedAt ? (s, t) : (t, s)
            }
            return (sourceState ?? targetState, nil)
        }()

        let mergedLanguageMode = preferredLangState?.languageMode ?? fallbackLangState?.languageMode
        let mergedTargetLanguage = preferredLangState?.targetLanguage ?? fallbackLangState?.targetLanguage
        let mergedRatio = target.progressRatio
        let mergedLocator = target.progressLocatorID

        guard mergedLanguageMode != nil
            || mergedTargetLanguage != nil
            || mergedLocator != nil
            || mergedRatio > 0 else {
            return
        }

        let unified = ArticleReadingStateRecord(
            articleKey: targetKey,
            languageMode: mergedLanguageMode,
            targetLanguage: mergedTargetLanguage,
            progressLocatorID: mergedLocator,
            progressRatio: mergedRatio,
            updatedAt: max(sourceState?.updatedAt ?? .distantPast, targetState?.updatedAt ?? Date())
        )
        persistReadingState(unified, mirroringFor: target)
    }

    public func saveArticleLanguageMode(
        _ mode: ReaderLanguageMode,
        targetLanguage: SupportedLanguage,
        for item: LibraryItemViewModel
    ) {
        let key = readingStateKey(for: item)
        guard !key.isEmpty else { return }
        var record = savedReadingState(for: item) ?? ArticleReadingStateRecord(
            articleKey: key, progressLocatorID: item.progressLocatorID, progressRatio: item.progressRatio
        )
        record.articleKey = key
        record.languageMode = ReaderTranslationPolicy.persistedModeRawValue(for: mode)
        record.targetLanguage = targetLanguage.rawValue
        record.updatedAt = Date()
        persistReadingState(record, mirroringFor: item)
    }

    public func saveArticleReadingProgress(
        for item: LibraryItemViewModel,
        locatorID: String,
        ratio: Double
    ) {
        let trimmedLocator = locatorID.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = readingStateKey(for: item)
        guard !key.isEmpty, !trimmedLocator.isEmpty else { return }
        let clamped = min(max(ratio, 0), 1)
        var record = savedReadingState(for: item) ?? ArticleReadingStateRecord(articleKey: key)
        if record.articleKey == key,
           articleReadingStatesByKey[key]?.progressLocatorID == trimmedLocator,
           abs((articleReadingStatesByKey[key]?.progressRatio ?? -1) - clamped) < 0.001 {
            return
        }
        record.articleKey = key
        record.progressLocatorID = trimmedLocator
        record.progressRatio = clamped
        record.updatedAt = Date()
        persistReadingState(record, mirroringFor: item)
    }

    public func setReadStatus(itemID: String, isRead: Bool) {
        guard let index = items.firstIndex(where: {
            $0.id == itemID || (!$0.articleID.isEmpty && $0.articleID == itemID)
        }) else { return }
        let canonicalItemID = items[index].id
        let wasAlreadyRead = items[index].progressRatio >= 0.90
        recordUndo(actionLabel: isRead ? String(localized: "Marked as read") : String(localized: "Marked as unread"))
        let newRatio = isRead ? 1.0 : 0.0
        let newLocator = isRead ? items[index].blocks.last?.locatorID : nil
        items[index].progressRatio = newRatio
        items[index].progressLocatorID = newLocator
        let now = Date()
        if isRead {
            lastReadTimestamps[canonicalItemID] = now.timeIntervalSince1970
            if !wasAlreadyRead {
                growthCoordinator.recordArticleCompleted(itemID: canonicalItemID)
            }
        } else {
            lastReadTimestamps.removeValue(forKey: canonicalItemID)
            lastReadTimestamps.removeValue(forKey: items[index].articleID)
            for candidateKey in readingStateCandidateKeys(for: items[index]) {
                guard var existingState = articleReadingStatesByKey[candidateKey]
                    ?? (try? database?.fetchArticleReadingState(articleKey: candidateKey)) else {
                    continue
                }
                existingState.articleKey = candidateKey
                existingState.progressLocatorID = nil
                existingState.progressRatio = 0
                existingState.updatedAt = now
                articleReadingStatesByKey[candidateKey] = existingState
                try? database?.saveArticleReadingState(existingState)
            }
        }
        _ = try? libraryStore?.updateProgress(
            itemID: canonicalItemID,
            locatorID: newLocator ?? "",
            ratio: newRatio
        )
        persist(items[index], includeContent: false)
        scheduleProgressCloudSync(
            itemID: canonicalItemID,
            locatorID: newLocator,
            clearProgressLocator: !isRead,
            ratio: newRatio,
            immediate: true
        )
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
        items[index].tags = normalized
        persist(items[index])
        syncLibraryItemPatch(UpdateLibraryItemPatch(tags: normalized), for: itemID)
    }

    public func updateNote(_ note: String, for itemID: String) {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        items[index].note = trimmedNote
        persist(items[index])
        scheduleNoteCloudSync(itemID: itemID, note: trimmedNote)
    }

    // MARK: - Bulk Actions with Undo

    public func bulkArchive(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        recordUndo(actionLabel: String(localized: "Archived \(ids.count) items"))
        for idx in items.indices where ids.contains(items[idx].id) {
            items[idx].state = .archive
        }
        _ = try? libraryStore?.performBulkAction(.archive, itemIDs: Array(ids))
        syncBulkLibraryAction(.archive, itemIDs: ids)
    }

    public func bulkMoveToQueue(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        recordUndo(actionLabel: String(localized: "Queued \(ids.count) items"))
        for idx in items.indices where ids.contains(items[idx].id) {
            items[idx].state = .queue
        }
        _ = try? libraryStore?.performBulkAction(.queue, itemIDs: Array(ids))
        syncBulkLibraryAction(.queue, itemIDs: ids)
    }

    public func bulkAddTag(_ tag: String, to ids: Set<String>) {
        var clean = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        while clean.hasPrefix("#") { clean.removeFirst() }
        let normalized = clean.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !ids.isEmpty, !normalized.isEmpty else { return }
        recordUndo(actionLabel: String(localized: "Tagged \(ids.count) items with #\(normalized)"))
        for idx in items.indices where ids.contains(items[idx].id) {
            items[idx].tags.removeAll { $0.caseInsensitiveCompare(normalized) == .orderedSame }
            items[idx].tags.insert(normalized, at: 0)
            persist(items[idx], includeContent: false)
        }
        _ = try? libraryStore?.performBulkAction(.addTags([normalized]), itemIDs: Array(ids))
        syncBulkLibraryAction(.addTags, itemIDs: ids, tags: [normalized])
    }

    public func bulkDelete(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        recordUndo(actionLabel: String(localized: "Deleted \(ids.count) items"))
        var resolvedIDs = Set<String>()
        var allTargetIDs = Set<String>()
        for id in ids where !id.isEmpty {
            allTargetIDs.insert(id)
            let resolved = itemIndex(matching: id).map { items[$0].id } ?? canonicalItemID(for: id)
            if !resolved.isEmpty {
                allTargetIDs.insert(resolved)
                resolvedIDs.insert(resolved)
            }
        }
        for targetID in allTargetIDs {
            pendingProgressSyncTasks.removeValue(forKey: targetID)?.cancel()
            pendingNoteSyncTasks.removeValue(forKey: targetID)?.cancel()
            lastReadTimestamps.removeValue(forKey: targetID)
            folioThreads.removeValue(forKey: targetID)
        }
        let matchedItems = items.filter { item in
            allTargetIDs.contains(item.id) || ids.contains(where: { isSameReconciledItem(item.id, $0) })
        }
        let removedArticleIDs = Set(matchedItems.map(\.articleID).filter { !$0.isEmpty })
        let removedCanonicalArticleIDs = Set(removedArticleIDs.map { canonicalArticleID(for: $0) })
        items.removeAll { item in
            allTargetIDs.contains(item.id) || ids.contains(where: { isSameReconciledItem(item.id, $0) })
        }
        for articleID in removedArticleIDs.union(removedCanonicalArticleIDs) {
            lastReadTimestamps.removeValue(forKey: articleID)
        }
        annotations.removeAll { annotation in
            allTargetIDs.contains(annotation.itemID)
                || ids.contains(where: { isSameReconciledItem(annotation.itemID, $0) })
                || (!annotation.articleID.isEmpty && removedCanonicalArticleIDs.contains(canonicalArticleID(for: annotation.articleID)))
        }
        if let selected = selectedArticleID, ids.contains(where: { isSameReconciledItem(selected, $0) }) {
            selectedArticleID = nil
        }
        _ = try? libraryStore?.performBulkAction(.delete, itemIDs: Array(allTargetIDs))
        scheduleSpotlightDelete(canonicalIDs: Array(allTargetIDs) + Array(removedArticleIDs))
        syncBulkLibraryAction(.delete, itemIDs: resolvedIDs.isEmpty ? ids : resolvedIDs)
        for targetID in allTargetIDs {
            unmarkProvisionalLocalItem(targetID)
        }
    }

    public func performUndo() {
        guard let snapshot = undoSnapshot else { return }
        let currentByID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let currentIDs = Set(currentByID.keys)
        let restoredIDs = Set(snapshot.previousItems.map(\.id))
        let idsToDelete = currentIDs.subtracting(restoredIDs)
        let deletedArticleIDs = items.filter { idsToDelete.contains($0.id) }.map(\.articleID)
        for id in idsToDelete {
            try? libraryStore?.deleteItem(id: id)
        }
        if !idsToDelete.isEmpty {
            scheduleSpotlightDelete(canonicalIDs: Array(idsToDelete) + deletedArticleIDs)
        }
        items = snapshot.previousItems
        if let previousAnnotations = undoPreviousAnnotations {
            annotations = previousAnnotations
        }
        if let previousProvisionalIDs = undoPreviousProvisionalLocalItemIDs {
            provisionalLocalItemIDs.subtract(idsToDelete)
            provisionalLocalItemIDs.formUnion(previousProvisionalIDs.intersection(restoredIDs))
            try? database?.replaceProvisionalLocalItemIDs(provisionalLocalItemIDs)
        }
        undoAutoDismissTask?.cancel()
        undoAutoDismissTask = nil
        undoSnapshot = nil
        undoPreviousAnnotations = nil
        undoPreviousProvisionalLocalItemIDs = nil
        persistAllToLocalDatabase(includeContent: true)

        for restored in snapshot.previousItems {
            guard isSyncedCloudLibraryItemID(restored.id),
                  let current = currentByID[restored.id] else { continue }
            let stateChanged = restored.state != current.state
            let orderChanged = restored.queueOrder != current.queueOrder
            let pinChanged = restored.isPinned != current.isPinned
            let favChanged = restored.isFavorite != current.isFavorite
            let tagsChanged = restored.tags != current.tags
            let noteChanged = restored.note != current.note
            let progressChanged = restored.progressRatio != current.progressRatio
                || restored.progressLocatorID != current.progressLocatorID
            guard stateChanged || orderChanged || pinChanged || favChanged || tagsChanged || noteChanged || progressChanged else {
                continue
            }
            if progressChanged {
                pendingProgressSyncTasks.removeValue(forKey: restored.id)?.cancel()
            }
            if noteChanged {
                pendingNoteSyncTasks.removeValue(forKey: restored.id)?.cancel()
            }
            let validLocator = progressChanged ? Self.sanitizedCloudLocatorID(restored.progressLocatorID) : nil
            let shouldClearLocator = progressChanged && validLocator == nil
            syncLibraryItemPatch(
                UpdateLibraryItemPatch(
                    state: stateChanged ? restored.state : nil,
                    queueOrder: orderChanged ? restored.queueOrder : nil,
                    isPinned: pinChanged ? restored.isPinned : nil,
                    isFavorite: favChanged ? restored.isFavorite : nil,
                    tags: tagsChanged ? restored.tags : nil,
                    note: noteChanged ? Self.sanitizedCloudNote(restored.note) : nil,
                    progressLocatorID: validLocator,
                    clearProgressLocator: shouldClearLocator,
                    progressRatio: progressChanged ? min(max(restored.progressRatio, 0.0), 1.0) : nil
                ),
                for: restored.id
            )
        }
    }

    public func dismissUndo() {
        undoAutoDismissTask?.cancel()
        undoAutoDismissTask = nil
        undoSnapshot = nil
        undoPreviousAnnotations = nil
        undoPreviousProvisionalLocalItemIDs = nil
    }

    // MARK: - RSS Subscriptions & Live Feed Fetching

    public static func friendlyFeedErrorMessage(for error: Error, isDeviceOffline: Bool = false) -> String {
        if let feedError = error as? RSSFeedFetcherError {
            return feedError.errorCategory.feedUserFacingMessage
                ?? String(localized: "Couldn't refresh this feed right now. Tap Retry to try again.")
        }
        let category = FeedRefreshErrorCategory.classify(error, isDeviceOffline: isDeviceOffline)
        return category.feedUserFacingMessage
            ?? String(localized: "Couldn't refresh this feed right now. Tap Retry to try again.")
    }

    public func validateAndSubscribeFeed(
        urlString: String,
        title: String? = nil,
        fallbackFeedURL: String? = nil
    ) async -> Result<FeedSubscriptionItem, Error> {
        let timer = ReliabilityOperationTimer()
        let networkState = ReliabilityNetworkState(isOffline: isOfflineMode)
        LiveServicesManager.reliabilityTelemetry.recordSourceAddStarted(
            operationID: timer.operationID,
            sourceType: .rss,
            networkState: networkState
        )
        guard let normalizedInput = FeedURLValidator.normalizedFeedURL(urlString, allowBareDomain: true) else {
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
                from: normalizedInput,
                maxEntries: 12,
                fallbackFeedURL: fallbackFeedURL
            )
            let normalizedFeedURL = FeedURLValidator.normalizedFeedURL(resolvedURL.absoluteString, allowBareDomain: false)
                ?? resolvedURL.absoluteString
            let parsedSiteDomain = parsed.siteURL.flatMap { FeedURLValidator.siteDomain(forFeedURL: $0) }
            let cleanHost = parsedSiteDomain
                ?? FeedURLValidator.siteDomain(forFeedURL: normalizedFeedURL)
                ?? FeedURLValidator.siteDomain(forFeedURL: normalizedInput)
                ?? ""
            let customTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let parsedTitle = parsed.feedTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTitle = (parsedTitle?.isEmpty == false ? parsedTitle : nil)
                ?? (customTitle?.isEmpty == false ? customTitle : nil)
                ?? cleanHost

            let normalizedFeedKey = AuthorIdentityMatcher.normalizedFeedURL(normalizedFeedURL)
            let subscription: FeedSubscriptionItem
            if let idx = subscriptions.firstIndex(where: {
                AuthorIdentityMatcher.normalizedFeedURL($0.feedURL) == normalizedFeedKey
            }) {
                subscriptions[idx].status = .active
                subscriptions[idx].consecutiveFailures = 0
                subscriptions[idx].lastErrorCode = nil
                transientTimeoutSubscriptionIDs.remove(subscriptions[idx].id)
                subscription = subscriptions[idx]
            } else {
                let newSub = FeedSubscriptionItem(
                    feedURL: normalizedFeedURL,
                    title: resolvedTitle,
                    siteDomain: cleanHost,
                    status: .active
                )
                subscriptions.insert(newSub, at: 0)
                subscription = newSub
            }

            let inserted = ingestParsedFeed(
                parsed,
                subscriptionID: subscription.id,
                fallbackDomain: cleanHost,
                fallbackTitle: resolvedTitle,
                allowTitleUpdate: false
            )
            if inserted > 0 {
                bannerMessage = String(localized: "Added \(inserted) articles to Feeds from \(resolvedTitle).")
            }
            if let apiClient {
                Task {
                    _ = try? await apiClient.subscribeFeed(feedURL: normalizedFeedURL)
                }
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
        guard let sub = subscriptions.first(where: { $0.id == id }) else {
            return String(localized: "This subscription could not be found.")
        }
        do {
            let (parsed, resolvedURL) = try await RSSFeedFetcher.shared.fetchFeedWithDiscovery(
                from: sub.feedURL,
                maxEntries: 12
            )
            let resolvedFeedURL = resolvedURL.absoluteString
            if let idx = subscriptions.firstIndex(where: { $0.id == sub.id }),
               !resolvedFeedURL.isEmpty,
               subscriptions[idx].feedURL.caseInsensitiveCompare(resolvedFeedURL) != .orderedSame {
                subscriptions[idx].feedURL = resolvedFeedURL
            }
            let inserted = ingestParsedFeed(
                parsed,
                subscriptionID: sub.id,
                fallbackDomain: sub.siteDomain,
                fallbackTitle: sub.title,
                allowTitleUpdate: false
            )
            if inserted > 0 {
                bannerMessage = String(localized: "Added \(inserted) articles from \(sub.title).")
            }
            return nil
        } catch {
            if AppNetworkErrorCategory.isCancellation(error) || Task.isCancelled {
                return nil
            }
            recordFeedRefreshFailure(subscriptionID: sub.id, error: error)
            return Self.friendlyFeedErrorMessage(for: error, isDeviceOffline: isOfflineMode)
        }
    }

    /// Restores a previously unfollowed subscription in place without triggering a network re-fetch
    /// (prevents offline Undo from mutating feed status into `.error`).
    public func restoreSubscription(_ sub: FeedSubscriptionItem) {
        guard !subscriptions.contains(where: {
            $0.id == sub.id || $0.feedURL.caseInsensitiveCompare(sub.feedURL) == .orderedSame
        }) else {
            return
        }
        subscriptions.insert(sub, at: 0)
    }

    public func subscribeFeed(
        urlString: String,
        title: String? = nil,
        sourceKind: FollowedSourceKind? = nil,
        authorID: String? = nil,
        authorAvatarURL: String? = nil,
        siteDomainOverride: String? = nil,
        fallbackFeedURL: String? = nil,
        telemetryTimer: ReliabilityOperationTimer? = nil
    ) -> Bool {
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
        guard let normalizedFeedURL = FeedURLValidator.normalizedFeedURL(urlString, allowBareDomain: true) else {
            LiveServicesManager.reliabilityTelemetry.recordSourceAddFailed(
                operationID: timer.operationID,
                sourceType: telemetrySourceType,
                errorCategory: .invalidInput,
                durationMS: timer.elapsedMilliseconds(),
                networkState: networkState
            )
            bannerMessage = String(localized: "Enter a valid feed URL.")
            return false
        }
        let normalizedFeedKey = AuthorIdentityMatcher.normalizedFeedURL(normalizedFeedURL)
        let explicitDomain = siteDomainOverride.map(AuthorIdentityMatcher.normalizedDomain(from:))
        let cleanHost = (explicitDomain?.isEmpty == false ? explicitDomain : nil)
            ?? FeedURLValidator.siteDomain(forFeedURL: normalizedFeedURL)
            ?? ""
        let customTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = customTitle.flatMap { $0.isEmpty ? nil : $0 } ?? (cleanHost.isEmpty ? normalizedFeedURL : cleanHost)
        let cleanAuthorID = authorID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let effectiveAuthorID = (cleanAuthorID?.isEmpty == false) ? cleanAuthorID : nil
        let resolvedKind = sourceKind ?? AuthorIdentityMatcher.inferSourceKind(
            feedURL: normalizedFeedURL,
            siteDomain: cleanHost,
            title: resolvedTitle,
            authorID: effectiveAuthorID
        )

        let subscriptionID: String
        if let existingIdx = subscriptions.firstIndex(where: {
            AuthorIdentityMatcher.normalizedFeedURL($0.feedURL) == normalizedFeedKey
                || (effectiveAuthorID != nil && $0.authorID?.lowercased() == effectiveAuthorID)
        }) {
            subscriptionID = subscriptions[existingIdx].id
            if subscriptions[existingIdx].authorID == nil, let effectiveAuthorID {
                subscriptions[existingIdx].authorID = effectiveAuthorID
                subscriptions[existingIdx].sourceKind = resolvedKind
            }
            if subscriptions[existingIdx].authorAvatarURL == nil, let authorAvatarURL, !authorAvatarURL.isEmpty {
                subscriptions[existingIdx].authorAvatarURL = authorAvatarURL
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
            subscriptions.insert(newSub, at: 0)
            subscriptionID = newSub.id
        }

        // Asynchronously fetch the live RSS/Atom/RSSHub feed and ingest entries into Inbox + sync backend.
        let usedHostAsTitle = (customTitle == nil || customTitle?.isEmpty == true || customTitle?.caseInsensitiveCompare(cleanHost) == .orderedSame)
        Task { [weak self] in
            guard let self else { return }
            let countBefore = self.items.count
            await self.fetchAndIngestFeed(
                subscriptionID: subscriptionID,
                feedURL: normalizedFeedURL,
                fallbackDomain: cleanHost,
                fallbackTitle: resolvedTitle,
                allowTitleUpdate: usedHostAsTitle,
                fallbackFeedURL: fallbackFeedURL
            )
            let addedCount = max(0, self.items.count - countBefore)
            LiveServicesManager.reliabilityTelemetry.recordSourceAddCompleted(
                operationID: timer.operationID,
                sourceType: telemetrySourceType,
                durationMS: timer.elapsedMilliseconds(),
                itemsAdded: addedCount,
                networkState: ReliabilityNetworkState(isOffline: self.isOfflineMode)
            )
            if let apiClient = self.apiClient {
                _ = try? await apiClient.subscribeFeed(feedURL: normalizedFeedURL)
            }
        }
        return true
    }

    private enum FeedRefreshGroupEvent: Sendable {
        case fetched(FeedSubscriptionItem, Result<ParsedRSSFeed, Error>)
        case deadlineReached
    }

    /// Interactive pull-to-refresh deadline: gives `rsshub://` subscriptions 32s (past Edge's 28s
    /// container budget) and standard HTTP(S) subscriptions 15s.
    public nonisolated static func refreshDeadlineSeconds(for subscriptions: [FeedSubscriptionItem]) -> TimeInterval {
        let hasRssHub = subscriptions.contains { FeedURLValidator.isRssHubScheme($0.feedURL) }
        return hasRssHub ? EdgeCanonicalFeedClient.rssHubRequestTimeout : EdgeCanonicalFeedClient.standardRequestTimeout
    }

    /// Deterministic permanent feed errors that should surface `status = .error` immediately.
    public nonisolated static func isPermanentFeedRefreshError(_ category: FeedRefreshErrorCategory) -> Bool {
        switch category {
        case .http404, .invalidURL, .unsafeURL, .noFeedFound:
            return true
        default:
            return false
        }
    }

    /// Single source of truth for recording feed refresh failures across `refreshAllRSSFeeds()`,
    /// `refreshRSSFeed(id:)`, and `fetchAndIngestFeed(...)`:
    /// - Cancellation NEVER increments `consecutiveFailures` or mutates `status`.
    /// - A single transient timeout NEVER falsely increments `consecutiveFailures` or triggers `⚠️ Issue`.
    /// - Permanent feed errors (404/410, invalidURL, unsafeURL, noFeedFound) surface `.error` immediately.
    /// - Repeated transient failures transition `status = .error` at `visibleIssueFailureThreshold` (3).
    internal func recordFeedRefreshFailure(subscriptionID: String, error: Error) {
        // Under pure cloud-sync mode (Spec 011), server health metadata is authoritative;
        // never fabricate client-side failure counters or error badges.
        guard !LiveServicesManager.isFeatureEnabled(.feedsCloudSyncOnly) else { return }
        let category: FeedRefreshErrorCategory = (error as? RSSFeedFetcherError)?.errorCategory
            ?? FeedRefreshErrorCategory.classify(error, isDeviceOffline: isOfflineMode)
        if AppNetworkErrorCategory.isCancellation(error) || Task.isCancelled || category == .cancelled {
            return
        }
        guard let idx = subscriptions.firstIndex(where: { $0.id == subscriptionID }) else { return }

        if category == .timeout && !transientTimeoutSubscriptionIDs.contains(subscriptionID) {
            transientTimeoutSubscriptionIDs.insert(subscriptionID)
            return
        }

        subscriptions[idx].consecutiveFailures += 1
        subscriptions[idx].lastErrorCode = Self.friendlyFeedErrorMessage(
            for: error,
            isDeviceOffline: isOfflineMode
        )
        if Self.isPermanentFeedRefreshError(category)
            || subscriptions[idx].consecutiveFailures >= FeedSubscriptionItem.visibleIssueFailureThreshold {
            subscriptions[idx].status = .error
        }
    }

    /// Pull-to-refresh entry point that fetches live RSS/Atom/RSSHub entries from all active subscriptions
    /// with bounded concurrency (`maxConcurrency = 6`) and an adaptive refresh deadline (`32s` when any
    /// active subscription is `rsshub://`, `15s` otherwise), inserting deduplicated articles into Feeds
    /// (persisted to GRDB).
    /// Cancellation (user pull cancel or deadline cancel) and single transient timeouts NEVER falsely
    /// increment `consecutiveFailures` or trigger `⚠️ Issue`.
    @discardableResult
    public func refreshAllRSSFeeds() async -> Int {
        guard !isRefreshingFeeds else { return 0 }
        isRefreshingFeeds = true
        defer { isRefreshingFeeds = false }

        let activeSubs = subscriptions.filter { $0.status != .paused }
        guard !activeSubs.isEmpty else { return 0 }

        let maxConcurrency = 6
        let deadlineSeconds = Self.refreshDeadlineSeconds(for: activeSubs)
        var fetchedResults: [(FeedSubscriptionItem, Result<ParsedRSSFeed, Error>)] = []
        fetchedResults.reserveCapacity(activeSubs.count)

        await withTaskGroup(of: FeedRefreshGroupEvent.self) { group in
            group.addTask {
                try? await Task.sleep(for: .seconds(deadlineSeconds))
                return .deadlineReached
            }

            var nextIndex = 0
            let initialBatch = min(maxConcurrency, activeSubs.count)
            while nextIndex < initialBatch && !Task.isCancelled {
                let sub = activeSubs[nextIndex]
                nextIndex += 1
                group.addTask {
                    do {
                        let parsed = try await RSSFeedFetcher.shared.fetchFeed(from: sub.feedURL, maxEntries: 10)
                        return .fetched(sub, .success(parsed))
                    } catch {
                        return .fetched(sub, .failure(error))
                    }
                }
            }

            var completedFeeds = 0
            var didHitDeadline = false
            for await event in group {
                switch event {
                case .deadlineReached:
                    didHitDeadline = true
                    group.cancelAll()
                case .fetched(let sub, let result):
                    if case .failure = result, didHitDeadline {
                        // In-flight fetches aborted by the interactive deadline must never count as feed errors.
                    } else {
                        fetchedResults.append((sub, result))
                    }
                    completedFeeds += 1
                    if completedFeeds >= activeSubs.count {
                        group.cancelAll()
                    } else if !didHitDeadline && nextIndex < activeSubs.count && !Task.isCancelled {
                        let nextSub = activeSubs[nextIndex]
                        nextIndex += 1
                        group.addTask {
                            do {
                                let parsed = try await RSSFeedFetcher.shared.fetchFeed(from: nextSub.feedURL, maxEntries: 10)
                                return .fetched(nextSub, .success(parsed))
                            } catch {
                                return .fetched(nextSub, .failure(error))
                            }
                        }
                    }
                }
            }
        }

        var totalInserted = 0
        for (sub, result) in fetchedResults {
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
                recordFeedRefreshFailure(subscriptionID: sub.id, error: error)
            }
        }

        if totalInserted > 0 && !Task.isCancelled {
            bannerMessage = String(localized: "Fetched \(totalInserted) new articles from your feeds.")
        }
        return totalInserted
    }

    private func fetchAndIngestFeed(
        subscriptionID: String,
        feedURL: String,
        fallbackDomain: String,
        fallbackTitle: String,
        allowTitleUpdate: Bool,
        fallbackFeedURL: String? = nil
    ) async {
        do {
            let parsed = try await RSSFeedFetcher.shared.fetchFeed(
                from: feedURL,
                maxEntries: 12,
                fallbackFeedURL: fallbackFeedURL
            )
            guard !Task.isCancelled else { return }
            let inserted = ingestParsedFeed(
                parsed,
                subscriptionID: subscriptionID,
                fallbackDomain: fallbackDomain,
                fallbackTitle: fallbackTitle,
                allowTitleUpdate: allowTitleUpdate
            )
            if inserted > 0 {
                bannerMessage = String(localized: "Added \(inserted) articles to Feeds from \(parsed.feedTitle ?? fallbackTitle).")
            }
        } catch {
            if AppNetworkErrorCategory.isCancellation(error) || Task.isCancelled {
                return
            }
            recordFeedRefreshFailure(subscriptionID: subscriptionID, error: error)
            let friendly = Self.friendlyFeedErrorMessage(for: error, isDeviceOffline: isOfflineMode)
            bannerMessage = friendly
        }
    }

    public func clearSubscriptionFeedError(id subscriptionID: String) {
        transientTimeoutSubscriptionIDs.remove(subscriptionID)
        guard let idx = subscriptions.firstIndex(where: { $0.id == subscriptionID }) else { return }
        subscriptions[idx].status = .active
        subscriptions[idx].consecutiveFailures = 0
        subscriptions[idx].lastErrorCode = nil
    }

    /// Reuses an already-fetched `ParsedRSSFeed` from `FeedDetailView` so pulling to refresh or retrying
    /// never triggers duplicate network fetches while still updating Inbox items and clearing stale errors.
    @discardableResult
    public func ingestAlreadyParsedFeed(
        _ parsed: ParsedRSSFeed,
        subscriptionID: String,
        resolvedFeedURL: String? = nil
    ) -> Int {
        guard let idx = subscriptions.firstIndex(where: { $0.id == subscriptionID }) else {
            return 0
        }
        if let resolvedFeedURL, !resolvedFeedURL.isEmpty {
            subscriptions[idx].feedURL = resolvedFeedURL
        }
        let sub = subscriptions[idx]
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
        guard subscriptions.contains(where: { $0.id == subscriptionID }) else {
            return 0
        }
        var existingIDByURLKey: [String: String] = [:]
        var existingIDsByTitleKey: [String: [String]] = [:]
        existingIDByURLKey.reserveCapacity(items.count)
        existingIDsByTitleKey.reserveCapacity(items.count)
        for existing in items {
            let urlKey = Self.normalizedCanonicalURLKey(existing.canonicalURL)
            if !urlKey.isEmpty, existingIDByURLKey[urlKey] == nil {
                existingIDByURLKey[urlKey] = existing.id
            }
            // Imported documents (PDF/EPUB/fileImport) are never title-matched against public RSS feeds.
            let isImportedDoc = existing.savedVia == .fileImport
                || existing.sourceType == .pdf
                || existing.sourceType == .epub
            if !isImportedDoc,
               let titleKey = Self.normalizedTitleDedupKey(
                   title: existing.title,
                   domain: existing.sourceDomain,
                   sourceType: existing.sourceType
               ) {
                existingIDsByTitleKey[titleKey, default: []].append(existing.id)
            }
        }
        let existingDedupCandidates: [InboxDedupCandidate] = items.map { existing in
            InboxDedupCandidate(
                id: existing.id,
                title: existing.title,
                sourceDomain: existing.sourceDomain,
                authors: existing.authors,
                publishedAt: existing.publishedAt ?? existing.savedAt,
                isAuthorizedNewsletter: Self.isEmailNewsletterItem(existing),
                isUnreadInboxOnly: existing.state == .inbox && existing.progressRatio == 0 && existing.note.isEmpty
            )
        }
        var insertedCount = 0
        let feedDisplayName = (parsed.feedTitle?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackTitle
        var nextInboxOrder = (items.filter { $0.state == .inbox }.map(\.queueOrder).min() ?? 1000.0) - 100.0
        let ingestNow = Date()

        for entry in parsed.entries {
            guard let entryURL = URL(string: entry.link) else { continue }
            let canonical = canonicalizeURLString(entryURL)
            let urlKey = Self.normalizedCanonicalURLKey(canonical)
            let entryDomain = (entryURL.host?.lowercased().replacingOccurrences(of: "www.", with: "")) ?? fallbackDomain
            let titleKey = Self.normalizedTitleDedupKey(
                title: entry.title,
                domain: entryDomain,
                sourceType: .web
            )
            let authorName = entry.author ?? feedDisplayName
            let isVerifiedFull = entry.bodyCompleteness == .full
            let coverURL: URL? = {
                let raw = entry.coverImageURL?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let raw, !raw.isEmpty, let url = URL(string: raw),
                   let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                    return url
                }
                if let firstImg = entry.blocks.first(where: { $0.blockType == "image" && ($0.mediaRef?.isEmpty == false) })?.mediaRef,
                   let url = URL(string: firstImg),
                   let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                    return url
                }
                return nil
            }()

            let urlMatchedID = !urlKey.isEmpty ? existingIDByURLKey[urlKey] : nil
            let titleMatchedID: String? = titleKey.flatMap { key in
                existingIDsByTitleKey[key]?.first(where: { candidateID in
                    guard let existing = items.first(where: { $0.id == candidateID }) else { return false }
                    return Self.areDatesWithinTitleDedupWindow(
                        lhsPublishedAt: entry.publishedAt,
                        lhsFallbackDate: ingestNow,
                        rhsPublishedAt: existing.publishedAt,
                        rhsFallbackDate: existing.savedAt
                    )
                })
            }
            let matchedExistingID = urlMatchedID ?? titleMatchedID
            if let existingID = matchedExistingID,
               let existingIdx = items.firstIndex(where: { $0.id == existingID }) {
                let existing = items[existingIdx]
                // Never overwrite, downgrade, or mutate Zone C authorized items, private newsletters, or imported documents.
                if Self.isProtectedPrivateOrAuthorizedItem(existing) {
                    continue
                }
                let incomingBlocks = isVerifiedFull ? entry.contentBlocks(idPrefix: existing.id) : []
                let existingChars = existing.blocks.reduce(0) { $0 + $1.plainText.count }
                let incomingChars = incomingBlocks.reduce(0) { $0 + $1.plainText.count }
                let incomingIsStrictlyRicher = isVerifiedFull
                    && !incomingBlocks.isEmpty
                    && (
                        existing.bodyCompleteness != .full
                            || existing.blocks.isEmpty
                            || (incomingBlocks.count > existing.blocks.count && incomingChars > existingChars)
                    )
                if incomingIsStrictlyRicher {
                    var upgraded = existing
                    upgraded.blocks = incomingBlocks
                    upgraded.bodyCompleteness = .full
                    upgraded.accessState = .publicFull
                    upgraded.fallbackReason = nil
                    upgraded.importStatus = "ready"
                    if existing.bodyCompleteness != .full {
                        upgraded.estimatedMinutes = entry.estimatedReadingMinutes > 0
                            ? entry.estimatedReadingMinutes
                            : existing.estimatedMinutes
                    } else {
                        upgraded.estimatedMinutes = max(existing.estimatedMinutes, entry.estimatedReadingMinutes)
                    }
                    upgraded.contentVersion = max(existing.contentVersion, entry.contentVersion)
                    if upgraded.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !entry.summary.isEmpty {
                        upgraded.summary = entry.summary
                    }
                    if upgraded.publishedAt == nil {
                        upgraded.publishedAt = entry.publishedAt
                    }
                    let existingAuthorClean = upgraded.authorsDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
                    let incomingAuthorClean = authorName.trimmingCharacters(in: .whitespacesAndNewlines)
                    if (existingAuthorClean.isEmpty || existingAuthorClean.contains(".")),
                       !incomingAuthorClean.isEmpty && !incomingAuthorClean.contains(".") {
                        upgraded.authors = [incomingAuthorClean]
                        upgraded = normalizeAuthors(for: upgraded)
                    }
                    if upgraded.canonicalURL.lowercased().hasPrefix("http://") && canonical.lowercased().hasPrefix("https://") {
                        upgraded.canonicalURL = canonical
                    }
                    if upgraded.discoveryCoverURL == nil, let coverURL {
                        upgraded.discoveryCoverURL = coverURL
                    }
                    if let coverURL {
                        PodcastArtworkCache.store(
                            url: coverURL,
                            itemID: upgraded.id,
                            canonicalURL: upgraded.canonicalURL,
                            title: upgraded.title
                        )
                    }
                    syncReadingStateAndProgress(from: existing, into: &upgraded)
                    items[existingIdx] = upgraded
                    persist(upgraded, includeContent: true)
                    if !urlKey.isEmpty { existingIDByURLKey[urlKey] = upgraded.id }
                    if let titleKey, !(existingIDsByTitleKey[titleKey]?.contains(upgraded.id) ?? false) {
                        existingIDsByTitleKey[titleKey, default: []].append(upgraded.id)
                    }
                } else if existing.discoveryCoverURL == nil, let coverURL {
                    var enriched = existing
                    enriched.discoveryCoverURL = coverURL
                    PodcastArtworkCache.store(
                        url: coverURL,
                        itemID: enriched.id,
                        canonicalURL: enriched.canonicalURL,
                        title: enriched.title
                    )
                    items[existingIdx] = enriched
                    persist(enriched, includeContent: false)
                }
                continue
            }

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
            let stableID = "rss-\(UUID().uuidString.prefix(12))"
            let blocks = isVerifiedFull ? entry.contentBlocks(idPrefix: stableID) : []
            let estimatedMinutes = entry.estimatedReadingMinutes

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
                publishedAt: entry.publishedAt,
                savedAt: Date(),
                progressLocatorID: nil,
                progressRatio: 0,
                blocks: blocks,
                transcriptMetadata: nil,
                transcriptSegments: [],
                savedVia: .rss,
                bodyCompleteness: entry.bodyCompleteness,
                contentVersion: entry.contentVersion,
                discoveryCoverURL: coverURL
            ))
            if let coverURL {
                PodcastArtworkCache.store(
                    url: coverURL,
                    itemID: newItem.id,
                    canonicalURL: newItem.canonicalURL,
                    title: newItem.title
                )
            }
            if !urlKey.isEmpty { existingIDByURLKey[urlKey] = newItem.id }
            if let titleKey { existingIDsByTitleKey[titleKey, default: []].append(newItem.id) }
            nextInboxOrder -= 10.0
            items.insert(newItem, at: 0)
            persist(newItem, includeContent: isVerifiedFull && !blocks.isEmpty)
            insertedCount += 1
        }

        deduplicateLibraryItems(trigger: "feed_ingest")
        transientTimeoutSubscriptionIDs.remove(subscriptionID)

        if let idx = subscriptions.firstIndex(where: { $0.id == subscriptionID }) {
            if allowTitleUpdate, let realTitle = parsed.feedTitle, !realTitle.isEmpty {
                subscriptions[idx].title = realTitle
            }
            subscriptions[idx].status = .active
            subscriptions[idx].consecutiveFailures = 0
            subscriptions[idx].lastErrorCode = nil
            let subTarget = FeedSubscriptionMatchTarget(subscription: subscriptions[idx])
            let liveIndex = LiveFeedMembershipIndex(
                previewEntries: parsed.entries,
                fallbackDomain: subscriptions[idx].siteDomain
            )
            subscriptions[idx].unreadInboxCount = items.filter { item in
                item.state == .inbox
                    && FeedSubscriptionArticleMatcher.matches(
                        article: FeedMatchArticleCandidate(item: item),
                        target: subTarget,
                        liveEntries: liveIndex
                    )
            }.count
        }
        return insertedCount
    }

    public func unsubscribeFeed(_ id: String, clearUnreadInbox: Bool = false) {
        guard let sub = subscriptions.first(where: { $0.id == id }) else { return }
        subscriptions.removeAll { $0.id == id }
        if clearUnreadInbox {
            // Queue and Archive items (and any items with notes) are ALWAYS preserved per spec Q3.
            let removedItems = items.filter { item in
                item.state == .inbox &&
                    item.sourceDomain == sub.siteDomain &&
                    item.note.isEmpty &&
                    item.progressRatio == 0
            }
            let removedIDs = removedItems.map(\.id)
            let removedArticleIDs = removedItems.map(\.articleID)
            let removedIDSet = Set(removedIDs)
            items.removeAll { removedIDSet.contains($0.id) }
            for removedID in removedIDs {
                try? libraryStore?.deleteItem(id: removedID)
            }
            if !removedIDs.isEmpty {
                scheduleSpotlightDelete(canonicalIDs: removedIDs + removedArticleIDs)
            }
        }
    }

    // MARK: - Helpers

    private func loadOrSeedFromDatabase(seedItems: [LibraryItemViewModel]) {
        guard let store = libraryStore else {
            self.items = seedItems
            return
        }
        let persisted = (try? store.fetchItems(sort: .manual)) ?? []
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
            // Purge all local pre-baked seed articles; keep ONLY real user-saved / server-synced items.
            let userSaved = persisted.filter { record in
                !legacyStubArticleIDs.contains(record.articleID)
            }
            for record in persisted where legacyStubArticleIDs.contains(record.articleID) {
                try? store.deleteItem(id: record.id)
            }
            let hydratedUserSaved = userSaved.map { record in
                let blocks = hydrateBlocksFromLocalStore(store: store, articleID: record.articleID)
                let segments = (try? store.fetchTranscriptSegments(articleID: record.articleID)) ?? []
                return LibraryItemViewModel(from: record, blocks: blocks, transcriptSegments: segments)
            }
            self.items = hydratedUserSaved + seedItems
            if !seedItems.isEmpty {
                persistAllToLocalDatabase(includeContent: true)
            }
            UserDefaults.standard.set(Self.currentSeedVersion, forKey: Self.seedVersionKey)
        } else {
            let hydratedPersisted = persisted.map { record in
                let blocks = hydrateBlocksFromLocalStore(store: store, articleID: record.articleID)
                let segments = (try? store.fetchTranscriptSegments(articleID: record.articleID)) ?? []
                return LibraryItemViewModel(from: record, blocks: blocks, transcriptSegments: segments)
            }
            if hydratedPersisted.isEmpty && !seedItems.isEmpty {
                self.items = seedItems
                persistAllToLocalDatabase(includeContent: true)
            } else {
                self.items = hydratedPersisted
            }
        }
        hydrateProvisionalLocalItemsFromDatabase()
    }

    public func reloadFromDatabase() {
        guard let store = libraryStore,
              let persisted = try? store.fetchItems(sort: .manual) else { return }
        let previousItems = self.items
        var reloaded: [LibraryItemViewModel] = persisted.map { record in
            let blocks = hydrateBlocksFromLocalStore(store: store, articleID: record.articleID)
            let segments = (try? store.fetchTranscriptSegments(articleID: record.articleID)) ?? []
            return LibraryItemViewModel(from: record, blocks: blocks, transcriptSegments: segments)
        }
        let reloadedIDs = Set(reloaded.map(\.id))
        var reconciledAnyBody = false
        for oldItem in previousItems where !reloadedIDs.contains(oldItem.id) {
            let oldURLKeys = Self.normalizedURLKeys(for: oldItem)
            let oldIsProtected = Self.isProtectedPrivateOrAuthorizedItem(oldItem)
            guard let matchIdx = reloaded.firstIndex(where: { candidate in
                guard Self.canMatchProtectedBoundary(
                    existing: candidate,
                    incomingProtected: oldIsProtected,
                    incomingSavedVia: oldItem.savedVia
                ) else {
                    return false
                }
                if !oldItem.articleID.isEmpty && candidate.articleID == oldItem.articleID {
                    return oldItem.accessState == candidate.accessState
                }
                guard !oldIsProtected, !Self.isProtectedPrivateOrAuthorizedItem(candidate) else {
                    return false
                }
                return !oldURLKeys.isDisjoint(with: Self.normalizedURLKeys(for: candidate))
            }) else {
                continue
            }
            var target = reloaded[matchIdx]
            let shouldPreserveOpenBody = Self.hasSubstantialExtractedBody(oldItem)
                && oldItem.accessState == target.accessState
                && Self.canMatchProtectedBoundary(
                    existing: target,
                    incomingProtected: oldIsProtected,
                    incomingSavedVia: oldItem.savedVia
                )
                && (
                    target.blocks.isEmpty
                        || isArticleCurrentlyOpen(id: oldItem.id, articleID: oldItem.articleID, canonicalURL: oldItem.canonicalURL)
                )
            if shouldPreserveOpenBody {
                target.blocks = oldItem.blocks
                if target.accessState == .publicFull || target.accessState == .authorizedFull {
                    target.bodyCompleteness = oldItem.bodyCompleteness == .unknown ? .full : oldItem.bodyCompleteness
                } else {
                    target.bodyCompleteness = oldItem.bodyCompleteness == .unknown ? .partial : oldItem.bodyCompleteness
                }
                reconciledAnyBody = true
            }
            reconcileItemIdentity(from: oldItem, to: &target)
            reloaded[matchIdx] = target
            if shouldPreserveOpenBody {
                persist(target, includeContent: true)
            }
        }
        _ = reconciledAnyBody
        self.items = reloaded
        hydrateProvisionalLocalItemsFromDatabase()
        normalizePersistedAuthors()
        deduplicateLibraryItems(trigger: "database_reload")
    }

    private func hydrateBlocksFromLocalStore(store: LibraryStore, articleID: String) -> [ContentBlock] {
        let storedBlocks = (try? store.fetchContentBlocks(articleID: articleID)) ?? []
        if LiveServicesManager.isFeatureEnabled(.markdownFirstReader),
           let doc = try? store.fetchArticleDocument(articleID: articleID),
           doc.contentFormat == MarkdownBlockProjector.canonicalContentFormat,
           let mdBody = doc.markdownBody,
           !mdBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let projected = ArticleDocumentProjectionCache.shared.projectAndCache(
                articleID: articleID,
                contentVersion: doc.contentVersion,
                markdown: mdBody,
                contentSha256: doc.contentSha256,
                sidecar: doc.decodedSidecar()
            )
            if !projected.blocks.isEmpty {
                return projected.blocks
            }
        }
        return storedBlocks
    }

    internal func persistArticleDocumentIfMarkdown(_ content: ArticleContentPayload) {
        guard let store = libraryStore,
              content.contentFormat == MarkdownBlockProjector.canonicalContentFormat,
              let mdBody = content.markdownBody,
              !mdBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        try? store.saveArticleDocument(
            articleID: content.articleID,
            contentVersion: content.contentVersion,
            contentFormat: MarkdownBlockProjector.canonicalContentFormat,
            markdownBody: mdBody,
            contentSha256: content.contentSha256,
            sidecar: content.sidecar
        )
    }

    /// Commit the actual preserved body and its matching projection together.
    /// A discarded or unverified markdown document must never shadow the retained
    /// blocks on a cold restart.
    internal func persistRetainedBodyEdition(
        from sourceArticleID: String, to synced: LibraryItemViewModel
    ) throws {
        guard synced.savedVia != .fileImport, let store = libraryStore,
              !sourceArticleID.isEmpty, !synced.articleID.isEmpty else { return }
        let existingDoc = try store.fetchArticleDocument(articleID: sourceArticleID)
        var document: LocalArticleDocumentRecord?
        if var existingDoc,
           existingDoc.contentVersion == synced.contentVersion,
           existingDoc.contentFormat == MarkdownBlockProjector.canonicalContentFormat,
           let mdBody = existingDoc.markdownBody,
           !mdBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           MarkdownBlockProjector.project(markdown: mdBody, sidecar: existingDoc.decodedSidecar()).blocks == synced.blocks {
            existingDoc.articleID = synced.articleID
            document = existingDoc
        }
        try store.database.saveLibraryEdition(synced.toLocalRecord, blocks: synced.blocks, document: document)
    }

    internal func persistExtractedMarkdownDocument(
        articleID: String,
        extracted: ExtractedWebArticle
    ) {
        guard let mdBody = extracted.markdownBody,
              !mdBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let store = libraryStore else {
            return
        }
        try? store.saveArticleDocument(
            articleID: articleID,
            contentVersion: 1,
            contentFormat: MarkdownBlockProjector.canonicalContentFormat,
            markdownBody: mdBody,
            contentSha256: extracted.contentSha256,
            sidecar: extracted.sidecar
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

    private func recordUndo(actionLabel: String) {
        undoAutoDismissTask?.cancel()
        undoSnapshot = LibraryUndoSnapshot(actionLabel: actionLabel, previousItems: items)
        undoPreviousAnnotations = annotations
        undoPreviousProvisionalLocalItemIDs = provisionalLocalItemIDs
        undoAutoDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.dismissUndo()
        }
    }

    internal func persistImportedItem(_ item: LibraryItemViewModel, includeContent: Bool = true) {
        persist(item, includeContent: includeContent)
    }

    func deletePersistedItem(id: String) {
        try? libraryStore?.deleteItem(id: id)
    }

    func persist(_ item: LibraryItemViewModel, includeContent: Bool = false) {
        // Private documents are reloaded from the authenticated server, not the shared device cache.
        guard item.savedVia != .fileImport, let store = libraryStore else { return }
        var record = item.toLocalRecord
        if item.sourceType == .podcast || item.sourceType == .youtube {
            record.durationSeconds = item.estimatedMinutes > 0 ? item.estimatedMinutes * 60 : nil
            record.wordCount = 0
        } else if item.bodyCompleteness == .full, !item.blocks.isEmpty {
            let words = item.blocks.reduce(0) { count, block in
                guard block.blockType != "image", block.blockType != "video" else { return count }
                return count + block.plainText.split(whereSeparator: \.isWhitespace).count
            }
            if words > 0 { record.wordCount = words }
        }
        try? store.upsert(record)
        if includeContent {
            if !item.blocks.isEmpty {
                try? store.saveContentBlocks(articleID: item.articleID, blocks: item.blocks)
            }
            if !item.transcriptSegments.isEmpty {
                try? store.saveTranscriptSegments(articleID: item.articleID, segments: item.transcriptSegments)
            }
        }
        if !isHydratingPersistedState {
            scheduleSpotlightUpsert(for: item)
        }
    }

    private func persistSubscriptions() {
        if let libraryStore {
            do {
                try libraryStore.replaceAllFeedSubscriptions(subscriptions.map { $0.toRecord() })
                // Clear any legacy UserDefaults copy once GRDB owns subscriptions so unfollowing
                // the last feed can never resurrect stale rows on relaunch (D3).
                UserDefaults.standard.removeObject(forKey: Self.subscriptionsDefaultsKey)
            } catch {
                // Keep fallback untouched if GRDB write fails.
            }
            return
        }
        let dtos = subscriptions.map(PersistedSubscriptionDTO.init(from:))
        if let data = try? JSONEncoder().encode(dtos) {
            UserDefaults.standard.set(data, forKey: Self.subscriptionsDefaultsKey)
        }
    }

    private static func loadPersistedSubscriptions(from libraryStore: LibraryStore? = nil) -> [FeedSubscriptionItem] {
        if let libraryStore,
           let grdbRecords = try? libraryStore.fetchFeedSubscriptions(),
           !grdbRecords.isEmpty {
            UserDefaults.standard.removeObject(forKey: subscriptionsDefaultsKey)
            return grdbRecords.map(FeedSubscriptionItem.init(record:))
        }
        guard let data = UserDefaults.standard.data(forKey: subscriptionsDefaultsKey),
              let dtos = try? JSONDecoder().decode([PersistedSubscriptionDTO].self, from: data) else {
            return []
        }
        let migrated = dtos.map { $0.toModel() }
        if let libraryStore {
            if migrated.isEmpty {
                UserDefaults.standard.removeObject(forKey: subscriptionsDefaultsKey)
            } else if (try? libraryStore.replaceAllFeedSubscriptions(migrated.map { $0.toRecord() })) != nil {
                // Remove legacy UserDefaults key immediately after lossless GRDB migration so
                // subsequent unfollow-all + relaunch stays empty instead of resurrecting deleted feeds.
                UserDefaults.standard.removeObject(forKey: subscriptionsDefaultsKey)
            }
        }
        return migrated
    }

    private func persistAnnotations() {
        let dtos = annotations.map(PersistedAnnotationDTO.init(from:))
        if let data = try? JSONEncoder().encode(dtos) {
            UserDefaults.standard.set(data, forKey: Self.annotationsDefaultsKey)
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

    private func persistDismissedDiscoverTargets() {
        let bounded = Array(dismissedDiscoverTargets.suffix(500))
        let dtos = bounded.map(PersistedNotInterestedTargetDTO.init(from:))
        if let data = try? JSONEncoder().encode(dtos) {
            UserDefaults.standard.set(data, forKey: Self.dismissedDiscoverTargetsDefaultsKey)
        }
    }

    private static func loadPersistedDismissedDiscoverTargets() -> [NotInterestedTarget] {
        guard let data = UserDefaults.standard.data(forKey: dismissedDiscoverTargetsDefaultsKey),
              let dtos = try? JSONDecoder().decode([PersistedNotInterestedTargetDTO].self, from: data) else {
            return []
        }
        return dtos.compactMap { $0.toModel() }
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
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }
        let candidate: String
        if trimmed.contains("://") {
            candidate = trimmed
        } else {
            candidate = "https://\(trimmed)"
        }
        guard let parsed = URL(string: candidate),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = parsed.host?.lowercased(),
              !host.isEmpty,
              host.contains("."),
              !host.hasPrefix("."),
              !host.hasSuffix(".") else {
            return nil
        }
        return parsed
    }

    private func canonicalizeURLString(_ url: URL) -> String {
        CanonicalURLNormalizer.canonicalizedFetchURLString(url)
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

private struct PersistedSubscriptionDTO: Codable {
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
    let feedSourceID: String?
    let siteURL: String?
    let routeKindRaw: String?
    let pollCadenceTierRaw: String?
    let pollIntervalMinutes: Int?
    let lastPolledAt: Date?
    let nextPollAt: Date?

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
        self.feedSourceID = item.feedSourceID
        self.siteURL = item.siteURL
        self.routeKindRaw = item.routeKind?.rawValue
        self.pollCadenceTierRaw = item.pollCadenceTier?.rawValue
        self.pollIntervalMinutes = item.pollIntervalMinutes
        self.lastPolledAt = item.lastPolledAt
        self.nextPollAt = item.nextPollAt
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
            authorAvatarURL: authorAvatarURL,
            feedSourceID: feedSourceID,
            siteURL: siteURL,
            routeKind: routeKindRaw.flatMap(FeedRouteKind.init(rawValue:)),
            pollCadenceTier: pollCadenceTierRaw.flatMap(FeedPollCadenceTier.init(rawValue:)),
            pollIntervalMinutes: pollIntervalMinutes,
            lastPolledAt: lastPolledAt,
            nextPollAt: nextPollAt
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

private struct PersistedNotInterestedTargetDTO: Codable {
    let kind: String
    let value: String

    init(from target: NotInterestedTarget) {
        switch target {
        case .article(let id):
            self.kind = "article"
            self.value = id
        case .author(let name):
            self.kind = "author"
            self.value = name
        case .source(let domain):
            self.kind = "source"
            self.value = domain
        case .topic(let topic):
            self.kind = "topic"
            self.value = topic
        }
    }

    func toModel() -> NotInterestedTarget? {
        switch kind {
        case "article": return .article(value)
        case "author": return .author(value)
        case "source": return .source(value)
        case "topic": return .topic(value)
        default: return nil
        }
    }
}
