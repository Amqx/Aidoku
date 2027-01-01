//
//  ReaderWebtoonViewController.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 9/27/22.
//

import AidokuRunner
import AsyncDisplayKit
import Nuke
import UIKit

class ReaderWebtoonViewController: ZoomableCollectionViewController {
    let viewModel: ReaderWebtoonViewModel
    weak var delegate: ReaderHoldingDelegate?

    var chapter: AidokuRunner.Chapter?
    var readingMode: ReadingMode = .webtoon {
        didSet {
            let layout = collectionNode.collectionViewLayout as? VerticalContentOffsetPreservingLayout
            layout?.spacing = readingMode == .webtoon ? 0 : 15
            collectionNode.invalidateCalculatedLayout()
        }
    }

    private let pillarboxLayoutState = ReaderPillarboxLayoutState()

    // Indicates if infinite scroll is enabled
    private lazy var infinite = UserDefaults.standard.bool(forKey: "Reader.verticalInfiniteScroll")
    // How many pages before the end of the last chapter the next one starts loading
    private lazy var pagesToPreload = UserDefaults.standard.integer(forKey: "Reader.pagesToPreload")
    // How many chapters we allow to be held in memory
    private let maxRetainedChapters = 3
    private var loadingPrevious = false
    private var loadingNext = false

    // The chapters currently shown in the reader view
    private var chapters: [AidokuRunner.Chapter] = []
    // The pages corresponding to the `chapters` variable
    private var pages: [[Page]] = []

    // Indicates if the page slider is currently in use
    private var isSliding = false
    // Indicates if a zoom gesture is in progress
    var isZooming = false
    // Indicates if a scroll is in progress
    private var isScrolling = false
    // Indicates if an info refresh should be done if info pages are off screen
    private var needsInfoRefresh = false
    // How many size transitions haven't completed yet, so overlapping ones share the first anchor
    private var pendingSizeTransitions = 0
    private(set) var isContentScrolling = false {
        didSet {
            guard isContentScrolling != oldValue else { return }
            onContentScrollingChange?(isContentScrolling)
        }
    }

    // Stores the last calculated page number
    private var previousPage = 0

    private var autoScrollDisplayLink: CADisplayLink?
    private var autoScrollLastTimestamp: CFTimeInterval?
    private var autoScrollPausedForUserInteraction = false

    private(set) var isAutoScrolling = false {
        didSet {
            guard isAutoScrolling != oldValue else { return }
            // keep the screen awake while auto scrolling, since the user isn't touching it
            UIApplication.shared.isIdleTimerDisabled = isAutoScrolling
            onAutoScrollStateChange?(isAutoScrolling)
        }
    }
    var onAutoScrollStateChange: ((Bool) -> Void)?
    var onContentScrollingChange: ((Bool) -> Void)?

    init(
        source: AidokuRunner.Source?,
        manga: AidokuRunner.Manga,
        temporaryPageStore: ReaderTemporaryPageStore
    ) {
        self.viewModel = ReaderWebtoonViewModel(
            source: source,
            manga: manga,
            temporaryPageStore: temporaryPageStore
        )
        super.init(layout: VerticalContentOffsetPreservingLayout())
    }

    deinit {
        autoScrollDisplayLink?.invalidate()
    }

    override func configure() {
        super.configure()

        collectionNode.delegate = self
        collectionNode.dataSource = self
//        collectionNode.view.prefetchDataSource = self
//        collectionNode.isPrefetchingEnabled = true

        // override texture's automatic decreased preloading range
        collectionNode.setTuningParameters(collectionNode.tuningParameters(for: .display), for: .minimum, rangeType: .display)
        collectionNode.setTuningParameters(collectionNode.tuningParameters(for: .preload), for: .minimum, rangeType: .preload)
        collectionNode.setTuningParameters(collectionNode.tuningParameters(for: .display), for: .lowMemory, rangeType: .display)
        collectionNode.setTuningParameters(collectionNode.tuningParameters(for: .preload), for: .lowMemory, rangeType: .preload)

        scrollView.contentInset = .zero
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.bounces = false // bouncing can cause issues with page appending
        scrollView.scrollsToTop = false // dont want status bar tap to work
        scrollView.panGestureRecognizer.addTarget(self, action: #selector(handleAutoScrollPan(_:)))
        scrollNode.insetsLayoutMarginsFromSafeArea = false

        if #available(iOS 27.0, *) {
            scrollView.topEdgeEffect.style = .soft
            scrollView.bottomEdgeEffect.style = .soft
            collectionNode.view.topEdgeEffect.isHidden = true
            collectionNode.view.bottomEdgeEffect.isHidden = true
        }

        collectionNode.contentInset = .zero
        collectionNode.showsVerticalScrollIndicator = false
        collectionNode.showsHorizontalScrollIndicator = false
        collectionNode.view.contentInsetAdjustmentBehavior = .never
        collectionNode.view.bounces = false
        collectionNode.view.scrollsToTop = false

        collectionNode.automaticallyManagesSubnodes = true
        collectionNode.shouldAnimateSizeChanges = false
        collectionNode.insetsLayoutMarginsFromSafeArea = false

        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 5

        zoomView.doubleTapEnabled = !UserDefaults.standard.bool(forKey: "Reader.disableDoubleTap")
        zoomView.onZoomScaleChanged = { [weak self] scale in
            self?.clearSliderPosition()
            self?.setLiveTextButtonHidden(scale != 1)
        }

        // set initial portrait state before view presentation
        let isPortrait = view.bounds.size.height >= view.bounds.size.width
        pillarboxLayoutState.setIsPortrait(isPortrait)
    }

    override func observe() {
        addObserver(forName: "Reader.verticalInfiniteScroll") { [weak self] notification in
            self?.infinite = notification.object as? Bool ?? UserDefaults.standard.bool(forKey: "Reader.verticalInfiniteScroll")
        }
        addObserver(forName: "Reader.pagesToPreload") { [weak self] notification in
            self?.pagesToPreload = notification.object as? Int
                ?? UserDefaults.standard.integer(forKey: "Reader.pagesToPreload")
        }
        addObserver(forName: "Reader.disableDoubleTap") { [weak self] notification in
            self?.zoomView.doubleTapEnabled = !(notification.object as? Bool ?? UserDefaults.standard.bool(forKey: "Reader.disableDoubleTap"))
        }
        addObserver(forName: .readerShowingBars) { [weak self] _ in
            self?.setLiveTextButtonHidden(false)
        }
        addObserver(forName: .readerHidingBars) { [weak self] _ in
            self?.setLiveTextButtonHidden(true)
        }

        addObserver(forName: UIApplication.didReceiveMemoryWarningNotification.rawValue) { _ in
            CrashReporter.warn("memory warning — \(String(format: "%.1f", CrashReporter.memoryFootprint))MB in use")

            // clear image memory cache
            ImagePipeline.shared.configuration.imageCache?.removeAll()
        }
    }

    enum ScreenPosition {
        case top
        case middle
        case bottom
    }

    /// Get the current row of the page view at `pos`
    func getCurrentPagePath(pos: ScreenPosition = .middle) -> IndexPath? {
        let additional: CGFloat
        switch pos {
            case .top: additional = 0
            case .middle: additional = collectionNode.bounds.height / 2
            case .bottom: additional = collectionNode.bounds.height
        }
        let currentPoint = CGPoint(x: collectionNode.contentOffset.x, y: collectionNode.contentOffset.y + additional)
        if let indexPath = collectionNode.indexPathForItem(at: currentPoint) {
            return indexPath
        }
        // the point is in the gap between two pages, so use the page above it
        guard let layout = collectionNode.collectionViewLayout as? VerticalContentOffsetPreservingLayout else { return nil }
        let gap = layout.spacing * layout.getScale()
        return collectionNode.indexPathForItem(at: CGPoint(x: currentPoint.x, y: currentPoint.y - gap))
    }

    func getCurrentPage() -> Int {
        guard
            let chapter = chapter,
            let chapterIndex = chapters.firstIndex(of: chapter),
            let currentPages = pages[safe: chapterIndex]
        else { return 0 }
        let pageRow = getCurrentPagePath()?.row ?? 0
        let hasStartInfo = currentPages.first?.type != .imagePage
        return min(
            max(pageRow + (hasStartInfo ? 0 : 1), 0),
            currentPages.count - (hasStartInfo ? 1 : 0)
        )
    }

    /// A one-line dump of everything that has to stay in sync for the collection node not to tra
    private var consistencySnapshot: String {
        let nodeSections = collectionNode.numberOfSections
        let modelItems = pages.map(\.count)
        let nodeItems = (0..<nodeSections).map { collectionNode.numberOfItems(inSection: $0) }
        let matches = pages.count == nodeSections && modelItems == nodeItems
        return "model \(pages.count)\(modelItems) node \(nodeSections)\(nodeItems)"
            + (matches ? "" : " ← MISMATCH")
    }

    /// The chapters currently backing the sections, for log lines.
    private var chapterSnapshot: String {
        let current = chapter.map { chapters.firstIndex(of: $0).map(String.init) ?? "not-in-list" } ?? "nil"
        return "chapters \(chapters.map(\.key)) current \(chapter?.key ?? "nil") at \(current)"
    }

    /// Put the collection node back into the full preload range.
    private func restorePreloadRange() {
        (collectionNode as ASRangeControllerUpdateRangeProtocol).updateCurrentRange(with: .full)
    }

    private func canTrimSection(at index: Int) -> Bool {
        guard
            chapters.count > maxRetainedChapters,
            pages.indices.contains(index),
            chapters.indices.contains(index),
            let layout = collectionNode.collectionViewLayout as? VerticalContentOffsetPreservingLayout
        else { return false }
        if let chapter, chapters.firstIndex(of: chapter) == index { return false }

        // test the section's frame against the viewport rather than sampling index paths
        guard
            !pages[index].isEmpty,
            let firstFrame = layout.layoutAttributesForItem(at: IndexPath(item: 0, section: index))?.frame,
            let lastFrame = layout.layoutAttributesForItem(at: IndexPath(item: pages[index].count - 1, section: index))?.frame,
            firstFrame.height > 0,
            lastFrame.height > 0
        else { return false }
        let visible = CGRect(origin: collectionNode.contentOffset, size: collectionNode.bounds.size)
        return lastFrame.maxY <= visible.minY || firstFrame.minY >= visible.maxY
    }

    /// Stop holding the position picked with the slider, so that the reader can be scrolled from it.
    private func clearSliderPosition() {
        (collectionNode.collectionViewLayout as? VerticalContentOffsetPreservingLayout)?.clearPinnedPosition()
    }

    private func setLiveTextButtonHidden(_ hidden: Bool) {
        collectionNode.visibleNodes.forEach {
            guard let pageNode = $0 as? ReaderWebtoonPageNode else { return }
            if hidden || delegate?.barsHidden == true {
                pageNode.setLiveTextHidden(true)
            } else {
                let scale = zoomView.scrollNode.view.zoomScale
                pageNode.setLiveTextHidden(scale != 1)
            }
        }
    }
}

// MARK: - Auto Scroll
extension ReaderWebtoonViewController {
    func toggleAutoScroll() {
        if isAutoScrolling {
            stopAutoScroll()
        } else {
            startAutoScroll()
        }
    }

    func stopAutoScroll() {
        isAutoScrolling = false
        autoScrollPausedForUserInteraction = false
        autoScrollLastTimestamp = nil
        autoScrollDisplayLink?.invalidate()
        autoScrollDisplayLink = nil

        updateContentScrollingState()
    }

    private func startAutoScroll() {
        guard !isAutoScrolling else { return }

        isAutoScrolling = true
        resumeAutoScroll()

        let displayLink = CADisplayLink(target: self, selector: #selector(handleAutoScrollFrame(_:)))
        displayLink.add(to: .main, forMode: .common)
        autoScrollDisplayLink = displayLink

        updateContentScrollingState()
    }

    func pauseAutoScroll() {
        guard isAutoScrolling else { return }
        autoScrollPausedForUserInteraction = true
        autoScrollLastTimestamp = nil
        updateContentScrollingState()
    }

    func resumeAutoScroll() {
        guard isAutoScrolling else { return }
        autoScrollPausedForUserInteraction = false
        autoScrollLastTimestamp = nil
        updateContentScrollingState()
    }

    @objc private func handleAutoScrollPan(_ gesture: UIPanGestureRecognizer) {
        guard gesture.state == .began else { return }
        pauseAutoScroll()
    }

    @objc private func handleAutoScrollFrame(_ displayLink: CADisplayLink) {
        defer { autoScrollLastTimestamp = displayLink.timestamp }

        guard
            isAutoScrolling,
            !autoScrollPausedForUserInteraction,
            !isZooming,
            !isSliding,
            let previousTimestamp = autoScrollLastTimestamp
        else {
            return
        }

        clearSliderPosition()
        restorePreloadRange()

        let speed = max(UserDefaults.standard.integer(forKey: "Reader.autoScrollSpeed"), 1)
        let distance = CGFloat(speed * 100) * CGFloat(displayLink.timestamp - previousTimestamp)
        let minimumY = -scrollView.adjustedContentInset.top
        let maximumY = max(
            minimumY,
            scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
        )
        let nextY = min(max(scrollView.contentOffset.y + distance, minimumY), maximumY)

        scrollView.setContentOffset(.init(x: scrollView.contentOffset.x, y: nextY), animated: false)

        if nextY >= maximumY {
            stopAutoScroll()

            if infinite {
                isScrolling = false
                checkInfiniteLoad()
            }
        }
    }

    private func updateContentScrollingState() {
        isContentScrolling =
            scrollView.isDragging
            || scrollView.isDecelerating
            || (isAutoScrolling && !autoScrollPausedForUserInteraction)
    }
}

// MARK: - Scroll View Delegate
extension ReaderWebtoonViewController {
    override func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        super.scrollViewWillBeginDragging(scrollView)
        clearSliderPosition()
        restorePreloadRange()
        pauseAutoScroll()
        setLiveTextButtonHidden(true)
        updateContentScrollingState()
    }

    // Update current page when scrolling
    override func scrollViewDidScroll(_ scrollView: UIScrollView) {
        super.scrollViewDidScroll(scrollView)

        isScrolling = true

        // ignore if page slider is being used
        guard !isSliding && !isZooming else { return }

        guard
            let chapter = chapter,
            let chapterIndex = chapters.firstIndex(of: chapter)
        else { return }

        let pagePath = getCurrentPagePath()
        let pageSection = pagePath?.section ?? 0

        if infinite {
            // check if we need to switch chapters
            if chapterIndex > 0 && pageSection < chapterIndex {
                CrashReporter.breadcrumb("scroll crossed into section \(pageSection) (was \(chapterIndex)), moving back")
                movePreviousChapter()
                needsInfoRefresh = true
            } else if chapterIndex < chapters.count - 1 {
                if pageSection > chapterIndex {
                    CrashReporter.breadcrumb("scroll crossed into section \(pageSection) (was \(chapterIndex)), moving forward")
                    moveNextChapter()
                    needsInfoRefresh = true
                }
            }
        }

        // update page number
        let page = getCurrentPage()
        if previousPage != page {
            previousPage = page
            delegate?.setCurrentPage(page, position: nil)
        }
    }

    // disable slider movement while zooming
    // zooming sometimes causes page count to jitter between two pages
    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        isZooming = true
        stopAutoScroll()
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        isZooming = false
        scrollViewDidScroll(scrollView)
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        clearSliderPosition()

        // Stop active scroll deceleration before capturing the rotation anchor.
        let offset = scrollView.contentOffset
        scrollView.setContentOffset(offset, animated: false)
        collectionNode.contentOffset = offset

        let layout = collectionNode.collectionViewLayout as? VerticalContentOffsetPreservingLayout
        // a transition that starts before the last one completes would capture an in-between position
        if pendingSizeTransitions == 0 {
            layout?.preserveVisiblePosition()
        }
        pendingSizeTransitions += 1

        super.viewWillTransition(to: size, with: coordinator)

        coordinator.animate { [weak self] _ in
            guard let self else { return }

            let isPortrait = size.height >= size.width
            pillarboxLayoutState.setIsPortrait(isPortrait)

            self.collectionNode.invalidateCalculatedLayout()
            self.collectionNode.collectionViewLayout.invalidateLayout()
            self.zoomView.adjustContentSize()
        } completion: { [weak self] _ in
            guard let self else { return }

            // restore the anchor against the final bounds, rather than relying on the collection view
            // to have asked for a target offset (it may not, or may ask before the size settles)
            collectionNode.view.layoutIfNeeded()
            let offset = layout?.preservedContentOffset() ?? collectionNode.contentOffset
            pendingSizeTransitions -= 1
            if pendingSizeTransitions == 0 {
                layout?.clearPreservedPosition()
            }
            zoomView.adjustContentSize()
            scrollView.contentOffset = offset
            collectionNode.contentOffset = offset
        }
    }
}

// MARK: - Context Menu
extension ReaderWebtoonViewController: UIContextMenuInteractionDelegate {
    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard
            case let point = interaction.location(in: collectionNode.view),
            let indexPath = collectionNode.indexPathForItem(at: point),
            let node = collectionNode.nodeForItem(at: indexPath) as? ReaderWebtoonPageNode,
            let image = node.imageNode.image,
            !UserDefaults.standard.bool(forKey: "Reader.disableQuickActions")
        else {
            return nil
        }
        // disable when live text highlighting is active
        if
            #available(iOS 16.0, *),
            let imageAnalaysisInteraction = node.imageNode.imageAnalaysisInteraction,
            imageAnalaysisInteraction.selectableItemsHighlighted
        {
            return nil
        }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil, actionProvider: { [weak self] _ in
            guard let self else { return nil }

            let shareAction = UIAction(
                title: NSLocalizedString("SHARE"),
                image: UIImage(systemName: "square.and.arrow.up")
            ) { _ in
                let items = [image]
                let activityController = UIActivityViewController(activityItems: items, applicationActivities: nil)

                activityController.popoverPresentationController?.sourceView = self.view
                activityController.popoverPresentationController?.sourceRect = CGRect(origin: location, size: .zero)

                self.present(activityController, animated: true)
            }

            let saveToPhotosAction = UIAction(
                title: NSLocalizedString("SAVE_TO_PHOTOS"),
                image: UIImage(systemName: "square.and.arrow.down")
            ) { _ in
                image.saveToAlbum(viewController: self)
            }

            let reloadAction = UIAction(
                title: NSLocalizedString("RELOAD"),
                image: UIImage(systemName: "arrow.clockwise")
            ) { _ in
                Task { @MainActor in
                    await self.reloadPageImage(for: node)
                }
            }

            return UIMenu(title: "", children: [shareAction, saveToPhotosAction, reloadAction])
        })
    }

    /// Reloads the page image for the given webtoon page node
    @MainActor
    private func reloadPageImage(for node: ReaderWebtoonPageNode) async {
        let success = await node.reloadCurrentImage()
        if !success {
            // Show error feedback if reload failed
            showReloadError()
        }
    }

    /// Shows an error message when image reload fails
    private func showReloadError() {
        let alert = UIAlertController(
            title: NSLocalizedString("RELOAD_FAILED"),
            message: NSLocalizedString("RELOAD_FAILED_TEXT"),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: NSLocalizedString("OK"), style: .default))
        present(alert, animated: true)
    }
}

// MARK: - Infinite Scroll
extension ReaderWebtoonViewController {

    // check for infinite load when deceleration stops
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if UserDefaults.standard.bool(forKey: "Reader.hideBarsOnSwipe") {
            delegate?.hideBars()
        }

        guard !decelerate else {
            return
        }
        setLiveTextButtonHidden(false)

        if infinite {
            isScrolling = false
            checkInfiniteLoad()
        }
        resumeAutoScroll()
        updateContentScrollingState()
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        setLiveTextButtonHidden(false)
        if infinite {
            isScrolling = false
            checkInfiniteLoad()
        }
        resumeAutoScroll()
        updateContentScrollingState()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        setLiveTextButtonHidden(false)
        if infinite {
            isScrolling = false
            checkInfiniteLoad()
        }
    }

    // check if at the top or bottom to append the next/prev chapter
    func checkInfiniteLoad() {
        // prepend previous chapter
        if !loadingPrevious {
            let topPath = getCurrentPagePath(pos: .top)
            if topPath == nil || (topPath?.section == 0 && topPath?.row == 0) {
                CrashReporter.breadcrumb(
                    "checkInfiniteLoad: prepending, top path \(topPath.map(String.init(describing:)) ?? "nil")"
                        + " offset \(Int(collectionNode.contentOffset.y)) — \(chapterSnapshot)"
                )
                loadingPrevious = true
                Task {
                    await prependPreviousChapter()
                    loadingPrevious = false
                }
            }
        }
        let bottomPath = getCurrentPagePath(pos: .bottom)

        // mark the current chapter completed at the end of its own section, which isn't
        // necessarily the last one now that the next chapter can be appended early
        if
            let chapter,
            let chapterIndex = chapters.firstIndex(of: chapter),
            let chapterPages = pages[safe: chapterIndex],
            let bottomPath,
            bottomPath.section == chapterIndex && bottomPath.item == chapterPages.count - 1
        {
            delegate?.setCompleted()
        }

        if !loadingNext {
            let lastSection = pages.count - 1
            let lastItem = (pages.last?.count ?? 0) - 1
            let atEnd = bottomPath == nil || (bottomPath?.section == lastSection && bottomPath?.item == lastItem)
            // append the next chapter before reaching the end, so its pages have time to load
            let withinPreloadRange = bottomPath?.section == lastSection
                && lastItem - (bottomPath?.item ?? lastItem) <= pagesToPreload

            if atEnd || withinPreloadRange {
                CrashReporter.breadcrumb(
                    "checkInfiniteLoad: appending, bottom path \(bottomPath.map(String.init(describing:)) ?? "nil")"
                        + " atEnd \(atEnd) withinPreloadRange \(withinPreloadRange) — \(chapterSnapshot)"
                )
                loadingNext = true
                Task {
                    await appendNextChapter()
                    loadingNext = false
                }
            }
        }
    }

    /// Prepend the previous chapter's pages
    func prependPreviousChapter() async {
        guard let prevChapter = delegate?.getPreviousChapter() else {
            CrashReporter.breadcrumb("prepend: no previous chapter, bailing")
            return
        }
        guard !chapters.contains(prevChapter) else {
            CrashReporter.breadcrumb("prepend: \(prevChapter.key) already in the list, bailing")
            return
        }
        CrashReporter.breadcrumb("prepend: preloading \(prevChapter.key)")
        // hold our own reference: an append can preload into the shared slot while we're parked
        let preloadedPages = await viewModel.preload(chapter: prevChapter)

        // check if pages failed to load
        if preloadedPages.isEmpty {
            CrashReporter.breadcrumb("prepend: \(prevChapter.key) preloaded 0 pages, bailing")
            return
        }
        CrashReporter.breadcrumb("prepend: \(prevChapter.key) preloaded \(preloadedPages.count) pages")

        // wait until zooming and scrolling stops
        while isZooming || isScrolling {
            CrashReporter.breadcrumb("prepend: waiting (zooming \(isZooming) scrolling \(isScrolling))")
            try? await Task.sleep(nanoseconds: 500_000_000)
        }

        var chapterPages = [Page(
            type: .prevInfoPage,
            sourceId: viewModel.source?.key ?? viewModel.manga.sourceKey,
            chapterId: prevChapter.key,
            index: -1
        )] + preloadedPages
        // A trimmed chapter may have owned the separator before the retained neighbor.
        if pages.first?.first?.type == .imagePage {
            chapterPages.append(Page(
                type: .nextInfoPage,
                sourceId: viewModel.source?.key ?? viewModel.manga.sourceKey,
                chapterId: prevChapter.key,
                index: -2
            ))
        }
        chapters.insert(prevChapter, at: 0)
        pages.insert(chapterPages, at: 0)

        let layout = collectionNode.collectionViewLayout as? VerticalContentOffsetPreservingLayout
        layout?.preserveOffsetAcrossChangeAbove()

        CrashReporter.breadcrumb("prepend: inserting section 0 — \(consistencySnapshot)")

        // disable animations and adjust offset before re-enabling
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setAnimationDuration(0)
        await collectionNode.performBatch(animated: false) {
            collectionNode.insertSections(IndexSet(integer: 0))
        }
        CrashReporter.breadcrumb("prepend: inserted section 0 — \(consistencySnapshot)")

        // settle the insert's offset adjustment before the trim changes the content size again,
        // so the two don't fold into one delta
        collectionNode.view.layoutIfNeeded()

        // trim the newest section once the window is full. it sits below the viewport, so the
        // offset needs no adjustment. skip it while an append is in flight, since that task
        // resumes with a chapter it resolved before parking and would leave a gap in the list
        let trimIndex = pages.count - 1
        if !loadingNext, canTrimSection(at: trimIndex) {
            CrashReporter.breadcrumb("prepend: trimming section \(trimIndex) (\(chapters[trimIndex].key))")
            chapters.removeLast()
            pages.removeLast()
            await collectionNode.performBatch(animated: false) {
                collectionNode.deleteSections(IndexSet(integer: trimIndex))
            }
            CrashReporter.breadcrumb("prepend: trimmed — \(consistencySnapshot)")
        }

        self.scrollView.contentOffset = self.collectionNode.contentOffset
        self.zoomView.adjustContentSize()
        CATransaction.commit()
    }

    /// Append the next chapter's pages
    func appendNextChapter() async {
        guard let nextChapter = delegate?.getNextChapter() else {
            CrashReporter.breadcrumb("append: no next chapter, bailing")
            return
        }
        guard !chapters.contains(nextChapter) else {
            CrashReporter.breadcrumb("append: \(nextChapter.key) already in the list, bailing")
            return
        }
        CrashReporter.breadcrumb("append: preloading \(nextChapter.key)")
        let preloadedPages = await viewModel.preload(chapter: nextChapter)

        // check if pages failed to load
        if preloadedPages.isEmpty {
            CrashReporter.breadcrumb("append: \(nextChapter.key) preloaded 0 pages, bailing")
            return
        }
        CrashReporter.breadcrumb("append: \(nextChapter.key) preloaded \(preloadedPages.count) pages")

        // wait until zooming and scrolling stops
        while isZooming || isScrolling {
            CrashReporter.breadcrumb("append: waiting (zooming \(isZooming) scrolling \(isScrolling))")
            try? await Task.sleep(nanoseconds: 500_000_000)
        }

        var chapterPages = preloadedPages + [Page(
            type: .nextInfoPage,
            sourceId: viewModel.source?.key ?? viewModel.manga.sourceKey,
            chapterId: nextChapter.id,
            index: -2
        )]
        // A trimmed chapter may have owned the separator after the retained neighbor.
        if pages.last?.last?.type == .imagePage {
            chapterPages.insert(Page(
                type: .prevInfoPage,
                sourceId: viewModel.source?.key ?? viewModel.manga.sourceKey,
                chapterId: nextChapter.key,
                index: -1
            ), at: 0)
        }
        chapters.append(nextChapter)
        pages.append(chapterPages)

        CrashReporter.breadcrumb("append: inserting section \(pages.count - 1) — \(consistencySnapshot)")

        // disable animations and adjust offset before re-enabling
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setAnimationDuration(0)
        await collectionNode.performBatch(animated: false) {
            collectionNode.insertSections(IndexSet(integer: pages.count - 1))
        }
        CrashReporter.breadcrumb("append: inserted — \(consistencySnapshot)")

        collectionNode.view.layoutIfNeeded()

        if !loadingPrevious, canTrimSection(at: 0) {
            CrashReporter.breadcrumb("append: trimming section 0 (\(chapters[0].key))")
            // preserve the visible cell as its section index changes
            let layout = collectionNode.collectionViewLayout as? VerticalContentOffsetPreservingLayout
            layout?.preserveOffsetAcrossChangeAbove()
            chapters.removeFirst()
            pages.removeFirst()
            await collectionNode.performBatch(animated: false) {
                collectionNode.deleteSections(IndexSet(integer: 0))
            }
            CrashReporter.breadcrumb("append: trimmed — \(consistencySnapshot)")
        }

        scrollView.contentOffset = self.collectionNode.contentOffset
        zoomView.adjustContentSize()
        CATransaction.commit()
    }

    /// Switch current chapter to previous
    func movePreviousChapter() {
        guard
            let currChapter = chapter,
            let chapterIndex = chapters.firstIndex(of: currChapter),
            let chapter = chapters[safe: chapterIndex - 1],
            let pages = pages[safe: chapterIndex - 1]
        else {
            CrashReporter.breadcrumb("movePrevious: bailed — \(chapterSnapshot)")
            return
        }
        CrashReporter.breadcrumb("movePrevious: now on \(chapter.key) (section \(chapterIndex - 1))")
        self.chapter = chapter
        delegate?.setChapter(chapter)
        delegate?.setPages(pages.filter({ $0.type == .imagePage }))
        viewModel.setPages(chapter: chapter, pages: pages)
    }

    /// Switch current chapter to next
    func moveNextChapter() {
        guard
            let currChapter = chapter,
            let chapterIndex = chapters.firstIndex(of: currChapter),
            let chapter = chapters[safe: chapterIndex + 1],
            let pages = pages[safe: chapterIndex + 1]
        else {
            CrashReporter.breadcrumb("moveNext: bailed — \(chapterSnapshot)")
            return
        }
        CrashReporter.breadcrumb("moveNext: now on \(chapter.key) (section \(chapterIndex + 1))")
        self.chapter = chapter
        delegate?.setChapter(chapter)
        delegate?.setPages(pages.filter({ $0.type == .imagePage }))
        viewModel.setPages(chapter: chapter, pages: pages)
    }

    /// Refresh info page chapter info
    func refreshInfoPages() {
        let paths = pages.enumerated().flatMap { section, pages in
            pages.enumerated().compactMap { item, page in
                if page.type != .imagePage {
                    return IndexPath(item: item, section: section)
                } else {
                    return nil
                }
            }
        }
        let nodeSections = collectionNode.numberOfSections
        let outOfBounds = paths.filter {
            $0.section >= nodeSections || $0.item >= collectionNode.numberOfItems(inSection: $0.section)
        }
        if outOfBounds.isEmpty {
            CrashReporter.breadcrumb("refreshInfoPages: reloading \(paths.count) paths — \(consistencySnapshot)")
        } else {
            CrashReporter.warn(
                "refreshInfoPages: \(outOfBounds.count) of \(paths.count) paths are out of bounds"
                    + " \(outOfBounds.map(String.init(describing:))) — \(consistencySnapshot)"
            )
        }

        collectionNode.performBatchUpdates {
            collectionNode.reloadItems(at: paths)
        } completion: { finished in
            if finished {
                Task { @MainActor in
                    self.zoomView.adjustContentSize()
                }
            }
        }
    }
}

// MARK: - Reader Delegate
extension ReaderWebtoonViewController: ReaderReaderDelegate {
    func moveLeft() {
        clearSliderPosition()
        let offset = CGPoint(
            x: collectionNode.contentOffset.x,
            y: max(
                0,
                collectionNode.contentOffset.y - collectionNode.bounds.height * 2/3
            )
        )
        scrollView.setContentOffset(
            offset,
            animated: UserDefaults.standard.bool(forKey: "Reader.animatePageTransitions")
        )
    }

    func moveRight() {
        clearSliderPosition()
        let offset = CGPoint(
            x: collectionNode.contentOffset.x,
            y: min(
                scrollView.contentSize.height - scrollView.bounds.height,
                collectionNode.contentOffset.y + collectionNode.bounds.height * 2/3
            )
        )
        scrollView.setContentOffset(
            offset,
            animated: UserDefaults.standard.bool(forKey: "Reader.animatePageTransitions")
        )
    }

    func sliderMoved(value: CGFloat) {
        isSliding = true

        // get slider area
        guard
            let chapter = chapter,
            let chapterIndex = chapters.firstIndex(of: chapter),
            let layout = self.collectionNode.collectionViewLayout as? VerticalContentOffsetPreservingLayout,
            let currentPages = pages[safe: chapterIndex]
        else { return }

        let hasStartInfo = currentPages.first?.type != .imagePage
        let hasEndInfo = currentPages.last?.type != .imagePage
        let firstItem = hasStartInfo ? 1 : 0
        let endItem = max(firstItem, currentPages.count - (hasEndInfo ? 1 : 0))

        // go by page rather than by height, since the heights of pages that haven't loaded are unknown
        guard let offset = layout.pinPosition(
            progress: value,
            section: chapterIndex,
            items: firstItem..<endItem
        ) else { return }

        scrollView.setContentOffset(offset, animated: false)

        let page = getCurrentPage()
        delegate?.displayPage(page)
    }

    func sliderStopped(value: CGFloat) {
        isSliding = false
        scrollViewDidScroll(collectionNode.view)
    }

    func setChapter(_ chapter: AidokuRunner.Chapter, startPage: Int) {
        CrashReporter.note(
            "setChapter: \(chapter.key) startPage \(startPage)"
                + " (loadingNext \(loadingNext) loadingPrevious \(loadingPrevious)) — \(chapterSnapshot)"
        )
        clearSliderPosition()
        self.chapter = chapter
        chapters = [chapter]

        Task {
            await viewModel.loadPages(chapter: chapter)
            delegate?.setPages(viewModel.pages)
            if viewModel.pages.isEmpty {
                pages = []
                await collectionNode.reloadData()
                return
            }
            let sourceId = viewModel.source?.key ?? viewModel.manga.sourceKey
            pages = [[
                Page(
                    type: .prevInfoPage,
                    sourceId: sourceId,
                    chapterId: chapter.key,
                    index: -1
                )
            ] + viewModel.pages + [
                Page(
                    type: .nextInfoPage,
                    sourceId: sourceId,
                    chapterId: chapter.key,
                    index: -2
                )
            ]]

            var startPage = startPage
            if startPage < 1 {
                startPage = 1
            } else if startPage > viewModel.pages.count {
                startPage = viewModel.pages.count
            }

            CrashReporter.breadcrumb("setChapter: reloading with \(pages.first?.count ?? 0) pages")
            await collectionNode.reloadData()
            CrashReporter.breadcrumb("setChapter: reloaded — \(consistencySnapshot)")
            zoomView.adjustContentSize()

            // scroll to first page
            collectionNode.scrollToItem(
                at: IndexPath(row: startPage, section: 0),
                at: .top,
                animated: false
            )
            scrollView.contentOffset = collectionNode.contentOffset
        }
    }
}

// MARK: - Collection View Delegate
extension ReaderWebtoonViewController: ASCollectionDelegate {

    // Refresh info pages after they move off screen
    func collectionNode(_ collectionNode: ASCollectionNode, didEndDisplayingItemWith node: ASCellNode) {
        guard needsInfoRefresh else { return }
        if node is ReaderWebtoonTransitionNode {
            CrashReporter.breadcrumb("transition node left the screen, refreshing info pages")
            needsInfoRefresh = false
            refreshInfoPages()
        }
    }
}

// MARK: - Data Source
extension ReaderWebtoonViewController: ASCollectionDataSource {

    func numberOfSections(in collectionNode: ASCollectionNode) -> Int {
        pages.count
    }

    func collectionNode(
        _ collectionNode: ASCollectionNode,
        numberOfItemsInSection section: Int
    ) -> Int {
        guard section < pages.count else {
            CrashReporter.warn("numberOfItems asked for section \(section), model has \(pages.map(\.count))")
            return 0
        }
        return pages[section].count
    }

    func collectionNode(
        _ collectionNode: ASCollectionNode,
        nodeBlockForItemAt indexPath: IndexPath
    ) -> ASCellNodeBlock {
        guard let chapter else { return { ASCellNode() } }
        guard
            let sectionPages = pages[safe: indexPath.section],
            var page = sectionPages[safe: indexPath.item]
        else {
            CrashReporter.warn("nodeBlock asked for \(indexPath), model has \(pages.map(\.count))")
            return { ASCellNode() }
        }
        if page.type == .imagePage {
            // image page
            return { [weak self] in
                guard
                    let self,
                    let temporaryPageStore = self.viewModel.temporaryPageStore
                else {
                    return ASCellNode()
                }
                let cell = ReaderWebtoonPageNode(
                    source: self.viewModel.source,
                    page: page,
                    temporaryPageStore: temporaryPageStore,
                    pillarboxLayoutState: self.pillarboxLayoutState
                )
                cell.delegate = self
                return cell
            }
        } else {
            // transition page
            let chapterIndex = chapters.firstIndex(of: chapter) ?? 0

            // determine page type
            if (indexPath.section == chapterIndex && indexPath.item == 0)
                || (indexPath.section == chapterIndex - 1 && indexPath.item > 0) {
                page.type = .prevInfoPage
            } else {
                page.type = .nextInfoPage
            }

            let to = page.type == .prevInfoPage
                ? self.delegate?.getPreviousChapter()
                : self.delegate?.getNextChapter()
            return {
                ReaderWebtoonTransitionNode(
                    transition: .init(
                        type: page.type == .prevInfoPage ? .prev : .next,
                        from: chapter,
                        to: to
                    ),
                    pillarboxLayoutState: self.pillarboxLayoutState
                )
            }
        }
    }
}
