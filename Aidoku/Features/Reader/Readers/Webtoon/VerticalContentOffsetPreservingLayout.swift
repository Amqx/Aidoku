//
//  VerticalContentOffsetPreservingLayout.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 3/1/23.
//  Thanks to Mantton (https://github.com/Mantton) for this.
//

import UIKit
import AsyncDisplayKit

class VerticalContentOffsetPreservingLayout: UICollectionViewFlowLayout {

    private(set) var isChangingCellsAbove: Bool = false
    var onOffsetPreserved: ((CGPoint) -> Void)?

    func preserveOffsetAcrossChangeAbove() {
        isChangingCellsAbove = true
    }

    var spacing: CGFloat {
        get { minimumLineSpacing }
        set { minimumLineSpacing = newValue }
    }

    private var scale: CGFloat = 1

    private var contentSize = CGSize.zero
    override var collectionViewContentSize: CGSize {
        contentSize
    }

    private var currentAttributes: [IndexPath: UICollectionViewLayoutAttributes] = [:]
    private var itemIdentifiers: [IndexPath: AnyHashable] = [:]

    private struct ViewportAnchor {
        let indexPath: IndexPath
        // the anchored node, so the anchor follows its page if sections change above it
        let identifier: AnyHashable?
        let position: CGPoint
    }

    private var preservedViewportAnchor: ViewportAnchor?

    func preserveVisiblePosition() {
        guard let collectionView else { return }

        let bounds = collectionView.bounds
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        guard
            let attributes = layoutAttributesForElements(in: bounds)?
                .filter({ $0.representedElementCategory == .cell && $0.frame.width > 0 && $0.frame.height > 0 })
                .min(by: {
                    let first = max($0.frame.minY - center.y, center.y - $0.frame.maxY, 0)
                    let second = max($1.frame.minY - center.y, center.y - $1.frame.maxY, 0)
                    return first < second
                })
        else {
            preservedViewportAnchor = nil
            return
        }

        preservedViewportAnchor = ViewportAnchor(
            indexPath: attributes.indexPath,
            identifier: itemIdentifiers[attributes.indexPath],
            position: CGPoint(
                x: (center.x - attributes.frame.minX) / attributes.frame.width,
                y: (center.y - attributes.frame.minY) / attributes.frame.height
            )
        )
    }

    func clearPreservedPosition() {
        preservedViewportAnchor = nil
    }

    private struct PinnedPosition {
        let indexPath: IndexPath
        let identifier: AnyHashable?
        // how far into the page the center of the viewport should be
        let fraction: CGFloat
        // the items of the section that the viewport should stay within
        let items: Range<Int>
    }

    private var pinnedPosition: PinnedPosition?

    /// Pins the viewport to a position in a section, where every item takes up an equal share of `progress`.
    ///
    /// Pages that haven't loaded only have a placeholder height, so the offset for a position changes
    /// as they load. The position is kept across layout passes until `clearPinnedPosition` is called.
    /// - Returns: The content offset for the position in the current layout.
    func pinPosition(progress: CGFloat, section: Int, items: Range<Int>) -> CGPoint? {
        guard !items.isEmpty else {
            pinnedPosition = nil
            return nil
        }
        let position = min(max(progress, 0), 1) * CGFloat(items.count)
        let index = min(Int(position), items.count - 1)
        let indexPath = IndexPath(item: items.lowerBound + index, section: section)
        pinnedPosition = PinnedPosition(
            indexPath: indexPath,
            identifier: itemIdentifiers[indexPath],
            fraction: position - CGFloat(index),
            items: items
        )
        return pinnedContentOffset()
    }

    func clearPinnedPosition() {
        pinnedPosition = nil
    }

    private func pinnedContentOffset() -> CGPoint? {
        guard
            let collectionView,
            let pinnedPosition,
            let indexPath = currentIndexPath(for: pinnedPosition.identifier, fallback: pinnedPosition.indexPath),
            let frame = currentAttributes[indexPath]?.frame,
            let first = currentAttributes[IndexPath(item: pinnedPosition.items.lowerBound, section: indexPath.section)]?.frame,
            let last = currentAttributes[IndexPath(item: pinnedPosition.items.upperBound - 1, section: indexPath.section)]?.frame
        else { return nil }

        let height = collectionView.bounds.height
        let target = frame.minY + frame.height * pinnedPosition.fraction - height / 2
        return CGPoint(
            x: collectionView.contentOffset.x,
            y: max(min(target, last.maxY - height), first.minY)
        )
    }

    /// The index path an item has in the current layout, which changes if sections are added or removed above it.
    private func currentIndexPath(for identifier: AnyHashable?, fallback: IndexPath) -> IndexPath? {
        guard let identifier else { return fallback }
        return itemIdentifiers.first(where: { $0.value == identifier })?.key
    }

    override init() {
        super.init()
        scrollDirection = .vertical
        minimumInteritemSpacing = 0
        minimumLineSpacing = 0
        sectionInset = .zero
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepare() {
        guard let collectionView else { return }

        // Anchor the top visible cell using the previous layout. Node identity survives
        // chapter insertion/removal, which changes the visible cell's section index.
        let anchor = isChangingCellsAbove ? currentAttributes.values
            .filter { $0.frame.maxY > collectionView.contentOffset.y }
            .min { $0.frame.minY < $1.frame.minY } : nil
        let anchorIdentifier = anchor.flatMap { itemIdentifiers[$0.indexPath] }
        let oldAnchorY = anchor?.frame.minY
        isChangingCellsAbove = false

        // calculate collection view size
        currentAttributes = [:]
        itemIdentifiers = [:]

        var origin: CGFloat = 0
        let width = collectionView.bounds.size.width

        for section in 0..<collectionView.numberOfSections {
            for itemIndex in 0..<collectionView.numberOfItems(inSection: section) {
                let indexPath = IndexPath(item: itemIndex, section: section)
                let attributes = UICollectionViewLayoutAttributes(forCellWith: indexPath)

                let size = CGSize(width: width, height: getHeight(for: indexPath))
                attributes.frame = CGRect(origin: CGPoint(x: 0, y: origin), size: size)
                currentAttributes[indexPath] = attributes
                itemIdentifiers[indexPath] = itemIdentifier(for: indexPath)

                origin += attributes.frame.size.height + minimumLineSpacing
            }
        }

        // scale for zoom
        let size = CGSize(width: width, height: origin)
        let transform = CGAffineTransform(scaleX: scale, y: scale)
        contentSize = size.applying(transform)

        if scale != 1 {
            // adjust cells for zoom
            for section in 0..<collectionView.numberOfSections {
                for itemIndex in 0..<collectionView.numberOfItems(inSection: section) {
                    let indexPath = IndexPath(item: itemIndex, section: section)
                    if let origFrame = currentAttributes[indexPath]?.frame {
                        let frame = CGRect(
                            origin: CGPoint(
                                x: origFrame.origin.x / size.width * contentSize.width,
                                y: origFrame.origin.y / origin * contentSize.height
                            ),
                            size: origFrame.size.applying(transform)
                        )
                        // setting frame without transform doesn't scale content,
                        // and setting frame with transform messes up the scale
                        currentAttributes[indexPath]?.transform = transform
                        currentAttributes[indexPath]?.center = CGPoint(
                            x: frame.origin.x + frame.width / 2,
                            y: frame.origin.y + frame.height / 2
                        )
                    }
                }
            }
        }

        if let offset = pinnedContentOffset() {
            if offset != collectionView.contentOffset {
                UIView.performWithoutAnimation {
                    collectionView.contentOffset = offset
                    onOffsetPreserved?(offset)
                }
            }
            return
        }

        // Only movement of the anchor counts. Resizing this cell or cells below it
        // must not drag the viewport toward the end of the chapter.
        if
            let anchorIdentifier, let oldAnchorY,
            let newIndexPath = itemIdentifiers.first(where: { $0.value == anchorIdentifier })?.key,
            let newAnchorY = currentAttributes[newIndexPath]?.frame.minY
        {
            UIView.performWithoutAnimation {
                let offset = CGPoint(
                    x: collectionView.contentOffset.x,
                    y: collectionView.contentOffset.y + newAnchorY - oldAnchorY
                )
                collectionView.contentOffset = offset
                onOffsetPreserved?(offset)
            }
        }
    }

    func itemIdentifier(for indexPath: IndexPath) -> AnyHashable? {
        guard
            let collectionView = collectionView as? ASCollectionView,
            let node = collectionView.collectionNode?.nodeForItem(at: indexPath)
        else { return nil }
        return ObjectIdentifier(node)
    }

    func getHeight(for indexPath: IndexPath) -> CGFloat {
        guard
            let collectionView = collectionView as? ASCollectionView,
            let collectionNode = collectionView.collectionNode,
            let node = collectionNode.nodeForItem(at: indexPath) as? HeightQueryable
        else {
            return 0
        }
        return node.getHeight(for: collectionView.bounds.size)
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        currentAttributes[indexPath]
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        var attributes: [UICollectionViewLayoutAttributes] = []
        for item in currentAttributes where rect.intersects(item.value.frame) {
            attributes.append(item.value)
        }
        return attributes
    }

    override func targetContentOffset(forProposedContentOffset proposedContentOffset: CGPoint) -> CGPoint {
        preservedContentOffset() ?? proposedContentOffset
    }

    /// The content offset that puts the preserved anchor back at the center of the current bounds.
    func preservedContentOffset() -> CGPoint? {
        guard let collectionView, let anchor = preservedViewportAnchor else { return nil }

        guard
            let indexPath = currentIndexPath(for: anchor.identifier, fallback: anchor.indexPath),
            let attributes = layoutAttributesForItem(at: indexPath)
        else { return nil }

        let frame = attributes.frame
        let size = collectionView.bounds.size
        let inset = collectionView.adjustedContentInset
        let minimum = CGPoint(x: -inset.left, y: -inset.top)
        let maximum = CGPoint(
            x: max(minimum.x, collectionViewContentSize.width - size.width + inset.right),
            y: max(minimum.y, collectionViewContentSize.height - size.height + inset.bottom)
        )

        return CGPoint(
            x: min(max(frame.minX + frame.width * anchor.position.x - size.width / 2, minimum.x), maximum.x),
            y: min(max(frame.minY + frame.height * anchor.position.y - size.height / 2, minimum.y), maximum.y)
        )
    }
}

// MARK: - Zoom Support
extension VerticalContentOffsetPreservingLayout: @MainActor ZoomableLayoutProtocol {
    func getScale() -> CGFloat {
        scale
    }

    func setScale(_ scale: CGFloat) {
        self.scale = scale
    }
}
