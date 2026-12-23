import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit

/// Scroll alignment target for imperative jumps inside `ReaderArticleCollectionLayout`.
enum ReaderScrollAlignment: Equatable {
    case center
    case top
}

/// Exact pixel-level reading anchor captured before a reflow (translation toggle, appearance
/// change, or width change) so the anchored paragraph remains at the exact same screen Y.
struct ReaderPixelAnchor: Equatable {
    let itemID: String
    /// Distance in points from the visible safe-area top (`contentOffset.y + topInset`) to `frame.minY`.
    let viewportOffsetY: CGFloat
}

/// Structural descriptor for one item in section 0 of `ReaderArticleCollectionLayout`.
struct ReaderCollectionLayoutItem: Equatable {
    let id: String
    let isFullBleed: Bool
    let usesHostedSizing: Bool
    let extraTopSpacing: CGFloat
    let extraBottomSpacing: CGFloat
    var zIndex: Int

    init(
        id: String,
        isFullBleed: Bool = false,
        usesHostedSizing: Bool = true,
        extraTopSpacing: CGFloat = 0,
        extraBottomSpacing: CGFloat = 0,
        zIndex: Int = 0
    ) {
        self.id = id
        self.isFullBleed = isFullBleed
        self.usesHostedSizing = usesHostedSizing
        self.extraTopSpacing = extraTopSpacing
        self.extraBottomSpacing = extraBottomSpacing
        self.zIndex = zIndex
    }
}

/// Bounded in-memory cache of self-sized hosted chrome & rich-block heights (masthead, header,
/// hero, headings, tables, code, tweets) so Exit -> Reopen starts with exact Frame-0 heights
/// even for non-prose items above the restored reading position.
@MainActor
final class ReaderChromeHeightCache {
    static let shared = ReaderChromeHeightCache()

    struct Key: Hashable {
        let articleID: String
        let itemID: String
        let widthTenths: Int
        let appearanceLayoutKey: String
        let languageModeRaw: String
        let targetLanguageRaw: String
        let contentSizeCategory: String
    }

    private static let maxEntries = 256
    private var entries: [Key: CGFloat] = [:]
    private var accessOrder: [Key] = []

    init() {}

    func height(for key: Key) -> CGFloat? {
        entries[key]
    }

    func store(_ height: CGFloat, for key: Key) {
        guard height.isFinite, height >= 0 else { return }
        if entries[key] == nil {
            accessOrder.append(key)
        }
        entries[key] = height
        if entries.count > Self.maxEntries, accessOrder.count > Self.maxEntries {
            let overflow = accessOrder.count - Self.maxEntries
            for oldKey in accessOrder.prefix(overflow) {
                entries.removeValue(forKey: oldKey)
            }
            accessOrder.removeFirst(overflow)
        }
    }

    func invalidate(articleID: String, itemIDs: Set<String>) {
        guard !itemIDs.isEmpty else { return }
        entries = entries.filter { !($0.key.articleID == articleID && itemIDs.contains($0.key.itemID)) }
        accessOrder.removeAll { $0.articleID == articleID && itemIDs.contains($0.itemID) }
    }

    func clearAll() {
        entries.removeAll()
        accessOrder.removeAll()
    }
}

/// Deterministic exact-height single-column `UICollectionViewLayout` for `ArticleReaderView`.
///
/// Architectural guarantees:
/// 1. **O(N) Frame Rebuild & O(log N) Visible Query**: Computes exact centered reading frames
///    (`maxColumnWidth: 740`, `horizontalPadding`, `stackBaseSpacing`, per-block `extraTop/Bottom`,
///    full-bleed masthead, `topPadding = DesignTokens.Spacing.lg`, `bottomPadding = 120`) in < 0.1ms.
/// 2. **Frame-0 Zero-Jump Reopen**: Given exact prefix heights from `ReaderBlockHeightEngine` /
///    `TextKit2LayoutCache`, computes exact `targetContentOffsetY` before the first rendered frame.
/// 3. **Atomic Above-Viewport Compensation**: When ANY item strictly above the visible viewport
///    changes height (self-sized SwiftUI cell, uncached image load, streaming translation chunk),
///    applies `contentOffsetAdjustment = CGPoint(x: 0, y: deltaH)` atomically in the same layout
///    invalidation pass so visible content moves by 0.0pt.
@MainActor
final class ReaderArticleCollectionLayout: UICollectionViewLayout {
    static let defaultMaxColumnWidth: CGFloat = 740
    static let defaultTopPadding: CGFloat = DesignTokens.Spacing.lg
    static let defaultBottomPadding: CGFloat = 120
    /// Vertical expansion around visible query rect so overhanging overlays (e.g. "Play from here"
    /// capsule at `y = -26`) stay mounted right up to viewport exit.
    private static let overhangQueryMargin: CGFloat = 44

    var maxColumnWidth: CGFloat = defaultMaxColumnWidth
    var topPadding: CGFloat = defaultTopPadding
    var bottomPadding: CGFloat = defaultBottomPadding
    private(set) var horizontalPadding: CGFloat = 20
    private(set) var stackBaseSpacing: CGFloat = 12

    private(set) var items: [ReaderCollectionLayoutItem] = []
    private(set) var itemHeights: [CGFloat] = []
    private(set) var cachedAttributes: [UICollectionViewLayoutAttributes] = []
    private(set) var itemIndexByID: [String: Int] = [:]
    private(set) var cachedContentSize: CGSize = .zero
    private(set) var lastViewportWidth: CGFloat = 0
    private var isLayoutDirty: Bool = true
    private var preferredSizingBurstByIndex: [Int: (count: Int, uptime: TimeInterval)] = [:]
    private static let maxPreferredSizingBurstsPerWindow = 4
    private static let preferredSizingBurstWindow: TimeInterval = 0.15

    /// Invoked whenever a hosted SwiftUI cell reports a new self-sized height via
    /// `invalidationContext(forPreferredLayoutAttributes:withOriginalAttributes:)`.
    var onHostedCellHeightUpdated: ((_ itemID: String, _ height: CGFloat) -> Void)?

    func columnWidth(for viewportWidth: CGFloat) -> CGFloat {
        guard viewportWidth.isFinite, viewportWidth > 0 else { return 350 }
        return max(200, min(maxColumnWidth, viewportWidth) - (horizontalPadding * 2))
    }

    func configure(
        items: [ReaderCollectionLayoutItem],
        heights: [CGFloat],
        horizontalPadding: CGFloat,
        stackBaseSpacing: CGFloat,
        viewportWidth: CGFloat
    ) {
        precondition(items.count == heights.count, "Layout items and heights must match 1:1")
        self.items = items
        self.itemHeights = heights.map { $0.isFinite ? max(0, $0) : 0 }
        self.horizontalPadding = horizontalPadding
        self.stackBaseSpacing = stackBaseSpacing
        self.itemIndexByID = Dictionary(
            uniqueKeysWithValues: items.enumerated().map { ($1.id, $0) }
        )
        self.preferredSizingBurstByIndex.removeAll()
        self.isLayoutDirty = true
        if viewportWidth.isFinite, viewportWidth > 0 {
            rebuildFrames(viewportWidth: viewportWidth)
        }
    }

    func index(forItemID itemID: String) -> Int? {
        itemIndexByID[itemID]
    }

    func itemID(at index: Int) -> String? {
        guard items.indices.contains(index) else { return nil }
        return items[index].id
    }

    func height(at index: Int) -> CGFloat? {
        guard itemHeights.indices.contains(index) else { return nil }
        return itemHeights[index]
    }

    func frame(forItemID itemID: String) -> CGRect? {
        guard let index = itemIndexByID[itemID], cachedAttributes.indices.contains(index) else {
            return nil
        }
        return cachedAttributes[index].frame
    }

    func visibleBlocks(in viewport: CGRect, content: [ReaderCollectionItem]) -> (
        ids: Set<String>, frames: [String: ReaderBlockVerticalFrame], firstTranslatableID: String?
    ) {
        var allFrames: [String: ReaderBlockVerticalFrame] = [:]
        var textFrames: [String: ReaderBlockVerticalFrame] = [:]
        var firstTranslatableID: String?
        // Layout attributes are in article order, including any chrome before the first block.
        for attrs in layoutAttributesForElements(in: viewport) ?? [] {
            let index = attrs.indexPath.item
            guard content.indices.contains(index), case .block(let block) = content[index],
                  attrs.frame.maxY > viewport.minY, attrs.frame.minY < viewport.maxY else { continue }
            let frame = ReaderBlockVerticalFrame(
                locatorID: block.locatorID,
                minY: Double(attrs.frame.minY - viewport.minY),
                maxY: Double(attrs.frame.maxY - viewport.minY)
            )
            allFrames[block.locatorID] = frame
            if LiveTranslationCache.isTranslatableBlock(block) {
                if firstTranslatableID == nil,
                   TranslationViewportPlanner.isFrameVisible(frame, viewportHeight: Double(viewport.height)) {
                    firstTranslatableID = block.locatorID
                }
            } else if block.blockType == "image" || block.blockType == "video" || block.blockType == "cover"
                        || block.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                continue
            }
            textFrames[block.locatorID] = frame
        }
        return (Set(allFrames.keys), textFrames.isEmpty ? allFrames : textFrames, firstTranslatableID)
    }

    func updateZIndex(_ zIndex: Int, forItemID itemID: String) {
        guard let index = itemIndexByID[itemID], items.indices.contains(index) else { return }
        guard items[index].zIndex != zIndex else { return }
        items[index].zIndex = zIndex
        if cachedAttributes.indices.contains(index) {
            cachedAttributes[index].zIndex = zIndex
        }
    }

    func rebuildFrames(viewportWidth: CGFloat) {
        guard viewportWidth.isFinite, viewportWidth > 0 else { return }
        lastViewportWidth = viewportWidth
        let count = items.count
        var nextAttributes: [UICollectionViewLayoutAttributes] = []
        nextAttributes.reserveCapacity(count)

        let columnOuterWidth = min(maxColumnWidth, viewportWidth)
        let columnOuterX = (viewportWidth - columnOuterWidth) * 0.5
        let contentX = columnOuterX + horizontalPadding
        let contentWidth = max(200, columnOuterWidth - (horizontalPadding * 2))

        var cursorY: CGFloat = 0
        var hasPlacedColumnItem = false
        var previousWasFullBleed = false

        for idx in 0..<count {
            let item = items[idx]
            let height = itemHeights[idx]
            let indexPath = IndexPath(item: idx, section: 0)
            let attrs = UICollectionViewLayoutAttributes(forCellWith: indexPath)
            attrs.zIndex = item.zIndex

            if item.isFullBleed {
                let y = cursorY
                attrs.frame = CGRect(x: 0, y: y, width: viewportWidth, height: height)
                cursorY = y + height + topPadding
                previousWasFullBleed = true
            } else if height <= 0.01 {
                // Zero-height structural sentinel (e.g. "cover" block): occupies no vertical gap.
                attrs.frame = CGRect(x: contentX, y: cursorY, width: contentWidth, height: 0)
                attrs.isHidden = true
            } else {
                if !hasPlacedColumnItem {
                    if !previousWasFullBleed {
                        cursorY += topPadding
                    }
                    cursorY += item.extraTopSpacing
                } else {
                    cursorY += stackBaseSpacing + item.extraTopSpacing
                }
                attrs.frame = CGRect(x: contentX, y: cursorY, width: contentWidth, height: height)
                cursorY += height + item.extraBottomSpacing
                hasPlacedColumnItem = true
                previousWasFullBleed = false
            }

            nextAttributes.append(attrs)
        }

        let totalHeight = count == 0 ? 0 : (cursorY + bottomPadding)
        cachedAttributes = nextAttributes
        cachedContentSize = CGSize(width: viewportWidth, height: totalHeight)
        isLayoutDirty = false
    }

    // MARK: - Deterministic Scroll Offset & Anchor Math

    func targetContentOffsetY(
        forCenteringItemID itemID: String,
        viewportHeight: CGFloat,
        contentInset: UIEdgeInsets,
        alignment: ReaderScrollAlignment = .center
    ) -> CGFloat? {
        guard let itemFrame = frame(forItemID: itemID),
              viewportHeight.isFinite, viewportHeight > 0 else {
            return nil
        }
        let minOffsetY = -contentInset.top
        let maxOffsetY = max(minOffsetY, cachedContentSize.height + contentInset.bottom - viewportHeight)
        let rawY: CGFloat
        switch alignment {
        case .center:
            let visibleHeight = max(1, viewportHeight - contentInset.top - contentInset.bottom)
            let visibleMidYFromBoundsTop = contentInset.top + (visibleHeight * 0.5)
            rawY = itemFrame.midY - visibleMidYFromBoundsTop
        case .top:
            rawY = itemFrame.minY - contentInset.top - 16
        }
        return min(max(rawY, minOffsetY), maxOffsetY)
    }

    func capturePixelAnchor(
        contentOffsetY: CGFloat,
        viewportHeight: CGFloat,
        topInset: CGFloat,
        bottomInset: CGFloat,
        preferredItemID: String? = nil,
        eligibleIDs: Set<String>? = nil
    ) -> ReaderPixelAnchor? {
        let visibleTopY = contentOffsetY + topInset
        if let preferredItemID,
           let preferredFrame = frame(forItemID: preferredItemID),
           preferredFrame.height > 0 {
            return ReaderPixelAnchor(
                itemID: preferredItemID,
                viewportOffsetY: preferredFrame.minY - visibleTopY
            )
        }
        guard viewportHeight > 0, !cachedAttributes.isEmpty else { return nil }
        let visibleHeight = max(1, viewportHeight - topInset - bottomInset)
        let visibleBottomY = visibleTopY + visibleHeight
        let targetMidY = visibleTopY + (visibleHeight * 0.45)

        var bestItemID: String?
        var bestFrame: CGRect?
        var bestDistance = CGFloat.greatestFiniteMagnitude

        for idx in 0..<cachedAttributes.count {
            let attrs = cachedAttributes[idx]
            guard attrs.frame.height > 0,
                  attrs.frame.maxY > visibleTopY,
                  attrs.frame.minY < visibleBottomY else {
                continue
            }
            let item = items[idx]
            if let eligibleIDs, !eligibleIDs.contains(item.id) { continue }
            let distance = abs(attrs.frame.midY - targetMidY)
            if distance < bestDistance {
                bestDistance = distance
                bestItemID = item.id
                bestFrame = attrs.frame
            }
        }
        guard let bestItemID, let bestFrame else { return nil }
        return ReaderPixelAnchor(
            itemID: bestItemID,
            viewportOffsetY: bestFrame.minY - visibleTopY
        )
    }

    func targetContentOffsetY(
        forPreservingAnchor anchor: ReaderPixelAnchor,
        viewportHeight: CGFloat,
        contentInset: UIEdgeInsets
    ) -> CGFloat? {
        guard let itemFrame = frame(forItemID: anchor.itemID),
              viewportHeight.isFinite, viewportHeight > 0 else {
            return nil
        }
        let minOffsetY = -contentInset.top
        let maxOffsetY = max(minOffsetY, cachedContentSize.height + contentInset.bottom - viewportHeight)
        let rawY = itemFrame.minY - anchor.viewportOffsetY - contentInset.top
        return min(max(rawY, minOffsetY), maxOffsetY)
    }

    /// Pure calculation of the vertical `contentOffsetAdjustment` required when item `index`
    /// changes height to `newHeight`, keeping visible content locked at 0.0pt shift if and only if
    /// the resized item sits strictly above the visible viewport.
    func aboveViewportContentOffsetDelta(
        forItemAt index: Int,
        newHeight: CGFloat,
        contentOffsetY: CGFloat,
        topInset: CGFloat
    ) -> CGFloat {
        guard cachedAttributes.indices.contains(index),
              itemHeights.indices.contains(index),
              newHeight.isFinite else {
            return 0
        }
        let clampedNew = max(0, newHeight)
        let oldHeight = itemHeights[index]
        let deltaH = clampedNew - oldHeight
        guard abs(deltaH) >= 0.5 else { return 0 }

        let oldFrame = cachedAttributes[index].frame
        let visibleTopY = contentOffsetY + topInset
        // Strictly above the visible viewport -> shift contentOffset by deltaH so nothing visible jumps.
        guard oldFrame.maxY <= visibleTopY + 1.0 else { return 0 }
        let minOffsetY = -topInset
        return max(minOffsetY - contentOffsetY, deltaH)
    }

    /// Updates `itemHeights[index]` and invalidates the layout cleanly, applying atomic
    /// above-viewport `contentOffsetAdjustment` when `collectionView` is provided.
    @discardableResult
    func applyMeasuredHeight(
        _ newHeight: CGFloat,
        forItemAt index: Int,
        in collectionView: UICollectionView?
    ) -> CGFloat {
        guard itemHeights.indices.contains(index), newHeight.isFinite else { return 0 }
        let clampedNew = max(0, ceil(newHeight))
        let oldHeight = itemHeights[index]
        let deltaH = clampedNew - oldHeight
        guard abs(deltaH) >= 0.5 else { return 0 }

        let offsetAdjustment: CGFloat
        if let collectionView {
            offsetAdjustment = aboveViewportContentOffsetDelta(
                forItemAt: index,
                newHeight: clampedNew,
                contentOffsetY: collectionView.contentOffset.y,
                topInset: collectionView.adjustedContentInset.top
            )
        } else {
            offsetAdjustment = 0
        }

        itemHeights[index] = clampedNew
        let width = collectionView?.bounds.width ?? lastViewportWidth
        if width.isFinite, width > 0 {
            rebuildFrames(viewportWidth: width)
        } else {
            isLayoutDirty = true
        }

        if collectionView != nil {
            let context = UICollectionViewLayoutInvalidationContext()
            if abs(offsetAdjustment) >= 0.5 {
                context.contentOffsetAdjustment = CGPoint(x: 0, y: offsetAdjustment)
            }
            let affectedPaths = (index..<items.count).map { IndexPath(item: $0, section: 0) }
            context.invalidateItems(at: affectedPaths)
            context.contentSizeAdjustment = CGSize(width: 0, height: deltaH)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            invalidateLayout(with: context)
            CATransaction.commit()
        }
        return offsetAdjustment
    }

    // MARK: - UICollectionViewLayout Overrides

    override func prepare() {
        super.prepare()
        guard let collectionView else { return }
        let width = collectionView.bounds.width
        guard width.isFinite, width > 0 else { return }
        if isLayoutDirty || abs(width - lastViewportWidth) > 0.5 || cachedAttributes.count != items.count {
            rebuildFrames(viewportWidth: width)
        }
    }

    override var collectionViewContentSize: CGSize {
        cachedContentSize
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard !cachedAttributes.isEmpty else { return [] }
        let queryMinY = rect.minY - Self.overhangQueryMargin
        let queryMaxY = rect.maxY + Self.overhangQueryMargin

        // Binary search for the first attribute whose maxY >= queryMinY.
        var low = 0
        var high = cachedAttributes.count
        while low < high {
            let mid = (low + high) / 2
            if cachedAttributes[mid].frame.maxY < queryMinY {
                low = mid + 1
            } else {
                high = mid
            }
        }

        var result: [UICollectionViewLayoutAttributes] = []
        var idx = low
        while idx < cachedAttributes.count {
            let attrs = cachedAttributes[idx]
            if attrs.frame.minY > queryMaxY {
                break
            }
            if !attrs.isHidden {
                let copy = (attrs.copy() as? UICollectionViewLayoutAttributes) ?? attrs
                result.append(copy)
            }
            idx += 1
        }
        return result
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard indexPath.section == 0, cachedAttributes.indices.contains(indexPath.item) else {
            return nil
        }
        let attrs = cachedAttributes[indexPath.item]
        return (attrs.copy() as? UICollectionViewLayoutAttributes) ?? attrs
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        abs(newBounds.width - lastViewportWidth) > 0.5
    }

    override func shouldInvalidateLayout(
        forPreferredLayoutAttributes preferredAttributes: UICollectionViewLayoutAttributes,
        withOriginalAttributes originalAttributes: UICollectionViewLayoutAttributes
    ) -> Bool {
        let index = preferredAttributes.indexPath.item
        guard preferredAttributes.indexPath.section == 0,
              itemHeights.indices.contains(index),
              items[index].usesHostedSizing,
              preferredAttributes.size.height.isFinite else {
            return false
        }
        let targetHeight = max(0, ceil(preferredAttributes.size.height))
        guard abs(targetHeight - itemHeights[index]) >= 1.0 else {
            return false
        }
        let now = ProcessInfo.processInfo.systemUptime
        if let burst = preferredSizingBurstByIndex[index],
           (now - burst.uptime) < Self.preferredSizingBurstWindow,
           burst.count >= Self.maxPreferredSizingBurstsPerWindow {
            return false
        }
        return true
    }

    override func invalidationContext(
        forPreferredLayoutAttributes preferredAttributes: UICollectionViewLayoutAttributes,
        withOriginalAttributes originalAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutInvalidationContext {
        let context = super.invalidationContext(
            forPreferredLayoutAttributes: preferredAttributes,
            withOriginalAttributes: originalAttributes
        )
        let index = preferredAttributes.indexPath.item
        guard preferredAttributes.indexPath.section == 0,
              itemHeights.indices.contains(index),
              items[index].usesHostedSizing,
              preferredAttributes.size.height.isFinite else {
            return context
        }

        let newHeight = max(0, ceil(preferredAttributes.size.height))
        let oldHeight = itemHeights[index]
        let deltaH = newHeight - oldHeight
        guard abs(deltaH) >= 1.0 else { return context }

        let now = ProcessInfo.processInfo.systemUptime
        if let burst = preferredSizingBurstByIndex[index],
           (now - burst.uptime) < Self.preferredSizingBurstWindow {
            preferredSizingBurstByIndex[index] = (burst.count + 1, burst.uptime)
        } else {
            preferredSizingBurstByIndex[index] = (1, now)
        }

        let offsetDelta: CGFloat
        if let collectionView {
            offsetDelta = aboveViewportContentOffsetDelta(
                forItemAt: index,
                newHeight: newHeight,
                contentOffsetY: collectionView.contentOffset.y,
                topInset: collectionView.adjustedContentInset.top
            )
        } else {
            offsetDelta = 0
        }

        itemHeights[index] = newHeight
        let width = collectionView?.bounds.width ?? lastViewportWidth
        if width.isFinite, width > 0 {
            rebuildFrames(viewportWidth: width)
        } else {
            isLayoutDirty = true
        }

        if abs(offsetDelta) >= 0.5 {
            context.contentOffsetAdjustment = CGPoint(x: 0, y: offsetDelta)
        }
        context.contentSizeAdjustment = CGSize(width: 0, height: deltaH)
        let affectedPaths = (index..<items.count).map { IndexPath(item: $0, section: 0) }
        context.invalidateItems(at: affectedPaths)

        if items.indices.contains(index) {
            onHostedCellHeightUpdated?(items[index].id, newHeight)
        }
        return context
    }
}
#endif
