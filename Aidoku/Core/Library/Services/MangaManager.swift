//
//  MangaManager.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 8/14/22.
//

import AidokuRunner
import BackgroundTasks
import CoreData
import Nuke
import UIKit

actor MangaManager {
    static let shared = MangaManager()

    private static let taskIdentifier = (Bundle.main.bundleIdentifier ?? "") + ".libraryRefresh"

    private var libraryRefreshTask: Task<Bool, Never>?
    private var onLibraryRefreshProgress: (@MainActor (Progress, String?) -> Void)?

    private static let continuedTaskIdentifier = (Bundle.main.bundleIdentifier ?? "") + ".libraryRefresh.continued"
    private var pendingLibraryRefresh = false

    private var targetCategory: String?
    private var skipReachabilityCheck: Bool = false

    private static let maxConcurrentLibraryUpdateTasks = 10

    nonisolated func getNextChapter(
        manga: AidokuRunner.Manga,
        chapters: [AidokuRunner.Chapter],
        readingHistory: [String: (page: Int, date: Int)],
        sortAscending: Bool
    ) -> AidokuRunner.Chapter? {
        let resumeLastOpened = AppSettings.library.resumeLastOpenedChapter.get()

        // 1. Resume Reading: Find the most recently read chapter that isn't
        // completed, unless the "resume last opened" option is enabled.
        var selectedChapter: AidokuRunner.Chapter?
        var selectedDate: Int = -1

        for chapter in chapters {
            guard
                let history = readingHistory[chapter.id],
                resumeLastOpened || history.page != -1,
                history.date > selectedDate
            else { continue }

            if chapter.locked {
                let identifier = ChapterIdentifier(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: chapter.key)
                let isDownloaded = DownloadManager.shared.getDownloadStatus(for: identifier) == .finished
                guard isDownloaded else { continue }
            }

            selectedDate = history.date
            selectedChapter = chapter
        }

        if let selectedChapter {
            return selectedChapter
        }

        // 2. Fallback: Find first uncompleted chapter in sort order (Start Reading)
        let sorted = sortAscending ? chapters : chapters.reversed()

        return sorted.first(where: { chapter in
            // check cheap conditions before stat-ing the filesystem
            let isCompleted = readingHistory[chapter.id]?.page ?? 0 == -1
            if isCompleted { return false }
            if !chapter.locked { return true }
            let identifier = ChapterIdentifier(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: chapter.key)
            return DownloadManager.shared.getDownloadStatus(for: identifier) == .finished
        })
    }

    /// Fetches the stored chapters for a manga in the user's sort order, along with the next chapter to read.
    nonisolated func getNextChapter(
        mangaId: MangaIdentifier,
        fallbackChapters: [AidokuRunner.Chapter]? = nil,
        fetchIfNeeded: Bool = false
    ) async -> (chapters: [AidokuRunner.Chapter], nextChapter: AidokuRunner.Chapter?) {
        let readingHistory = await CoreDataManager.shared.getReadingHistory(mangaId: mangaId)
        var chapters = await CoreDataManager.shared.getChapters(mangaId: mangaId)
            .map { $0.toNew() }

        // Fall back to loaded/source chapters when no complete list has been stored yet.
        if chapters.isEmpty {
            if let fallbackChapters, !fallbackChapters.isEmpty {
                chapters = fallbackChapters
            } else if fetchIfNeeded, let source = await SourceManager.shared.source(for: mangaId.sourceKey) {
                let manga = AidokuRunner.Manga(sourceKey: mangaId.sourceKey, key: mangaId.mangaKey, title: "")
                let updatedManga = try? await source.getMangaUpdate(
                    manga: manga,
                    needsDetails: false,
                    needsChapters: true
                )
                chapters = updatedManga?.chapters ?? []
            }
        }

        let filters = await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.getMangaChapterFilters(
                mangaId: mangaId,
                context: context
            )
        }
        let sortOption = ChapterSortOption(flags: filters.flags)
        let sortAscending = filters.flags & ChapterFlagMask.sortAscending != 0

        let sortedChapters: [AidokuRunner.Chapter] = switch sortOption {
            case .sourceOrder:
                sortAscending ? chapters.reversed() : chapters
            case .chapter:
                chapters.sorted {
                    let lhs = $0.chapterNumber ?? -1
                    let rhs = $1.chapterNumber ?? -1
                    return sortAscending ? lhs < rhs : lhs > rhs
                }
            case .uploadDate:
                chapters.sorted {
                    let lhs = $0.dateUploaded ?? .distantPast
                    let rhs = $1.dateUploaded ?? .distantPast
                    return sortAscending ? lhs < rhs : lhs > rhs
                }
        }

        let manga = AidokuRunner.Manga(sourceKey: mangaId.sourceKey, key: mangaId.mangaKey, title: "")
        let nextChapter = getNextChapter(
            manga: manga,
            chapters: sortedChapters,
            readingHistory: readingHistory,
            sortAscending: sortAscending
        )

        return (sortedChapters, nextChapter)
    }
}

// MARK: - Library Managing
extension MangaManager {
    func addToLibrary(
        manga: AidokuRunner.Manga,
        chapters: [AidokuRunner.Chapter] = [],
        fetchMangaDetails: Bool = false
    ) async {
        var manga = manga
        var chapters = chapters
        // update manga or chapters
        if fetchMangaDetails || chapters.isEmpty {
            if let source = await SourceManager.shared.source(for: manga.sourceKey) {
                manga = (try? await source.getMangaUpdate(manga: manga, needsDetails: fetchMangaDetails, needsChapters: chapters.isEmpty)) ?? manga
                chapters = manga.chapters ?? chapters
            }
        }
        await CoreDataManager.shared.container.performBackgroundTask { [manga, chapters] context in
            CoreDataManager.shared.addToLibrary(
                manga: manga,
                chapters: chapters,
                context: context
            )
            CoreDataManager.shared.addToDefaultCategory(mangaId: manga.identifier, context: context)
            do {
                try context.save()
            } catch {
                LogManager.logger.error("MangaManager.addToLibrary: \(error.localizedDescription)")
            }
        }
        await Self.finishAddingToLibrary(manga: manga)
    }

    /// Everything that follows a manga being saved to the library.
    private static func finishAddingToLibrary(manga: AidokuRunner.Manga) async {
        // add enhanced trackers
        await TrackerManager.shared.bindEnhancedTrackers(manga: manga)

        let mangaId = manga.identifier
        await MainActor.run {
            NotificationCenter.default.post(name: .addToLibrary, object: mangaId)
            NotificationCenter.default.post(name: .updateLibrary, object: nil)
        }
    }

    func removeFromLibrary(mangaId: MangaIdentifier) async {
        await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.removeFromLibrary(ids: [mangaId], context: context)
            do {
                try context.save()
            } catch {
                LogManager.logger.error("Failed to remove manga: \(error)")
            }
        }
        await Self.finishRemovingFromLibrary(mangaId: mangaId)
    }

    /// Everything that follows a manga being removed from the library.
    private static func finishRemovingFromLibrary(mangaId: MangaIdentifier) async {
        await MainActor.run {
            NotificationCenter.default.post(name: .removeFromLibrary, object: mangaId)
            NotificationCenter.default.post(name: .updateLibrary, object: nil)
            NotificationCenter.default.post(name: .updateTrackers, object: nil)
        }
    }

    func removeFromLibrary(mangaIds: [MangaIdentifier]) async {
        if mangaIds.count > 100 {
            await UIApplication.shared.appDelegate?.showLoadingIndicator()
        }
        await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.removeFromLibrary(ids: mangaIds, context: context)
            do {
                try context.save()
            } catch {
                LogManager.logger.error("Failed to remove multiple manga: \(error)")
            }
        }
        await MainActor.run {
            for id in mangaIds {
                NotificationCenter.default.post(name: .removeFromLibrary, object: id)
            }
            NotificationCenter.default.post(name: .updateLibrary, object: nil)
            NotificationCenter.default.post(name: .updateTrackers, object: nil)
        }
        await UIApplication.shared.appDelegate?.hideLoadingIndicator()
    }

    func restoreToLibrary(
        manga: Manga,
        chapters: [Chapter],
        trackItems: [TrackItem],
        categories: [String]
    ) async {
        let newManga = manga.toNew()
        let newChapters = chapters.map { $0.toNew() }
        let lastOpened = manga.lastOpened
        let lastUpdated = manga.lastUpdated
        let lastUpdatedChapters = manga.lastUpdatedChapters
        let lastChapter = manga.lastChapter
        let lastRead = manga.lastRead
        let dateAdded = manga.dateAdded

        await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.addToLibrary(
                manga: newManga,
                chapters: newChapters,
                context: context
            )

            if let libraryObject = CoreDataManager.shared.getLibraryManga(
                mangaId: newManga.identifier,
                context: context
            ) {
                if
                    let lastOpened,
                    let lastUpdated,
                    let lastUpdatedChapters,
                    let dateAdded
                {
                    libraryObject.lastOpened = lastOpened
                    libraryObject.lastUpdated = lastUpdated
                    libraryObject.lastUpdatedChapters = lastUpdatedChapters
                    libraryObject.lastChapter = lastChapter
                    libraryObject.lastRead = lastRead
                    libraryObject.dateAdded = dateAdded
                }
            }

            for item in trackItems {
                CoreDataManager.shared.createTrack(
                    id: item.id,
                    trackerId: item.trackerId,
                    mangaId: item.mangaId,
                    title: item.title,
                    context: context
                )
            }

            for category in categories {
                let hasCategory = CoreDataManager.shared.hasCategory(title: category, context: context)
                if !hasCategory {
                    CoreDataManager.shared.createCategory(title: category, context: context)
                }
            }
            CoreDataManager.shared.addCategoriesToManga(
                mangaId: newManga.identifier,
                categories: categories,
                context: context
            )

            do {
                try context.save()
            } catch {
                LogManager.logger.error(
                    "MangaManager.restoreToLibrary: \(error.localizedDescription)")
            }
        }
    }

    static func shouldAskForCategories() async -> Bool {
        let categories = await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.getCategoryTitles(sorted: false, context: context)
        }
        guard !categories.isEmpty else { return false }
        if
            let defaultCategory = AppSettings.library.defaultCategory.get(),
            defaultCategory == "none" || categories.contains(defaultCategory)
        {
            return false
        }
        return true
    }
}

// MARK: - Category Managing
extension MangaManager {
    func setCategories(mangaId: MangaIdentifier, categories: [String]) async {
        await CoreDataManager.shared.setMangaCategories(
            mangaId: mangaId,
            categories: categories
        )
        NotificationCenter.default.post(name: .updateMangaCategories, object: MangaInfo(id: mangaId))
    }
}

// MARK: - Library Updating
extension MangaManager {
    nonisolated func register() {
#if !targetEnvironment(simulator)
        let handler: @Sendable (BGTask) -> Void = { [weak self] task in
            let completion = BackgroundTaskCompletion { success in
                task.setTaskCompleted(success: success)
            }
            let worker = Task {
                guard let self else {
                    completion.finish(success: false)
                    return
                }
                let success = await self.runBackgroundRefresh(task)
                completion.finish(success: success)
            }
            task.expirationHandler = {
                // Source and tracker work may not respond to cancellation before the OS deadline.
                completion.finish(success: false)
                worker.cancel()
            }
        }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.taskIdentifier, using: nil, launchHandler: handler)
        if #available(iOS 26.0, *) {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.continuedTaskIdentifier, using: nil, launchHandler: handler)
        }
#endif
    }

    private func runBackgroundRefresh(_ task: BGTask) async -> Bool {
        let continued = task.identifier == Self.continuedTaskIdentifier
        if continued {
            guard pendingLibraryRefresh else { return false }
            pendingLibraryRefresh = false
        }
        let category = continued ? targetCategory : nil
        let skipReachability = continued && skipReachabilityCheck
        if continued {
            targetCategory = nil
            skipReachabilityCheck = false
        }
        // A scheduler task must own its work so expiration cannot cancel another refresh.
        guard libraryRefreshTask == nil else { return false }
        return await refreshLibrary(category: category, skipReachabilityCheck: skipReachability, task: task)
    }

    func cancelLibraryRefresh() {
        libraryRefreshTask?.cancel()
        if pendingLibraryRefresh {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.continuedTaskIdentifier)
            pendingLibraryRefresh = false
            targetCategory = nil
            skipReachabilityCheck = false
        }
    }

    func scheduleLibraryRefresh(allowImmediate: Bool = true) {
        let lastUpdated = AppSettings.library.lastUpdated.get()
        let interval: Double = switch AppSettings.library.updateInterval.get() {
            case "12hours": 43200
            case "daily": 86400
            case "2days": 172800
            case "weekly": 604800
            default: 0
        }
        guard interval > 0 else {
#if !targetEnvironment(simulator)
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskIdentifier)
#endif
            return
        }
        let nextUpdateTime = (allowImmediate ? lastUpdated : max(lastUpdated, Date.now)) + interval

        if nextUpdateTime < Date.now {
            guard !pendingLibraryRefresh, !AppSettings.flags.libraryRefreshInProgress.get() else { return }
            // interval time has passed, refresh now
            Task {
                await refreshLibrary()
            }
        } else {
#if !targetEnvironment(simulator)
            // schedule task for the future
            let request = BGProcessingTaskRequest(identifier: Self.taskIdentifier)
            request.earliestBeginDate = nextUpdateTime
            request.requiresExternalPower = false
            request.requiresNetworkConnectivity = true

            Task {
                do {
                    try await BGTaskScheduler.shared.submit(request: request)
                } catch {
                    LogManager.logger.error("Could not schedule library refresh: \(error)")
                }
            }
#endif
        }
    }

    func backgroundRefreshLibrary(category: String? = nil, skipReachabilityCheck: Bool = false) async {
        guard libraryRefreshTask == nil, !pendingLibraryRefresh else { return }

#if !targetEnvironment(simulator)
        if #available(iOS 26.0, *), AppSettings.library.backgroundRefresh.get(), !ProcessInfo.processInfo.isMacCatalystApp {
            let request = BGContinuedProcessingTaskRequest(
                identifier: Self.continuedTaskIdentifier,
                title: NSLocalizedString("REFRESHING_LIBRARY"),
                subtitle: NSLocalizedString("PROCESSING_ENTRIES")
            )
            request.strategy = .fail
            targetCategory = category
            self.skipReachabilityCheck = skipReachabilityCheck
            pendingLibraryRefresh = true
            do {
                try BGTaskScheduler.shared.submit(request)
                return
            } catch {
                pendingLibraryRefresh = false
                targetCategory = nil
                self.skipReachabilityCheck = false
                LogManager.logger.error("Failed to start background library refresh: \(error)")
            }
        }
#endif

        await refreshLibrary(category: category, skipReachabilityCheck: skipReachabilityCheck)
    }

    /// Refresh manga objects in library. Concurrent callers join the same refresh.
    @discardableResult
    func refreshLibrary(
        category: String? = nil,
        forceAll: Bool = false,
        skipReachabilityCheck: Bool = false,
        task: BGTask? = nil
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        if let libraryRefreshTask {
            return await libraryRefreshTask.value
        }
        guard !pendingLibraryRefresh else { return false }

        AppSettings.flags.libraryRefreshInProgress.set(true)
        let refreshTask = Task {
            let tabController = await UIApplication.shared.firstKeyWindow?.rootViewController as? TabBarController
            // Provide limited background time on systems without continued processing support.
            let backgroundAssertion: LibraryRefreshBackgroundAssertion? = if task == nil {
                await LibraryRefreshBackgroundAssertion {
                    Task { await self.cancelLibraryRefresh() }
                }
            } else {
                nil
            }
            await tabController?.showLibraryRefreshView()
            self.onLibraryRefreshProgress = { progress, title in
                tabController?.setLibraryRefreshProgress(Float(progress.fractionCompleted), title: title)
                let reportingTask = task as? ProgressReporting
                reportingTask?.progress.totalUnitCount = progress.totalUnitCount
                reportingTask?.progress.completedUnitCount = progress.completedUnitCount
                if #available(iOS 26.0, *), let task = task as? BGContinuedProcessingTask {
                    task.updateTitle(
                        NSLocalizedString("REFRESHING_LIBRARY"),
                        subtitle: [
                            title,
                            String(format: NSLocalizedString("%i_OF_%i"), Int(progress.completedUnitCount), Int(progress.totalUnitCount))
                        ].compactMap { $0 }.joined(separator: " · ")
                    )
                }
            }
            await doLibraryRefresh(
                category: category,
                skipReachabilityCheck: skipReachabilityCheck,
                forceAll: forceAll
            )
            let success = !Task.isCancelled
            self.onLibraryRefreshProgress = nil
            await tabController?.hideAccessoryView()
            AppSettings.flags.libraryRefreshInProgress.reset()
            NotificationCenter.default.post(name: .updateLibrary, object: nil)
            // A cancelled or Wi-Fi-blocked refresh must not immediately restart itself.
            scheduleLibraryRefresh(allowImmediate: false)
            await backgroundAssertion?.end()
            libraryRefreshTask = nil
            return success
        }
        libraryRefreshTask = refreshTask
        return await withTaskCancellationHandler {
            await refreshTask.value
        } onCancel: {
            refreshTask.cancel()
        }
    }

    /// Check if a manga should skip updating based on skip options.
    private nonisolated func shouldSkip(
        manga: Manga,
        options: [String],
        excludedCategories: [String] = [],
        loadedSourceKeys: Set<String>,
        context: NSManagedObjectContext
    ) -> Bool {
        // update strategy is never
        if manga.updateStrategy == .never {
            return true
        }
        // next update time hasn't been reached
        if let nextUpdateTime = manga.nextUpdateTime {
            if nextUpdateTime > Date() {
                return true
            }
        }
        // source is missing
        if !loadedSourceKeys.contains(manga.sourceId) {
            return true
        }
        // completed
        if options.contains("completed") && manga.status == .completed {
            return true
        }
        // has unread chapters
        if options.contains("hasUnread") && CoreDataManager.shared.unreadCount(
            mangaId: manga.identifier,
            lang: manga.langFilter,
            scanlators: manga.scanlatorFilter,
            context: context
        ) > 0 {
            return true
        }
        // has no read chapters
        if options.contains("notStarted") && CoreDataManager.shared.readCount(
            mangaId: manga.identifier,
            lang: manga.langFilter,
            scanlators: manga.scanlatorFilter,
            context: context
        ) == 0 {
            return true
        }

        if !excludedCategories.isEmpty {
            // check if excluded via category
            let categories = CoreDataManager.shared.getCategories(
                mangaId: manga.identifier,
                context: context
            ).compactMap { $0.title }

            if !categories.isEmpty {
                if excludedCategories.contains(where: categories.contains) {
                    return true
                }
            }
        }

        return false
    }

    private func doLibraryRefresh(
        category: String?,
        skipReachabilityCheck: Bool,
        forceAll: Bool
    ) async {
        guard !Task.isCancelled else { return }
        // make sure user agent and sources have loaded before doing library refresh
        _ = await UserAgentProvider.shared.getUserAgent()
        guard !Task.isCancelled else { return }
        await SourceManager.shared.waitForSourcesLoad()

        guard !Task.isCancelled else { return }

        // process failed tracker updates first
        await TrackerManager.shared.processPendingUpdates()
        guard !Task.isCancelled else { return }

        // fetch all library items from db
        let allManga = await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.getLibraryManga(category: category, context: context).compactMap { $0.manga?.toManga() }
        }

        // ensure there are manga to update
        guard !allManga.isEmpty else {
            return
        }

        // check if connected to wi-fi
        if
            !skipReachabilityCheck,
            AppSettings.library.updateOnlyOnWifi.get(),
            Reachability.getConnectionType() != .wifi
        {
            return
        }

        let skipOptions = forceAll ? [] : AppSettings.library.skipTitles.get()
        let excludedCategories = forceAll ? [] : AppSettings.library.excludedUpdateCategories.get().filter { $0 != category }
        let updateMetadata = forceAll || AppSettings.library.refreshMetadata.get()

        let allLoadedSourceKeys = await Set(SourceManager.shared.getLoadedSources().map { $0.key })

        // filter items that we should skip
        let filteredManga = await CoreDataManager.shared.container.performBackgroundTask { context in
            allManga.filter { manga in
                !self.shouldSkip(
                    manga: manga,
                    options: skipOptions,
                    excludedCategories: excludedCategories,
                    loadedSourceKeys: allLoadedSourceKeys,
                    context: context
                )
            }
        }

        guard !Task.isCancelled else { return }

        let total = filteredManga.count

        let isBackground = await UIApplication.shared.applicationState != .active
        let notificationsEnabled = isBackground && NotificationManager.shared.isEnabled()

        let tracker = LibraryRefreshTracker(
            total: total,
            notificationsEnabled: notificationsEnabled,
            onProgress: onLibraryRefreshProgress
        )

        // group by source so each source is processed serially, while different sources run in parallel
        var groups: [[LibraryRefreshItem]] = []
        var groupIndexes: [String: Int] = [:]
        for manga in filteredManga {
            let item = LibraryRefreshItem(
                hash: manga.hashValue,
                manga: manga.toNew(),
                identifier: manga.identifier,
                title: manga.title,
                sourceId: manga.sourceId
            )
            if let index = groupIndexes[manga.sourceId] {
                groups[index].append(item)
            } else {
                groupIndexes[manga.sourceId] = groups.count
                groups.append([item])
            }
        }

        let maxConcurrentSources = 4
        await withTaskGroup(of: Void.self) { taskGroup in
            var nextGroup = 0
            func addNext() {
                guard nextGroup < groups.count else { return }
                let items = groups[nextGroup]
                nextGroup += 1
                taskGroup.addTask {
                    await Self.refreshLibraryItems(items, updateMetadata: updateMetadata, tracker: tracker)
                }
            }
            for _ in 0..<maxConcurrentSources {
                addNext()
            }
            while await taskGroup.next() != nil {
                guard !Task.isCancelled else { break }
                addNext()
            }
        }

        let newDetails = await tracker.results
        let pendingNotifications = await tracker.pendingNotifications

        if notificationsEnabled, !pendingNotifications.isEmpty {
            await NotificationManager.shared.notifyNewChapters(pendingNotifications)
        }

        if updateMetadata {
            for mangaItem in filteredManga {
                guard let newInfo = newDetails[mangaItem.hashValue] else { continue }
                mangaItem.load(from: newInfo.toOld())
            }
        }

        if !Task.isCancelled {
            AppSettings.library.lastUpdated.set(Date.now)
        }
    }

    private struct LibraryRefreshItem: Sendable {
        let hash: Int
        let manga: AidokuRunner.Manga
        let identifier: MangaIdentifier
        let title: String?
        let sourceId: String
    }

    // shared state for concurrent library refresh groups
    private actor LibraryRefreshTracker {
        private(set) var results: [Int: AidokuRunner.Manga] = [:]
        private(set) var pendingNotifications: [NotificationManager.NewChaptersSummary] = []

        private let progress: Progress
        private let notificationsEnabled: Bool
        private let onProgress: (@MainActor (Progress, String?) -> Void)?
        private var completed = 0

        init(
            total: Int,
            notificationsEnabled: Bool,
            onProgress: (@MainActor (Progress, String?) -> Void)?
        ) {
            self.progress = Progress(totalUnitCount: Int64(total))
            self.notificationsEnabled = notificationsEnabled
            self.onProgress = onProgress
        }

        func begin(title: String?) async {
            await onProgress?(progress, title)
        }

        func finish(
            title: String?,
            hash: Int,
            details: AidokuRunner.Manga?,
            summary: NotificationManager.NewChaptersSummary?
        ) async {
            if let details {
                results[hash] = details
            }
            if notificationsEnabled, let summary {
                pendingNotifications.append(summary)
            }
            completed += 1
            progress.completedUnitCount = Int64(completed)
            await onProgress?(progress, title)
        }
    }

    // processes the manga of a single source one after another
    private static func refreshLibraryItems(
        _ items: [LibraryRefreshItem],
        updateMetadata: Bool,
        tracker: LibraryRefreshTracker
    ) async {
        for item in items {
            guard !Task.isCancelled else { return }
            await tracker.begin(title: item.title)
            guard !Task.isCancelled else { return }

            guard
                let newManga = try? await SourceManager.shared.source(for: item.sourceId)?
                    .getMangaUpdate(manga: item.manga, needsDetails: updateMetadata, needsChapters: true)
            else {
                guard !Task.isCancelled else { return }
                await tracker.finish(title: item.title, hash: item.hash, details: nil, summary: nil)
                continue
            }

            guard !Task.isCancelled else { return }

            let mangaId = item.identifier
            let mangaTitle = item.title

            let summary = await CoreDataManager.shared.container.performBackgroundTask { context -> NotificationManager.NewChaptersSummary? in
                guard
                    let libraryObject = CoreDataManager.shared.getLibraryManga(
                        mangaId: mangaId,
                        context: context
                    ),
                    let mangaObject = libraryObject.manga
                else {
                    return nil
                }

                // update details
                if updateMetadata {
                    mangaObject.load(from: newManga)
                }

                // update chapters
                guard let chapters = newManga.chapters, !chapters.isEmpty else { return nil }

                let newChapters = CoreDataManager.shared.setChapters(
                    chapters,
                    mangaId: mangaId,
                    context: context
                )
                var notifiableCount = 0
                if !newChapters.isEmpty {
                    // add manga updates
                    let scanlatorFilter = mangaObject.scanlatorFilter ?? []
                    for chapter in newChapters
                    where
                        (mangaObject.langFilter != nil ? chapter.lang == mangaObject.langFilter : true)
                        && (!scanlatorFilter.isEmpty ? scanlatorFilter.contains(chapter.scanlator ?? "") : true)
                    {
                        CoreDataManager.shared.createMangaUpdate(
                            mangaId: mangaId,
                            chapterObject: chapter,
                            context: context
                        )
                        notifiableCount += 1
                    }
                    libraryObject.lastChapter = chapters.compactMap { $0.dateUploaded }.max()
                    libraryObject.lastUpdatedChapters = Date.now
                }

                if updateMetadata || !newChapters.isEmpty {
                    libraryObject.lastUpdated = Date.now
                }

                if context.hasChanges {
                    try? context.save()
                }

                guard notifiableCount > 0 else { return nil }
                let title = mangaObject.title.isEmpty ? (mangaTitle ?? "") : mangaObject.title
                return NotificationManager.NewChaptersSummary(
                    mangaIdentifier: mangaId,
                    mangaTitle: title,
                    chapterCount: notifiableCount
                )
            }

            await tracker.finish(
                title: item.title,
                hash: item.hash,
                details: updateMetadata ? newManga : nil,
                summary: summary
            )
        }
    }

    private func updateLibraryRefreshProgress(_ progress: Progress, title: String?) async {
        await onLibraryRefreshProgress?(progress, title)
    }
}

// MARK: - Detail Editing
extension MangaManager {
    // sets uploaded cover image and returns the new cover url
    func setCover(manga: AidokuRunner.Manga, cover: PlatformImage) async -> String? {
        if manga.isLocal() {
            return await LocalFileManager.shared.setCover(for: manga.key, image: cover)
        }

        // upload cover image to Documents/Covers/id.png
        let documentsDirectory = FileManager.default.documentDirectory
        let targetDirectory = documentsDirectory.appendingPathComponent("Covers")
        let ext = if #available(iOS 17.0, *) {
            "heic"
        } else {
            "png"
        }
        var targetUrl = targetDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        while targetUrl.exists {
            targetUrl = targetDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        }
        targetDirectory.createDirectory()
        do {
            let data = if #available(iOS 17.0, *) {
                cover.heicData()
            } else {
                cover.pngData()
            }
            try data?.write(to: targetUrl)
        } catch {
            LogManager.logger.error("MangaManager.setMangaCover: \(error.localizedDescription)")
            return nil
        }

        // set cover in coredata
        let coverUrl = "aidoku-image:///Covers/\(targetUrl.lastPathComponent)"
        await CoreDataManager.shared.setCover(
            mangaId: manga.identifier,
            coverUrl: coverUrl
        )

        return coverUrl
    }

    func resetCover(manga: AidokuRunner.Manga) async -> String? {
        var cover: String?
        defer {
            // set new cover and get old cover url
            let originalCover = await CoreDataManager.shared.setCover(
                mangaId: manga.identifier,
                coverUrl: cover,
                original: true
            )

            // if the original cover is an aidoku image, remove it
            if originalCover != cover, let originalCover, let url = URL(string: originalCover)?.toAidokuFileUrl() {
                url.removeItem()
            }
        }

        guard let source = await SourceManager.shared.source(for: manga.sourceKey) else { return nil }

        // fetch new manga details (for cover)
        let newManga = try? await source.getMangaUpdate(
            manga: manga,
            needsDetails: true,
            needsChapters: false
        )

        cover = newManga?.cover

        return cover
    }
}

// MARK: Migration
extension MangaManager {
    private static let maxMigrationSaveAttempts = 5

    /// Migrates or copies series to their chosen targets.
    /// - Returns: The identifiers of the old series that had a target but couldn't be migrated. Nothing
    ///   is changed for these.
    @discardableResult
    func migrate(
        copy: Bool,
        forceRemoveFromLibrary: Bool = false,
        fromSeries: [AidokuRunner.Manga],
        toSeries: [MangaIdentifier: AidokuRunner.Manga?],
        withChapters: [MangaIdentifier: [AidokuRunner.Chapter]] = [:],
        progressReport: (@Sendable (Float) -> Void)? = nil
    ) async -> [MangaIdentifier] {
        await migrate(
            copy: copy,
            forceRemoveFromLibrary: forceRemoveFromLibrary,
            fromSeries: fromSeries,
            toSeries: toSeries,
            withChapters: withChapters,
            progressReport: progressReport,
            container: CoreDataManager.shared.container,
            sourceProvider: { await SourceManager.shared.source(for: $0) }
        )
    }

    /// The store and sources are parameters so that tests don't have to touch the user's library.
    func migrate(
        copy: Bool,
        forceRemoveFromLibrary: Bool = false,
        fromSeries: [AidokuRunner.Manga],
        toSeries: [MangaIdentifier: AidokuRunner.Manga?],
        withChapters: [MangaIdentifier: [AidokuRunner.Chapter]] = [:],
        progressReport: (@Sendable (Float) -> Void)? = nil,
        container: NSPersistentContainer,
        sourceProvider: @escaping @Sendable (String) async -> AidokuRunner.Source?
    ) async -> [MangaIdentifier] {
        // fetching is the first half of the progress, and writing is the second
        func reportProgress(_ completed: Int) {
            progressReport?(Float(completed) / Float(fromSeries.count * 2))
        }

        let newDetails = await fetchNewDetails(
            fromSeries: fromSeries,
            toSeries: toSeries,
            withChapters: withChapters,
            sourceProvider: sourceProvider,
            progressReport: reportProgress
        )

        // series share rows (categories, or even the target), so they have to be written one at a time
        var failed: [MangaIdentifier] = []
        for (index, oldManga) in fromSeries.enumerated() {
            if (toSeries[oldManga.identifier] ?? nil) != nil {
                let success = if let (newManga, newChapters) = newDetails[oldManga.identifier] {
                    await Self.migrate(
                        copy: copy,
                        forceRemoveFromLibrary: forceRemoveFromLibrary,
                        from: oldManga,
                        to: newManga,
                        withChapters: newChapters,
                        container: container
                    )
                } else {
                    false
                }
                if !success {
                    failed.append(oldManga.identifier)
                }
            }
            reportProgress(fromSeries.count + index + 1)
        }
        return failed
    }

    private static func migrate(
        copy: Bool,
        forceRemoveFromLibrary: Bool = false,
        from oldManga: AidokuRunner.Manga,
        to newManga: AidokuRunner.Manga,
        withChapters newChapters: [AidokuRunner.Chapter],
        container: NSPersistentContainer
    ) async -> Bool {
        let isSameSeries = oldManga.identifier == newManga.identifier
        let removeOld = copy && forceRemoveFromLibrary && !isSameSeries

        let addedToLibrary = await saveMigration(container: container) { context in
            CoreDataManager.shared.migrateManga(
                copy: copy,
                removeOld: removeOld,
                from: oldManga,
                to: newManga,
                chapters: newChapters,
                context: context
            )
        }
        guard let addedToLibrary else {
            LogManager.logger.error("Unable to migrate \(oldManga.identifier): save failed")
            return false
        }

        // migrate settings
        let oldReadingModeKey = "Reader.readingMode.\(oldManga.identifier)"
        if !isSameSeries, let readingMode = UserDefaults.standard.string(forKey: oldReadingModeKey) {
            UserDefaults.standard.set(readingMode, forKey: "Reader.readingMode.\(newManga.identifier)")
            if !copy {
                UserDefaults.standard.removeObject(forKey: oldReadingModeKey)
            }
        }

        if copy {
            if addedToLibrary {
                await finishAddingToLibrary(manga: newManga)
            }
            if removeOld {
                await finishRemovingFromLibrary(mangaId: oldManga.identifier)
            } else {
                await MainActor.run {
                    NotificationCenter.default.post(name: .updateLibrary, object: nil)
                }
            }
        } else {
            await TrackerManager.shared.bindEnhancedTrackers(manga: newManga)
            NotificationCenter.default.post(name: .migratedManga, object: (from: oldManga, to: newManga))
        }

        return true
    }

    /// Applies the changes for a single series in one save, so that it's migrated completely or not at all.
    ///
    /// The context keeps the default error merge policy. The other policies pick one side of a conflict, which
    /// could drop changes saved since we read the data (such as by a library refresh or iCloud import).
    /// Instead, the series is redone from the current data.
    /// - Returns: The result of the changes, or `nil` if nothing was saved.
    private static func saveMigration<T: Sendable>(
        container: NSPersistentContainer,
        changes: @escaping @Sendable (NSManagedObjectContext) -> T
    ) async -> T? {
        for attempt in 1...maxMigrationSaveAttempts {
            // the error holds managed objects, so it can't be used outside of the context's queue
            let (result, isConflict): (T?, Bool) = await container.performBackgroundTask { context in
                let result = changes(context)
                do {
                    try context.save()
                    return (result, false)
                } catch {
                    LogManager.logger.error("Error saving migration (attempt \(attempt)): \(error)")
                    return (nil, (error as? CocoaError)?.code == .managedObjectMerge)
                }
            }
            guard result == nil, isConflict else { return result }
        }
        return nil
    }

    /// Fetches the details and chapters for each target, keyed by the old series.
    /// Series without a target or that fail to load are left out.
    private func fetchNewDetails(
        fromSeries: [AidokuRunner.Manga],
        toSeries: [MangaIdentifier: AidokuRunner.Manga?],
        withChapters: [MangaIdentifier: [AidokuRunner.Chapter]],
        sourceProvider: @escaping @Sendable (String) async -> AidokuRunner.Source?,
        progressReport: (Int) -> Void
    ) async -> [MangaIdentifier: (AidokuRunner.Manga, [AidokuRunner.Chapter])] {
        await withTaskGroup(
            of: (MangaIdentifier, AidokuRunner.Manga, [AidokuRunner.Chapter])?.self,
            returning: [MangaIdentifier: (AidokuRunner.Manga, [AidokuRunner.Chapter])].self
        ) { group in
            let batchSize = 5
            var ret: [MangaIdentifier: (AidokuRunner.Manga, [AidokuRunner.Chapter])] = [:]
            var counter = 0

            for batch in fromSeries.chunked(into: batchSize) {
                for oldManga in batch {
                    group.addTask {
                        guard let newManga = toSeries[oldManga.identifier] ?? nil else { return nil }
                        guard let source = await sourceProvider(newManga.sourceKey) else {
                            LogManager.logger.error("Unable to migrate \(oldManga.identifier): source \(newManga.sourceKey) isn't loaded")
                            return nil
                        }

                        // an empty list may only mean that the chapters couldn't be loaded earlier
                        let knownChapters = withChapters[oldManga.identifier].flatMap { $0.isEmpty ? nil : $0 }

                        do {
                            let updatedManga = try await source.getMangaUpdate(
                                manga: newManga,
                                needsDetails: true,
                                needsChapters: knownChapters == nil
                            )
                            // chapters are optional, and missing ones aren't the same as there being none
                            guard let chapters = knownChapters ?? updatedManga.chapters else {
                                throw SourceError.missingResult
                            }
                            return (oldManga.identifier, updatedManga, chapters)
                        } catch {
                            LogManager.logger.error("Unable to migrate \(oldManga.identifier): \(error)")
                            return nil
                        }
                    }
                }

                // wait for all results in batch to finish before continuing
                for await result in group {
                    counter += 1
                    progressReport(counter)
                    if let result {
                        ret[result.0] = (result.1, result.2)
                    }
                }
            }

            return ret
        }
    }
}
