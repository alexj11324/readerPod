import MarkdownUI
import ReaderPodCore
@testable import ReaderPod
import SwiftUI
import UIKit
import XCTest

/// Uber-style deterministic Core UI Snapshot & Contract Regression Test Suite.
///
/// Renders critical SwiftUI components at iPhone 16 Pro width (`393pt`) via `UIHostingController`,
/// verifying non-empty dimensions, non-blank pixel variance (proving views never collapse or render blank),
/// and perceptual pixel diff (`<= 1%`) against golden PNGs in `ios/Tests/__Snapshots__/`.
///
/// Run with `RECORD_SNAPSHOTS=1` to record or intentionally update reference snapshots.
@MainActor
final class ReaderPodSnapshotTests: XCTestCase {
    func testSpeechSettingsDoesNotAdvertiseRetiredOrUnverifiedRoutes() throws {
        let bundled = SpeechModelRegistry.fallback.models
        XCTAssertTrue(SpeechModelSettingsPresentation.visibleModels(bundled).isEmpty)
        let sample = try XCTUnwrap(bundled.first { $0.operation == .stt })
        func model(provider: String, state: String, routes: Bool, op: String = "stt") throws -> SpeechModel {
            let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(sample)) as? [String: Any])
            let body = raw.merging(["provider": provider, "readiness": state, "canRoute": routes, "operation": op]) { _, latest in latest }
            return try JSONDecoder().decode(SpeechModel.self, from: JSONSerialization.data(withJSONObject: body))
        }
        let ready = try model(provider: "verified-fixture", state: "ready", routes: true)
        let retired = try model(provider: "runpod", state: "ready", routes: true)
        let unverified = try model(provider: "verified-fixture", state: "unverified", routes: false)
        let denied = try model(provider: "verified-fixture", state: "ready", routes: false)
        let narration = try model(provider: "verified-fixture", state: "ready", routes: true, op: "tts")
        XCTAssertEqual(SpeechModelSettingsPresentation.visibleModels(
            bundled + [retired, unverified, ready, denied, narration]), [ready])
    }

    private let iPhone16ProWidth: CGFloat = 393
    private let iPhone16ProHeight: CGFloat = 852
    private let iPadWidth: CGFloat = 820
    private let iPadHeight: CGFloat = 1180
    private let snapshotScale: CGFloat = 2.0
    private let maxAllowedPixelDiffRatio: Double = 0.01

    private struct SnapshotTraitConfiguration {
        let suffix: String
        let size: CGSize
        let colorScheme: ColorScheme
        let dynamicTypeSize: DynamicTypeSize
        let uiContentSizeCategory: UIContentSizeCategory
        let horizontalSizeClass: UserInterfaceSizeClass
        let uiHorizontalSizeClass: UIUserInterfaceSizeClass

        var readerTheme: ReaderPod.ReaderTheme {
            colorScheme == .dark ? .dark : .paper
        }
    }

    private var defaultIPhoneLightTrait: SnapshotTraitConfiguration {
        SnapshotTraitConfiguration(
            suffix: "iPhone_Light_Default",
            size: CGSize(width: iPhone16ProWidth, height: iPhone16ProHeight),
            colorScheme: .light,
            dynamicTypeSize: .large,
            uiContentSizeCategory: .large,
            horizontalSizeClass: .compact,
            uiHorizontalSizeClass: .compact
        )
    }

    private var multiTraitMatrix: [SnapshotTraitConfiguration] {
        [
            defaultIPhoneLightTrait,
            SnapshotTraitConfiguration(
                suffix: "iPhone_Dark_Default",
                size: CGSize(width: iPhone16ProWidth, height: iPhone16ProHeight),
                colorScheme: .dark,
                dynamicTypeSize: .large,
                uiContentSizeCategory: .large,
                horizontalSizeClass: .compact,
                uiHorizontalSizeClass: .compact
            ),
            SnapshotTraitConfiguration(
                suffix: "iPhone_Light_AX3",
                size: CGSize(width: iPhone16ProWidth, height: iPhone16ProHeight),
                colorScheme: .light,
                dynamicTypeSize: .accessibility3,
                uiContentSizeCategory: .accessibilityExtraExtraExtraLarge,
                horizontalSizeClass: .compact,
                uiHorizontalSizeClass: .compact
            ),
            SnapshotTraitConfiguration(
                suffix: "iPad_Light_Default",
                size: CGSize(width: iPadWidth, height: iPadHeight),
                colorScheme: .light,
                dynamicTypeSize: .large,
                uiContentSizeCategory: .large,
                horizontalSizeClass: .regular,
                uiHorizontalSizeClass: .regular
            ),
            SnapshotTraitConfiguration(
                suffix: "iPad_Dark_AX3",
                size: CGSize(width: iPadWidth, height: iPadHeight),
                colorScheme: .dark,
                dynamicTypeSize: .accessibility3,
                uiContentSizeCategory: .accessibilityExtraExtraExtraLarge,
                horizontalSizeClass: .regular,
                uiHorizontalSizeClass: .regular
            )
        ]
    }

    // MARK: - 1. PaywallPreviewHandoffSection (03G.01)

    func testPaywallPreviewHandoffSectionSnapshot() throws {
        let previewBlocks = [
            ContentBlock(
                locatorID: "p-1",
                position: 0,
                blockType: "paragraph",
                plainText: "Across the Mediterranean and the American Southwest, urban planners are redesigning shaded corridors and reflective streets to keep neighborhoods livable during multi-week heat domes."
            ),
            ContentBlock(
                locatorID: "p-2",
                position: 1,
                blockType: "paragraph",
                plainText: "Early pilot blocks recorded surface temperatures up to twelve degrees cooler at dusk, reshaping how municipal bond budgets prioritize tree canopy alongside transit."
            )
        ]

        let item = makeSampleLibraryItem(
            id: "snap-paywall-preview",
            canonicalURL: "https://www.nytimes.com/2026/01/15/climate/cities-extreme-heat.html",
            sourceDomain: "www.nytimes.com",
            title: "How Cities Rebuild After Extreme Heat",
            authors: ["Jane Doe"],
            accessState: .paywallPreview,
            blocks: previewBlocks
        )

        var appearance = ReaderAppearanceSettings()
        appearance.theme = .paper
        appearance.fontSize = 18

        let view = PaywallPreviewHandoffSection(
            item: item,
            previewBlocks: previewBlocks,
            appearance: appearance,
            theme: .paper,
            onOpenOriginal: {},
            onArchive: {},
            onRemoveFromQueue: {}
        )
        .padding(.horizontal, 20)
        .padding(.vertical, 24)
        .background(Color(uiColor: .systemBackground))

        let image = try renderAndAssertSnapshot(
            view,
            named: "03G01_PaywallPreviewHandoffSection",
            minHeight: 280
        )
        XCTAssertGreaterThanOrEqual(image.size.height, 280)
    }

    // MARK: - 2. PaywallDirectHandoffView (03G.02)

    func testPaywallDirectHandoffViewSnapshot() throws {
        let item = makeSampleLibraryItem(
            id: "snap-paywall-direct",
            canonicalURL: "https://www.wsj.com/tech/global-semiconductor-supply-chain",
            sourceDomain: "www.wsj.com",
            title: "Inside the Global Semiconductor Supply Chain",
            authors: ["Alex Smith"],
            accessState: .paywallPreview,
            blocks: []
        )

        let view = PaywallDirectHandoffView(
            item: item,
            theme: .paper,
            onOpenOriginal: {},
            onKeepInQueue: {}
        )
        .padding(.horizontal, 20)
        .padding(.vertical, 24)
        .background(Color(uiColor: .systemBackground))

        let image = try renderAndAssertSnapshot(
            view,
            named: "03G02_PaywallDirectHandoffView",
            minHeight: 280
        )
        XCTAssertGreaterThanOrEqual(image.size.height, 280)
    }

    // MARK: - 3. ArticleHeroBannerView + FixedAspectImage Cached Immediate Render

    func testArticleHeroBannerCachedImageRendersImmediatelySnapshot() throws {
        let heroURL = try XCTUnwrap(URL(string: "https://cdn.readerpod.test/snapshots/hero-harbor.png"))
        let syntheticHero = makeDeterministicHeroImage(size: CGSize(width: 600, height: 360))
        RemoteImageCache.shared.seedMemoryCache(syntheticHero, for: heroURL)

        XCTAssertNotNil(
            RemoteImageCache.shared.cachedImage(for: heroURL),
            "Seeded image must be synchronously available in RemoteImageCache for Frame-0 rendering."
        )

        let view = ArticleHeroBannerView(
            url: heroURL,
            caption: "Archival photograph of the harbor at dawn.",
            theme: .paper,
            horizontalPadding: 20
        )
        .padding(.vertical, 16)
        .background(Color(uiColor: .systemBackground))

        let image = try renderAndAssertSnapshot(
            view,
            named: "03A_ArticleHeroBannerCached",
            minHeight: 240
        )

        // Verify the hero banner region (top 230pt) rendered the colorful synthetic image,
        // NOT a blank or solid-gray placeholder.
        let cgImage = try XCTUnwrap(image.cgImage)
        let heroRegionVariance = try computePixelLuminanceStdDev(
            in: cgImage,
            cropRect: CGRect(
                x: 0,
                y: Int(16 * snapshotScale),
                width: cgImage.width,
                height: min(cgImage.height - Int(16 * snapshotScale), Int(220 * snapshotScale))
            )
        )
        XCTAssertGreaterThan(
            heroRegionVariance,
            18.0,
            "Hero image region must display cached pixel variance immediately with zero placeholder collapse."
        )
    }

    // MARK: - 4. FolioMarkdownNormalizer + MarkdownUI CJK Bold

    func testFolioMarkdownNormalizerCJKBoldSnapshot() throws {
        let raw = "让**“Roof Koreans”**成为洛杉矶历史记忆中的关键符号，同时**「城堡法」**也引发讨论。"
        let normalized = FolioMarkdownNormalizer.normalizeCJKMarkdownEmphasis(raw)

        XCTAssertTrue(
            normalized.contains("\u{200B}"),
            "FolioMarkdownNormalizer must insert zero-width space around punctuation inside CJK bold delimiters."
        )

        // Verify CommonMark parser produces clean bold text with ZERO raw `**` tokens.
        let attributed = try AttributedString(
            markdown: normalized,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        )
        let plainRendered = String(attributed.characters).replacingOccurrences(of: "\u{200B}", with: "")
        XCTAssertFalse(
            plainRendered.contains("**"),
            "Rendered CJK bold text must contain zero raw '**' markers; got: \(plainRendered)"
        )
        XCTAssertTrue(
            plainRendered.contains("让“Roof Koreans”成为"),
            "Rendered CJK bold text must preserve the exact phrase; got: \(plainRendered)"
        )

        let view = VStack(alignment: .leading, spacing: 12) {
            Markdown(normalized)
                .markdownTextStyle(\.text) {
                    FontSize(18)
                }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background(Color(uiColor: .systemBackground))

        _ = try renderAndAssertSnapshot(
            view,
            named: "03A_CJKBoldMarkdownUI",
            minHeight: 72
        )
    }

    // MARK: - 5. P1-1 Multi-Trait Matrix (Light + Dark + AX3 + iPhone 393x852 + iPad 820x1180)

    func testPaywallPreviewHandoffSectionMultiTraitMatrix() throws {
        let previewBlocks = [
            ContentBlock(
                locatorID: "p-1",
                position: 0,
                blockType: "paragraph",
                plainText: "Across the Mediterranean and the American Southwest, urban planners are redesigning shaded corridors and reflective streets to keep neighborhoods livable during multi-week heat domes."
            ),
            ContentBlock(
                locatorID: "p-2",
                position: 1,
                blockType: "paragraph",
                plainText: "Early pilot blocks recorded surface temperatures up to twelve degrees cooler at dusk, reshaping how municipal bond budgets prioritize tree canopy alongside transit."
            )
        ]

        let item = makeSampleLibraryItem(
            id: "snap-paywall-preview-matrix",
            canonicalURL: "https://www.nytimes.com/2026/01/15/climate/cities-extreme-heat.html",
            sourceDomain: "www.nytimes.com",
            title: "How Cities Rebuild After Extreme Heat",
            authors: ["Jane Doe"],
            accessState: .paywallPreview,
            blocks: previewBlocks
        )

        for trait in multiTraitMatrix {
            var appearance = ReaderAppearanceSettings()
            appearance.theme = trait.readerTheme
            appearance.fontSize = 18

            let view = PaywallPreviewHandoffSection(
                item: item,
                previewBlocks: previewBlocks,
                appearance: appearance,
                theme: trait.readerTheme,
                onOpenOriginal: {},
                onArchive: {},
                onRemoveFromQueue: {}
            )
            .padding(.horizontal, 20)
            .padding(.vertical, 24)
            .background(Color(uiColor: .systemBackground))

            let image = try renderAndAssertSnapshot(
                view,
                named: "Matrix_PaywallPreviewHandoffSection_\(trait.suffix)",
                minHeight: 280,
                trait: trait
            )
            XCTAssertGreaterThanOrEqual(image.size.height, 280)
        }
    }

    func testPaywallDirectHandoffViewMultiTraitMatrix() throws {
        let item = makeSampleLibraryItem(
            id: "snap-paywall-direct-matrix",
            canonicalURL: "https://www.wsj.com/tech/global-semiconductor-supply-chain",
            sourceDomain: "www.wsj.com",
            title: "Inside the Global Semiconductor Supply Chain",
            authors: ["Alex Smith"],
            accessState: .paywallPreview,
            blocks: []
        )

        for trait in multiTraitMatrix {
            let view = PaywallDirectHandoffView(
                item: item,
                theme: trait.readerTheme,
                onOpenOriginal: {},
                onKeepInQueue: {}
            )
            .padding(.horizontal, 20)
            .padding(.vertical, 24)
            .background(Color(uiColor: .systemBackground))

            let image = try renderAndAssertSnapshot(
                view,
                named: "Matrix_PaywallDirectHandoffView_\(trait.suffix)",
                minHeight: 280,
                trait: trait
            )
            XCTAssertGreaterThanOrEqual(image.size.height, 280)
        }
    }

    func testArticleHeroBannerViewMultiTraitMatrix() throws {
        let heroURL = try XCTUnwrap(URL(string: "https://cdn.readerpod.test/snapshots/hero-harbor-matrix.png"))
        let syntheticHero = makeDeterministicHeroImage(size: CGSize(width: 820, height: 460))
        RemoteImageCache.shared.seedMemoryCache(syntheticHero, for: heroURL)

        for trait in multiTraitMatrix {
            let view = ArticleHeroBannerView(
                url: heroURL,
                caption: "Archival photograph of the harbor at dawn.",
                theme: trait.readerTheme,
                horizontalPadding: 20
            )
            .padding(.vertical, 16)
            .background(Color(uiColor: .systemBackground))

            let image = try renderAndAssertSnapshot(
                view,
                named: "Matrix_ArticleHeroBannerView_\(trait.suffix)",
                minHeight: 240,
                trait: trait
            )
            XCTAssertGreaterThanOrEqual(image.size.height, 240)
        }
    }

    func testFolioSheetViewCJKMarkdownMultiTraitMatrix() throws {
        let blocks = [
            ContentBlock(
                locatorID: "p-1",
                position: 0,
                blockType: "paragraph",
                plainText: "In 1992, shopkeepers in Los Angeles became an enduring historical symbol while debates over self-defense statutes reshaped urban policy."
            )
        ]
        let item = makeSampleLibraryItem(
            id: "snap-folio-cjk-matrix",
            canonicalURL: "https://example.com/essays/la-history-cjk",
            sourceDomain: "example.com",
            title: "洛杉矶历史记忆与城市治理",
            authors: ["Jane Doe"],
            accessState: .publicFull,
            blocks: blocks
        )

        let database = try ReaderPodDatabase.inMemory()
        let store = ReaderPodAppStore(
            database: database,
            seedItems: [item],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        store.languagePreferences.preferredReadLanguage = .zhHans

        let rawCJKSummary = "这篇文章梳理了**“Roof Koreans”**成为历史记忆关键符号的背景，并讨论**「城堡法」**在现代城市治理中的争议。"
        let normalizedSummary = FolioMarkdownNormalizer.normalizeCJKMarkdownEmphasis(rawCJKSummary)
        ArticleAISummaryCache.shared.set(
            ArticleAISummaryCache.CachedSummary(
                text: normalizedSummary,
                updatedAt: Date(timeIntervalSince1970: 1_735_689_600)
            ),
            for: item,
            language: .zhHans
        )

        for trait in multiTraitMatrix {
            let view = FolioSheetView(
                item: item,
                store: store,
                selectedBlock: blocks.first,
                initialPrompt: nil,
                onJumpToLocator: { _ in }
            )

            let image = try renderAndAssertSnapshot(
                view,
                named: "Matrix_FolioSheetView_CJK_\(trait.suffix)",
                minHeight: 420,
                trait: trait
            )
            XCTAssertGreaterThanOrEqual(image.size.height, 420)
        }
    }

    // MARK: - Snapshot Harness

    @discardableResult
    private func renderAndAssertSnapshot<V: View>(
        _ view: V,
        named name: String,
        minHeight: CGFloat,
        colorScheme: ColorScheme = .light,
        trait: SnapshotTraitConfiguration? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> UIImage {
        let resolvedTrait = trait ?? SnapshotTraitConfiguration(
            suffix: "default",
            size: CGSize(width: iPhone16ProWidth, height: iPhone16ProHeight),
            colorScheme: colorScheme,
            dynamicTypeSize: .large,
            uiContentSizeCategory: .large,
            horizontalSizeClass: .compact,
            uiHorizontalSizeClass: .compact
        )
        let image = try renderSwiftUIView(view, minHeight: minHeight, trait: resolvedTrait)
        let cgImage = try XCTUnwrap(image.cgImage, "Rendered snapshot CGImage must not be nil.", file: file, line: line)

        let expectedPixelWidth = Int(resolvedTrait.size.width * snapshotScale)
        XCTAssertEqual(
            cgImage.width,
            expectedPixelWidth,
            "Snapshot width must match target width (\(expectedPixelWidth)px @2x).",
            file: file,
            line: line
        )
        XCTAssertGreaterThanOrEqual(
            cgImage.height,
            Int(minHeight * snapshotScale),
            "Snapshot height collapsed below minimum threshold.",
            file: file,
            line: line
        )

        let stdDev = try computePixelLuminanceStdDev(in: cgImage)
        XCTAssertGreaterThan(
            stdDev,
            4.0,
            "Rendered snapshot appears blank or flat (luminance stdDev=\(stdDev)).",
            file: file,
            line: line
        )

        let snapshotURL = snapshotFileURL(named: name, testFile: file)
        let shouldRecord = ProcessInfo.processInfo.environment["RECORD_SNAPSHOTS"] == "1"

        if shouldRecord {
            try FileManager.default.createDirectory(
                at: snapshotURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let pngData = try XCTUnwrap(image.pngData(), "Failed to encode snapshot PNG.", file: file, line: line)
            try pngData.write(to: snapshotURL, options: .atomic)
            return image
        }

        if FileManager.default.fileExists(atPath: snapshotURL.path) {
            let referenceData = try Data(contentsOf: snapshotURL)
            let referenceImage = try XCTUnwrap(UIImage(data: referenceData), "Failed to decode reference snapshot PNG.", file: file, line: line)
            let referenceCG = try XCTUnwrap(referenceImage.cgImage, "Reference snapshot CGImage nil.", file: file, line: line)

            let diffRatio = try computePerceptualDiffRatio(actual: cgImage, reference: referenceCG)
            XCTAssertLessThanOrEqual(
                diffRatio,
                maxAllowedPixelDiffRatio,
                "Snapshot '\(name)' drifted by \(String(format: "%.2f", diffRatio * 100))% (max allowed: \(String(format: "%.2f", maxAllowedPixelDiffRatio * 100))%). Re-run with RECORD_SNAPSHOTS=1 if intentional.",
                file: file,
                line: line
            )
        }

        return image
    }

    private func renderSwiftUIView<V: View>(
        _ view: V,
        minHeight: CGFloat,
        trait: SnapshotTraitConfiguration
    ) throws -> UIImage {
        let width = trait.size.width
        let hosting = UIHostingController(
            rootView: view
                .frame(width: width)
                .environment(\.colorScheme, trait.colorScheme)
                .environment(\.dynamicTypeSize, trait.dynamicTypeSize)
                .environment(\.horizontalSizeClass, trait.horizontalSizeClass)
        )
        hosting.overrideUserInterfaceStyle = trait.colorScheme == .dark ? .dark : .light
        hosting.traitOverrides.preferredContentSizeCategory = trait.uiContentSizeCategory
        hosting.traitOverrides.horizontalSizeClass = trait.uiHorizontalSizeClass
        hosting.view.backgroundColor = .systemBackground

        let measured = hosting.sizeThatFits(
            in: CGSize(width: width, height: .greatestFiniteMagnitude)
        )
        let targetHeight = min(trait.size.height, max(minHeight, ceil(measured.height)))
        let targetSize = CGSize(width: width, height: targetHeight)

        let window = UIWindow(frame: CGRect(origin: .zero, size: targetSize))
        window.overrideUserInterfaceStyle = trait.colorScheme == .dark ? .dark : .light
        window.traitOverrides.preferredContentSizeCategory = trait.uiContentSizeCategory
        window.traitOverrides.horizontalSizeClass = trait.uiHorizontalSizeClass
        window.rootViewController = hosting
        window.makeKeyAndVisible()

        hosting.view.frame = CGRect(origin: .zero, size: targetSize)
        hosting.view.setNeedsLayout()
        hosting.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let format = UIGraphicsImageRendererFormat()
        format.scale = snapshotScale
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let image = renderer.image { _ in
            hosting.view.drawHierarchy(in: hosting.view.bounds, afterScreenUpdates: true)
        }

        window.isHidden = true
        window.rootViewController = nil
        return image
    }

    private func snapshotFileURL(named name: String, testFile: StaticString) -> URL {
        let testFileURL = URL(fileURLWithPath: "\(testFile)")
        return testFileURL
            .deletingLastPathComponent()
            .appendingPathComponent("__Snapshots__", isDirectory: true)
            .appendingPathComponent("\(name).png")
    }

    private func makeDeterministicHeroImage(size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { context in
            let cg = context.cgContext
            let colors = [
                UIColor(red: 0.12, green: 0.28, blue: 0.48, alpha: 1.0).cgColor,
                UIColor(red: 0.85, green: 0.45, blue: 0.24, alpha: 1.0).cgColor,
                UIColor(red: 0.96, green: 0.84, blue: 0.56, alpha: 1.0).cgColor
            ] as CFArray
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors,
                locations: [0.0, 0.55, 1.0]
            ) {
                cg.drawLinearGradient(
                    gradient,
                    start: .zero,
                    end: CGPoint(x: size.width, y: size.height),
                    options: []
                )
            }
            UIColor(red: 0.08, green: 0.14, blue: 0.22, alpha: 0.85).setFill()
            cg.fill(CGRect(x: 0, y: size.height * 0.65, width: size.width, height: size.height * 0.35))
            UIColor.white.withAlphaComponent(0.9).setFill()
            cg.fillEllipse(in: CGRect(x: size.width * 0.65, y: size.height * 0.18, width: 64, height: 64))
        }
    }

    private func makeSampleLibraryItem(
        id: String,
        canonicalURL: String,
        sourceDomain: String,
        title: String,
        authors: [String],
        accessState: AccessState,
        blocks: [ContentBlock]
    ) -> LibraryItemViewModel {
        let fixedDate = Date(timeIntervalSince1970: 1_735_689_600) // 2025-01-01T00:00:00Z
        return LibraryItemViewModel(
            id: id,
            articleID: "article-\(id)",
            sourceType: .web,
            canonicalURL: canonicalURL,
            sourceDomain: sourceDomain,
            title: title,
            authors: authors,
            summary: blocks.first?.plainText ?? "",
            state: .queue,
            queueOrder: 1.0,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: accessState,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 6,
            publishedAt: fixedDate,
            savedAt: fixedDate,
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: blocks,
            transcriptMetadata: nil,
            transcriptSegments: []
        )
    }

    private func rgbaBytes(for cgImage: CGImage) throws -> [UInt8] {
        let width = cgImage.width
        let height = cgImage.height
        let bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * height)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let context = CGContext(
            data: &buffer,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw NSError(domain: "ReaderPodSnapshotTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unable to create RGBA CGContext."])
        }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }

    private func computePixelLuminanceStdDev(in cgImage: CGImage, cropRect: CGRect? = nil) throws -> Double {
        let targetImage: CGImage
        if let cropRect, let cropped = cgImage.cropping(to: cropRect) {
            targetImage = cropped
        } else {
            targetImage = cgImage
        }

        let bytes = try rgbaBytes(for: targetImage)
        let pixelCount = targetImage.width * targetImage.height
        guard pixelCount > 0 else { return 0 }

        var sum: Double = 0
        var sumSquares: Double = 0
        let stride = 4
        var idx = 0
        while idx + 2 < bytes.count {
            let r = Double(bytes[idx])
            let g = Double(bytes[idx + 1])
            let b = Double(bytes[idx + 2])
            let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
            sum += luma
            sumSquares += luma * luma
            idx += stride
        }

        let mean = sum / Double(pixelCount)
        let variance = max(0, (sumSquares / Double(pixelCount)) - (mean * mean))
        return sqrt(variance)
    }

    private func computePerceptualDiffRatio(actual: CGImage, reference: CGImage) throws -> Double {
        guard actual.width == reference.width, actual.height == reference.height else {
            return 1.0
        }
        let actualBytes = try rgbaBytes(for: actual)
        let refBytes = try rgbaBytes(for: reference)
        let totalPixels = actual.width * actual.height
        guard totalPixels > 0 else { return 0 }

        let channelThreshold: Int = 8
        var diffPixels = 0
        var idx = 0
        while idx + 2 < actualBytes.count {
            let dr = abs(Int(actualBytes[idx]) - Int(refBytes[idx]))
            let dg = abs(Int(actualBytes[idx + 1]) - Int(refBytes[idx + 1]))
            let db = abs(Int(actualBytes[idx + 2]) - Int(refBytes[idx + 2]))
            if max(dr, max(dg, db)) > channelThreshold {
                diffPixels += 1
            }
            idx += 4
        }
        return Double(diffPixels) / Double(totalPixels)
    }

    // MARK: - Table Block Skip & Indexed Annotation Count Regressions

    func testTableBlocksAreSkippedByTTSAndTranslationAndLanguageDetection() {
        let proseBlock = ContentBlock(
            locatorID: "blk_prose_1",
            position: 0,
            blockType: "paragraph",
            plainText: "Apple Silicon unified memory reduces copy overhead between CPU and GPU."
        )
        let tableBlock = ContentBlock(
            locatorID: "blk_table_1",
            position: 1,
            blockType: "table",
            plainText: "| 模型名称 | 吞吐性能 | 平均延迟 | 综合评分 |\n| --- | ---: | ---: | ---: |\n| 统一内存架构方案一 | 每秒处理两百个样本 | 十四毫秒 | 非常优秀 |\n| 统一内存架构方案二 | 每秒处理三百个样本 | 九毫秒 | 极其出色 |"
        )
        let blocks = [proseBlock, tableBlock]

        // 1. TTS spokenBlocks must exclude table blocks so pipe markup is never read aloud.
        let spoken = AudioPlayerController.filterSpokenBlocks(blocks)
        XCTAssertEqual(spoken.map(\.locatorID), ["blk_prose_1"])

        // 2. Translation eligibility & passthrough helpers must skip table blocks.
        XCTAssertTrue(LiveTranslationCache.isTranslatableBlock(proseBlock))
        XCTAssertFalse(LiveTranslationCache.isTranslatableBlock(tableBlock))
        XCTAssertNil(LiveTranslationCache.shared.translatedText(for: tableBlock, targetLanguage: .zhHans, scope: .current(articleID: "table", contentVersion: 1)))
        XCTAssertNil(LiveTranslationCache.shared.committedTranslatedText(for: tableBlock, targetLanguage: .zhHans, scope: .current(articleID: "table", contentVersion: 1)))
        XCTAssertEqual(
            ArticleTranslationHelper.translatedText(for: tableBlock, targetLanguage: .zhHans),
            tableBlock.plainText
        )

        // 3. Offline language detection must ignore table blocks when sampling prose.
        let detected = LanguagePreferences.detectArticleLanguage(
            title: "",
            blocks: [tableBlock, proseBlock]
        )
        XCTAssertEqual(detected, "en")
    }

    func testStoreAnnotationCountIndexMatchesItemAndArticleIDs() throws {
        let item = makeSampleLibraryItem(
            id: "item-indexed-count-1",
            canonicalURL: "https://example.com/indexed-annotations",
            sourceDomain: "example.com",
            title: "Indexed Annotation Count Test",
            authors: ["Alex"],
            accessState: .publicFull,
            blocks: [
                ContentBlock(
                    locatorID: "blk_1",
                    position: 0,
                    blockType: "paragraph",
                    plainText: "Testing O(1) annotation counts for Queue and Archive rows."
                )
            ]
        )
        // Warm up UserDefaults seed version like an earlier test in the same process would,
        // proving explicit `seedItems` are never silently dropped on subsequent in-memory stores.
        _ = ReaderPodAppStore(
            database: try ReaderPodDatabase.inMemory(),
            seedItems: [],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        let database = try ReaderPodDatabase.inMemory()
        let store = ReaderPodAppStore(
            database: database,
            seedItems: [item],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        XCTAssertEqual(store.items.count, 1)
        store.annotations = [
            ReaderAnnotation(
                id: "ann-by-item",
                itemID: item.id,
                articleID: item.articleID,
                articleTitle: item.title,
                sourceDomain: item.sourceDomain,
                locatorID: "blk_1",
                quotedText: "Testing O(1)"
            ),
            ReaderAnnotation(
                id: "ann-by-article",
                itemID: "legacy-other-item-id",
                articleID: item.articleID,
                articleTitle: item.title,
                sourceDomain: item.sourceDomain,
                locatorID: "blk_1",
                quotedText: "Queue and Archive"
            )
        ]

        XCTAssertEqual(store.annotationCount(for: item.id), 2)
        XCTAssertEqual(store.annotationCount(for: "non-existent-item"), 0)
    }

    // MARK: - Paywall HIG, Publisher Identity & Preview Contract Regressions

    func testAppleNewsWSJResolvesRealPublisherAndFiltersInterstitialBoilerplate() throws {
        let legacyAppleNewsWSJ = LibraryItemViewModel(
            id: "legacy-apple-news-wsj",
            articleID: "article-legacy-apple-news-wsj",
            sourceType: .web,
            canonicalURL: "https://apple.news/A_wsj_test_story",
            sourceDomain: "apple.news",
            title: "Analysis | OpenAI and Anthropic Are Threatened by a Mass Shift to Cheap Chinese Models",
            authors: ["The Wall Street Journal"],
            summary: "Subscriber-only article on wsj.com. Continue in Safari with your subscription.",
            state: .queue,
            queueOrder: 1.0,
            isPinned: false,
            isFavorite: false,
            tags: ["ai"],
            note: "",
            accessState: .paywallPreview,
            fallbackReason: "paywall_allowlist_handoff",
            importStatus: "ready",
            estimatedMinutes: 3,
            publishedAt: Date(timeIntervalSince1970: 1_796_800_000),
            savedAt: Date(timeIntervalSince1970: 1_796_800_000),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [
                ContentBlock(locatorID: "blk_0", position: 0, blockType: "paragraph", plainText: "Apple News"),
                ContentBlock(locatorID: "blk_1", position: 1, blockType: "paragraph", plainText: "Opening story...")
            ],
            transcriptMetadata: nil,
            transcriptSegments: []
        )

        XCTAssertEqual(legacyAppleNewsWSJ.effectivePublisherDomain, "wsj.com")
        XCTAssertEqual(legacyAppleNewsWSJ.effectivePublisherDisplayName, "The Wall Street Journal")
        XCTAssertEqual(legacyAppleNewsWSJ.effectiveBylineDisplay, "The Wall Street Journal")
        XCTAssertFalse(legacyAppleNewsWSJ.shouldDisplayReadingTime)
        XCTAssertEqual(ArticlePublicationMastheadView.resolvedTitle(for: legacyAppleNewsWSJ), "The Wall Street Journal")
        XCTAssertEqual(ArticleEditorialMetadata.displayExcerpt(for: legacyAppleNewsWSJ), "")
        XCTAssertTrue(LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate("Apple News"))
        XCTAssertTrue(LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate("Opening story..."))
        XCTAssertTrue(LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate("Subscriber-only article on wsj.com. Continue in Safari with your subscription."))

        let emptyAuthorAppleNews = LibraryItemViewModel(
            id: "empty-author-apple-news",
            articleID: "article-empty-author-apple-news",
            sourceType: .web,
            canonicalURL: "https://www.wsj.com/tech/ai/test-story",
            sourceDomain: "apple.news",
            title: "Test Story",
            authors: ["Apple News"],
            summary: "",
            state: .queue,
            queueOrder: 1.0,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .paywallPreview,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 1,
            publishedAt: nil,
            savedAt: Date(timeIntervalSince1970: 1_796_800_000),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [],
            transcriptMetadata: nil,
            transcriptSegments: []
        )
        XCTAssertEqual(emptyAuthorAppleNews.effectiveBylineDisplay, "The Wall Street Journal")
        XCTAssertFalse(emptyAuthorAppleNews.shouldDisplayReadingTime)

        let wsjURL = try XCTUnwrap(URL(string: "https://www.wsj.com/tech/ai/openai-anthropic-china-ai-model-competition-7ae7665b"))
        let fallbackTitle = LiveWebArticleExtractor.cleanFallbackTitle(for: wsjURL)
        XCTAssertFalse(fallbackTitle.localizedCaseInsensitiveContains("7ae7665b"))
        XCTAssertTrue(LiveWebArticleExtractor.hasOpaqueTrailingSlugHash("Openai Anthropic China Ai Model Competition 7Ae7665B"))
        XCTAssertFalse(LiveWebArticleExtractor.hasOpaqueTrailingSlugHash("OpenAI and Anthropic Are Threatened"))
    }

    func testPublicationBylineKeepsSquareBrandBadgeWhilePersonalAuthorsStayCircular() {
        let wsjWithoutHero = LibraryItemViewModel(
            id: "wsj-no-hero",
            articleID: "article-wsj-no-hero",
            sourceType: .web,
            canonicalURL: "https://www.wsj.com/tech/ai/enterprise-ai-shift",
            sourceDomain: "wsj.com",
            title: "Why Enterprise AI Budgets Are Shifting Toward Open-Weight Models",
            authors: ["The Wall Street Journal"],
            summary: "",
            state: .queue,
            queueOrder: 2.0,
            isPinned: false,
            isFavorite: false,
            tags: ["ai"],
            note: "",
            accessState: .paywallPreview,
            fallbackReason: "paywall_allowlist_handoff",
            importStatus: "ready",
            estimatedMinutes: 1,
            publishedAt: Date(timeIntervalSince1970: 1_796_800_000),
            savedAt: Date(timeIntervalSince1970: 1_796_800_000),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [],
            transcriptMetadata: nil,
            transcriptSegments: [],
            authorAvatarURL: "https://s.wsj.net/media/wsj_square_logo.png"
        )
        let wsjArtwork = ArticleEditorialMetadata.rowArtwork(for: wsjWithoutHero)
        XCTAssertNil(wsjArtwork.url, "Publication byline must fall through to square SourceFaviconView brand badge.")
        XCTAssertFalse(wsjArtwork.isCircular, "Publication logo must never be clipped into a circular portrait.")

        let personalWriter = LibraryItemViewModel(
            id: "pg-essay",
            articleID: "article-pg-essay",
            sourceType: .web,
            canonicalURL: "https://paulgraham.com/think.html",
            sourceDomain: "paulgraham.com",
            title: "How to Think for Yourself",
            authors: ["Paul Graham"],
            summary: "",
            state: .queue,
            queueOrder: 3.0,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 17,
            publishedAt: Date(timeIntervalSince1970: 1_796_800_000),
            savedAt: Date(timeIntervalSince1970: 1_796_800_000),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [],
            transcriptMetadata: nil,
            transcriptSegments: [],
            authorAvatarURL: "https://upload.wikimedia.org/wikipedia/commons/e/e3/Paul_Graham_2014.jpg"
        )
        let pgArtwork = ArticleEditorialMetadata.rowArtwork(for: personalWriter)
        XCTAssertNotNil(pgArtwork.url)
        XCTAssertTrue(pgArtwork.isCircular, "Personal author portrait must remain circular.")
    }
}

final class DiscoverBylineSemanticsTests: XCTestCase {
    func testUnknownBylineDoesNotBecomeMutableAuthor() {
        let card = LiveDiscoverCard(
            catalogItemID: "catalog-hn-1",
            articleID: "article-hn-1",
            canonicalURL: "https://www.bbc.com/news/articles/example",
            title: "Recovered original article",
            summary: "",
            authors: [],
            sourceName: "Hacker News",
            sourceDomain: "bbc.com",
            topics: ["tech"],
            publishedAt: "2026-12-10T00:00:00Z"
        )

        let item = card.toDiscoverCardItem(index: 0)

        XCTAssertTrue(item.authors.isEmpty, "unknown authorship must stay empty instead of using the discovery channel as a mutable author")
        XCTAssertEqual(item.primaryAuthor, "Hacker News", "presentation may still use the source label as display fallback")
    }

    func testCompactSourceLabelKeepsPublisherVisibleBesideIndividualAuthor() {
        let card = LiveDiscoverCard(
            catalogItemID: "catalog-pragmatic-1",
            articleID: "article-pragmatic-1",
            canonicalURL: "https://newsletter.pragmaticengineer.com/p/building-a-bare-metal-cloud-provider",
            title: "Building a bare-metal cloud provider with 48 people",
            summary: "",
            authors: ["Gergely Orosz"],
            sourceName: "The Pragmatic Engineer",
            sourceDomain: "newsletter.pragmaticengineer.com",
            publisherSiteName: "The Pragmatic Engineer"
        ).toDiscoverCardItem(index: 0)

        XCTAssertEqual(
            DiscoverEditorialCardView.compactSourceLabel(for: card),
            "The Pragmatic Engineer · Gergely Orosz"
        )
    }

    func testCompactSourceLabelDoesNotDuplicateSourceFallbackWhenAuthorUnknown() {
        let card = LiveDiscoverCard(
            catalogItemID: "catalog-hn-2",
            articleID: "article-hn-2",
            canonicalURL: "https://example.com/story",
            title: "Unknown author story",
            summary: "",
            authors: [],
            sourceName: "Hacker News",
            sourceDomain: "example.com"
        ).toDiscoverCardItem(index: 0)

        XCTAssertEqual(DiscoverEditorialCardView.compactSourceLabel(for: card), "Hacker News")
    }
}

/// No Clerk session, UserDefaults, user database, network or image fetch.
@MainActor
final class DiscoverPresentationContractTests: XCTestCase {
    func testSignedPreviewRequiresScopedPositiveProgressAndNeverCachesCursors() throws {
        let a = DiscoverScope(ownerID: "synthetic-a", personalization: true, topics: ["science"])
        let b = DiscoverScope(ownerID: "synthetic-b", personalization: true, topics: ["science"])
        let c = DiscoverScope(ownerID: "synthetic-a", personalization: false)
        let guest = DiscoverScope(ownerID: nil, personalization: nil)
        let first = "home.2." + String(repeating: "a", count: 64) + "." + String(repeating: "b", count: 48) + ".-." + String(repeating: "a", count: 64)
        let second = "home.2." + String(repeating: "a", count: 64) + "." + String(repeating: "b", count: 48) + ".-." + String(repeating: "c", count: 64)
        let advance = DiscoverAdvance(scope: a, forceRefresh: true, token: first)
        XCTAssertThrowsError(try DiscoverAdvance.header(scope: guest, forceRefresh: false, after: nil))
        XCTAssertEqual(try DiscoverAdvance.header(scope: a, forceRefresh: true, after: nil), DiscoverHomeScan.start)
        XCTAssertEqual(try DiscoverAdvance.header(scope: a, forceRefresh: true, after: advance), first)
        for scope in [guest, b, c, DiscoverScope(ownerID: a.ownerID, personalization: true, topics: ["music"])] {
            XCTAssertThrowsError(try DiscoverAdvance.header(scope: scope, forceRefresh: true, after: advance))
        }
        XCTAssertThrowsError(try DiscoverAdvance.header(scope: a, forceRefresh: false, after: advance))

        func body(_ state: String, _ token: Any) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "sections": [], "home_read_policy": "completed-v3", "home_history_policy": "meaningful-v1", "home_scan": ["state": state, "next_cursor": token] as [String: Any]
            ] as [String: Any])
        }
        let missing = Data(#"{"sections":[]}"#.utf8)
        let sparse = try body("more", first)
        let feed = try LiveDiscoverService.decodeFeed(sparse, scanHeader: DiscoverHomeScan.start, signedLiveTraversal: true)
        XCTAssertTrue(feed.sections.isEmpty)
        XCTAssertEqual(feed.homeScan, .more(first))
        let encoded = try JSONEncoder().encode(feed)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains(first))
        XCTAssertNil(try JSONDecoder().decode(LiveDiscoverFeedResponse.self, from: encoded).homeScan)
        XCTAssertThrowsError(try LiveDiscoverService.decodeFeed(missing, scanHeader: DiscoverHomeScan.start, signedLiveTraversal: true))
        XCTAssertThrowsError(try LiveDiscoverService.decodeFeed(sparse))
        XCTAssertThrowsError(try LiveDiscoverService.decodeFeed(sparse, scanHeader: first, signedLiveTraversal: true))
        XCTAssertEqual(try LiveDiscoverService.decodeFeed(try body("more", second), scanHeader: DiscoverHomeScan.start, signedLiveTraversal: true).homeScan, .more(second))
        XCTAssertThrowsError(try LiveDiscoverService.decodeFeed(try body("more", NSNull()), scanHeader: first, signedLiveTraversal: true))
        XCTAssertThrowsError(try LiveDiscoverService.decodeFeed(try body("end", first), scanHeader: first, signedLiveTraversal: true))
        XCTAssertThrowsError(try LiveDiscoverService.decodeFeed(try body("more", first + "0"), scanHeader: first, signedLiveTraversal: true))
        let more = try LiveDiscoverService.decodeFeed(try body("more", second), scanHeader: first, signedLiveTraversal: true)
        XCTAssertEqual(more.homeScan, .more(second))
        let done = try LiveDiscoverService.decodeFeed(try body("end", NSNull()), scanHeader: second, signedLiveTraversal: true)
        XCTAssertEqual(done.homeScan, .end)
    }

    func testInteractiveDiscoverDeadlineAndCancellationRemainDistinct() async {
        let zero: DiscoverResult<Int> = await LiveDiscoverService.interactive(budget: .zero) {
            .loaded(1, lifetime: 0)
        }
        guard case .timedOut = zero else { return XCTFail("Expired budget must not run the request") }
        let delayed: DiscoverResult<Int> = await LiveDiscoverService.interactive(budget: .milliseconds(10)) {
            try? await Task.sleep(for: .seconds(5))
            return .loaded(2, lifetime: 10)
        }
        guard case .timedOut = delayed else { return XCTFail("Late response replaced timeout") }
        let task = Task { () -> DiscoverResult<Int> in
            withUnsafeCurrentTask { $0?.cancel() }
            return await LiveDiscoverService.interactive { .loaded(3, lifetime: 10) }
        }
        let cancelled = await task.value
        guard case .cancelled = cancelled else { return XCTFail("Cancellation is not a timeout") }
        let denied: DiscoverResult<Int> = await LiveDiscoverService.interactive { .accessDenied }
        guard case .accessDenied = denied else { return XCTFail("Denied is not guest data") }
    }

    private func row(_ id: String, source: String, kind: String = "article", audio: String? = nil) -> LiveDiscoverCard {
        LiveDiscoverCard(
            catalogItemID: id, articleID: "article-\(id)", canonicalURL: "https://\(source)/\(id)",
            title: "Story \(id)", summary: "", authors: [], sourceName: source, sourceDomain: source,
            topics: ["ai"], contentKind: kind, audioEnclosureURL: audio
        )
    }

    func testLocalCompletionRefillsBeforeDroppingTheOriginalPublisherAndDoesNotRepeat() throws {
        let first = row("a1", source: "publisher.test")
        let second = row("a2", source: "publisher.test")
        let other = row("b", source: "other.test")
        let feed = LiveDiscoverFeedResponse(
            sections: [
                LiveDiscoverSection(sectionKey: "for_you", title: "For You", cards: [second]),
                LiveDiscoverSection(sectionKey: "top_picks", title: "Top Picks", cards: [first, other])
            ],
            topPickRefill: LiveDiscoverRefill(order: [
                "https://not-in-response.test/1", second.canonicalURL, second.canonicalURL
            ], cards: [])
        )
        let decoded = try JSONDecoder().decode(LiveDiscoverFeedResponse.self, from: JSONEncoder().encode(feed))
        let sections = LiveDiscoverService.mapSections(from: decoded).liveSections
        let reserve = DiscoverProjection.alternatives(decoded)
        XCTAssertEqual(reserve.map(\.id), ["a2"])
        XCTAssertEqual(reserve.first?.reasonKind, .editorialPick)
        var item = first.toDiscoverCardItem(index: 0).toLibraryItemViewModel()
        item.canonicalURL = "https://PUBLISHER.test:443/a1/?utm_campaign=ignored#x"
        func visible(_ item: LibraryItemViewModel, hide: String? = nil) -> [[String]] {
            DiscoverProjection.visible(
                sections, reserve: reserve, completed: DiscoverProjection.completedKeys([item]),
                personal: true, dismissed: { $0.id == hide }
            ).map { $0.items.map(\.id) }
        }
        XCTAssertEqual(visible(item), [["a1", "b"], ["a2"]])
        item.progressRatio = 0.95
        XCTAssertEqual(visible(item), [["a1", "b"], ["a2"]])
        item.progressRatio = 1
        XCTAssertEqual(visible(item), [["b", "a2"]])
        XCTAssertEqual(visible(item, hide: "a2"), [["b"]])
        item.accessState = .authorizedFull
        XCTAssertEqual(visible(item), [["a1", "b"], ["a2"]])
        item.accessState = .publicFull
        item.progressRatio = 0
        XCTAssertEqual(visible(item), [["a1", "b"], ["a2"]])
    }

    func testEquivalentStoryURLsDoNotFoldCaseOrMeaningfulParameters() {
        XCTAssertEqual(
            DiscoverProjection.storyKey("https://EXAMPLE.test/A/?ref=1&b=value&a=x#ignored"),
            DiscoverProjection.storyKey("https://example.test/A?a=x&b=value")
        )
        XCTAssertNotEqual(DiscoverProjection.storyKey("https://a.test/A"), DiscoverProjection.storyKey("https://a.test/a"))
        XCTAssertNotEqual(DiscoverProjection.storyKey("https://a.test/?id=2"), DiscoverProjection.storyKey("https://a.test/?id=3"))
        XCTAssertNil(DiscoverProjection.storyKey("file:///fake"))
    }

    func testEmptyResponseDenialMalformedAndMissingArtAreDistinct() throws {
        func response(_ status: Int, _ body: String) throws -> DiscoverResult<LiveDiscoverFeedResponse> {
            let url = try XCTUnwrap(URL(string: "https://feed.test/"))
            let http = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            return LiveDiscoverService.interpret(Data(body.utf8), response: http) {
                try JSONDecoder().decode(LiveDiscoverFeedResponse.self, from: $0)
            }
        }
        let empty = #"{"sections":[]}"#
        for status in [401, 403] {
            guard case .accessDenied = try response(status, empty) else { return XCTFail("must clear on denial") }
        }
        guard case .invalidResponse = try response(503, empty) else { return XCTFail("HTTP error is not empty") }
        for invalid in [#"{"sections":[{"cards":"wrong"}]}"#, #"{"sections":[{"cards":[{}]}]}"#, "{}"] {
            guard case .invalidResponse = try response(200, invalid) else { return XCTFail("bad data is not empty") }
        }
        for body in [empty, #"{"sections":[{"cards":[]}]}"#] {
            guard case let .loaded(feed, _) = try response(200, body) else { return XCTFail("valid empty success") }
            XCTAssertTrue(LiveDiscoverService.mapSections(from: feed).liveSections.isEmpty)
        }
        let noCover = #"{"sections":[{"slug":"top_picks","items":[{"url":"https://s.test/1","title":"A"}]}]}"#
        guard case let .loaded(feed, _) = try response(200, noCover) else { return XCTFail("legacy shape") }
        XCTAssertNil(feed.topPickRefill)
        XCTAssertEqual(LiveDiscoverService.mapSections(from: feed).liveSections.first?.items.first?.title, "A")
    }

    func testScopeExpiryLogoutNewerRequestAndDeniedPersistence() {
        let now = Date(timeIntervalSince1970: 1000)
        let scope = DiscoverScope(ownerID: "fixture", personalization: true, topics: ["AI", "ai"])
        let otherTopics = DiscoverScope(ownerID: "fixture", personalization: true, topics: ["food"])
        let off = DiscoverScope(ownerID: "fixture", personalization: false, topics: ["AI"])
        let loggedOut = DiscoverScope(ownerID: nil, personalization: true, topics: ["AI"])
        XCTAssertTrue(off.topics.isEmpty)
        XCTAssertTrue(loggedOut.topics.isEmpty)
        XCTAssertEqual(scope.topics, ["ai"])
        let ticket = DiscoverTicket(scope: scope)
        let latest = DiscoverTicket(scope: scope)
        XCTAssertTrue(ticket.remainsCurrent(ticket, scope: scope))
        XCTAssertFalse(ticket.remainsCurrent(nil, scope: scope))
        XCTAssertFalse(ticket.remainsCurrent(latest, scope: scope))
        let ttl = DiscoverPresentation.lifetime(cacheControl: "private, max-age=60", age: "20")
        XCTAssertEqual(ttl, 40)
        let snapshot = DiscoverPresentation(scope: scope, received: now, lifetime: ttl)
        for changed in [off, loggedOut, otherTopics] {
            XCTAssertFalse(ticket.remainsCurrent(ticket, scope: changed))
            XCTAssertFalse(snapshot.mayRetain(for: changed, at: now))
        }
        XCTAssertTrue(snapshot.mayRetain(for: scope, at: now.addingTimeInterval(39)))
        XCTAssertFalse(snapshot.mayRetain(for: scope, at: now.addingTimeInterval(40)))
        XCTAssertFalse(snapshot.mayRetain(for: scope, at: now.addingTimeInterval(-1)))
        XCTAssertEqual(DiscoverPresentation.lifetime(cacheControl: "max-age=60, private, no-store", age: nil), 0)
        XCTAssertEqual(DiscoverPresentation.lifetime(cacheControl: nil, age: nil), 0)
    }

    func testPreferenceNeedsMatchingServerConfirmationAndDoesNotHidePublicPicks() throws {
        let confirmation = Data(#"{"personalization_enabled":false,"preferred_topics":["AI"]}"#.utf8)
        XCTAssertFalse(try LiveDiscoverService.confirmedPreference(confirmation, expected: nil))
        XCTAssertFalse(try LiveDiscoverService.confirmedPreference(confirmation, expected: false))
        XCTAssertThrowsError(try LiveDiscoverService.confirmedPreference(confirmation, expected: true))
        XCTAssertThrowsError(try LiveDiscoverService.confirmedPreference(Data("{}".utf8), expected: false))
        let card = row("a1", source: "publisher.test").toDiscoverCardItem(index: 0, sectionKey: "five_min_reads")
        XCTAssertEqual(card.reasonKind, .editorialPick)
        XCTAssertTrue(card.reasonLabel.isEmpty)
        let list = [
            LiveDiscoverSectionModel(slug: "for_you", title: "For You", isPersonalized: true, items: [card]),
            LiveDiscoverSectionModel(slug: "topics", title: "Topics", items: [card])
        ]
        let visible = DiscoverProjection.visible(list, reserve: [], completed: [], personal: false, dismissed: { _ in false })
        XCTAssertEqual(visible.map(\.slug), ["topics"])
    }

    func testRelatedSuccessDenialExhaustionAndAmbiguousRepliesAreDistinct() throws {
        func response(_ status: Int, _ body: String) throws -> DiscoverResult<[LiveDiscoverCard]> {
            let url = try XCTUnwrap(URL(string: "https://feed.test/related"))
            let http = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            return LiveDiscoverService.interpret(Data(body.utf8), response: http, decode: LiveDiscoverService.decodeRelated)
        }
        for status in [401, 403] {
            guard case .accessDenied = try response(status, "[]") else { return XCTFail("no fallback on denial") }
        }
        guard case .invalidResponse = try response(503, "[]") else { return XCTFail("upstream unavailable") }
        for body in ["[]", #"{"items":[],"cards":[]}"#, #"{"related":[]}"#, #"{"cards":[]}"#] {
            guard case let .loaded(rows, _) = try response(200, body) else { return XCTFail("valid exhaustion") }
            XCTAssertEqual(rows, [])
        }
        let one = row("one", source: "publisher.test")
        let packed = String(decoding: try JSONEncoder().encode([one]), as: UTF8.self)
        guard case let .loaded(rows, _) = try response(200, #"{"items":\#(packed),"cards":\#(packed)}"#) else {
            return XCTFail("the current server emits equivalent names for the same result")
        }
        XCTAssertEqual(rows.map(\.catalogItemID), ["one"])
        for bad in [
            "{}", #"{"cards":false}"#, #"{"items":[],"cards":\#(packed)}"#, #"[{}]"#,
            #"[{"canonical_url":"file:///private"}]"#, #"[{"canonical_url":"https://a:b@host.test"}]"#,
            String(decoding: try JSONEncoder().encode(Array(repeating: one, count: 21)), as: UTF8.self)
        ] {
            guard case .invalidResponse = try response(200, bad) else { return XCTFail("cannot guess relatedness") }
        }
    }

    func testRelatedUsesCurrentEligibleServerRowsOncePerWorkOrURL() {
        let anchor = row("anchor", source: "host.test").toDiscoverCardItem(index: 0)
        let seed = DiscoverRelatedSeed(card: anchor)
        func alias(_ id: String, _ work: String, _ link: String) -> LiveDiscoverCard {
            LiveDiscoverCard(
                catalogItemID: id, articleID: work, canonicalURL: "https://host.test/\(link)",
                title: "Story \(id)", summary: "", authors: [], sourceName: "host", sourceDomain: "host.test"
            )
        }
        let candidates = [
            alias("dupe-token", "alias", "anchor?utm_campaign=test"),
            alias(anchor.id, "other-work", "more"), alias("syndicated", anchor.articleID, "other"),
            alias("read", "read", "already/?utm_source=test"), alias("dismissed", "skip", "dismissed"),
            alias("one", "a", "first"), alias("two", "a", "second"), alias("three", "b", "first#fragment"),
            alias("four", "c", "last")
        ]
        let choices = DiscoverProjection.related(
            candidates, seed: seed, completed: ["https://host.test/already"], dismissed: { $0.id == "dismissed" }
        )
        XCTAssertEqual(choices.map(\.id), ["one", "four"])
        XCTAssertTrue(DiscoverProjection.related([], seed: seed, completed: [], dismissed: { _ in false }).isEmpty)
        let many = (0..<20).map { row(String($0), source: "host.test") }
        XCTAssertEqual(DiscoverProjection.related(many, seed: seed, completed: [], dismissed: { _ in false }).count, 6)
    }

    private func previewTestStore() throws -> ReaderPodAppStore {
        ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil,
                          overrideOnboardingCompleted: true, spotlightAccountIDProvider: { nil })
    }

    func testRelatedReaderSeedExcludesPrivateDocumentsAndNeverCarriesLibraryTitles() throws {
        let store = try previewTestStore()
        let card = row("anchor", source: "publisher.test").toDiscoverCardItem(index: 0)
        XCTAssertEqual(DiscoverRelatedSeed(card: card).publicTitle, card.title)
        var item = store.makePreviewItem(from: card)
        XCTAssertNil(DiscoverRelatedSeed(reader: item).url)
        item.accessState = .publicFull
        item.canonicalURL = "https://publisher.test/anchor?utm_source=test"
        XCTAssertEqual(DiscoverRelatedSeed(reader: item).url, card.canonicalURL)
        XCTAssertNil(DiscoverRelatedSeed(reader: item).publicTitle)
        item.canonicalURL = "https://publisher.test/anchor?private_key=sample"
        XCTAssertNil(DiscoverRelatedSeed(reader: item).url)
        item.canonicalURL = card.canonicalURL
        item.savedVia = .authorizedWeb
        XCTAssertNil(DiscoverRelatedSeed(reader: item).url)
        item.savedVia = .manual
        item.accessState = .authorizedFull
        XCTAssertNil(DiscoverRelatedSeed(reader: item).url)
        item.accessState = .publicFull
        item.sourceDomain = "mail.google.com"
        XCTAssertNil(DiscoverRelatedSeed(reader: item).url)
        let scope = DiscoverScope(ownerID: "test", personalization: true)
        XCTAssertNotEqual(DiscoverRelatedSession(scope: scope, epoch: UUID()),
                          DiscoverRelatedSession(scope: scope, epoch: UUID()))
    }

    func testPublicArticleWithoutAVerifiedPublicationDateNeverLooksNewlyPublished() throws {
        let store = try previewTestStore()
        let decoder = JSONDecoder()
        for input in [
            #"{"canonical_url":"https://publisher.test/no-date"}"#,
            #"{"canonical_url":"https://publisher.test/no-date","published_at":null}"#,
            #"{"canonical_url":"https://publisher.test/no-date","published_at":""}"#,
            #"{"canonical_url":"https://publisher.test/no-date","published_at":"not-a-date"}"#
        ] {
            let row = try decoder.decode(LiveDiscoverCard.self, from: Data(input.utf8))
            let card = row.toDiscoverCardItem(index: 0)
            XCTAssertEqual(card.publishedAt, .distantPast)
            var preview = store.makePreviewItem(from: card)
            preview.savedAt = Date(timeIntervalSince1970: 1_810_000_000)
            XCTAssertNil(preview.publishedAt)
            XCTAssertNil(preview.publisherDateText)
            XCTAssertNil(card.toLibraryItemViewModel().publishedAt)
        }
        for timestamp in ["2024-01-01T00:00:00Z", "2024-01-01T00:00:00.000Z"] {
            let input = #"{"canonical_url":"https://publisher.test/dated","published_at":"\#(timestamp)"}"#
            let row = try decoder.decode(LiveDiscoverCard.self, from: Data(input.utf8))
            let item = store.makePreviewItem(from: row.toDiscoverCardItem(index: 0))
            let expected = Date(timeIntervalSince1970: 1_704_067_200)
            XCTAssertEqual(item.publishedAt, expected)
            XCTAssertEqual(item.publisherDateText, expected.formatted(date: .abbreviated, time: .omitted))
        }
    }

    func testPublicationOrderKeepsUndatedArticlesAfterVerifiedPublications() throws {
        let store = try previewTestStore()
        var article = store.makePreviewItem(from: row("verified", source: "publisher.test").toDiscoverCardItem(index: 0))
        article.publishedAt = Date(timeIntervalSince1970: 1_600_000_000)
        article.savedAt = Date(timeIntervalSince1970: 1_601_000_000)
        var undated = store.makePreviewItem(from: row("undated", source: "publisher.test").toDiscoverCardItem(index: 1))
        undated.savedAt = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(LibraryItemViewModel.publicationComesFirst(article, undated))
        XCTAssertFalse(LibraryItemViewModel.publicationComesFirst(undated, article))
        XCTAssertFalse(LibraryItemViewModel.publicationComesFirst(article, article))
        XCTAssertGreaterThan(undated.savedAt, article.savedAt)
        undated.publishedAt = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertTrue(LibraryItemViewModel.publicationComesFirst(undated, article))
    }

    private actor CapturingTransport: HTTPTransport {
        private(set) var requests: [URLRequest] = []

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 202, httpVersion: nil, headerFields: nil) else {
                throw URLError(.badURL)
            }
            requests.append(request)
            return (Data(), response)
        }
    }

    @MainActor
    private final class SignalSessionFixture {
        var live: DiscoverSignalSession?
        var authorizations = 0
        init(_ value: DiscoverSignalSession?) { live = value }
    }

    func testImmediateSignalRequiresTheOriginalObservedSessionAndCredential() async throws {
        let a = DiscoverSignalSession(ownerID: "synthetic_A", epoch: UUID())
        let b = DiscoverSignalSession(ownerID: "synthetic_B", epoch: UUID())
        let aAgain = DiscoverSignalSession(ownerID: a.ownerID, epoch: UUID())
        let guest = DiscoverSignalSession(ownerID: nil, epoch: UUID())
        let cases: [(DiscoverSignalSession, DiscoverSignalSession?, DiscoverSignalSession?, String?, Int, Int)] = [
            (a, a, a, "fixture", 1, 1), (a, b, b, "unused", 0, 0),
            (a, a, b, "unused", 1, 0), (a, a, aAgain, "unused", 1, 0),
            (a, a, nil, "unused", 1, 0), (a, a, a, nil, 1, 0), (a, a, a, " ", 1, 0),
            (guest, guest, guest, nil, 0, 1), (guest, a, a, "unused", 0, 0)
        ]
        for (expected, start, finish, credential, authCount, requestCount) in cases {
            let transport = CapturingTransport()
            let service = LiveDiscoverService(httpClient: ResilientHTTPClient(transport: transport))
            let fixture = SignalSessionFixture(start)
            await service.sendSignal(
                itemURL: "https://source.test/work", signal: "thumbs_up", section: "top_picks",
                occurredAt: Date(timeIntervalSince1970: 1_704_067_200),
                expected: expected, current: { fixture.live },
                authorize: {
                    fixture.authorizations += 1
                    fixture.live = finish
                    return credential
                }
            )
            let requests = await transport.requests
            XCTAssertEqual(fixture.authorizations, authCount)
            XCTAssertEqual(requests.count, requestCount)
            if let request = requests.first {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), credential.map { "Bearer \($0)" })
                let body = try XCTUnwrap(request.httpBody)
                let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
                XCTAssertNil(fields["user_id"])
                XCTAssertEqual(fields["signal"], "thumbs_up")
                XCTAssertEqual(fields["timestamp"], "2024-01-01T00:00:00.000Z")
            }
        }
    }

    func testPodcastClassificationIsIndependentOfAudioAvailabilityAndPublisher() {
        let link = "https://media.test/a.mp3"
        func mapped(_ kind: String, audio: String?) -> DiscoverCardItem {
            row("program", source: "indie.test", kind: kind, audio: audio).toDiscoverCardItem(index: 0)
        }
        let episode = mapped("podcast_episode", audio: link)
        XCTAssertEqual(episode.audioURL, link)
        XCTAssertEqual(episode.discoverSourceType, .podcast)
        XCTAssertEqual(episode.toLibraryItemViewModel().sourceType, .podcast)
        XCTAssertTrue(mapped("podcast_episode", audio: nil).isPodcast)
        XCTAssertNil(mapped("podcast", audio: "file:///not-a-stream").audioURL)
        XCTAssertEqual(mapped("x_article", audio: nil).discoverSourceType, .xArticle)
        XCTAssertEqual(mapped("article", audio: link).discoverSourceType, .web)
        XCTAssertNil(mapped("article", audio: link).audioURL)
    }
}

@MainActor
final class ReaderTranslationTriggerBoundaryTests: XCTestCase {
    func testTranslationGenerationRequiresExplicitApprovalEvenInTranslatedDisplayMode() {
        XCTAssertFalse(
            ReaderTranslationPolicy.allowsTranslationGenerationRequest(
                translationGenerationApproved: false,
                languageMode: .fullTranslation,
                needsTranslation: true
            ),
            "Cache-displayed translation mode must never start network generation on open/refresh/sync."
        )
        XCTAssertFalse(
            ReaderTranslationPolicy.allowsTranslationGenerationRequest(
                translationGenerationApproved: true,
                languageMode: .original,
                needsTranslation: true
            )
        )
        XCTAssertFalse(
            ReaderTranslationPolicy.allowsTranslationGenerationRequest(
                translationGenerationApproved: true,
                languageMode: .bilingual,
                needsTranslation: false
            )
        )
        XCTAssertTrue(
            ReaderTranslationPolicy.allowsTranslationGenerationRequest(
                translationGenerationApproved: true,
                languageMode: .bilingual,
                needsTranslation: true
            ),
            "After an explicit Translate action, lazy continuation in the same translation session remains allowed."
        )
    }

    func testCacheOnlyTargetLanguageChangeFallsBackToOriginalWhenUncached() {
        XCTAssertEqual(
            ReaderTranslationPolicy.cacheOnlyDisplayModeAfterTargetLanguageChange(
                currentMode: .fullTranslation,
                needsTranslation: true,
                hasCompleteCachedTranslation: false
            ),
            .original,
            "A preference/sync target-language change must not leave uncached original text inside translated layout."
        )
        XCTAssertEqual(
            ReaderTranslationPolicy.cacheOnlyDisplayModeAfterTargetLanguageChange(
                currentMode: .bilingual,
                needsTranslation: true,
                hasCompleteCachedTranslation: true
            ),
            .bilingual,
            "A complete saved translation may continue to be displayed after the target changes."
        )
        XCTAssertEqual(
            ReaderTranslationPolicy.cacheOnlyDisplayModeAfterTargetLanguageChange(
                currentMode: .fullTranslation,
                needsTranslation: false,
                hasCompleteCachedTranslation: true
            ),
            .original
        )
    }

    func testAutomaticTranslationModeRequiresCompleteCachedTitleAndEveryBlock() {
        let blocks = [
            ContentBlock(
                locatorID: "blk_test_cached_1",
                position: 0,
                blockType: "paragraph",
                plainText: "The four steps are simple: choose a field, learn enough to get to the frontier, notice gaps, and explore promising ones."
            ),
            ContentBlock(
                locatorID: "blk_test_cached_2",
                position: 1,
                blockType: "paragraph",
                plainText: "Curiosity is the best guide. Your curiosity never lies, and it knows more than you do about what's worth paying attention to."
            ),
        ]

        XCTAssertTrue(
            ReaderTranslationPolicy.hasCompleteCachedTranslation(
                articleID: "article-cache-complete",
                title: "How to Do Great Work",
                blocks: blocks,
                targetLanguage: .zhHans
            ),
            "A fully cached/offline translation may be shown automatically without any network generation."
        )
        XCTAssertFalse(
            ReaderTranslationPolicy.hasCompleteCachedTranslation(
                articleID: "article-cache-miss-title",
                title: "A title with no cached translation",
                blocks: blocks,
                targetLanguage: .zhHans
            ),
            "A missing title translation must keep automatic mode in original instead of triggering generation on open."
        )
    }

    func testAutomaticTranslationModeRejectsAnyUncachedBodyBlock() {
        let blocks = [
            ContentBlock(
                locatorID: "blk_test_cached_3",
                position: 0,
                blockType: "paragraph",
                plainText: "The four steps are simple: choose a field, learn enough to get to the frontier, notice gaps, and explore promising ones."
            ),
            ContentBlock(
                locatorID: "blk_test_uncached_4",
                position: 1,
                blockType: "paragraph",
                plainText: "This paragraph has no authorized cached translation."
            ),
        ]

        XCTAssertFalse(
            ReaderTranslationPolicy.hasCompleteCachedTranslation(
                articleID: "article-cache-miss-block",
                title: "How to Do Great Work",
                blocks: blocks,
                targetLanguage: .zhHans
            ),
            "Even one uncached body block must prevent open-triggered automatic translation display."
        )
    }
}

/// D-Q01: Removing a recommendation from the Queue is triage, not deletion.
@MainActor
final class DiscoverQueuePreservationTests: XCTestCase {
    func testForegroundReadingIsNotLayoutResumeOrSeek() {
        let work = ForegroundReadingVisit.Work(
            id: "preview-one", articleID: "canonical", owner: "reader", epoch: UUID(),
            version: 1, revision: nil, previewURL: "https://example.org/one"
        )
        let bounce = ForegroundReadingVisit(work: work, now: 0)
        bounce.observe(band: 100, short: true, manual: false, now: 0)
        XCTAssertNil(bounce.evidence(at: 14.99))
        XCTAssertEqual(bounce.evidence(at: 15), .init(seconds: 15, completed: true))
        let jump = ForegroundReadingVisit(work: work, now: 0)
        jump.observe(band: 0, short: false, manual: false, now: 0)
        jump.observe(band: 100, short: false, manual: false, now: 18)
        XCTAssertNil(jump.evidence(at: 24))
        jump.observe(band: 99, short: false, manual: true, now: 25)
        XCTAssertEqual(jump.evidence(at: 25), .init(seconds: 25, completed: false))
        let resume = ForegroundReadingVisit(work: work, now: 100)
        resume.observe(band: 20, short: false, manual: false, now: 100)
        for band in stride(from: 30, through: 100, by: 10) {
            resume.observe(band: band, short: false, manual: true, now: 100 + Double(band) / 10)
        }
        resume.observeLastLine(true)
        XCTAssertNil(resume.evidence(at: 113))
        XCTAssertEqual(resume.evidence(at: 116), .init(seconds: 16, completed: true))
        let afterBackground = ForegroundReadingVisit(work: work, now: 360)
        afterBackground.observe(band: 100, short: true, manual: false, now: 361)
        XCTAssertNil(afterBackground.evidence(at: 365))
    }

    func testOnlyTheSameForegroundPanCanCarryEvidenceIntoDeceleration() throws {
        let work = ForegroundReadingVisit.Work(id: "sample", articleID: "one", owner: "a", epoch: UUID(),
                                               version: 1, revision: 0, previewURL: nil)
        for mode in ["kinetic", "hidden", "programmatic", "unrelated", "interrupted"] {
            let visit = ForegroundReadingVisit(work: work, now: 0)
            visit.observe(band: 0, short: false, manual: false, now: 0)
            visit.transition(from: .tracking, to: .interacting)
            for band in [6, 16, 26, 36, 46, 56, 66, 76, 86, 94] {
                visit.observe(band: band, short: false, manual: visit.userMotion, now: Double(band) / 3)
            }
            switch mode {
            case "programmatic": visit.transition(from: .interacting, to: .animating)
            case "unrelated": visit.transition(from: .idle, to: .decelerating)
            case "interrupted":
                visit.transition(from: .interacting, to: .idle)
                visit.transition(from: .interacting, to: .decelerating)
            default: visit.transition(from: .interacting, to: .decelerating)
            }
            visit.observe(band: 100, short: false, manual: visit.userMotion, now: 34)
            visit.transition(from: .decelerating, to: .idle)
            visit.observeLastLine(mode != "hidden")
            let proof = try XCTUnwrap(visit.evidence(at: 36))
            XCTAssertEqual(proof.completed, mode == "kinetic", mode)
            XCTAssertEqual(proof.seconds, 36)
        }
    }

    func testPartialVisitResumesWithoutCountingBackgroundOrBorrowingAnotherAccountsCoverage() throws {
        let epoch = UUID()
        func work(_ owner: String, version: Int = 1) -> ForegroundReadingVisit.Work {
            .init(id: "preview", articleID: "work", owner: owner, epoch: epoch,
                  version: version, revision: nil, previewURL: "https://example.org/a")
        }
        var journey = ForegroundReadingVisit.Journey()
        let first = try XCTUnwrap(journey.resume(work("a"), now: 0))
        first.observe(band: 0, short: false, manual: false, now: 0)
        for n in [10, 20, 30, 40, 50, 60] {
            first.observe(band: n, short: false, manual: true, now: Double(n) / 4)
        }
        let partial = try XCTUnwrap(first.evidence(at: 19))
        XCTAssertFalse(partial.completed)
        journey.pause(first, proof: partial, now: 19)
        var other = journey
        let foreign = try XCTUnwrap(other.resume(work("b"), now: 1_000))
        foreign.observe(band: 70, short: false, manual: false, now: 1_000)
        foreign.observe(band: 100, short: false, manual: true, now: 1_016)
        XCTAssertEqual(foreign.evidence(at: 1_016), .init(seconds: 16, completed: false))
        let second = try XCTUnwrap(journey.resume(work("a"), now: 1_000))
        XCTAssertNotEqual(first.id, second.id)
        second.observe(band: 70, short: false, manual: false, now: 1_000)
        second.observe(band: 80, short: false, manual: true, now: 1_004)
        journey.pause(second, proof: nil, now: 1_005)
        let third = try XCTUnwrap(journey.resume(work("a"), now: 3_000))
        third.observe(band: 80, short: false, manual: false, now: 3_000)
        third.observe(band: 100, short: false, manual: true, now: 3_008)
        third.observeLastLine(true)
        XCTAssertNil(third.evidence(at: 3_009))
        let final = try XCTUnwrap(third.evidence(at: 3_011))
        XCTAssertEqual(final, .init(seconds: 16, completed: true))
        journey.pause(third, proof: final, now: 3_011)
        XCTAssertNil(journey.resume(work("a"), now: 5_000))
        XCTAssertNotNil(journey.resume(work("a", version: 2), now: 5_000))
    }

    func testExplicitReadOfPreviewAndArchiveRollbackPreservePositionAndDoNotInventActivity() throws {
        let database = try ReaderPodDatabase.inMemory()
        let record = LocalLibraryRecord(
            id: "n04-item-a", articleID: "n04-body-a", canonicalURL: "https://example.org/n04",
            title: "Incomplete issue", state: "inbox", accessState: "paywall_preview",
            progressLocatorID: "p2", progressRatio: 0.31, bodyCompleteness: "partial"
        )
        try database.upsert(record)
        let store = ReaderPodAppStore(
            database: database, apiBaseURL: nil, overrideOnboardingCompleted: true,
            spotlightAccountIDProvider: { nil }
        )
        let dates = store.lastReadTimestamps
        defer { store.dismissUndo(); store.lastReadTimestamps = dates }
        XCTAssertTrue(store.applyReadStatus(ids: [record.id], isRead: true, archiveAfter: true))
        store.reloadFromDatabase()
        var item = try XCTUnwrap(store.items.first)
        XCTAssertTrue(item.isCompleted)
        XCTAssertEqual(item.progressRatio, 0.31)
        XCTAssertEqual(item.progressLocatorID, "p2")
        XCTAssertEqual(item.state, .archive)
        XCTAssertEqual(store.lastReadTimestamps, dates)
        store.performUndo()
        store.reloadFromDatabase()
        item = try XCTUnwrap(store.items.first)
        XCTAssertEqual(item.state, .inbox)
        XCTAssertEqual(item.readingStatus, .inProgress)
        store.setReadStatus(itemID: record.id, isRead: true)
        store.updateReadingProgress(itemID: record.id, locatorID: "p1", ratio: 0.12)
        store.reloadFromDatabase()
        XCTAssertTrue(try XCTUnwrap(store.items.first).isCompleted)
        store.setReadStatus(itemID: record.id, isRead: false)
        let reset = try XCTUnwrap(database.fetchItem(id: record.id))
        XCTAssertFalse(reset.isCompleted)
        XCTAssertEqual(reset.progressRatio, 0)
        XCTAssertNil(reset.progressLocatorID)
        XCTAssertNil(reset.readRevision)
    }

    func testAuthorityNotPositionGovernsAReopenedArticle() throws {
        let row = LocalLibraryRecord(
            id: "n04-item-b", articleID: "n04-body-b", canonicalURL: "https://example.org/history",
            title: "Rereading", progressRatio: 0.97,
            readCompleted: true, readRevision: 3, readOwnerKey: "alice"
        )
        let prior = LibraryItemViewModel(from: row, blocks: [], transcriptSegments: [])
        XCTAssertTrue(prior.isCompleted)
        XCTAssertEqual(DiscoverProjection.completedKeys([prior], ownerKey: "alice").count, 1)
        XCTAssertTrue(DiscoverProjection.completedKeys([prior], ownerKey: "bruno").isEmpty)
        var incoming = prior
        incoming.readRevision = 2
        incoming.progressRatio = 0
        incoming.readCompleted = false
        incoming.preserveReadingState(from: prior)
        XCTAssertTrue(incoming.isCompleted)
        XCTAssertEqual(incoming.readRevision, 3)
        incoming.readRevision = 4
        incoming.readCompleted = false
        incoming.progressRatio = 0
        incoming.preserveReadingState(from: prior)
        XCTAssertEqual(incoming.readingStatus, .unread)
        incoming.readRevision = nil
        incoming.readOwnerKey = "bruno"
        incoming.preserveReadingState(from: prior)
        XCTAssertFalse(incoming.isCompleted)
        XCTAssertNil(incoming.readRevision)
    }

    func testSimilarTitlesAndURLsNeverAuthorizeLibraryMerges() throws {
        let database = try ReaderPodDatabase.inMemory()
        let cases = [
            ("web", "example.org", "/monday"), ("web", "example.org", "/tuesday"),
            ("podcast", "first.example", "/one"), ("podcast", "other.example", "/two"),
            ("web", "example.org", "/Case"), ("web", "example.org", "/case"),
            ("web", "example.org", "/monday?utm_source=feed"),
        ]
        for (index, value) in cases.enumerated() {
            let record = LocalLibraryRecord(
                id: "n03a-item-\(index)", articleID: "n03a-body-\(index)",
                sourceType: value.0, canonicalURL: "https://\(value.1)\(value.2)",
                sourceDomain: value.1, title: "The Morning Briefing",
                note: "Private note \(index)", progressRatio: index == 0 ? 1 : 0
            )
            try database.upsert(record)
        }
        let store = ReaderPodAppStore(
            database: database, apiBaseURL: nil, overrideOnboardingCompleted: true,
            spotlightAccountIDProvider: { nil }
        )
        let initial = store.annotations
        defer { store.annotations = initial }
        let sample = try XCTUnwrap(store.items.first)
        store.annotations.append(ReaderAnnotation(
            id: "n03a-mark", itemID: sample.id, articleID: sample.articleID,
            articleTitle: sample.title, sourceDomain: sample.sourceDomain,
            locatorID: "a", quotedText: "Only this episode"
        ))
        store.items.append(sample)
        store.deduplicateLibraryItems()
        XCTAssertEqual(store.items.count, cases.count)
        XCTAssertEqual(store.annotations.last?.itemID, sample.id)
        XCTAssertEqual(store.annotations.last?.articleID, sample.articleID)
        store.reloadFromDatabase()
        XCTAssertEqual(store.items.count, cases.count)
        for index in cases.indices {
            let id = "n03a-item-\(index)"
            let row = try XCTUnwrap(database.fetchItem(id: id))
            XCTAssertEqual(row.note, "Private note \(index)")
            XCTAssertEqual(row.progressRatio, index == 0 ? 1 : 0)
        }
    }

    func testExplicitDeleteUndoIsScopedToSaveNotURLOrSharedArticle() throws {
        for bulk in [false, true] {
            let db = try ReaderPodDatabase.inMemory()
            let url = "https://example.org/identity"
            let a = LocalLibraryRecord(id: "saveA", articleID: "public-a", canonicalURL: url, title: "A", note: "First note")
            let b = LocalLibraryRecord(id: "saveB", articleID: "other-b", canonicalURL: url, title: "B", note: "Second note")
            let c = LocalLibraryRecord(id: "saveC", articleID: "public-a", canonicalURL: url, title: "C", note: "Shared article")
            let d = LocalLibraryRecord(id: "saveD", articleID: "private-d", canonicalURL: url, title: "D", note: "Other note")
            let records = [a, b, c, d]
            for row in records { try db.upsert(row) }
            let store = ReaderPodAppStore(
                database: db, apiBaseURL: nil, overrideOnboardingCompleted: true,
                spotlightAccountIDProvider: { nil }
            )
            let original = store.annotations
            let dates = store.lastReadTimestamps
            defer {
                store.dismissUndo()
                store.annotations = original
                store.lastReadTimestamps = dates
            }
            store.annotations = records.map { row in
                ReaderAnnotation(
                    id: "mark-" + row.id, itemID: row.id, articleID: row.articleID,
                    articleTitle: row.title, sourceDomain: "example.org",
                    locatorID: "s1", quotedText: "Text for " + row.id
                )
            }
            store.lastReadTimestamps = [a.id: 50, a.articleID: 60, d.id: 70]
            if bulk { store.bulkDelete([a.id, d.id]) } else { store.deleteItem(a.id) }
            XCTAssertNil(try db.fetchItem(id: a.id))
            XCTAssertEqual(store.lastReadTimestamps[a.articleID], 60)
            XCTAssertFalse(store.annotations.contains { $0.itemID == a.id })
            XCTAssertTrue(store.annotations.contains { $0.itemID == c.id })
            XCTAssertEqual(try db.fetchItem(id: b.id)?.note, b.note)
            store.lastReadTimestamps[a.articleID] = 80
            if bulk {
                var newer = d
                newer.note = "New edit to same item"
                try db.upsert(newer)
            }
            store.performUndo()
            XCTAssertEqual(try db.fetchItem(id: a.id)?.note, a.note)
            XCTAssertEqual(try db.fetchItem(id: c.id)?.note, c.note)
            XCTAssertEqual(store.annotations.filter { $0.itemID == a.id }.count, 1)
            XCTAssertEqual(store.annotations.filter { $0.itemID == c.id }.count, 1)
            XCTAssertEqual(store.lastReadTimestamps[a.id], 50)
            XCTAssertEqual(store.lastReadTimestamps[a.articleID], 80)
            if bulk {
                XCTAssertEqual(try db.fetchItem(id: d.id)?.note, "New edit to same item")
                XCTAssertFalse(store.annotations.contains { $0.itemID == d.id })
            }
        }
    }

    func testUndoDoesNotDeleteAnotherSaveOrRewindUnrelatedEdits() throws {
        let database = try ReaderPodDatabase.inMemory()
        let first = LocalLibraryRecord(
            id: "n03-item-a", articleID: "n03-a", canonicalURL: "https://example.org/a",
            title: "First saved article", state: "queue", note: "Before"
        )
        let second = LocalLibraryRecord(
            id: "n03-item-b", articleID: "n03-b", canonicalURL: "https://example.org/b",
            title: "Second saved article", state: "queue", note: "Also saved"
        )
        try database.upsert(first)
        let store = ReaderPodAppStore(
            database: database, apiBaseURL: nil, overrideOnboardingCompleted: true,
            spotlightAccountIDProvider: { nil }
        )
        let original = store.annotations
        let dates = store.lastReadTimestamps
        defer {
            store.dismissUndo()
            store.annotations = original
            store.lastReadTimestamps = dates
        }
        store.moveItem(first.id, to: .archive)
        try database.upsert(second)
        store.reloadFromDatabase()
        store.toggleFavorite(first.id)
        store.updateReadingProgress(itemID: first.id, locatorID: "s2", ratio: 0.35)
        store.annotations.append(ReaderAnnotation(
            id: "n03-mark-b", itemID: second.id, articleID: second.articleID, articleTitle: second.title,
            sourceDomain: "example.org", locatorID: "s1", quotedText: "Independent save"
        ))
        store.performUndo()
        store.reloadFromDatabase()
        let restored = try XCTUnwrap(database.fetchItem(id: first.id))
        XCTAssertEqual(restored.state, "queue")
        XCTAssertTrue(restored.isFavorite)
        XCTAssertEqual(restored.progressRatio, 0.35)
        XCTAssertEqual(try database.fetchItem(id: second.id)?.note, "Also saved")
        XCTAssertEqual(Set(store.items.map(\.id)), [first.id, second.id])
        XCTAssertTrue(store.annotations.contains { $0.id == "n03-mark-b" })

        store.bulkArchive([first.id, second.id])
        var winner = try XCTUnwrap(database.fetchItem(id: second.id))
        winner.state = "inbox"
        try database.upsert(winner)
        store.performUndo()
        XCTAssertEqual(try database.fetchItem(id: first.id)?.state, "queue")
        XCTAssertEqual(try database.fetchItem(id: second.id)?.state, "inbox")
        store.reloadFromDatabase()
        store.deleteItem(first.id)
        var replacement = first
        replacement.note = "Saved again, do not overwrite"
        try database.upsert(replacement)
        store.performUndo()
        XCTAssertEqual(try database.fetchItem(id: first.id)?.note, replacement.note)
        store.reloadFromDatabase()
        store.deleteItem(first.id)
        XCTAssertNil(try database.fetchItem(id: first.id))
        store.performUndo()
        XCTAssertEqual(try database.fetchItem(id: first.id)?.note, replacement.note)
        store.bulkAddTag("scope", to: [first.id])
        var simultaneous = try XCTUnwrap(database.fetchItem(id: first.id))
        simultaneous.tags = ["newer"]
        try database.upsert(simultaneous)
        store.performUndo()
        XCTAssertEqual(try database.fetchItem(id: first.id)?.tags, ["newer"])
        XCTAssertTrue(store.annotations.contains { $0.id == "n03-mark-b" })
    }

    func testBackgroundMaintenanceDoesNotConsumeProtectedSaves() async throws {
        let db = try ReaderPodDatabase.inMemory()
        let suspect = LocalLibraryRecord(
            id: "saved-login", articleID: "art-login",
            canonicalURL: "https://accounts.google.com/example", sourceDomain: "accounts.google.com",
            title: "My saved sign-in guide", state: "queue", isFavorite: true, note: "Keep me"
        )
        try db.upsert(suspect)
        let store = ReaderPodAppStore(
            database: db, apiBaseURL: nil, overrideOnboardingCompleted: true,
            spotlightAccountIDProvider: { nil }
        )
        let annotationsBefore = store.annotations
        defer { store.annotations = annotationsBefore }
        let kept = try XCTUnwrap(store.item(for: suspect.id))
        XCTAssertFalse(ReaderPodAppStore.permitsAutomaticHydration(kept))
        await store.healIncompleteQueueItems()
        XCTAssertEqual(try db.fetchItem(id: suspect.id)?.note, "Keep me")
        XCTAssertTrue(try XCTUnwrap(db.fetchItem(id: suspect.id)).isFavorite)

        let heading = "The long road to a more reliable reading experience"
        let record = LocalLibraryRecord(
            id: "rss-source", articleID: "rss-article",
            canonicalURL: "https://example.org/rss", sourceDomain: "example.org",
            title: heading, state: "inbox", isFavorite: true, tagsText: "study"
        )
        try db.upsert(record)
        store.reloadFromDatabase()
        store.annotations.append(ReaderAnnotation(
            id: "rss-highlight", itemID: record.id, articleID: record.articleID,
            articleTitle: heading, sourceDomain: "example.org", locatorID: "p1", quotedText: "Saved quote"
        ))
        let dto = GmailNewsletterDTO(
            id: "mail-1", title: heading, senderName: "Example", senderEmail: "news@example.org",
            receivedAt: ISO8601DateFormatter().string(from: record.savedAt), plainText: "Newsletter"
        )
        XCTAssertEqual(store.ingestGmailNewsletters([dto]), 1)
        XCTAssertEqual(store.ingestGmailNewsletters([dto]), 0)
        let source = try XCTUnwrap(db.fetchItem(id: record.id))
        XCTAssertTrue(source.isFavorite)
        XCTAssertEqual(source.tags, record.tags)
        XCTAssertEqual(store.annotations(for: record.id).first?.id, "rss-highlight")
        var mail = try XCTUnwrap(store.item(for: "gmail-mail-1"))
        XCTAssertFalse(mail.isFavorite)
        XCTAssertEqual(mail.tags, ["Newsletter"])
        mail.tags = []
        XCTAssertFalse(ReaderPodAppStore.permitsAutomaticHydration(mail))
    }

    func testNextArticleGestureMatchesExplicitCompletionInsteadOfPosition() {
        func queued(_ id: String, completed: Bool?, ratio: Double) -> LibraryItemViewModel {
            let row = LocalLibraryRecord(
                id: id, articleID: "article-" + id, canonicalURL: "https://fixture.invalid/" + id,
                sourceDomain: "fixture.invalid", title: id, state: "queue"
            )
            var item = LibraryItemViewModel(from: row, blocks: [], transcriptSegments: [])
            item.readCompleted = completed
            item.progressRatio = ratio
            return item
        }
        let current = queued("active", completed: false, ratio: 0)
        let explicitRead = queued("read", completed: true, ratio: 0)
        let explicitUnread = queued("unread", completed: false, ratio: 1)
        let legacyPartial = queued("legacy", completed: nil, ratio: 0.96)
        func next(_ items: [LibraryItemViewModel]) -> String? {
            ReaderQueueNavigation.next(in: items, currentID: current.id)?.id
        }
        XCTAssertNil(next([current, explicitRead]))
        XCTAssertEqual(next([current, explicitRead, explicitUnread]), explicitUnread.id)
        XCTAssertEqual(next([current, explicitRead, legacyPartial]), legacyPartial.id)
        XCTAssertEqual(next([explicitUnread, current, legacyPartial]), legacyPartial.id)
        XCTAssertEqual(next([explicitUnread, current]), explicitUnread.id)
    }

    func testDiscoverUsesSameSaveForBadgeOpenAndToggle() throws {
        let store = ReaderPodAppStore(
            database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil,
            overrideOnboardingCompleted: true, spotlightAccountIDProvider: { nil }
        )
        let annotationsBefore = store.annotations
        defer { store.dismissUndo(); store.annotations = annotationsBefore }
        func saved(_ id: String, _ article: String, _ url: String, _ state: String) -> LibraryItemViewModel {
            var record = LocalLibraryRecord(
                id: id, articleID: article, canonicalURL: url,
                sourceDomain: "example.org", title: id, state: state
            )
            record.readOwnerKey = ReadingProjection.ownerKey(LiveServicesManager.currentUserID)
            return LibraryItemViewModel(from: record, blocks: [], transcriptSegments: [])
        }
        let url = "https://example.org/Essay"
        func card(_ article: String) -> DiscoverCardItem {
            LiveDiscoverCard(
                catalogItemID: "view", articleID: article, canonicalURL: url + "?utm_source=discover",
                title: "Example", summary: "", authors: [], sourceName: "Example",
                sourceDomain: "example.org", topics: [], publishedAt: "2026-12-10T00:00:00Z"
            ).toDiscoverCardItem(index: 0)
        }
        let a = saved("a", "article-a", url, "queue")
        let b = saved("b", "article-b", url, "archive")
        let ref = card(a.articleID)
        store.items = [b, a]
        XCTAssertEqual(store.makePreviewItem(from: ref).id, a.id)
        XCTAssertTrue(store.isDiscoverCardSaved(ref))
        XCTAssertFalse(store.toggleDiscoverCardInQueue(ref, suppressBanner: true))
        XCTAssertEqual(store.item(for: a.id)?.state, .archive)
        XCTAssertEqual(store.item(for: b.id)?.state, .archive)
        XCTAssertFalse(store.isDiscoverCardSaved(ref))
        XCTAssertTrue(store.makePreviewItem(from: card("ambiguous")).id.hasPrefix("preview-"))
        var privateItem = a
        privateItem.accessState = .authorizedFull
        var otherOwner = b
        otherOwner.readOwnerKey = "different-actor"
        let lowercase = saved("c", "article-c", url.lowercased(), "queue")
        store.items = [privateItem, otherOwner, lowercase]
        XCTAssertFalse(store.isDiscoverCardSaved(ref))
        XCTAssertTrue(store.makePreviewItem(from: ref).id.hasPrefix("preview-"))
        XCTAssertFalse(store.isDiscoverCardSaved(card("article-c")))
        store.items = [a]
        XCTAssertTrue(store.isDiscoverCardSaved(card("another-presentation")))
        let sibling = saved("sibling", a.articleID, url, "queue")
        store.items = [sibling, a]
        for key in ["a", "sibling"] {
            store.annotations.append(ReaderAnnotation(
                id: "annotation-" + key, itemID: key, articleID: a.articleID, articleTitle: key,
                sourceDomain: "example.org", locatorID: "p1", quotedText: "Quote"
            ))
        }
        XCTAssertEqual(store.annotations(for: "a").map(\.id), ["annotation-a"])
        XCTAssertEqual(store.annotations(for: "sibling").map(\.id), ["annotation-sibling"])
        let updated = store.upsertAnnotation(
            item: sibling, locatorID: "p1", quotedText: "Quote", noteBody: "Only on sibling"
        )
        XCTAssertEqual(updated.itemID, sibling.id)
        XCTAssertNotEqual(store.annotations(for: "a").first?.noteBody, "Only on sibling")
        store.rekeyAnnotations(fromItemID: "a", oldArticleID: a.articleID, toItemID: "r", newArticleID: "real")
        XCTAssertEqual(store.annotations.first { $0.id == "annotation-a" }?.itemID, "r")
        XCTAssertEqual(store.annotations.first { $0.id == "annotation-sibling" }?.itemID, "sibling")
    }

    func testArchiveAndRequeuePreserveCanonicalItemAndReadingHistory() throws {
        let database = try ReaderPodDatabase.inMemory()
        let record = LocalLibraryRecord(
            id: "d-q01-item", articleID: "d-q01-article",
            canonicalURL: "https://example.org/essay", sourceDomain: "example.org",
            title: "A saved essay", state: "queue", isFavorite: true, tagsText: "design",
            note: "Keep this note", progressLocatorID: "p1", progressRatio: 0.5
        )
        try database.upsert(record)
        try database.saveContentBlocks(articleID: record.articleID, blocks: [
            ContentBlock(locatorID: "p1", position: 0, blockType: "paragraph", plainText: "Keep this text")
        ])
        let store = ReaderPodAppStore(
            database: database, apiBaseURL: nil, overrideOnboardingCompleted: true,
            spotlightAccountIDProvider: { nil }
        )
        let annotationsBefore = store.annotations
        let timestampsBefore = store.lastReadTimestamps
        defer {
            store.dismissUndo()
            store.annotations = annotationsBefore
            store.lastReadTimestamps = timestampsBefore
        }
        store.annotations.append(ReaderAnnotation(
            id: "d-q01-highlight", itemID: record.id, articleID: record.articleID,
            articleTitle: record.title, sourceDomain: record.sourceDomain,
            locatorID: "p1", quotedText: "Keep this text"
        ))
        store.lastReadTimestamps[record.id] = 101
        store.lastReadTimestamps[record.articleID] = 102
        let card = LiveDiscoverCard(
            catalogItemID: "d-q01-catalog", articleID: "another-feed-id",
            canonicalURL: "https://example.org/essay?utm_source=feed#intro",
            title: record.title, summary: "", authors: [], sourceName: "Example",
            sourceDomain: record.sourceDomain, topics: ["design"], publishedAt: "2026-12-10T00:00:00Z"
        ).toDiscoverCardItem(index: 0)

        func assertRetained(in state: LibraryState) throws {
            store.reloadFromDatabase()
            XCTAssertEqual(store.items.map(\.id), [record.id])
            XCTAssertEqual(store.isDiscoverCardSaved(card), state == .queue)
            let row = try XCTUnwrap(database.fetchItem(id: record.id))
            XCTAssertEqual(row.state, state.rawValue)
            XCTAssertEqual(row.articleID, record.articleID)
            XCTAssertEqual(row.note, record.note)
            XCTAssertTrue(row.isFavorite)
            XCTAssertEqual(row.tags, record.tags)
            XCTAssertEqual(row.progressRatio, record.progressRatio)
            XCTAssertEqual(row.progressLocatorID, record.progressLocatorID)
            XCTAssertEqual(try database.fetchContentBlocks(articleID: row.articleID).first?.plainText, "Keep this text")
            XCTAssertTrue(store.annotations.contains { $0.id == "d-q01-highlight" })
            XCTAssertEqual(store.lastReadTimestamps[record.id], 101)
            XCTAssertEqual(store.lastReadTimestamps[record.articleID], 102)
        }

        XCTAssertTrue(store.isDiscoverCardSaved(card))
        XCTAssertFalse(store.toggleDiscoverCardInQueue(card, suppressBanner: true))
        try assertRetained(in: .archive)
        store.performUndo()
        try assertRetained(in: .queue)
        XCTAssertFalse(store.toggleDiscoverCardInQueue(card, suppressBanner: true))
        try assertRetained(in: .archive)
        let restored = store.saveDiscoverCard(card, recordSaveSignal: false, suppressBanner: true)
        XCTAssertEqual(restored.id, record.id)
        XCTAssertEqual(restored.state, .queue)
        try assertRetained(in: .queue)
    }
}
