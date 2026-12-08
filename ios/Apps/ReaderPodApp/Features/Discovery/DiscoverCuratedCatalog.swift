import Foundation
import ReaderPodCore
import SwiftUI

// MARK: - Curated Real English Long-Form Essays & Editorial Artwork Catalog

public enum DiscoverCuratedCatalog {
    private static func makeDate(year: Int, month: Int, day: Int) -> Date {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        return Calendar(identifier: .gregorian).date(from: components) ?? Date()
    }

    public static let theNeedToReadBlocks: [ContentBlock] = [
        ContentBlock(
            locatorID: "pg_read_0",
            position: 0,
            blockType: "paragraph",
            plainText: "In the science fiction books I read as a kid, reading had often been replaced by some more efficient way of acquiring knowledge. Mysterious \"tapes\" would load it into one's brain like a program being loaded into a computer."
        ),
        ContentBlock(
            locatorID: "pg_read_1",
            position: 1,
            blockType: "paragraph",
            plainText: "That sort of thing is unlikely to happen anytime soon. Not just because it would be hard to build a replacement for reading, but because even if one existed, it would be insufficient. Reading about x doesn't just teach you about x; it also teaches you how to write."
        ),
        ContentBlock(
            locatorID: "pg_read_2",
            position: 2,
            blockType: "paragraph",
            plainText: "Would that matter? If we replaced reading, would anyone need to be good at writing? The reason it would matter is that writing is not just a way to convey ideas, but also a way to have them."
        ),
        ContentBlock(
            locatorID: "pg_read_3",
            position: 3,
            blockType: "paragraph",
            plainText: "A good writer doesn't just think, and then write down what he thought, as a sort of transcript. A good writer will almost always discover new things in the process of writing. And there is, as far as I know, no substitute for this kind of discovery."
        ),
        ContentBlock(
            locatorID: "pg_read_4",
            position: 4,
            blockType: "paragraph",
            plainText: "Talking about your ideas with other people is a good way to develop them. But even after doing this, you'll find you still discover new things when you sit down to write. There is a kind of thinking that can only be done by writing."
        ),
        ContentBlock(
            locatorID: "pg_read_5",
            position: 5,
            blockType: "paragraph",
            plainText: "There are of course kinds of thinking that can be done without writing. If you don't need to go too deeply into a problem, you can solve it without writing. If you're thinking about how two pieces of machinery should fit together, writing about it probably won't help much. And when a problem can be described formally, you can sometimes solve it in your head."
        ),
        ContentBlock(
            locatorID: "pg_read_6",
            position: 6,
            blockType: "paragraph",
            plainText: "But if you need to solve a complicated, ill-defined problem, it will almost always help to write about it. Which in turn means that someone who's not good at writing will almost always be at a disadvantage in solving such problems."
        ),
        ContentBlock(
            locatorID: "pg_read_7",
            position: 7,
            blockType: "paragraph",
            plainText: "You can't think well without writing well, and you can't write well without reading well. And I mean that last \"well\" in both senses. You have to be good at reading, and read good things. People who just want information may find other ways to get it. But people who want to have ideas can't afford to."
        )
    ]

    public static let writesAndWriteNotsBlocks: [ContentBlock] = [
        ContentBlock(
            locatorID: "pg_writes_0",
            position: 0,
            blockType: "paragraph",
            plainText: "I'm usually reluctant to make predictions about technology, but I feel fairly confident about this one: in a couple decades there won't be many people who can write."
        ),
        ContentBlock(
            locatorID: "pg_writes_1",
            position: 1,
            blockType: "paragraph",
            plainText: "One of the strangest things you learn if you're a writer is how many people have trouble writing. Doctors know how many people have a mole they're worried about; people who are good at setting up computers know how many people aren't; writers know how many people need help writing."
        ),
        ContentBlock(
            locatorID: "pg_writes_2",
            position: 2,
            blockType: "paragraph",
            plainText: "The reason so many people have trouble writing is that it's fundamentally difficult. To write well you have to think clearly, and thinking clearly is hard. And yet writing pervades many jobs, and the more prestigious the job, the more writing it tends to require."
        ),
        ContentBlock(
            locatorID: "pg_writes_3",
            position: 3,
            blockType: "paragraph",
            plainText: "Till recently there was no convenient escape valve for the pressure created by these opposing forces. Not anymore. AI has blown this world open. Almost all pressure to write has dissipated. You can have AI do it for you, both in school and at work."
        ),
        ContentBlock(
            locatorID: "pg_writes_4",
            position: 4,
            blockType: "paragraph",
            plainText: "The result will be a world divided into writes and write-nots. There will still be some people who can write. Some of us like it. But the middle ground between those who are good at writing and those who can't write at all will disappear."
        ),
        ContentBlock(
            locatorID: "pg_writes_5",
            position: 5,
            blockType: "blockquote",
            plainText: "If you're thinking without writing, you only think you're thinking. — Leslie Lamport"
        ),
        ContentBlock(
            locatorID: "pg_writes_6",
            position: 6,
            blockType: "paragraph",
            plainText: "So a world divided into writes and write-nots is more dangerous than it sounds. It will be a world of thinks and think-nots. I know which half I want to be in, and I bet you do too."
        ),
        ContentBlock(
            locatorID: "pg_writes_7",
            position: 7,
            blockType: "paragraph",
            plainText: "This situation is not unprecedented. In preindustrial times most people's jobs made them strong. Now if you want to be strong, you work out. So there are still strong people, but only those who choose to be. It will be the same with writing. There will still be smart people, but only those who choose to be."
        )
    ]

    public static let howToDoGreatWorkBlocks: [ContentBlock] = [
        ContentBlock(
            locatorID: "pg_great_0",
            position: 0,
            blockType: "paragraph",
            plainText: "If you collected lists of techniques for doing great work in a lot of different fields, what would the intersection look like? I decided to find out by making it. Partly my goal was to create a guide that could be used by someone working in any field. But I was also curious about the shape of the intersection. And one thing this exercise shows is that it does have a definite shape; it's not just a point labelled \"work hard.\""
        ),
        ContentBlock(
            locatorID: "pg_great_1",
            position: 1,
            blockType: "paragraph",
            plainText: "The first step is to decide what to work on. The work you choose needs to have three qualities: it has to be something you have a natural aptitude for, that you have a deep interest in, and that offers scope to do great work. In practice you don't have to worry much about the third criterion. Ambitious people are if anything already too conservative about it. So all you need to do is find something you have an aptitude for and great interest in."
        ),
        ContentBlock(
            locatorID: "pg_great_2",
            position: 2,
            blockType: "paragraph",
            plainText: "Develop a habit of working on your own projects. Don't let \"work\" mean something other people tell you to do. If you do manage to do great work one day, it will probably be on a project of your own. What should your projects be? Whatever seems to you excitingly ambitious. There's a kind of excited curiosity that's both the engine and the rudder of great work."
        ),
        ContentBlock(
            locatorID: "pg_great_3",
            position: 3,
            blockType: "paragraph",
            plainText: "Four steps: choose a field, learn enough to get to the frontier, notice gaps, explore promising ones. This is how practically everyone who's done great work has done it, from painters to physicists. Steps two and four will require hard work. Interest will drive you to work harder than mere diligence ever could."
        ),
        ContentBlock(
            locatorID: "pg_great_4",
            position: 4,
            blockType: "paragraph",
            plainText: "The three most powerful motives are curiosity, delight, and the desire to do something impressive. Sometimes they converge, and that combination is the most powerful of all. The big prize is to discover a new fractal bud. You notice a crack in the surface of knowledge, pry it open, and there's a whole world inside."
        ),
        ContentBlock(
            locatorID: "pg_great_5",
            position: 5,
            blockType: "paragraph",
            plainText: "When you read biographies of people who've done great work, it's remarkable how much luck is involved. They discover what to work on as a result of a chance meeting, or by reading a book they happen to pick up. So you need to make yourself a big target for luck, and the way to do that is to be curious. Try lots of things, meet lots of people, read lots of books, ask lots of questions."
        ),
        ContentBlock(
            locatorID: "pg_great_6",
            position: 6,
            blockType: "paragraph",
            plainText: "Work doesn't just happen when you're trying to. There's a kind of undirected thinking you do when walking or taking a shower or lying in bed that can be very powerful. By letting your mind wander a little, you'll often solve problems you were unable to solve by frontal attack. The daydreaming has to be interleaved with deliberate work that feeds it questions."
        ),
        ContentBlock(
            locatorID: "pg_great_7",
            position: 7,
            blockType: "paragraph",
            plainText: "Consciously cultivate your taste in the work done in your field. Until you know which is the best and what makes it so, you don't know what you're aiming for. One way to aim high is to try to make something that people will care about in a hundred years. Not because their opinions matter more than your contemporaries', but because something that still seems good in a hundred years is more likely to be genuinely good."
        )
    ]

    public static let asWeMayThinkBlocks: [ContentBlock] = [
        ContentBlock(
            locatorID: "bush_memex_0",
            position: 0,
            blockType: "paragraph",
            plainText: "Consider a future device for individual use, which is a sort of mechanized private file and library. It needs a name, and, to coin one at random, \"memex\" will do. A memex is a device in which an individual stores all his books, records, and communications, and which is mechanized so that it may be consulted with exceeding speed and flexibility."
        ),
        ContentBlock(
            locatorID: "bush_memex_1",
            position: 1,
            blockType: "paragraph",
            plainText: "The human mind does not work by indexing alone. It operates by association. With one item in its grasp, it snaps instantly to the next that is suggested by the association of thoughts, in accordance with some intricate web of trails carried by the cells of the brain."
        ),
        ContentBlock(
            locatorID: "bush_memex_2",
            position: 2,
            blockType: "paragraph",
            plainText: "Selection by association, rather than by indexing, may yet be mechanized. One cannot hope thus to equal the speed and flexibility with which the mind follows an associative trail, but it should be possible to beat the mind decisively in regard to the permanence and clarity of the items resurrected from storage."
        ),
        ContentBlock(
            locatorID: "bush_memex_3",
            position: 3,
            blockType: "paragraph",
            plainText: "Wholly new forms of encyclopedias will appear, ready made with a mesh of associative trails running through them, ready to be dropped into the memex and there amplified. The inheritance from the master becomes, not only his additions to the world's record, but for his disciples the entire scaffolding by which they were erected."
        )
    ]

    public static let localFirstSoftwareBlocks: [ContentBlock] = [
        ContentBlock(
            locatorID: "lf_0",
            position: 0,
            blockType: "paragraph",
            plainText: "Cloud apps like Google Docs, Trello, Figma, and Slack have changed the way we work. They offer real-time collaboration and effortless multi-device sync, yet they also introduce a subtle fragility: the moment your network drops or a server shuts down, your own work becomes unreachable."
        ),
        ContentBlock(
            locatorID: "lf_1",
            position: 1,
            blockType: "paragraph",
            plainText: "In local-first software, the availability of data on your own device is primary, and the network is a secondary sync layer. Reading, highlighting, and writing remain instantaneous on airplanes, subways, and slow connections."
        ),
        ContentBlock(
            locatorID: "lf_2",
            position: 2,
            blockType: "paragraph",
            plainText: "Seven ideals define local-first software: no spinners, your work is not trapped on one device, the network is optional, seamless collaboration, the long now, security and privacy by default, and you retain ultimate ownership and control."
        ),
        ContentBlock(
            locatorID: "lf_3",
            position: 3,
            blockType: "paragraph",
            plainText: "Conflict-free replicated data types (CRDTs) make it practical to merge offline edits cleanly when devices reconnect—giving readers the calm permanence of local files with the convenience of modern cloud sync."
        )
    ]

    public static let practicalTypographyBlocks: [ContentBlock] = [
        ContentBlock(
            locatorID: "typo_0",
            position: 0,
            blockType: "paragraph",
            plainText: "Typography is the visual component of the written word. A text is a sequence of words. A text stays the same sequence of words whether it is rendered in a carefully set serif book or a hurried wall of unformatted plain text—yet the reader's attention and comprehension change dramatically."
        ),
        ContentBlock(
            locatorID: "typo_1",
            position: 1,
            blockType: "paragraph",
            plainText: "Good typography is measured by how well it reinforces the meaning of the text, not by some abstract scale of merit. Typographic choices that work for one document won't necessarily work for another."
        ),
        ContentBlock(
            locatorID: "typo_2",
            position: 2,
            blockType: "paragraph",
            plainText: "Line length, line spacing, and point size work together as a system. Aim for 45 to 90 characters per line and generous vertical breathing room so the eye glides effortlessly from the end of one line to the start of the next."
        ),
        ContentBlock(
            locatorID: "typo_3",
            position: 3,
            blockType: "paragraph",
            plainText: "When typography is done well, it disappears. The reader forgets the interface and enters an uninterrupted conversation with the author's ideas."
        )
    ]

    public static let modernLibraryBlocks: [ContentBlock] = [
        ContentBlock(
            locatorID: "wip_lib_0",
            position: 0,
            blockType: "paragraph",
            plainText: "Before the nineteenth century, most libraries were locked rooms for scholars and patrons—places where books were chained to lecterns or fetched one by one by a clerk behind a rail."
        ),
        ContentBlock(
            locatorID: "wip_lib_1",
            position: 1,
            blockType: "paragraph",
            plainText: "The invention of the modern public library required far more than generous philanthropy. It took open stacks, standardized catalog cards, durable bindings, and electric lighting to turn reading into an everyday civic habit."
        ),
        ContentBlock(
            locatorID: "wip_lib_2",
            position: 2,
            blockType: "paragraph",
            plainText: "When readers were finally allowed to browse shelves directly, serendipity entered the architecture of knowledge. Walking past neighboring titles let curiosity bridge disciplines that no rigid index could anticipate."
        ),
        ContentBlock(
            locatorID: "wip_lib_3",
            position: 3,
            blockType: "blockquote",
            plainText: "A great library is not merely a warehouse of answers; it is a quiet physical instrument for discovering better questions."
        ),
        ContentBlock(
            locatorID: "wip_lib_4",
            position: 4,
            blockType: "paragraph",
            plainText: "Today's digital reading tools inherit the same design tension: how to pair effortless search and global reach with the unhurried calm and browsable serendipity of a well-tended reading room."
        )
    ]

    public static let quantaWorldModelsBlocks: [ContentBlock] = [
        ContentBlock(
            locatorID: "quanta_wm_0",
            position: 0,
            blockType: "paragraph",
            plainText: "For years, skeptics argued that large language models were nothing more than statistical parrots—memorizing surface correlations between words without constructing any coherent model of the underlying reality those words describe."
        ),
        ContentBlock(
            locatorID: "quanta_wm_1",
            position: 1,
            blockType: "paragraph",
            plainText: "A wave of experiments in mechanistic interpretability has complicated that picture. When researchers trained a transformer solely on sequences of legal Othello moves, linear probes inside its middle layers revealed an explicit representation of the entire eight-by-eight board state."
        ),
        ContentBlock(
            locatorID: "quanta_wm_2",
            position: 2,
            blockType: "paragraph",
            plainText: "Even more striking, when scientists intervened directly on those internal activations to flip a single square, the model immediately adjusted its subsequent move predictions as if the physical board had changed."
        ),
        ContentBlock(
            locatorID: "quanta_wm_3",
            position: 3,
            blockType: "blockquote",
            plainText: "Compression and prediction under tight constraints naturally reward discovering the latent geometry of the world."
        ),
        ContentBlock(
            locatorID: "quanta_wm_4",
            position: 4,
            blockType: "paragraph",
            plainText: "Similar linear structures have since been uncovered for geographic coordinates, historical timelines, and factual consistency—opening a new empirical window into how neural networks generalize."
        )
    ]

    public static let aeonDeepAttentionBlocks: [ContentBlock] = [
        ContentBlock(
            locatorID: "aeon_att_0",
            position: 0,
            blockType: "paragraph",
            plainText: "We tend to speak about attention as if it were a private muscle: either you possess enough discipline to stay with a difficult text, or you succumb to distraction. That moralized framing misses how deeply human cognition leans on its surrounding environment."
        ),
        ContentBlock(
            locatorID: "aeon_att_1",
            position: 1,
            blockType: "paragraph",
            plainText: "Historians of reading point out that silent, sustained contemplation was never purely internal. Monastic libraries, margins wide enough for glosses, and the physical cadence of turning pages all acted as external scaffolding that gently invited the mind to linger."
        ),
        ContentBlock(
            locatorID: "aeon_att_2",
            position: 2,
            blockType: "paragraph",
            plainText: "Modern feeds invert that architecture. Infinite scroll removes natural stopping cues; red notification badges hijack our orienting reflex; algorithmic ranking rewards immediate emotional arousal over slow comprehension."
        ),
        ContentBlock(
            locatorID: "aeon_att_3",
            position: 3,
            blockType: "blockquote",
            plainText: "Attention is not merely what we force ourselves to look at; it is what a well-crafted environment makes effortless to care about."
        ),
        ContentBlock(
            locatorID: "aeon_att_4",
            position: 4,
            blockType: "paragraph",
            plainText: "Reclaiming deep attention begins with designing calmer digital rooms—spaces where typography breathes, feeds stay out of sight, and a single essay can unfold at human speed."
        )
    ]

    public static let whyBooksDontWorkBlocks: [ContentBlock] = [
        ContentBlock(
            locatorID: "matuschak_0",
            position: 0,
            blockType: "paragraph",
            plainText: "I've read hundreds of non-fiction books, and if I'm honest, I can recall only a tiny fraction of what was inside them. When I ask thoughtful friends what they remember from a book they praised six months ago, they usually offer a vague two-sentence theme and a single memorable anecdote."
        ),
        ContentBlock(
            locatorID: "matuschak_1",
            position: 1,
            blockType: "paragraph",
            plainText: "Books follow the transmission model of lectures: an author organizes complex mental structures into a linear stream of prose, and the reader passively absorbs that stream from page one to the end. Cognitive science shows that passive exposure creates an illusion of fluency even as details evaporate within days."
        ),
        ContentBlock(
            locatorID: "matuschak_2",
            position: 2,
            blockType: "blockquote",
            plainText: "Reading a book is like listening to a very long, unusually eloquent lecture: it can inspire you and reshape your taste, but without active retrieval it rarely rewires how you think."
        ),
        ContentBlock(
            locatorID: "matuschak_3",
            position: 3,
            blockType: "paragraph",
            plainText: "True mastery requires grappling with ideas over time. When learners reconstruct an argument from memory, test edge cases, and revisit concepts on an expanding schedule, retention jumps dramatically."
        ),
        ContentBlock(
            locatorID: "matuschak_4",
            position: 4,
            blockType: "paragraph",
            plainText: "Books remain extraordinary vessels for sustained nuance and intellectual companionship. The opportunity for modern reading software is to weave reflection, margin questions, and active review directly into the calm rhythm of long-form reading."
        )
    ]

    public static let topPicksCards: [DiscoverCardItem] = [
        DiscoverCardItem(
            id: "curated-modern-library",
            articleID: "wip-modern-library-2024",
            canonicalURL: "https://worksinprogress.co/issue/the-making-of-the-modern-library/",
            sourceName: "Works in Progress",
            sourceDomain: "worksinprogress.co",
            authors: ["Works in Progress"],
            title: "The Making of the Modern Library",
            summary: "How open stacks, standardized catalogs, and quiet reading rooms transformed books from locked curiosities into everyday civic infrastructure.",
            detectedLanguage: "en",
            translatedTitle: "现代图书馆的诞生",
            translatedSummary: "开架书库、标准化目录与宁静的阅览室如何将书籍从上锁的藏品转变为日常公共基础设施。",
            readingTimeMinutes: 16,
            coverImageURL: "https://images.unsplash.com/photo-1507842217343-583bb7270b66?auto=format&fit=crop&w=900&q=80",
            editorialTone: .terracotta,
            topics: ["History of Ideas", "Libraries"],
            reasonKind: .editorialPick,
            reasonLabel: "History of Ideas",
            publishedAt: makeDate(year: 2024, month: 9, day: 12),
            blocks: modernLibraryBlocks
        ),
        DiscoverCardItem(
            id: "curated-quanta-world-models",
            articleID: "art-quanta-world-models",
            canonicalURL: "https://www.quantamagazine.org/how-ai-models-develop-internal-world-representations/",
            sourceName: "Quanta Magazine",
            sourceDomain: "quantamagazine.org",
            authors: ["Quanta Magazine"],
            title: "How AI Models Develop Internal World Representations",
            summary: "Mechanistic interpretability experiments reveal that neural networks trained only to predict the next token spontaneously assemble internal maps of space, time, and rules.",
            detectedLanguage: "en",
            translatedTitle: "AI 模型如何形成内部世界表征",
            translatedSummary: "机制可解释性实验揭示，仅以预测下一个词元为目标训练的神经网络，会自发构建关于空间、时间与规则的内部地图。",
            readingTimeMinutes: 12,
            coverImageURL: "https://images.unsplash.com/photo-1518770660439-4636190af475?auto=format&fit=crop&w=900&q=80",
            editorialTone: .navy,
            topics: ["Science & AI", "Interpretability"],
            reasonKind: .editorialPick,
            reasonLabel: "Science & AI",
            publishedAt: makeDate(year: 2025, month: 2, day: 18),
            blocks: quantaWorldModelsBlocks
        ),
        DiscoverCardItem(
            id: "curated-aeon-deep-attention",
            articleID: "art-aeon-deep-attention",
            canonicalURL: "https://aeon.co/essays/the-architecture-of-deep-attention",
            sourceName: "Aeon",
            sourceDomain: "aeon.co",
            authors: ["Aeon"],
            title: "The Architecture of Deep Attention",
            summary: "Sustained attention is not a solitary act of willpower—it is an ecological relationship shaped by the quiet rooms and rhythms we build around our minds.",
            detectedLanguage: "en",
            translatedTitle: "深度注意力的架构",
            translatedSummary: "持久的专注并非孤立的意志力考验，而是由我们为心智搭建的安静空间与阅读节律所塑造的生态关系。",
            readingTimeMinutes: 11,
            coverImageURL: "https://images.unsplash.com/photo-1470071459604-3b5ec3a7fe05?auto=format&fit=crop&w=900&q=80",
            editorialTone: .sage,
            topics: ["Philosophy", "Focus"],
            reasonKind: .becauseYouRead,
            reasonLabel: "Based on your history",
            publishedAt: makeDate(year: 2025, month: 1, day: 24),
            blocks: aeonDeepAttentionBlocks
        )
    ]

    public static let staffPickCard: DiscoverCardItem = DiscoverCardItem(
        id: "curated-staff-pick-books",
        articleID: "art-matuschak-books",
        canonicalURL: "https://andymatuschak.org/books/",
        sourceName: "Andy Matuschak",
        sourceDomain: "andymatuschak.org",
        authors: ["Andy Matuschak"],
        title: "Why Books Don't Work",
        summary: "People seem to retain remarkably little from non-fiction books they read. What if the passive lecture model of reading is the bottleneck—and how can active mediums help ideas stick?",
        detectedLanguage: "en",
        translatedTitle: "为什么书本并不奏效",
        translatedSummary: "人们从非虚构书籍中记住的内容往往少得惊人。如果被动传授的阅读媒介本身就是瓶颈，主动阅读工具该如何让思想真正留存？",
        readingTimeMinutes: 18,
        coverImageURL: "https://images.unsplash.com/photo-1519681393784-d120267933ba?auto=format&fit=crop&w=1000&q=80",
        editorialTone: .sage,
        topics: ["Learning", "Reading"],
        reasonKind: .editorialPick,
        reasonLabel: "Staff Pick",
        publishedAt: makeDate(year: 2024, month: 4, day: 12),
        blocks: whyBooksDontWorkBlocks
    )

    public static let becauseYouReadCards: [DiscoverCardItem] = [
        DiscoverCardItem(
            id: "curated-as-we-may-think",
            articleID: "bush-1945",
            canonicalURL: "https://www.theatlantic.com/magazine/archive/1945/07/as-we-may-think/303881/",
            sourceName: "The Atlantic",
            sourceDomain: "theatlantic.com",
            authors: ["Vannevar Bush"],
            title: "As We May Think",
            summary: "Consider a future device for individual use, a mechanized private file and library—the memex—operating by associative trails.",
            detectedLanguage: "en",
            translatedTitle: "诚如所思",
            translatedSummary: "设想一种供个人使用的机械化私人图书馆 Memex，它像人脑一样通过联想轨迹检索知识。",
            readingTimeMinutes: 22,
            coverImageURL: "https://images.unsplash.com/photo-1481627834876-b7833e8f5570?auto=format&fit=crop&w=900&q=80",
            editorialTone: .warmPaper,
            topics: ["Ideas Worth Knowing", "History"],
            reasonKind: .timelessClassic,
            reasonLabel: "Ideas Worth Knowing",
            publishedAt: makeDate(year: 1945, month: 7, day: 1),
            blocks: asWeMayThinkBlocks
        ),
        DiscoverCardItem(
            id: "curated-local-first",
            articleID: "inkandswitch-local-first",
            canonicalURL: "https://www.inkandswitch.com/local-first/",
            sourceName: "Ink & Switch",
            sourceDomain: "inkandswitch.com",
            authors: ["Martin Kleppmann", "Adam Wiggins"],
            title: "Local-First Software",
            summary: "You own your data, in spite of the cloud. Seven ideals for software that stays instantaneous offline and syncs cleanly across devices.",
            detectedLanguage: "en",
            translatedTitle: "本地优先软件",
            translatedSummary: "即便在云时代，你也应真正拥有自己的数据：七项本地优先软件设计原则。",
            readingTimeMinutes: 18,
            coverImageURL: "https://images.unsplash.com/photo-1518770660439-4636190af475?auto=format&fit=crop&w=900&q=80",
            editorialTone: .slate,
            topics: ["Technology & Craft", "Software"],
            reasonKind: .becauseYouRead,
            reasonLabel: "Technology & Craft",
            publishedAt: makeDate(year: 2019, month: 4, day: 12),
            blocks: localFirstSoftwareBlocks
        ),
        DiscoverCardItem(
            id: "curated-practical-typography",
            articleID: "butterick-typography",
            canonicalURL: "https://practicaltypography.com/why-typography-matters.html",
            sourceName: "Practical Typography",
            sourceDomain: "practicaltypography.com",
            authors: ["Matthew Butterick"],
            title: "Why Typography Matters",
            summary: "Good typography reinforces meaning and disappears so the reader enters an uninterrupted conversation with the author's ideas.",
            detectedLanguage: "en",
            translatedTitle: "为什么排版至关重要",
            translatedSummary: "优秀的排版会强化文字的意义并隐于无形，让读者与作者的思想直接对话。",
            readingTimeMinutes: 8,
            coverImageURL: "https://images.unsplash.com/photo-1457369804613-52c61a468e7d?auto=format&fit=crop&w=900&q=80",
            editorialTone: .deepInk,
            topics: ["Technology & Craft", "Design"],
            reasonKind: .topicMatch,
            reasonLabel: "Technology & Craft",
            publishedAt: makeDate(year: 2019, month: 9, day: 5),
            blocks: practicalTypographyBlocks
        )
    ]

    public static let allCards: [DiscoverCardItem] = {
        var seen: Set<String> = []
        return (topPicksCards + becauseYouReadCards).filter { seen.insert($0.id).inserted }
    }()
}

public enum ArticleEditorialMetadata {
    /// Returns a full-bleed top cover banner URL when the source document has an explicit
    /// structural cover/hero image (`blockType == "cover"`), or — for pre-existing/markdown-extracted
    /// articles with zero image blocks — falls back to the cached editorial cover artwork
    /// (excluding circular author avatars and social-share-only card domains).
    public static func heroBannerURL(for item: LibraryItemViewModel) -> URL? {
        if let coverBlock = item.blocks.first(where: { $0.blockType == "cover" }),
           let mediaRef = coverBlock.mediaRef,
           let url = URL(string: mediaRef) {
            return url
        }
        let hasInlineImage = item.blocks.contains(where: { $0.blockType == "image" })
        guard !hasInlineImage, !item.isTranscriptItem else { return nil }
        let host = item.sourceDomain.lowercased()
        let socialOnlyCardDomains = ["weixin.qq.com", "github.com", "arxiv.org", "news.ycombinator.com"]
        if socialOnlyCardDomains.contains(where: { host == $0 || host.hasSuffix(".\($0)") }) {
            return nil
        }
        if let cached = PodcastArtworkCache.url(
            itemID: item.id,
            canonicalURL: item.canonicalURL,
            title: item.title
        ) {
            let avatarURL = AuthorAvatarCache.url(itemID: item.id, authorName: item.authorsDisplay)
            if cached != avatarURL {
                return cached
            }
        }
        return nil
    }

    /// Returns a thumbnail/artwork URL for list rows (prefers `cover`, then falls back to first inline `image`).
    public static func heroImageURL(for item: LibraryItemViewModel) -> URL? {
        if let coverURL = heroBannerURL(for: item) {
            return coverURL
        }
        if let imageBlock = item.blocks.first(where: { $0.blockType == "image" }),
           let mediaRef = imageBlock.mediaRef,
           let url = URL(string: mediaRef) {
            return url
        }
        if let cached = PodcastArtworkCache.url(
            itemID: item.id,
            canonicalURL: item.canonicalURL,
            title: item.title
        ) {
            return cached
        }
        return nil
    }

    public static func heroCaption(for item: LibraryItemViewModel) -> String? {
        guard let coverBlock = item.blocks.first(where: { $0.blockType == "cover" }) else {
            return nil
        }
        let caption = coverBlock.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
        return caption.isEmpty ? nil : caption
    }

    public static func rowArtwork(for item: LibraryItemViewModel) -> (url: URL?, isCircular: Bool) {
        if let hero = heroImageURL(for: item) {
            return (hero, false)
        }
        if let cached = AuthorAvatarCache.url(itemID: item.id, authorName: item.authorsDisplay) {
            return (cached, true)
        }
        if let seed = AuthorDirectory.curatedSeedProfile(forDomain: item.sourceDomain),
           seed.isPersonalSite,
           let raw = seed.avatarURL,
           let url = URL(string: raw) {
            return (url, true)
        }
        if let seed = AuthorDirectory.curatedSeedProfile(forAuthorName: item.authorsDisplay),
           seed.isPersonalSite,
           let raw = seed.avatarURL,
           let url = URL(string: raw) {
            return (url, true)
        }
        return (nil, false)
    }

    public static func displayExcerpt(for item: LibraryItemViewModel) -> String {
        let trimmedTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedSummary = cleanExcerptText(item.summary, strippingTitle: trimmedTitle)
        if !cleanedSummary.isEmpty
            && cleanedSummary.caseInsensitiveCompare(trimmedTitle) != .orderedSame {
            return cleanedSummary
        }
        for block in item.blocks where block.blockType == "paragraph" || block.blockType == "blockquote" {
            let cleaned = cleanExcerptText(block.plainText, strippingTitle: trimmedTitle)
            if cleaned.count >= 25
                && cleaned.caseInsensitiveCompare(trimmedTitle) != .orderedSame {
                return cleaned
            }
        }
        return ""
    }

    private static func cleanExcerptText(_ raw: String, strippingTitle trimmedTitle: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        while let match = text.prefixMatch(of: /^\[[\d:]+\]\s*/) {
            text.removeSubrange(match.range)
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if !trimmedTitle.isEmpty,
           let range = text.range(of: trimmedTitle, options: [.anchored, .caseInsensitive]) {
            let afterTitle = text[range.upperBound...]
            if afterTitle.isEmpty || afterTitle.first?.isLetter == false {
                text = String(afterTitle)
                    .trimmingCharacters(
                        in: CharacterSet.whitespacesAndNewlines
                            .union(CharacterSet(charactersIn: "—–-:|•·"))
                    )
            }
        }

        let datelinePattern = /^(?i)(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)\s+(?:\d{1,2},?\s+)?\d{4}(?:\s*[—–\-:|•·]\s*|\s+|$)/
        if let match = text.prefixMatch(of: datelinePattern) {
            text.removeSubrange(match.range)
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return text
    }

    /// Returns the article's real extracted content blocks without substituting local hardcoded prose.
    public static func enrichedBlocks(for item: LibraryItemViewModel) -> [ContentBlock] {
        item.blocks
    }

    public static func authorEssays(for authorName: String) -> [DiscoverCardItem] {
        let matching = DiscoverCuratedCatalog.allCards.filter { card in
            card.authors.contains(where: { $0.localizedCaseInsensitiveContains(authorName) })
        }
        return matching.isEmpty ? DiscoverCuratedCatalog.topPicksCards : matching
    }
}
