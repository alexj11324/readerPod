import Foundation
import Observation
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Observable MainActor controller bridging `ReaderDocumentFindEngine` (`ReaderPodCore`)
/// with Apple's native UIKit `UIFindInteraction` + custom `ReaderFindSession`.
///
/// Design invariants (ADR-0047):
/// - Document snapshots are built strictly outside SwiftUI `body` and cached by `documentSignature`.
/// - Counts and steps across **every exact occurrence** (e.g., 3 + 2 = 5 hits) across original,
///   full-translation, and bilingual tracks rather than counting matching blocks.
/// - Zero custom find bar UI duplication on iOS 18+; drives the system find navigator and supports
///   iPad hardware keyboard shortcuts (`Cmd+F`, `Cmd+G`, `Shift+Cmd+G`, `Esc`).
@Observable
@MainActor
public final class ReaderDocumentFindController {
    public private(set) var isNavigatorVisible: Bool = false
    public private(set) var currentQuery: String = ""
    public private(set) var currentOptions: ReaderFindSearchOptions = ReaderFindSearchOptions()
    public private(set) var result: ReaderDocumentFindResult = .empty
    public private(set) var highlightedMatchIndex: Int? = nil

    /// Monotonic counters observed by `ReaderNativeFindHost` to trigger UIKit navigator
    /// presentation/dismissal without imperative view-tree coupling.
    public private(set) var presentRequestToken: Int = 0
    public private(set) var dismissRequestToken: Int = 0

    @ObservationIgnored
    private var snapshot: ReaderDocumentFindSnapshot = ReaderDocumentFindSnapshot(
        documentSignature: "",
        segments: []
    )

    @ObservationIgnored
    public var preferredStartLocatorProvider: (() -> String?)?

    @ObservationIgnored
    public var onNavigateToMatch: ((ReaderFindMatch) -> Void)?

    public init() {}

    public var matchCount: Int { result.totalCount }

    public var activeMatch: ReaderFindMatch? {
        guard let idx = highlightedMatchIndex, result.matches.indices.contains(idx) else {
            return nil
        }
        return result.matches[idx]
    }

    public var currentDocumentSignature: String { snapshot.documentSignature }

    /// Replaces the indexed document snapshot when the article, `contentVersion`, display mode,
    /// or translation revision changes. Re-runs active search automatically when visible.
    public func updateSnapshot(_ newSnapshot: ReaderDocumentFindSnapshot) {
        guard newSnapshot.documentSignature != snapshot.documentSignature else { return }
        let previousMatch = activeMatch
        snapshot = newSnapshot
        if isNavigatorVisible, !currentQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let nextResult = ReaderDocumentFindEngine.search(
                query: currentQuery,
                in: snapshot,
                options: currentOptions
            )
            result = nextResult
            if let prev = previousMatch,
               let preservedIdx = nextResult.matches.firstIndex(where: {
                   $0.locatorID == prev.locatorID
                       && $0.track == prev.track
                       && $0.occurrenceIndexInSegment == prev.occurrenceIndexInSegment
               }) {
                highlightedMatchIndex = preservedIdx
            } else {
                highlightedMatchIndex = nextResult.initialMatchIndex(
                    preferredLocatorID: preferredStartLocatorProvider?(),
                    segmentOrder: snapshot.locatorOrder
                )
            }
        }
    }

    /// Builds and applies a cached `ReaderDocumentFindSnapshot` for an article's displayed blocks.
    public func updateArticleSnapshot(
        signature: String,
        blocks: [ContentBlock],
        languageMode: ReaderLanguageMode,
        targetLanguage: SupportedLanguage
    ) {
        guard signature != snapshot.documentSignature else { return }
        let displayMode: ReadingDisplayMode
        switch languageMode {
        case .original: displayMode = .original
        case .fullTranslation: displayMode = .fullTranslation
        case .bilingual: displayMode = .bilingual
        }
        let nextSnapshot = ReaderDocumentFindEngine.makeSnapshot(
            documentSignature: signature,
            blocks: blocks,
            displayMode: displayMode,
            translatedTextForBlock: { block in
                LiveTranslationCache.shared.translatedText(for: block, targetLanguage: targetLanguage)
                    ?? ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage)
            }
        )
        updateSnapshot(nextSnapshot)
    }

    public func requestPresentFindNavigator() {
        presentRequestToken &+= 1
    }

    public func requestDismissFindNavigator() {
        dismissRequestToken &+= 1
    }

    public func performSearch(
        query: String,
        options: ReaderFindSearchOptions = ReaderFindSearchOptions()
    ) {
        currentQuery = query
        currentOptions = options
        let nextResult = ReaderDocumentFindEngine.search(
            query: query,
            in: snapshot,
            options: options
        )
        result = nextResult
        let initialIdx = nextResult.initialMatchIndex(
            preferredLocatorID: preferredStartLocatorProvider?(),
            segmentOrder: snapshot.locatorOrder
        )
        highlightedMatchIndex = initialIdx
        if let initialIdx, nextResult.matches.indices.contains(initialIdx) {
            onNavigateToMatch?(nextResult.matches[initialIdx])
        }
    }

    public func stepMatch(forward: Bool) {
        guard let nextIdx = result.steppedIndex(from: highlightedMatchIndex, forward: forward) else {
            highlightedMatchIndex = nil
            return
        }
        highlightedMatchIndex = nextIdx
        onNavigateToMatch?(result.matches[nextIdx])
    }

    public func clearResults() {
        currentQuery = ""
        result = .empty
        highlightedMatchIndex = nil
    }

    public func setNavigatorVisible(_ visible: Bool) {
        isNavigatorVisible = visible
        if !visible {
            clearResults()
        }
    }

    /// O(1) lookup of all UTF-16 match ranges belonging to `(locatorID, track)`.
    public func matchRanges(for locatorID: String, track: HighlightTrack) -> [NSRange] {
        guard isNavigatorVisible, !result.isEmpty else { return [] }
        return result.matches(for: locatorID, track: track).map(\.utf16Range.nsRange)
    }

    /// O(1) lookup of the currently focused occurrence range for `(locatorID, track)`, if any.
    public func activeMatchRange(for locatorID: String, track: HighlightTrack) -> NSRange? {
        guard isNavigatorVisible,
              let match = activeMatch,
              match.locatorID == locatorID,
              match.track == track else {
            return nil
        }
        return match.utf16Range.nsRange
    }
}

#if canImport(UIKit)
extension ReaderFindSearchOptions {
    /// Converts UIKit's `UITextSearchOptions` into `ReaderPodCore`'s platform-independent search options.
    @MainActor
    public init(uiTextSearchOptions options: UITextSearchOptions?) {
        guard let options else {
            self.init()
            return
        }
        let compare = options.stringCompareOptions
        let caseSensitive = !compare.contains(.caseInsensitive)
        let diacriticInsensitive = compare.contains(.diacriticInsensitive)
        let wordMode: WordMatchMode
        switch options.wordMatchMethod {
        case .contains:
            wordMode = .contains
        case .startsWith:
            wordMode = .startsWith
        case .fullWord:
            wordMode = .fullWord
        @unknown default:
            wordMode = .contains
        }
        self.init(
            caseSensitive: caseSensitive,
            diacriticInsensitive: diacriticInsensitive,
            wordMatchMode: wordMode
        )
    }
}

/// Custom `UIFindSession` subclass bridging ReaderPod's lazy SwiftUI + TextKit 2 article reader
/// directly into Apple's native iOS/iPadOS system find panel (`UIFindInteraction`).
@MainActor
public final class ReaderFindSession: UIFindSession {
    public let controller: ReaderDocumentFindController
    public weak var findInteraction: UIFindInteraction?

    public init(controller: ReaderDocumentFindController, findInteraction: UIFindInteraction? = nil) {
        self.controller = controller
        self.findInteraction = findInteraction
        super.init()
        self.searchResultDisplayStyle = .currentAndTotal
    }

    public override var supportsReplacement: Bool { false }

    public override var allowsReplacementForCurrentlyHighlightedResult: Bool { false }

    public override var resultCount: Int {
        controller.matchCount
    }

    public override var highlightedResultIndex: Int {
        controller.highlightedMatchIndex ?? NSNotFound
    }

    public override func performSearch(query: String, options: UITextSearchOptions?) {
        let converted = ReaderFindSearchOptions(uiTextSearchOptions: options)
        controller.performSearch(query: query, options: converted)
        findInteraction?.updateResultCount()
    }

    public override func highlightNextResult(in direction: UITextStorageDirection) {
        let forward: Bool
        switch direction {
        case .forward:
            forward = true
        case .backward:
            forward = false
        @unknown default:
            forward = true
        }
        controller.stepMatch(forward: forward)
        findInteraction?.updateResultCount()
    }

    public override func invalidateFoundResults() {
        controller.clearResults()
        findInteraction?.updateResultCount()
    }
}

/// Zero-footprint UIKit host view that owns `UIFindInteraction` and responds to iPadOS/iOS
/// hardware keyboard Find shortcuts (`Cmd+F`, `Cmd+G`, `Shift+Cmd+G`, `Esc`).
@MainActor
public final class ReaderFindHostView: UIView {
    public var findInteraction: UIFindInteraction?

    public override var canBecomeFirstResponder: Bool { true }

    /// Pass all pointer/touch events through while keeping `isUserInteractionEnabled == true`
    /// so `becomeFirstResponder()` and `UIFindInteraction` succeed on UIKit.
    public override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        nil
    }

    public override var keyCommands: [UIKeyCommand]? {
        var commands: [UIKeyCommand] = [
            UIKeyCommand(
                title: "Find in Article",
                action: #selector(handlePresentFindCommand),
                input: "f",
                modifierFlags: .command
            ),
            UIKeyCommand(
                title: "Find Next",
                action: #selector(handleFindNextCommand),
                input: "g",
                modifierFlags: .command
            ),
            UIKeyCommand(
                title: "Find Previous",
                action: #selector(handleFindPreviousCommand),
                input: "g",
                modifierFlags: [.command, .shift]
            )
        ]
        if findInteraction?.isFindNavigatorVisible == true {
            commands.append(
                UIKeyCommand(
                    title: "Dismiss Find",
                    action: #selector(handleDismissFindCommand),
                    input: UIKeyCommand.inputEscape,
                    modifierFlags: []
                )
            )
        }
        return commands
    }

    @objc private func handlePresentFindCommand() {
        findInteraction?.presentFindNavigator(showingReplace: false)
    }

    @objc private func handleFindNextCommand() {
        guard let interaction = findInteraction else { return }
        if interaction.isFindNavigatorVisible {
            interaction.findNext()
        } else {
            interaction.presentFindNavigator(showingReplace: false)
        }
    }

    @objc private func handleFindPreviousCommand() {
        guard let interaction = findInteraction else { return }
        if interaction.isFindNavigatorVisible {
            interaction.findPrevious()
        } else {
            interaction.presentFindNavigator(showingReplace: false)
        }
    }

    @objc private func handleDismissFindCommand() {
        findInteraction?.dismissFindNavigator()
    }
}

/// SwiftUI bridge mounting `ReaderFindHostView` + `UIFindInteraction` inside `ArticleReaderView`.
struct ReaderNativeFindHost: UIViewRepresentable {
    let controller: ReaderDocumentFindController
    let presentRequestToken: Int
    let dismissRequestToken: Int
    let documentSignature: String

    @MainActor
    final class Coordinator: NSObject, UIFindInteractionDelegate {
        var controller: ReaderDocumentFindController
        weak var hostView: ReaderFindHostView?
        var findInteraction: UIFindInteraction?
        var lastPresentToken: Int = 0
        var lastDismissToken: Int = 0
        var lastDocumentSignature: String = ""

        init(controller: ReaderDocumentFindController) {
            self.controller = controller
        }

        func findInteraction(_ interaction: UIFindInteraction, sessionFor view: UIView) -> UIFindSession? {
            ReaderFindSession(controller: controller, findInteraction: interaction)
        }

        func findInteraction(_ interaction: UIFindInteraction, didBegin session: UIFindSession) {
            controller.setNavigatorVisible(true)
        }

        func findInteraction(_ interaction: UIFindInteraction, didEnd session: UIFindSession) {
            controller.setNavigatorVisible(false)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeUIView(context: Context) -> ReaderFindHostView {
        let hostView = ReaderFindHostView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        hostView.backgroundColor = .clear
        hostView.isUserInteractionEnabled = true
        hostView.isAccessibilityElement = false
        let interaction = UIFindInteraction(sessionDelegate: context.coordinator)
        hostView.addInteraction(interaction)
        hostView.findInteraction = interaction
        context.coordinator.hostView = hostView
        context.coordinator.findInteraction = interaction
        context.coordinator.lastPresentToken = presentRequestToken
        context.coordinator.lastDismissToken = dismissRequestToken
        context.coordinator.lastDocumentSignature = documentSignature
        return hostView
    }

    func updateUIView(_ uiView: ReaderFindHostView, context: Context) {
        context.coordinator.controller = controller
        guard let interaction = context.coordinator.findInteraction else { return }

        if context.coordinator.lastDocumentSignature != documentSignature {
            context.coordinator.lastDocumentSignature = documentSignature
            if interaction.isFindNavigatorVisible {
                interaction.updateResultCount()
            }
        }

        if context.coordinator.lastPresentToken != presentRequestToken {
            context.coordinator.lastPresentToken = presentRequestToken
            Task { @MainActor [weak uiView, weak interaction] in
                guard let uiView, let interaction, uiView.window != nil else { return }
                _ = uiView.becomeFirstResponder()
                interaction.presentFindNavigator(showingReplace: false)
            }
        }

        if context.coordinator.lastDismissToken != dismissRequestToken {
            context.coordinator.lastDismissToken = dismissRequestToken
            Task { @MainActor [weak uiView, weak interaction] in
                guard uiView != nil, let interaction, interaction.isFindNavigatorVisible else { return }
                interaction.dismissFindNavigator()
            }
        }
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: ReaderFindHostView,
        context: Context
    ) -> CGSize? {
        CGSize(width: 1, height: 1)
    }
}
#endif

public extension Notification.Name {
    static let readerPodPresentNativeFind = Notification.Name("readerpod.reader.presentNativeFind")
}

extension View {
    @ViewBuilder
    func readerNativeFindHost(controller: ReaderDocumentFindController) -> some View {
        #if canImport(UIKit)
        self.background {
            ReaderNativeFindHost(
                controller: controller,
                presentRequestToken: controller.presentRequestToken,
                dismissRequestToken: controller.dismissRequestToken,
                documentSignature: controller.currentDocumentSignature
            )
            .frame(width: 1, height: 1)
        }
        .onReceive(NotificationCenter.default.publisher(for: .readerPodPresentNativeFind)) { _ in
            controller.requestPresentFindNavigator()
        }
        #else
        self
        #endif
    }
}

#if DEBUG
@MainActor
enum ReaderNativeAcceptanceSeed {
    static let itemID = "owid-store-item-0"
    static let articleID = "owid-store-article-0"

    static func makeSeedItem() -> LibraryItemViewModel { makeQueueItems()[0] }

    static func makeQueueItems() -> [LibraryItemViewModel] {
        let articleA: [String] = [
            "Originally published by Max Roser at Our World in Data. Republished here under a Creative Commons license.",
            "For the world to transition to low-carbon electricity, energy from these sources needs to be cheaper than electricity from fossil fuels.",
            "Fossil fuels dominate the global power supply because, until very recently, electricity from fossil fuels was far cheaper than electricity from renewables. This has dramatically changed within the last decade. In most places in the world, power from new renewables is now cheaper than power from new fossil fuels.",
            "The fundamental driver of this change is that renewable energy technologies follow learning curves, which means that with each doubling of the cumulative installed capacity their price declines by the same fraction. The price of electricity from fossil fuel sources however does not follow learning curves so that we should expect that the price difference between expensive fossil fuels and cheap renewables will become even larger in the future.",
            "This is an argument for large investments in scaling up renewable technologies now. Increasing installed capacity has the important positive consequence that it drives down the price and thereby makes renewable energy sources more attractive earlier. In the coming years, most of the additional demand for new electricity will come from low- and middle-income countries; we have the opportunity now to ensure that much of the new power supply will be provided by low-carbon sources.",
            "Falling energy prices also mean that people’s real incomes rise. Investments to scale up energy production with cheap electric power from renewable sources are therefore not only an opportunity to reduce emissions but also to achieve more economic growth — particularly for the poorest places in the world.",
            "The world’s energy supply today is neither safe nor sustainable. What can we do to change this and make progress against this twin problem of the status quo?",
            "To see the way forward, we have to understand the present. Today, fossil fuels — coal, oil, and gas — account for 79% of the world’s energy production and as the chart below show, they have very large negative side effects. The bars to the left show the number of deaths, and the bars on the right compare the greenhouse gas emissions. My colleague Hannah Ritchie explains the data in this chart in detail in her article ‘What are the safest sources of energy?’.",
            "This makes two things very clear. As the burning of fossil fuels accounts for 87% of the world’s CO2 emissions, a world run on fossil fuels is not sustainable; they endanger the lives and livelihoods of future generations and the biosphere around us. And the very same energy sources lead to the deaths of many people right now — the air pollution from burning fossil fuels kills 3.6 million people in countries around the world every year; this is 6-times the annual death toll of all murders, war deaths, and terrorist attacks combined.1",
            "It is important to keep in mind that electric energy is only one of several forms of energy that humanity relies on; the transition to low-carbon energy is, therefore, a bigger task than the transition to low-carbon electricity.2",
            "What the chart makes clear is that the alternatives to fossil fuels — renewable energy sources and nuclear power — are orders of magnitude safer and cleaner than fossil fuels.",
            "Why then is the world relying on fossil fuels?",
            "Fossil fuels dominate the world’s energy supply because in the past they were cheaper than all other sources of energy. If we want the world to be powered by safer and cleaner alternatives, we have to make sure that those alternatives are cheaper than fossil fuels.",
            "The world’s electricity supply is dominated by fossil fuels. Coal is by far the biggest source, supplying 37% of electricity; gas is second and supplies 24%. Burning these fossil fuels for electricity and heat is the largest single source of global greenhouse gases, causing 30% of global emissions.3",
            "The chart here shows how the electricity prices from fossil fuels have changed over the past 15 years. The data is published by Lazard.4",
            "To make comparisons on a consistent basis, energy prices are expressed in ‘levelized costs of energy’ (LCOE). You can think of LCOE from the perspective of someone who is considering building a power plant. If you are in that situation, then the LCOE is the answer to the following question: What would be the minimum price that my customers would need to pay so that the power plant would break even over its lifetime?",
            "LCOE captures the cost of building the power plant itself as well as the ongoing costs for fuel and operating the power plant over its lifetime. It, however, does not take into account costs and benefits at an energy system level: such as price reductions due to low-carbon generation and higher systemic costs when storage or backup power is needed due to the variable output of renewable sources — we will return to the aspect of storage costs later.5",
            "This makes clear that it is a very crucial metric. If you, as the power plant builder, pick an energy source that has an LCOE that is higher than the price of the alternatives, you will struggle to find someone who is willing to buy your expensive electricity.",
            "The chart shows that electricity from gas and coal has become less expensive within the last 15 years.",
            "If we want to transition to renewables, it is their price relative to fossil fuels that matters.6 This chart here is identical to the previous one, but now also includes the price of electricity from renewable sources.",
            "All of these prices — renewables as well as fossil fuels — are without subsidies.",
            "Look at the change in solar and wind energy in recent years. Just 15 years ago, it wasn’t even close: it was much cheaper to build a new power plant that burns fossil fuels than to build a new solar photovoltaic (PV) or wind plant. Solar was more than three times more expensive than coal.",
            "But in the last few years, this has changed entirely.",
            "Electricity from utility-scale solar photovoltaics cost $496 per MWh in 2009. Within 15 years the price declined by 88% and the relative price flipped: the electricity price that you need to charge to break even with the new average coal plant is now much higher than what you can offer your customers when you build a wind or solar plant.",
            "It’s hard to overstate what a rare achievement these rapid price changes represent. Imagine if some other good had fallen in price as rapidly as renewable electricity: Imagine you’d found a great place to live back in 2009, and at the time, you thought it’d be worth paying $2500 in rent for it. If housing had then seen the price decline that we’ve seen for solar, it would have meant that by 2024 you’d pay just $300 for the same place.7",
            "I emphasized that it is the relative price that matters for the decision of which type of power plants are built. Did the decline in the price of renewables matter for the decisions of actual power plant builders in recent years? Yes, it did. Wind and solar energy were scaled up rapidly in recent years; in 2019, renewables accounted for 72% of all new capacity additions worldwide.8",
            "How can this be? Why do we see the cost of renewable energy decline so very fast?",
            "The costs of fossil fuels and nuclear power depend largely on two factors: the price of the fuel that they burn and the power plant’s operating costs.9 Renewable energy plants are different: their operating costs are comparatively low and they don’t have to pay for any fuel; their fuel doesn’t have to be dug out of the ground, their fuel — the wind and sunlight — comes to them. What determines the cost of renewable power is the cost of the power plant, the cost of the technology itself.",
            "To understand why solar power got so cheap, we have to understand why solar technology got cheap. For this, let’s go back in time for a moment.",
            "The first price point for usable solar technology that I can find is from the year 1956. At that time, the cost of just one watt of solar photovoltaic capacity was $1,865 (adjusted for inflation and in 2019 prices).10 One watt isn’t much. Today, one single solar panel of the type homeowners put on their roofs produces around 320 watts of power.11 This means that at the price of 1956, one of today’s solar modules would cost $596,800.12",
            "At this price — more than half a million dollars for a single panel — solar was obviously hopelessly uncompetitive with fossil fuels.",
            "Then why didn’t the history of solar technology end right there?",
            "There are two reasons why, instead of dying, solar has developed to become the world’s cheapest source of electricity today.",
            "Even at the very high price, solar technology did find a use. It is a technology that literally came from outer space. The very first practical use of solar power was to supply electricity for a satellite, the Vanguard I satellite, in 1958. It was in this high-tech niche where someone was willing to pay for solar technology even at that extremely high price.",
            "The second important reason is that the price of solar modules declined when more of them were produced. More production gave us the chance to learn how to improve the production process: a classic case of learning-by-doing. The initial demand in the high-tech sector meant that some solar technology was produced and this initial production started a virtuous cycle of increasing demand and falling prices.",
            "The visualization shows this mechanism. To satisfy increasing demand more solar modules get deployed, which leads to falling prices; at those lower prices the technology becomes cost-effective in new applications, which in turn means that demand increases. In this positive feedback loop solar technology has powered itself forward ever since its early days in outer space.",
            "During the 1960s the main application of solar remained in satellites. But the virtuous cycle was set in motion and this meant that slowly, but steadily, the price of solar modules declined.",
            "With falling prices, the technology came down from space to our planet. The first terrestrial applications in the 1970s were in remote locations where the connection to the wider electrical grid is costly — lighthouses, remote railroad crossings, or the refrigeration of vaccines.13",
            "The data point for 1976 in the top left corner of the chart shows the state of solar technology at the time.",
            "Back then, the price of a solar module, adjusted for inflation, was US-$106 per watt. And as you see on the bottom axis, global installed solar PV capacity was only 0.3 megawatts. Relative to 1956, this was already a price decline of 94%, but relative to the world’s energy demand, solar was still very expensive and therefore very small: a capacity of 0.3 megawatts is enough to provide electricity for about 20 people per year.14",
            "The time-series in the chart shows how the price of solar modules changed from then until now. The so-called ‘learning effect’ in solar technology is incredibly strong: while the installed capacity increased exponentially, the price of solar modules declined exponentially. The fact that both metrics changed exponentially can be nicely seen in this chart because both axes are logarithmic. On a logarithmic axis, a measure that declines exponentially follows a straight line.",
            "This straight line that represents the relationship between experience — measured as the cumulative installed capacity of the technology — and the price of that technology is called the learning curve of that technology. The relative price decline associated with each doubling of experience is the learning rate of a technology.",
            "This is the virtuous cycle in action. More deployment means falling prices, which means more deployment. With solar technology, it was for a long time the case that its increased deployment was made possible through government subsidies and mandates — arguably the most positive effect of these policies is that they too drove down the price of these new technologies along the learning curve. Paying for renewables at a high price point earlier allows everyone to pay less for them later.",
            "That more production leads to falling prices is not surprising — such ‘economies of scale’ are found in many corners of manufacturing. If you are already making one pizza, it isn’t that much extra work to make a second one.",
            "What is truly mind blowing about solar technology is how very strong this effect is: For more than four decades each doubling of global cumulative capacity was associated with the same relative decline in prices.",
            "The advances that made this price reduction possible span the entire production process of solar modules:15 larger, more efficient factories are producing the modules; R&D efforts increase; technological advances increase the efficiency of the panels; engineering advances improve the production processes of the silicon ingots and wafers; the mining and processing of the raw materials increases in scale and becomes cheaper; operational experience accumulates; the modules are more durable and live longer; market competition ensures that profits are low; and capital costs for the production decline. It is a myriad of small improvements across a large collective process that drives this continuous price decline.",
            "The learning rate of solar PV modules is 20.2%.16 With each doubling of the installed cumulative capacity, the price of solar modules declines by 20.2%.17 The high learning rate meant that the core technology of solar electricity declined rapidly. The price of solar modules declined from $106 to $0.38 per watt. A decline of 99.6%.",
            "To get our expectations for the future right, we ought to pay a lot of attention to those technologies that follow learning curves. Initially, we might only find them on a high-tech satellite out in space, but the future belongs to them. Renewable energy sources are not the only case; the most well-known case is the computer and the corresponding historical development there is ‘Moore’s Law’. If you are interested in getting your expectations about the future right, you are interested in how Moore’s Law helps us to see the future of technological development, and you want to know about whether it is indeed the case that scaled-up production causes declining prices, you can read the following information box that takes a deeper look at it.",
            "Solar modules are not the only technology where we see exponential progress. The case of exponential technological change that everyone knows of is Moore’s law — the observation of Intel’s co-founder Gordon Moore, who noticed that the number of transistors on microprocessors doubled every two years. He first made this observation back in 1965, and until today, this extraordinarily fast rate of technological progress still applies.",
            "Integrated circuits are the fundamental technology of computers and Moore’s law is what has driven the exponential progress in computers in recent decades — computers became rapidly cheaper, more energy efficient, and faster.",
            "As you might have noticed, Moore’s law is not stated in the same way that I’ve been looking at solar module prices. Moore’s law describes technological change as a function of time; for solar, I am looking at price changes as a function of experience — measured as the total amount of solar modules that were ever installed. This relationship, that each doubling in experience leads to the same relative decline in prices, was discovered much earlier than Moore’s law, by aerospace engineer Theodore Paul Wright in 1936.18 After him, it is called Wright’s Law. Moore’s observation for the progress in computing technology can be seen as a special case of Wright’s Law.19",
            "Solar panels and computer chips are not the only technologies that follow his law. Have a look at our visualization of the price declines of 66 different technologies and the research referenced in the footnote20",
            "How do we know that increasing experience is causing lower prices? After all, it could be the other way around — production only increases after costs have fallen. In most settings, this is difficult to disentangle empirically, but researchers François Lafond, Diana Greenwald, and Doyne Farmer found an instance where this question can be answered. In their paper ‘Can Stimulating Demand Drive Costs Down?’, they study the price changes at a time when reverse causality can be ruled out, when demand was clearly not the consequence of lower prices: the demand for military technology in the Second World War.21 Their finding is that for technologies for which Wright’s Law applies, it is mostly the cumulative experience that determines the price. As demand for weapons grew, production experience increased sharply, and prices declined. When the war was over and demand shrank, the price decline reverted to a slower rate. This suggests that it is really the cumulative experience that is driving the price decline that we are interested in.",
            "If you want to know what the future looks like, one of the most useful questions to ask is which technologies follow Wright’s Law and which do not.",
            "Most technologies obviously do not follow Wright’s Law — the prices of bicycles, fridges, or coal power plants do not decline exponentially as we produce more of them. But those that do follow Wright’s Law — like computers, solar PV, and batteries — are the ones to look out for. They might initially only be found in very niche applications, but a few decades later, they are everywhere.",
            "If you are unaware that technology follows Wright’s Law, you can get your predictions very wrong. At the dawn of the computer age in 1943, IBM president Thomas Watson famously said, \"I think there is a world market for maybe five computers.\"22 At the price point of computers at the time, that was perhaps perfectly true, but what he didn’t foresee was how rapidly the price of computers would fall. From its initial niche when there was perhaps truly only demand for five computers, they expanded to more and more applications and the virtuous cycle meant that the price of computers declined further and further. The exponential progress of computers expanded their use from a tiny niche to the defining technology of our time.",
            "Solar modules are on the same trajectory as we’ve seen before. At the price of solar modules in the 1950s, it would have sounded quite reasonable to say, “I think there is a world market for maybe five solar modules.” But as a prediction for the future, this statement too would have been ridiculously wrong.",
            "To get our expectations about the future right, we are well advised to take the exponential change of Wright’s Law seriously. My colleagues Doyne Farmer, François Lafond, Penny Mealy, Rupert Way, Matt Ives, Linus Mattauch, Cameron Hepburn, and others have done important pioneering work in this field. A central paper of their work is Farmer and Lafond’s ‘How predictable is technological progress?’ from 2016.23 The focus of this research paper is the price of solar modules so that we avoid repeating Watson’s mistake for solar technology. They lay out in detail what I discussed here: how solar modules decline in price, how demand is driving this change, and how we can learn about the future by relying on these insights.",
            "Solar PV modules might very well follow a rapidly declining learning curve, but solar modules themselves are not what we want. We want the electricity that they produce. Does the price of solar electricity follow a learning curve?",
            "The visualization shows the relevant data.24 On the vertical axis you see again the LCOE price for electricity and on the horizontal axis you now find the cumulative installed capacity.25 As in the solar module chart, both variables are plotted on logarithmic scales so that the line on the charts represents the learning rate for these technologies. But note that this data does not cover the 15-year span of the previous charts, but only the decade from 2010 to 2019.",
            "In bright orange you see the development for the price of power from solar PV over the last decade. The learning curve relationship that we saw for the price of solar modules also holds for the price of electricity. The learning rate is actually even faster: At each doubling of installed solar capacity the price of solar electricity declined by 36% — compared to 20% for solar modules.",
            "Wind power — shown in blue — also follows a learning curve. The onshore wind industry achieved a learning rate of 23%. Every doubling of capacity was associated with a price decline of almost a quarter.",
            "Offshore wind had a learning rate of 10% and is still relatively expensive, only 25% cheaper than nuclear and a bit more expensive than coal. But for two reasons, experts expect the power from offshore wind to become very cheap in the coming years: larger wind turbine sizes and the fact that the consistent winds out on the sea allow higher load factors.26 The obvious similarity of onshore and offshore wind also means that learning effects in one industry can be transferred to the other.",
            "Electricity generation from renewables is getting rapidly cheaper. What about its competitors? Let’s look first at coal.",
            "Why is electricity from coal not getting cheaper?",
            "In the ten years from 2010 to 2019, the global price of electricity from new coal (LCOE) declined from $111 to $109. While solar got 89% cheaper and wind 70%, the price of electricity from coal declined by merely 2%.",
            "The stagnating price of coal power in the last decade is not unusual. The historical development of the price of coal power is nowhere close to what we’ve been seeing for renewable power. Neither the price of the coal nor the price of the coal plants followed a learning curve, the prices didn’t even decline over the long run.27",
            "Electricity from coal was historically cheap and still is, but it is not getting cheaper. There are two reasons we shouldn’t expect this to change much in the future:",
            "First, there is little room for substantially improving the efficiency of coal power plants. Typical plants have efficiencies of around 33%, while the most efficient ones today reach 47%.28 Even a dramatic, unprecedented improvement from an efficiency of one-third to two-thirds would only correspond to the progress that solar PV modules make every 7.5 years.29",
            "Second, the price of electricity from all fossil fuels is not only determined by the technology but to a significant extent by the cost of the fuel itself. The cost of coal that the power plant burns makes up about 40% of total costs.30This means that for all non-renewable power plants which have these fuel costs there is a hard lower bound to how much the cost of their electricity can possibly decrease. Even if the price of constructing the power plant declines, the price of the fuel means that there is a floor below which the price of electricity cannot fall.",
            "For these reasons, it should not be surprising that coal power does not follow a learning curve.",
            "Electricity from gas, the second largest fossil fuel source, did become cheaper over the last decade.31 As we saw above, electricity from combined cycle gas plants declined by 32% to a global average cost of $56 per MWh.32",
            "The costs of building a gas plant declined during some periods in the last 70 years, as Rubin et al (2015) show.33 But the main reason the price of gas electricity declined over the last decade is that the price of gas itself happened to decline over this particular period. After a peak in 2008, the price of gas declined steeply. The increased supply from fracking is one key reason. This decline in gas prices, however, is not part of a long-run development. The price of gas today is higher than it was two or three decades ago.",
            "For the same reasons as discussed for coal — limited learning and fuel costs as a floor — we should therefore not expect the price of electricity from gas to decline significantly over the coming decades, and we should certainly not expect a learning curve effect similar to what we are seeing for renewables.",
            "For nuclear power, you see the data since 2009 in the chart. Nuclear power has increased in price.",
            "This increase is part of a longer-term trend. In many places, building a power plant has become more expensive, as the studies reviewed in Rubin et al (2015) document.33 This is, of course, very unfortunate, since nuclear is both a low-carbon source of electricity and one of the safest sources of electricity, as we have seen in the very first chart.",
            "One reason for rising prices is increased regulation for nuclear power, which has the important benefit of increased safety. A second reason is that the world has not built many nuclear power plants in recent years so that supply chains are small, uncompetitive, and are not benefiting from economies of scale.34",
            "Both of these reasons explain why the global average LCOE price has gone up. But for nuclear, there are large differences in price trends between countries: Prices and construction times have increased significantly in the US and the UK, while France and South Korea were at least able to keep prices and construction times constant.35",
            "Michel Berthélemy and Lina Escobar Rangel (2015) explain that those countries that were able to avoid price surges are countries that do not stand out in regulating nuclear power less, but in standardizing the construction of reactors more.35 Learning, after all, means transferring the knowledge gathered in one instance to another. No repetition, no learning.",
            "This is in sharp contrast with renewables in particular. While nuclear technology is not very standardized and gets built very rarely, solar PV modules and wind plants are the exact opposite, very standardized and extremely often built.36",
            "One hope is that a new boom in nuclear power and increased standardization of the reactors would lead to declining costs of nuclear power.",
            "But there is no strong price decline anywhere, and certainly nothing that could be characterized by a steep learning curve.",
            "But nuclear could still become more important in the future because it can complement renewables where these energy sources have their weaknesses: First, the intermittency of electricity from renewables remains a challenge and a viable energy mix of the future post-carbon world will likely include all low-carbon sources, renewables as well as nuclear power. And second, the land use of renewables is large, and a big environmental benefit of nuclear power is that it uses very little land.37",
            "And beyond the existing nuclear fission reactors, there are several teams working towards nuclear fusion reactors, which would potentially entirely change the world’s energy supply.38",
            "To make nuclear reactors competitive with fossil fuels is again an argument for carbon taxes. Nuclear reactors kill 350-times less people per unit of energy than fossil fuel plants, and as a low-carbon technology they can be key in making the transition away from fossil fuels.",
            "One of the downsides of renewable sources is their intermittent supply cycle. The sun doesn’t always shine, and the wind doesn't always blow. Technologies like batteries that store electric power are key to balancing the changing supply from renewables with the inflexible demand for electricity.",
            "Fortunately electricity storage technologies are also among the few technologies that are following learning curves – their learning curve are indeed very steep, as the chart here shows.",
            "This chart is from my colleague Hannah Ritchie; she documents in her article that the price of batteries declined by 97% in the last three decades.39",
            "At their current price, there might only be demand for five large power storage systems in the world, but as a prediction for the future, this might sound foolish one day (if you don’t know what I’m alluding to, you skipped reading the text in the fold-out box above).",
            "The takeaway of the previous discussion is that renewables follow steep learning curves and fossil fuels do not. A key reason is that renewables do not have fuel costs and comparatively small operating and maintenance costs, which means that the LCOE of renewable energy scales with the cost of their technologies. And the key technologies of renewable energy systems — solar, wind, and batteries — themselves follow a learning curve: each doubling of their installed capacity leads to the same decline of costs.",
            "If we are serious about making the transition to a low-carbon global energy system, we have a fantastic opportunity in front of us. Scaling up renewable energy systems not only has the direct benefit of more low-carbon energy, but also an indirect side effect that is even more important: cheaper energy.",
            "The learning rates for wind and solar PV are exceptionally fast. It is extremely rare to find technologies of this kind.",
            "Solar and wind have one more big advantage. While there is often little agreement in how to reduce greenhouse gas emissions, expanding solar and wind power are two options that are hugely popular with large majorities. Even in the often polarized US, renewables have the support of strong majorities of Democrats and Republicans. 85% of Americans are in favour of expanding wind power and 92% are in favor of expanding solar power, and in other countries, the support is often even higher.40",
            "Today, at a time when the global economy — and workers around the world – suffer greatly from the COVID-19 recession and when interest rates are low (or even negative), scaling up renewable energy systems offers us a great chance to move forward. It is rare to have a policy option that leads to more jobs, cheaper prices for consumers, and a greener, safer planet.41",
            "The more renewable energy technologies we deploy, the more their costs will fall. More growth will mean even more growth.",
            "One last argument on why lower prices due to technological change are so crucial for making the transition to the post-carbon world. If rich countries make investments into renewable technology that drive down the price along the learning curves, they are not just working towards the transition from fossil fuels to renewable energy for themselves, but for the entire world.",
            "The relative price of fossil fuels and renewables is key to anyone’s decision of which power plant to build. Making low-carbon technology cheap is a policy goal that not only reduces emissions in your own country but in the entire world, forever.",
            "Driving down the price of low-carbon energy should be seen as one of the most important goals (and achievements) of clean energy policy, because it matters beyond the borders of the country that is adopting that policy. This is the beautiful thing about technology: once it is invented somewhere it can help everywhere.",
            "The biggest growth in electricity demand in the coming years will not come from rich countries, but the poorer, yet rapidly developing countries in Africa and Asia.42 The steep decline of solar power is a particularly fortunate development for many of these countries that often have sunny climates.",
            "Energy systems have very long path dependencies, since it is very costly to build a power plant or to decide to shut a power plant down. Investments in renewable technologies now will therefore have very long-term benefits. Every instance when a country or an electricity company decides to build a low-carbon power plant instead of a coal plant is a win for decades. Low prices are the key argument to convince the world — especially those places that have the least money — to build low-carbon power systems for a sustainable future.",
            "One of the very worst misconceptions about the challenge of climate change is that it is an easy problem to solve. It is not.",
            "Climate policy is exceedingly difficult43 and the technological challenges are much larger than the electricity sector alone since it is only one of several big sectors that need to be decarbonized. We need change and technological innovation across all these sectors at a scale that matches the problem, and the problem is big.",
            "But what the consideration of changing electricity prices has shown is that we have a clear option in front of us where we are able to make very important progress. Low-carbon technologies that were so expensive just a few decades ago that they were only affordable for satellites have come down steadily in price and now provide the cheapest electricity on the planet (which implies that they are now the cheapest source of energy that humanity has ever had access to).",
            "Driving down the costs of renewables is key to a green, low-carbon future, but it also has a big benefit for people today: Your real income is the ratio between what you are paid and the price of the goods and services you pay for — that is why falling energy prices mean that people’s real income is growing. Falling energy prices mean economic growth and less poverty.",
            "The reason we can hope for a future in which renewables are deployed rapidly and where fossil fuel plants become increasingly unprofitable is that renewables follow steep learning curves, and fossil fuels do not. We are heading towards a future in which the disadvantages of fossil fuels will keep increasing. But limiting climate change is a race against time and we have a long way to go.",
            "The argument for scaling these technologies up sooner rather than later is that we are getting to the low-carbon, low-cost future faster. This ensures that the power plants that will be built in the coming years are not fossil fuel plants but renewables.",
            "This is key to bringing down greenhouse gas emissions fast. And it has the side effects that it saves people from air pollution and it reduces energy prices — which means growing incomes and declining poverty.",
            "I would like to thank Hannah Ritchie, François Lafond, Rupert Way, Marcel Gerber, Ernst van Woerden, Charlie Giattino, Breck Yunits, and Pablo Rosado for helping me with the data, for reading drafts of this article, and for their very helpful comments and ideas.",
            "In April 2025, I made minor changes to the text to improve grammar, and with the help of Pablo Rosado and Hannah Ritchie, I updated the two charts showing the change in LCOE prices of renewables and fossil fuels between 2009 and 2024.",
            "Text-only reading view. Charts and source references are available in the original article."
        ]
        let articleB: [String] = [
            "Originally published by Hannah Ritchie at Our World in Data. Republished here under a Creative Commons license.",
            "All energy sources have negative effects, but they differ enormously in size: as we will see, fossil fuels are the dirtiest and most dangerous, while nuclear and modern renewable energy sources are vastly safer and cleaner. From the perspectives of both human health and climate change, it matters less whether we transition to nuclear power or renewable energy and more that we stop relying on fossil fuels.",
            "Energy has been critical to human progress over the last few centuries. As the United Nations rightly says: “energy is central to nearly every major challenge and opportunity the world faces today.”",
            "But while energy brings us massive benefits, it’s not without its downsides. Energy production can have negative impacts on human health and the environment in three ways.",
            "The first is air pollution: millions of people die prematurely every year as a result of air pollution. Fossil fuels and the burning of biomass — wood, dung, and charcoal — are responsible for most of those deaths.",
            "The second is accidents. This includes accidents in the mining and extraction of fuels — coal, uranium, rare metals, oil, and gas. It also includes accidents in transporting raw materials and infrastructure, the construction of the power plant, or its maintenance.",
            "The third is greenhouse gas emissions: fossil fuels are the main source of greenhouse gases, the primary driver of climate change. In 2020, 91% of global CO2 emissions came from fossil fuels and industry.1",
            "No energy source is completely safe. All have short-term impacts on human health, either through air pollution or accidents, and they all have long-term impacts by contributing to climate change.",
            "But, their contribution to each differs enormously. Fossil fuels are both the dirtiest and most dangerous in the short term and emit the most greenhouse gases per unit of energy. This means that there are thankfully no trade-offs here: low-carbon energy sources are also the safest. From the perspective of both human health and climate change, it matters less whether we transition to nuclear power or renewable energy and more that we stop relying on fossil fuels.",
            "Before we consider the long-term impacts of climate change, let’s look at how each source stacks up in terms of short-term health risks.",
            "To make these comparisons fair, we can’t just look at the total deaths from each source: fossil fuels still dominate our global electricity mix, so we would expect that they would kill more people.",
            "Instead, we compare them based on the estimated number of deaths they cause per unit of electricity. This is measured in terawatt-hours. One terawatt-hour is about the same as the annual electricity consumption of 150,000 citizens in the European Union.2",
            "This includes deaths from air pollution and accidents in the supply chain.3",
            "Let’s look at this comparison in the chart. Fossil fuels and biomass kill many more people than nuclear and modern renewables per unit of electricity. Coal is, by far, the dirtiest.",
            "Even then, these estimates for fossil fuels are likely to be very conservative. They are based on power plants in Europe, which have good pollution controls and are based on older models of the health impacts of air pollution. As I discuss in more detail at the end of this article, global death rates from fossil fuels based on the most recent research on air pollution are likely to be even higher.",
            "Our perceptions of the safety of nuclear energy are strongly influenced by two accidents: Chernobyl in Ukraine in 1986 and Fukushima in Japan in 2011. These were tragic events. However, compared to the millions that die from fossil fuels every year, the final death tolls were very low. To calculate the death rates used here, I assume a death toll of 433 from Chernobyl, and 2,314 from Fukushima.4 If you are interested, I look at how many died in each accident in detail in a related article.",
            "The other source heavily influenced by a few large-scale accidents is hydropower. Its death rate since 1965 is 1.3 deaths per TWh. This rate is almost completely dominated by one event: the Banqiao Dam Failure in China in 1975, which killed approximately 171,000 people. Otherwise, hydropower was very safe, with a death rate of just 0.04 deaths per TWh — comparable to nuclear, solar, and wind.",
            "Finally, we have solar and wind. The death rates from both of these sources are low but not zero. A small number of people die in accidents in supply chains — ranging from helicopter collisions with turbines, fires during the installation of turbines or panels, and drownings on offshore wind sites.",
            "People often focus on the marginal differences at the bottom of the chart — between nuclear, solar, and wind. This comparison is misguided: the uncertainties around these values mean they are likely to overlap.",
            "The key insight is that they are all much, much safer than fossil fuels.",
            "Nuclear energy, for example, results in 99.9% fewer deaths than brown coal; 99.8% fewer than coal; 99.7% fewer than oil; and 97.6% fewer than gas. Wind and solar are just as safe.",
            "Looking at deaths per terawatt-hour can seem abstract. Let’s try to put it in perspective.",
            "Let’s consider how many deaths each source would cause for an average town of 150,000 people in the European Union, which — as I’ve said before — consumes one terawatt-hour of electricity per year. Let’s call this town ‘Euroville’.",
            "If Euroville were completely powered by coal, we’d expect at least 25 people to die prematurely every year from it. Most of these people would die from air pollution.",
            "This is how a coal-powered Euroville would compare with towns powered entirely by each energy source:",
            "The good news is that there is no trade-off between the safest sources of energy in the short term and the least damaging for the climate in the long term. They are one and the same, as the chart below shows.",
            "In the chart on the left-hand side, we have the same comparison of death rates from accidents and air pollution that we just looked at.",
            "On the right, we have the amount of greenhouse gases emitted per unit of electricity production include supply chains. These are not just the emissions from the burning of fuels but also the mining, transportation, and maintenance over a power plant’s lifetime.5",
            "Again, coal is the dirtiest fuel. It emits much more greenhouse gases than other sources — more than a hundred times more than nuclear.",
            "Oil and gas are also much worse than nuclear and renewables but to a lesser extent than coal.",
            "Unfortunately, the global electricity mix is still dominated by fossil fuels: coal, oil, and gas account for around 60%. If we want to stop climate change, we have a great opportunity in front of us: we can transition away from them to nuclear and renewables and also reduce deaths from accidents and air pollution as a side effect.6",
            "This transition will not only protect future generations, but it will also come with huge health benefits for the current one.",
            "The death rates from coal, oil, and gas used in these comparisons are sourced from the paper of Anil Markandya and Paul Wilkinson (2007) in the medical journal, The Lancet. To date, these are the best peer-reviewed references I could find on the death rates from these sources. These rates are based on electricity production in Europe.",
            "However, there are three key reasons why I think that these death rates are likely to be very conservative, and the global average death rates could be substantially higher.",
            "Another reason to suspect that the global average rates are much higher is the following: if we take the death rates from Markandya and Wilkinson (2007) and multiply them by global electricity production, the resulting estimates of total global deaths from fossil fuel electricity are much lower than the most recent research.",
            "If I multiply the Markandya and Wilkinson (2007) death rates for coal, oil, and gas by their respective global electricity outputs in 2021, I get a total death toll of 280,000 people.8 This is much lower than the estimates from more recent research. For example, Leliveld et al. (2018) estimate that 3.6 million die from fossil fuels yearly.9",
            "Not all deaths from fossil fuel air pollution are due to electricity production. But we can estimate how many deaths do. In a recent paper, Leliveld and his colleagues estimated the breakdown of air pollution deaths by sector. They estimate that 12% of all air pollution deaths (from fossil fuels and pollution from other sources) come from electricity production.10",
            "By my calculations, we would expect that 1.1 million to 2.55 million people die from fossil fuels used for electricity production each year.11",
            "The estimates we get from Markandya and Wilkinson (2007) death rates undercount by a factor of 4 to 9. This would suggest that actual death rates from fossil fuels could be 4 to 9 times higher. That would give a global average death rate from coal of 93 to 224 deaths per TWh.",
            "Unfortunately, we do not have more up-to-date death rates for coal, oil, and gas to reference here, but improved estimates are sorely needed. The current death rates shown are likely to be underestimated.",
            "The figures we reference on accidents from nuclear, solar, and wind are based on the most comprehensive figures we have to date. However, they are imperfect, and no timely dataset tracking these accidents exists. This is a key gap in our understanding of the safety of energy sources — and how their safety changes over time.",
            "To estimate death rates from renewable energy technologies, Sovacool et al. (2016) compiled a database of energy-related accidents across academic databases and news reports. They define an accident as “an unintentional incident or event at an energy facility that led to either one death (or more) or at least $50,000 in property damage,” which is consistent with definitions in the research literature.",
            "This raises several questions about which incidents should and shouldn’t be attributed to a given energy technology. For example, this database included deaths related to an incident in which water from a water tank ruptured during a construction test at a solar factory. It’s not clear whether these supply chain deaths should or shouldn’t be attributed to solar technologies.",
            "The comparability of these incidents across the different energy technologies is, therefore, difficult to assess with high certainty. One additional issue with this analysis by Sovacool et al. (2016) is that its database search was limited to English reports or non-English reports that had been translated. Some of these comparisons could therefore be a slight over- or underestimate. It is, however, unlikely that the position of these technologies would change significantly — renewable and nuclear technologies would consistently come out with a much lower death rate than fossil fuels. Consistent data collection and tracking of incidents across all energy technologies would greatly improve these comparisons.",
            "The figures presented in this research that I rely on do not include any health impacts from radiation exposure from the mining of metals and minerals used in supply chains.",
            "While we might think that this would only have an impact on nuclear energy, analyses suggest that the carcinogenic toxicity of other sources — including solar, wind, hydropower, coal, and gas are all significantly higher across their supply chains.12",
            "These figures only measure workers' potential exposure to toxic elements. They do not give us estimates of potential death rates, which is why we do not include them in our referenced figures above.",
            "However, the inclusion of these figures would not change the relative results, overall. Fossil fuels — coal, in particular — have a higher carcinogenic toxicity than both nuclear and renewables. Hence the relative difference between them would actually increase, rather than decrease. The key insight would still be the same: fossil fuels are much worse for human health, and both nuclear and modern renewables are similarly safe alternatives.",
            "However, estimates of the health burden of rare minerals in energy supply chains are still an important gap to fill, so that we can learn about their impact and ultimately reduce these risks moving forward.",
            "This article was first published in 2017. It was last updated in July 2022 based on more recent analysis and estimates of energy safety. Figures for the carbon intensity of different electricity sources were updated in March 2024 based on the most recent analysis of lifecycle emissions from the United Nations Economic Commission for Europe (UNECE).",
            "Text-only reading view. Charts and source references are available in the original article."
        ]
        let extra2: [String] = [
            "Originally published by Max Roser and Hannah Ritchie at Our World in Data. Republished here under a Creative Commons license.",
            "Text excerpt; the complete article and credits are available at the original link.",
            "Books, manuscripts, and written communication have played a crucial role in the spread of ideas and the development of culture.",
            "Historically, books were a luxury commodity: only affordable to the most wealthy. Studying the production and sales of books over time can therefore give us an idea for how income and wealth have changed over the last centuries.",
            "We can also look at trends, beyond income and education, to understand how religion, culture, and other context-specific factors might influence book publications and sales.",
            "Writing has been key in the generation and communication of ideas. Even prior to the invention of the first printing press by Gutenberg, around 1440, societies communicated in written form using tablets, scrolls, sheets of papyrus, and other materials.",
            "Finally, books also provide a good proxy for literacy rates within a population. Literacy is a crucial indicator of human development and education.",
            "On this page, you can find historical data and visualizations relating to manuscript and book production."
        ]
        let extra3: [String] = [
            "Originally published by Philip Ball at The Public Domain Review. Republished here under CC BY-SA 4.0.",
            "Text excerpt; the complete article and credits are available at the original link.",
            "Having taken many centuries to figure out what the primary colours are, we are now in the process of abandoning them. The very notion of primaries can now spark furious arguments among colour specialists. Some point out that the trio many of us learnt at school — red, yellow and blue — applies only to mixing pigments; mix light, as in the pixels of television screens, and you need different primaries (roughly, red, blue, green). But if you print with inks, you use another “primary” system: yellow, cyan and magenta. And in the rainbow spectrum of visible light, there’s no hierarchy at all: no reason to promote yellow light above the slightly longer-wavelength orange.",
            "What’s more, even though painters learn how to mix colours — blue and yellow to give a green, say — they quickly learn that the results can be disappointingly muddy compared to a “pure” pigment with the intended colour: it’s especially hard to get a rich purple from red and blue. As a result, artists often think of colour not so much as an abstract property but in terms of the substance that makes it: madder red, ultramarine blue, cadmium yellow. To truly understand what colour means to the artist, we need to think of its materiality. Or to put it another way, what the artist’s palette is capable of producing has always depended on the materials at his or her disposal, and the ingenuity that went into procuring them.",
            "That ingenuity has never been lacking. During the last Ice Age life was nasty, brutish and short, yet humans still found time for art. Tools dated to around one hundred thousand years ago have been found in Blombos Cave on the coast of South Africa: grindstones and hammer-stones for crushing a natural red ochre pigment, and abalone shells for mixing the powder with animal fat and urine to make a paint that would be used to decorate bodies, animal skins, and perhaps cave walls. The paintings made 15-35 millennia ago at Chauvet, Lascaux and Altamira attest to the genuine artistry that early humans achieved using the colours readily to hand: black charcoal, white chalk and ground bone, and the earthy reds and yellows of ochre, a mineral form of iron oxide.1",
            "But the classic red pigments don’t rely on iron minerals, the hue of which is not the glorious red of a sunset or of blood, but of the earth. For many centuries, the primary red of the palette came from compounds of two other metals: lead and mercury. The pigment known as “red lead” was made by first corroding lead with vinegar fumes, turning the surface white, and then heating that material in air. It was used in ancient China and Egypt, Greece and Rome.",
            "For the Roman author Pliny, any bright red was called minium — but by the Middle Ages that Latin term was more or less synonymous with red lead, which was used extensively in manuscript illumination. From the verb miniare (to paint in minium) we get the term “miniature”: nothing to do, then, with the Latin minimus, “smallest”. The association today with a diminutive scale comes simply from the constraints of fitting a miniature on the manuscript page.",
            "Pliny’s best minium was a different red pigment, called cinnabar. This was a natural mineral: chemically, mercury sulfide. It was mined in the ancient world, partly for use as a red colourant but also because the liquid metal mercury could easily be extracted from it by heating. Mercury was thought to have almost miraculous properties: ancient Chinese alchemists in particular used it in medicines."
        ]
        let extra4: [String] = [
            "Originally published by Susan Schulten at The Public Domain Review. Republished here under CC BY-SA 4.0.",
            "Text excerpt; the complete article and credits are available at the original link.",
            "We live in an age of visual information. Infographics flood the web, driven by accessible platforms that instantly translate information into a variety of graphic forms. News outlets routinely harvest large data sets like the census and election returns into maps and graphs that profile everything from consumer preferences to the political landscape. The current proliferation of visual information mirrors a similar moment in the early nineteenth century, when the advent of new printing techniques coincided with the rapid expansion of education. Schoolrooms from the Atlantic seaboard to the Mississippi frontier made room for the children of farmers as well as merchants, girls as well as boys. Together, these shifts created a robust and highly competitive market for school materials, including illustrated textbooks, school atlases, and even the new genre of wall maps.",
            "No individual exploited this publishing opportunity more than Emma Willard, one of the century’s most influential educators. From the 1820s through the Civil War, Willard’s history and geography textbooks exposed an entire generation of students to her deeply patriotic narratives, all of which were studded with innovative and creative pictures of information that sought to translate big data into manageable visual forms.",
            "When Willard began publishing textbooks in the 1820s, she knew the competition was fierce, full of sharp-elbowed authors who routinely accused one another of plagiarizing ideas and text. To build her brand, she designed cutting-edge graphics that would differentiate her work and catch the attention of the young. Take, for instance, her “Perspective Sketch of the Course of Empire” of 1835.",
            "By the nineteenth century, timelines had become relatively common, an innovation of the eighteenth century designed to feed growing public interest in ancient as well as modern history. First developed by Jacques Barbeu-Dubourg in the 1750s, early timelines generally charted the lives of individuals on a chronological grid, reflecting the Enlightenment assumption that history could be measured against an absolute scale of time, moving inexorably onward from zero. In 1765, Joseph Priestley drew from calendars, chronologies, and geographies to plot the lives of two thousand men between 1200 BC and 1750 AD in his popular Chart of Biography.",
            "After Priestley, timelines flourished, but they generally lacked any sense of the dimensionality of time, representing the past as a uniform march from left to right. By contrast, Emma Willard sought to invest chronology with a sense of perspective, presenting the biblical Creation as the apex of a triangle that then flowed forward in time and space toward the viewer. Commenting on her visual framework in 1835, Willard noted that individuals experience the past relative to their own lives, for “events apparently diminish when viewed through the vista of departed years.”1 In “Perspective Sketch of the Course of Empire”, she found striking ways to represent this dimensionality of time. The birth of Christ, for example, is marked with a bright light, marking the end of the first third of human history. The discovery of America separated the second (middle) from the third (modern) stage. Each “civilization” is situated not according to its geography, as on a traditional map, but according to its connection and relation to other civilizations. Some of these societies are permeable, flowing into others, while others, such as China, are firmly demarcated to denote their isolation. By studying this map, students were encouraged to see human history as a rise and fall of civilizations — an “ancestry of nations”.2"
        ]
        let extra5: [String] = [
            "Originally published by Jonas Öberg at Opensource.com. Republished here under CC BY-SA 4.0.",
            "Text excerpt; the complete article and credits are available at the original link.",
            "On my 21st birthday in 1998, I received a phone call from Richard Stallman, founder of the GNU Project and Free Software Foundation (FSF), to tell me the root password of the GNU Project's web server.",
            "I'd learned about something called UNIX a great many years prior, and in 1993, on a two-week language course in Swansea, Wales, I managed to up my storage quota on the university's Pyramid system from 2MB to 4MB, enough to download Slackware from the University of Vaasa's FTP server and bring it back home with me.",
            "Although I did install Slackware on my computer at home, and spent days and nights poring over man pages and learning the basics of the command line from it, I didn't get really excited about the system until I started my studies at the university in 1996. I made the switch to Debian, started programming in C (switching from x86 assembler as the language of choice), and got to thinking about how, in the spirit of free software, a web system could be built to give free (as in gratis) version control repositories, bug tracking, and web pages to free software developers.",
            "In September 1998, having just finished Steven Levy's book Hackers, I worked up the courage to write to Richard to tell him about my idea. Richard wrote back and said that what I had thought about offering to free software developers, was something they were already doing in the GNU Project, and wouldn't I want to help them instead? Just two months later, I had taken on a significant part of the webmaster tasks on the GNU Project. By December 1999, I made first contact with the Free Software Foundation's programming offices at 545 Technology Square in Boston. In some of my writing from that time, I reflected:",
            "On a board in the hallway, someone has scribbled \"I've smoked lots of stuff in my time,\" attributed to Gerald Sussman. Then there's a place where the hallway is filled with information on how to help Tibet. This is where rooms 425-427 are, and if someone is there when you walk by them and the phone happens to ring, you might hear them answer, \"Project GNU\" or \"Richard Stallman.\""
        ]
        return [
            makeLicensedArticle("owid-store-item-0", "owid-store-article-0", "https://ourworldindata.org/cheap-renewables-growth", "Why did renewables become so cheap so fast?", "Max Roser", "In most places, power from new renewables is now cheaper than new fossil fuels.", 1606824000, 1, articleA),
            makeLicensedArticle("owid-store-item-1", "owid-store-article-1", "https://ourworldindata.org/safest-sources-of-energy", "What are the safest and cleanest sources of energy?", "Hannah Ritchie", "Fossil fuels are the dirtiest and most dangerous energy sources, while nuclear and modern renewable energy sources are vastly safer and cleaner.", 1581336000, 2, articleB),
            makeLicensedArticle("owid-store-item-2", "owid-store-article-2", "https://ourworldindata.org/books", "Books", "Max Roser and Hannah Ritchie", "Books have been at the center of science and the arts for centuries.", nil, 3, extra2, domain: "ourworldindata.org", tag: "Books"),
            makeLicensedArticle("owid-store-item-3", "owid-store-article-3", "https://publicdomainreview.org/essay/primary-sources/", "Primary Sources: A Natural History of the Artist’s Palette", "Philip Ball", "The science and stories behind the pigments artists use.", 1595505600, 4, extra3, domain: "publicdomainreview.org", tag: "Art"),
            makeLicensedArticle("owid-store-item-4", "owid-store-article-4", "https://publicdomainreview.org/essay/emma-willard-maps-of-time/", "Emma Willard’s Maps of Time", "Susan Schulten", "The educator whose maps of time helped lay the groundwork for modern infographics.", 1579694400, 5, extra4, domain: "publicdomainreview.org", tag: "History"),
            makeLicensedArticle("owid-store-item-5", "owid-store-article-5", "https://opensource.com/life/15/10/my-open-source-story-jonas-oberg", "A road trip into the Free Software Foundation's early days", "Jonas Öberg", "An early contributor remembers how he began working with the GNU Project.", 1446206400, 6, extra5, domain: "opensource.com", tag: "Technology")
        ]
    }

    private static func makeLicensedArticle(
        _ id: String, _ articleID: String, _ url: String, _ title: String, _ author: String,
        _ summary: String, _ epoch: TimeInterval?, _ order: Double, _ paragraphs: [String],
        domain: String = "ourworldindata.org", tag: String = "Energy"
    ) -> LibraryItemViewModel {
        var blocks = paragraphs.enumerated().map { position, paragraph in
            ContentBlock(
                locatorID: String(format: "blk_v1_%04d_%08x", position + 1, 0x5200_0000 + position),
                position: position, blockType: "paragraph", plainText: paragraph
            )
        }
        let artworkIndex = Int(order) - 1
        blocks.append(ContentBlock(
            locatorID: "store-article-art-\(artworkIndex)", position: blocks.count,
            blockType: "image", plainText: "", mediaRef: "https://readerpod.example.invalid/article-art-\(artworkIndex).png"
        ))
        var article = LibraryItemViewModel(
            id: id, articleID: articleID, sourceType: .web, canonicalURL: url,
            sourceDomain: domain, title: title, authors: [author], summary: summary,
            state: .queue, queueOrder: order, isPinned: false, isFavorite: false, tags: [tag], note: "",
            accessState: .publicFull, fallbackReason: nil, importStatus: "ready",
            estimatedMinutes: max(5, paragraphs.joined(separator: " ").split(separator: " ").count / 230),
            publishedAt: epoch.map { Date(timeIntervalSince1970: $0) }, savedAt: Date(),
            progressLocatorID: nil, progressRatio: 0, blocks: blocks, transcriptMetadata: nil, transcriptSegments: []
        )
        article.bodyCompleteness = .full
        return article
    }

    @discardableResult
    static func prepareItem(in store: ReaderPodAppStore) -> LibraryItemViewModel {
        let item = makeSeedItem()
        if !store.items.contains(where: { $0.id == itemID }) {
            store.items.insert(item, at: 0)
        }
        guard store.annotations(for: itemID).count < 4 else {
            return store.items.first(where: { $0.id == itemID }) ?? item
        }

        let seeds: [(Int, String, HighlightColor, HighlightPresentationStyle, String)] = [
            (0, "who named the iconic feature?", .yellow, .highlight, ""),
            (1, "Yellowstone Volcano Observatory", .blue, .highlight, "Compare the early observations with the modern eruption interval."),
            (2, "130 feet (40 meters)", .green, .highlight, ""),
            (3, "approximately 150 geysers!", .pink, .underline, "")
        ]
        for (position, phrase, color, style, note) in seeds {
            let blk = item.blocks[position]
            let range = (blk.plainText as NSString).range(of: phrase)
            guard range.location != NSNotFound else { continue }
            if let anchor = HighlightAnchorResolver.makeAnchor(
                locatorID: blk.locatorID,
                in: blk.plainText,
                selectedUTF16Range: UTF16TextRange(location: range.location, length: range.length),
                track: .original,
                viewLanguage: "en",
                contentVersion: 1
            ) {
                _ = store.upsertAnchoredAnnotation(
                    item: item,
                    anchor: anchor,
                    noteBody: note,
                    color: color,
                    presentationStyle: style
                )
            }
        }
        return item
    }
}
#endif

