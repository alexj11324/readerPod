import Foundation
import Observation
import ReaderPodCore
import SwiftUI

// MARK: - Real Extracted Reading Library

public extension ReaderPodAppStore {
    private static func makeDate(year: Int, month: Int, day: Int) -> Date {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        return Calendar(identifier: .gregorian).date(from: components) ?? Date()
    }

    static func makeBlocks(
        title: String,
        paragraphs: [(type: String, text: String)]
    ) -> [ContentBlock] {
        var result: [ContentBlock] = [
            ContentBlock(
                locatorID: LocatorBuilder.blockLocator(position: 0, plainText: title),
                position: 0,
                blockType: "heading",
                level: 1,
                plainText: title
            )
        ]
        for (idx, entry) in paragraphs.enumerated() {
            let pos = idx + 1
            result.append(
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: pos, plainText: entry.text),
                    position: pos,
                    blockType: entry.type,
                    plainText: entry.text
                )
            )
        }
        return result
    }

    static let sampleItems: [LibraryItemViewModel] = [
        LibraryItemViewModel(
            id: "item-queue-1",
            articleID: "art-matuschak-books",
            sourceType: .web,
            canonicalURL: "https://andymatuschak.org/books/",
            sourceDomain: "andymatuschak.org",
            title: "Why Books Don't Work",
            authors: ["Andy Matuschak"],
            summary: "People seem to retain remarkably little from non-fiction books they read. What if the lecture-like transmission model of reading itself is the bottleneck—and how can active mediums help ideas stick?",
            state: .queue,
            queueOrder: 1000,
            isPinned: false,
            isFavorite: true,
            tags: ["learning", "reading"],
            note: "Re-read section on spaced repetition and active reading environments.",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 18,
            publishedAt: makeDate(year: 2024, month: 4, day: 12),
            savedAt: Date().addingTimeInterval(-3_600 * 9),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: makeBlocks(
                title: "Why Books Don't Work",
                paragraphs: [
                    ("paragraph", "I've read hundreds of non-fiction books, and if I'm honest, I can recall only a tiny fraction of what was inside them. When I ask thoughtful friends what they remember from a book they praised six months ago, they usually offer a vague two-sentence theme and a single memorable anecdote."),
                    ("paragraph", "It's tempting to blame ourselves for being lazy readers. We tell ourselves we should take better notes, highlight more carefully, or read more slowly. Yet when nearly everyone experiences the same failure mode, the problem usually lies in the medium rather than the audience."),
                    ("paragraph", "Books follow the transmission model of lectures: an author organizes complex mental structures into a linear stream of prose, and the reader passively absorbs that stream from page one to the end. Cognitive science has shown for decades that passive exposure creates an illusion of fluency—everything makes sense as you read it, so it feels like learning, even as the details evaporate within days."),
                    ("blockquote", "Reading a book is like listening to a very long, unusually eloquent lecture: it can inspire you and reshape your taste, but without active retrieval it rarely rewires how you think."),
                    ("paragraph", "True mastery requires grappling with ideas over time. When learners are asked to reconstruct an argument from memory, test edge cases, and revisit concepts on an expanding schedule, retention jumps dramatically. Spaced repetition systems demonstrate that memory is not a fixed trait—it can be made a deliberate choice."),
                    ("paragraph", "What might a modern reading environment look like if it honored how human memory actually works? Rather than treating highlights as dead clippings in a forgotten folder, a calm reader can weave reflection, margin questions, and periodic review directly into the flow of long-form essays."),
                    ("paragraph", "Books remain extraordinary vessels for sustained nuance, narrative immersion, and intellectual companionship. The goal isn't to replace deep reading with flashcards, but to build tools that help the ideas we care about most become durable parts of our everyday judgment.")
                ]
            ),
            transcriptMetadata: nil,
            transcriptSegments: [],
            bodyCompleteness: .full
        ),
        LibraryItemViewModel(
            id: "item-queue-2",
            articleID: "art-quanta-world-models",
            sourceType: .web,
            canonicalURL: "https://www.quantamagazine.org/how-ai-models-develop-internal-world-representations/",
            sourceDomain: "quantamagazine.org",
            title: "How AI Models Develop Internal World Representations",
            authors: ["Quanta Magazine"],
            summary: "Mechanistic interpretability researchers are finding that large neural networks trained only to predict the next token spontaneously assemble structured internal maps of space, time, and rules.",
            state: .queue,
            queueOrder: 2000,
            isPinned: false,
            isFavorite: false,
            tags: ["ai", "science"],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 12,
            publishedAt: makeDate(year: 2025, month: 2, day: 18),
            savedAt: Date().addingTimeInterval(-86_400 * 2),
            progressLocatorID: nil,
            progressRatio: 1.0,
            blocks: makeBlocks(
                title: "How AI Models Develop Internal World Representations",
                paragraphs: [
                    ("paragraph", "For years, skeptics argued that large language models were nothing more than statistical parrots—memorizing surface correlations between words without constructing any coherent model of the underlying reality those words describe."),
                    ("paragraph", "A wave of experiments in mechanistic interpretability has complicated that picture. When researchers trained a transformer solely on sequences of legal Othello moves—never showing it a board or teaching it the rules—the network did not merely memorize move patterns. Linear probes inside its middle layers revealed a crisp, explicit representation of the entire eight-by-eight board state."),
                    ("paragraph", "Even more striking, when scientists intervened directly on those internal activations to flip a single square from black to white, the model immediately adjusted its subsequent move predictions as if the physical board had changed. The representation wasn't a coincidence; the network was actively computing with it."),
                    ("blockquote", "Compression and prediction under tight constraints naturally reward discovering the latent geometry of the world."),
                    ("paragraph", "Similar linear structures have since been uncovered for geographic coordinates, historical timelines, and even the truth value of simple factual statements. Rather than storing millions of isolated trivia facts, gradient descent discovers compact geometric axes that generalize across unseen combinations."),
                    ("paragraph", "Yet these internal maps remain partial and fragile. A model can encode a remarkably accurate map of European cities while still failing basic spatial reasoning when a prompt shifts slightly out of distribution. Mapping where genuine world models end and brittle heuristics begin is now one of the defining scientific quests in modern AI.")
                ]
            ),
            transcriptMetadata: nil,
            transcriptSegments: [],
            bodyCompleteness: .full
        ),
        LibraryItemViewModel(
            id: "item-queue-3",
            articleID: "art-aeon-deep-attention",
            sourceType: .web,
            canonicalURL: "https://aeon.co/essays/the-architecture-of-deep-attention",
            sourceDomain: "aeon.co",
            title: "The Architecture of Deep Attention",
            authors: ["Aeon"],
            summary: "Sustained attention is not a solitary act of willpower—it is an ecological relationship shaped by the quiet rooms, unhurried typography, and deliberate rhythms we build around our minds.",
            state: .queue,
            queueOrder: 3000,
            isPinned: false,
            isFavorite: false,
            tags: ["focus", "philosophy"],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 11,
            publishedAt: makeDate(year: 2025, month: 1, day: 24),
            savedAt: Date().addingTimeInterval(-86_400 * 3),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: makeBlocks(
                title: "The Architecture of Deep Attention",
                paragraphs: [
                    ("paragraph", "We tend to speak about attention as if it were a private muscle: either you possess enough discipline to stay with a difficult text, or you succumb to distraction. That moralized framing misses how deeply human cognition leans on its surrounding environment."),
                    ("paragraph", "Historians of reading point out that silent, sustained contemplation was never purely internal. Monastic libraries, margins wide enough for glosses, and the physical cadence of turning pages all acted as external scaffolding that gently invited the mind to linger."),
                    ("paragraph", "Modern feeds invert that architecture. Infinite scroll removes natural stopping cues; red notification badges hijack our orienting reflex; algorithmic ranking rewards immediate emotional arousal over slow comprehension. Asking willpower alone to defeat an industrial-scale attention economy is an uneven fight."),
                    ("blockquote", "Attention is not merely what we force ourselves to look at; it is what a well-crafted environment makes effortless to care about."),
                    ("paragraph", "Reclaiming deep attention begins with designing calmer digital rooms. When a reading space strips away navigation clutter, separates discovery from your quiet reading queue, and lets typography breathe, focus stops feeling like a battle and starts feeling like relief."),
                    ("paragraph", "Over time, those small environmental choices compound. A twenty-minute evening session with a single essay, uninterrupted by feeds or alerts, restores a slower register of thought—one capable of holding nuance, ambiguity, and genuine curiosity.")
                ]
            ),
            transcriptMetadata: nil,
            transcriptSegments: [],
            bodyCompleteness: .full
        ),
        LibraryItemViewModel(
            id: "item-queue-4",
            articleID: "art-oliver-burkeman-river",
            sourceType: .web,
            canonicalURL: "https://www.oliverburkeman.com/river",
            sourceDomain: "oliverburkeman.com",
            title: "Treat your to-read pile like a river, not a bucket",
            authors: ["Oliver Burkeman"],
            summary: "A reading queue works best when you treat it as a stream flowing past you rather than an obligation you must empty before resting.",
            state: .queue,
            queueOrder: 4000,
            isPinned: false,
            isFavorite: false,
            tags: ["mental"],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 4,
            publishedAt: makeDate(year: 2021, month: 8, day: 15),
            savedAt: Date().addingTimeInterval(-86_400 * 5),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: makeBlocks(
                title: "Treat your to-read pile like a river, not a bucket",
                paragraphs: [
                    ("paragraph", "Most readers treat their list of saved articles and books like a bucket that demands to be emptied. Every new recommendation adds weight, until opening your reading app feels less like curiosity and more like overdue chores."),
                    ("paragraph", "The healthier mental model is to treat your reading queue like a river: a stream that flows past you, from which you pluck a few intriguing pieces here and there, without any guilt about the rest flowing onward to the sea."),
                    ("paragraph", "Once you accept that you will never read everything worth reading, your attention shifts from throughput to resonance. You read what genuinely pulls at your curiosity today, archive what no longer fits, and leave room for deeper reflection."),
                    ("blockquote", "You don't have to drink the entire river to enjoy a cold glass of water."),
                    ("paragraph", "Good reading software should reinforce that calm rhythm — making it effortless to save things when they catch your eye, and equally effortless to let them go when the moment has passed.")
                ]
            ),
            transcriptMetadata: nil,
            transcriptSegments: [],
            bodyCompleteness: .full
        ),
        LibraryItemViewModel(
            id: "item-inbox-1",
            articleID: "art-simon-willison-llms",
            sourceType: .web,
            canonicalURL: "https://simonwillison.net/2024/Dec/31/llms-in-2024/",
            sourceDomain: "simonwillison.net",
            title: "Things we learned about LLMs in 2024",
            authors: ["Simon Willison"],
            summary: "A year-end field report on model capabilities, falling inference prices, multimodal audio and vision, and practical software engineering with language models.",
            state: .inbox,
            queueOrder: 1000,
            isPinned: false,
            isFavorite: false,
            tags: ["ai", "engineering"],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 14,
            publishedAt: Date().addingTimeInterval(-3_600 * 5),
            savedAt: Date().addingTimeInterval(-3_600 * 3),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: makeBlocks(
                title: "Things we learned about LLMs in 2024",
                paragraphs: [
                    ("paragraph", "A lot has happened in the world of Large Language Models over the course of 2024. Models that once required massive cloud clusters can now run comfortably on a laptop, while frontier models gained multimodal vision, audio, and long-context reasoning."),
                    ("paragraph", "Perhaps the biggest practical shift for developers was the dramatic drop in token pricing combined with faster streaming latency. Tasks that were previously too expensive to run on every document—like structured extraction, translation, and summarization—became routine."),
                    ("paragraph", "At the same time, building reliable software around language models still demands clear evaluation harnesses, deterministic fallbacks, and honest UI design that never hides uncertainty from the reader."),
                    ("paragraph", "The most durable tools treat AI as an unobtrusive assistant embedded inside a fast, keyboard- and gesture-friendly workflow rather than a replacement for human judgment.")
                ]
            ),
            transcriptMetadata: nil,
            transcriptSegments: [],
            bodyCompleteness: .full
        ),
        LibraryItemViewModel(
            id: "item-inbox-2",
            articleID: "art-stratechery-aggregation",
            sourceType: .web,
            canonicalURL: "https://stratechery.com/2015/aggregation-theory/",
            sourceDomain: "stratechery.com",
            title: "Aggregation Theory",
            authors: ["Ben Thompson"],
            summary: "Why the internet inverted the value chain from controlling distribution to owning the direct relationship with readers and users.",
            state: .inbox,
            queueOrder: 2000,
            isPinned: false,
            isFavorite: false,
            tags: ["strategy"],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 9,
            publishedAt: Date().addingTimeInterval(-86_400 * 1),
            savedAt: Date().addingTimeInterval(-3_600 * 6),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: makeBlocks(
                title: "Aggregation Theory",
                paragraphs: [
                    ("paragraph", "The value chain for any given consumer market is divided into three parts: suppliers, distributors, and consumers. The best way to make outsize profits in any of these markets is to either gain a horizontal monopoly in one of the three parts or to integrate two of the parts such that you have a competitive advantage in delivering a vertical solution."),
                    ("paragraph", "In the pre-Internet era, the former depended on controlling distribution. Newspapers owned printing presses and delivery trucks; television networks controlled broadcast spectrum. Scarcity of distribution created durable moats."),
                    ("paragraph", "The Internet changed that fundamental constraint by reducing the marginal cost of distribution to zero. When distribution is free, competitive advantage shifts to whoever delivers the best user experience and aggregates demand directly."),
                    ("paragraph", "For independent writers, newsletters, and niche publications, that shift created a direct path to dedicated readers who intentionally curate their own quiet inbox rather than scrolling an algorithmic feed.")
                ]
            ),
            transcriptMetadata: nil,
            transcriptSegments: [],
            bodyCompleteness: .full
        )
    ]

    static let sampleSubscriptions: [FeedSubscriptionItem] = [
        FeedSubscriptionItem(
            id: "sub-1",
            feedURL: "https://simonwillison.net/atom/everything/",
            title: "Simon Willison's Weblog",
            siteDomain: "simonwillison.net",
            status: .active,
            lastErrorCode: nil,
            consecutiveFailures: 0,
            unreadInboxCount: 1
        ),
        FeedSubscriptionItem(
            id: "sub-2",
            feedURL: "https://stratechery.com/feed/",
            title: "Stratechery",
            siteDomain: "stratechery.com",
            status: .active,
            lastErrorCode: nil,
            consecutiveFailures: 0,
            unreadInboxCount: 1
        ),
        FeedSubscriptionItem(
            id: "sub-3",
            feedURL: "https://worksinprogress.co/feed.xml",
            title: "Works in Progress",
            siteDomain: "worksinprogress.co",
            status: .active,
            lastErrorCode: nil,
            consecutiveFailures: 0,
            unreadInboxCount: 0
        ),
        FeedSubscriptionItem(
            id: "sub-4",
            feedURL: "https://www.quantamagazine.org/feed/",
            title: "Quanta Magazine",
            siteDomain: "quantamagazine.org",
            status: .active,
            lastErrorCode: nil,
            consecutiveFailures: 0,
            unreadInboxCount: 0
        )
    ]
}
