//
//  HistoryView+ViewModel.swift
//  Aidoku
//
//  Created by Skitty on 7/31/25.
//

import AidokuRunner
import Combine
import SwiftUI

extension HistoryView {
    @MainActor
    class ViewModel: ObservableObject {
        @Published var filteredHistory: [Int: HistorySection] = [:]
        @Published var sourceCache: [String: AidokuRunner.Source] = [:]
        @Published var mangaCache: [MangaIdentifier: AidokuRunner.Manga] = [:]
        @Published var chapterCache: [ChapterIdentifier: AidokuRunner.Chapter] = [:]

        enum LoadingState {
            case idle  // more available to laod
            case loading  // currently loading more
            case complete  // nothing more to load
        }

        @Published var loadingState: LoadingState = .idle

        private var offset = 0
        private var historyData: [Int: [HistoryEntry]] = [:]
        private var loadTask: Task<Bool, Never>?
        private var historyReloadGeneration = 0

        private var searchQuery: String = ""
        private var searchTask: Task<Void, Never>?

        private var missingMangaQueue: [MangaIdentifier: Set<String>] = [:]  // [mangaKey: Set<chapterId>]
        private var missingMangaOrder: [MangaIdentifier] = []
        private var mangaLoadTask: Task<Void, Never>?
        private let maxConcurrentLoads = 3

        private let batchSize = 100

        private var cancellables = Set<AnyCancellable>()

        init() {
            registerNotifications()
        }
    }
}

extension HistoryView.ViewModel {
    private func registerNotifications() {
        NotificationCenter.default.publisher(for: .updateHistory)
            .sink { [weak self] _ in
                // reset all cached history entries
                guard let self else { return }
                Task { @MainActor in
                    _ = await self.loadTask?.value
                    self.historyReloadGeneration += 1
                    self.loadTask = nil
                    self.filteredHistory = [:]
                    self.historyData = [:]
                    self.offset = 0
                    self.loadingState = .idle
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .historyAdded)
            .sink { [weak self] output in
                // fetch new history entries
                guard
                    let self,
                    let chapters = output.object as? [ChapterIdentifier]
                else {
                    return
                }
                Task { @MainActor in
                    var refreshingDays = Set<Int>()
                    if chapters.count == 1, let chapterId = chapters.first {
                        // check if there's existing history to remove first
                        if
                            self.chapterCache[chapterId] != nil
                                || self.missingMangaQueue[chapterId.mangaIdentifier] != nil,
                            let day = self.removeStoredHistory(
                                chapterId: chapterId,
                                updateFilteredHistory: false
                            )
                        {
                            refreshingDays.insert(day)
                        }
                    }
                    await self.fetchNew(count: chapters.count, refreshingDays: refreshingDays)
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .historyRemoved)
            .sink { [weak self] output in
                // remove history entries
                guard let self else { return }
                Task { @MainActor in
                    if let chapters = output.object as? [ChapterIdentifier] {
                        self.removeStoredHistory(chapterIds: chapters)
                    } else if let mangaId = output.object as? MangaIdentifier {
                        self.removeStoredHistory(mangaId: mangaId)
                    }
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .historySet)
            .sink { [weak self] output in
                // remove existing history entry and add new one
                guard
                    let self,
                    let item = output.object as? (chapterId: ChapterIdentifier, page: Int)
                else {
                    return
                }
                Task { @MainActor in
                    var refreshingDays = Set<Int>()
                    // a history entry might exist already, so remove it
                    if
                        self.chapterCache[item.chapterId] != nil
                            || self.missingMangaQueue[item.chapterId.mangaIdentifier] != nil,
                        let day = self.removeStoredHistory(
                            chapterId: item.chapterId,
                            updateFilteredHistory: false
                        )
                    {
                        refreshingDays.insert(day)
                    }
                    // add new chapter history to the top
                    await self.fetchNew(count: 1, refreshingDays: refreshingDays)
                }
            }
            .store(in: &cancellables)
    }
}

// MARK: Loading
extension HistoryView.ViewModel {
    // fetch a specified number of new history entries (that will be appended to the top)
    func fetchNew(count: Int, refreshingDays: Set<Int> = []) async {
        if let loadTask {
            _ = await loadTask.value
        }

        loadTask = Task.detached {
            // offset needs to be the number of items before today, in case of entries in the future
            let now = Date()
            let offset = await self.historyData.reduce(into: 0) { offset, section in
                switch section.key {
                    case ..<0: // future
                        offset += section.value.count
                    case 0: // today
                        offset += section.value.prefix(while: { $0.date >= now }).count
                    default: // past
                        break
                }
            }
            let newObjectCount = await self.processHistoryObjects(
                limit: count,
                offset: offset,
                refreshingDays: refreshingDays
            )
            await self.increaseOffset(by: newObjectCount)
            return false
        }
        _ = await loadTask?.value
    }

    // load more history entries (called when scrolling to the bottom)
    func loadMore() async {
        guard loadingState == .idle else { return }

        let generation = historyReloadGeneration
        loadingState = .loading

        if loadTask == nil {
            loadTask = Task.detached { [offset] in
                let newObjectCount = await self.processHistoryObjects(limit: self.batchSize, offset: offset)
                await self.increaseOffset(by: newObjectCount)
                return newObjectCount < self.batchSize // if less than the limit, we reached the end
            }
        }
        guard let loadTask else { return }
        let completed = await loadTask.value
        // A refresh may have reset pagination while this task was suspended.
        guard generation == historyReloadGeneration else { return }
        self.loadTask = nil

        loadingState = completed ? .complete : .idle
    }
}

// MARK: Searching
extension HistoryView.ViewModel {
    // start a new search task with an optional delay
    func search(query: String, delay: Bool) async {
        guard searchQuery != query else { return }
        searchTask?.cancel()
        searchTask = Task {
            if delay {
                try? await Task.sleep(nanoseconds: 500_000_000) // wait 0.5s
            }
            guard !Task.isCancelled else { return }
            searchQuery = query
            refilterHistory()
        }
    }

    // refilter all of the existing cached history entries
    private func refilterHistory() {
        for (index, existingSection) in filteredHistory {
            let newSection = HistorySection(
                daysAgo: existingSection.daysAgo,
                entries: filterDay(entries: historyData[existingSection.daysAgo] ?? [])
            )
            filteredHistory[index] = newSection
        }
    }
}

// MARK: Removing
extension HistoryView.ViewModel {
    // remove history linked to an entry
    // if all is true, removes all history for the associated manga
    func removeHistory(entry: HistoryEntry, all: Bool = false) async {
        if all {
            await HistoryManager.shared.removeHistory(mangaId: entry.chapterId.mangaIdentifier)
        } else {
            await HistoryManager.shared.removeHistory(chapterIds: [entry.chapterId])
        }
    }

    // removes all history
    func clearHistory() {
        Task {
            await CoreDataManager.shared.container.performBackgroundTask { context in
                CoreDataManager.shared.clearHistory(context: context)
                try? context.save()
            }
            filteredHistory = [:]
            historyData = [:]
            offset = 0
            loadingState = .idle
        }
    }

    // remove a cached history entry for a chapter
    @discardableResult
    private func removeStoredHistory(chapterId: ChapterIdentifier, updateFilteredHistory: Bool = true) -> Int? {
        for section in historyData {
            for (index, entry) in section.value.enumerated() where entry.chapterId == chapterId {
                historyData[section.key]?.remove(at: index)
                if updateFilteredHistory {
                    filteredHistory[section.key] = HistorySection(
                        daysAgo: section.key,
                        entries: filterDay(entries: historyData[section.key] ?? [])
                    )
                }
                offset -= 1
                return section.key
            }
        }
        return nil
    }

    // remove cached history entries for many chapters, refiltering each modified day once
    private func removeStoredHistory(chapterIds: [ChapterIdentifier]) {
        guard !chapterIds.isEmpty else { return }
        // like the single chapter variant, only the first entry found for each chapter is removed
        var remaining = Set(chapterIds)
        var modifiedDays = Set<Int>()
        var newHistoryData = historyData
        var removedCount = 0
        for (day, entries) in historyData {
            guard !remaining.isEmpty else { break }
            var kept: [HistoryEntry] = []
            kept.reserveCapacity(entries.count)
            var removedInDay = false
            for entry in entries {
                if remaining.remove(entry.chapterId) != nil {
                    removedInDay = true
                    removedCount += 1
                } else {
                    kept.append(entry)
                }
            }
            if removedInDay {
                newHistoryData[day] = kept
                modifiedDays.insert(day)
            }
        }
        guard !modifiedDays.isEmpty else { return }
        historyData = newHistoryData
        offset -= removedCount

        var newFilteredHistory = filteredHistory
        for day in modifiedDays {
            newFilteredHistory[day] = HistorySection(
                daysAgo: day,
                entries: filterDay(entries: newHistoryData[day] ?? [])
            )
        }
        filteredHistory = newFilteredHistory
    }

    // remove all cached history entries for a manga
    private func removeStoredHistory(mangaId: MangaIdentifier) {
        var modifiedDays = Set<Int>()
        for section in historyData {
            var index = 0
            for _ in 0..<section.value.count {
                let entry = historyData[section.key]![index]
                if entry.chapterId.mangaIdentifier == mangaId {
                    historyData[section.key]?.remove(at: index)
                    modifiedDays.insert(section.key)
                    offset -= 1
                } else {
                    index += 1
                }
            }
        }

        for day in modifiedDays {
            filteredHistory[day] = HistorySection(
                daysAgo: day,
                entries: filterDay(entries: historyData[day] ?? [])
            )
        }
    }
}

// MARK: Queue
extension HistoryView.ViewModel {
    private func startMissingMangaQueueIfNeeded() {
        if mangaLoadTask == nil || mangaLoadTask?.isCancelled == true {
            mangaLoadTask = Task { await self.processMissingMangaQueue() }
        }
    }

    // add a chapter (missing from coredata) to the queue for loading
    private func addToQueue(mangaId: MangaIdentifier, chapterKey: String) {
        if missingMangaQueue[mangaId] == nil {
            missingMangaQueue[mangaId] = []
            missingMangaOrder.append(mangaId)
        }
        missingMangaQueue[mangaId]?.insert(chapterKey)
    }

    // loader for manga/chapters missing from coredata
    private func processMissingMangaQueue() async {
        while !missingMangaQueue.isEmpty {
            let mangaIds = Array(missingMangaOrder.prefix(maxConcurrentLoads))
            missingMangaOrder.removeFirst(mangaIds.count)
            let queuedItems = mangaIds.compactMap { mangaId in
                missingMangaQueue.removeValue(forKey: mangaId).map { (mangaId, $0) }
            }
            await withTaskGroup(of: Void.self) { group in
                for (mangaId, chapterIds) in queuedItems {
                    group.addTask {
                        await self.loadMangaAndChapters(mangaId: mangaId, chapterIds: chapterIds)
                    }
                }
                await group.waitForAll()
            }
        }
        mangaLoadTask = nil
    }

    // load manga and chapter data from source into cache
    private func loadMangaAndChapters(mangaId: MangaIdentifier, chapterIds: Set<String>) async {
        var source = sourceCache[mangaId.sourceKey]
        if source == nil {
            source = await SourceManager.shared.source(for: mangaId.sourceKey)
            sourceCache[mangaId.sourceKey] = source
        }
        guard let source else { return }

        let tempManga = AidokuRunner.Manga(sourceKey: mangaId.sourceKey, key: mangaId.mangaKey, title: "")
        let protectedManga = await CoreDataManager.shared.container.performBackgroundTask { context in
            guard let object = CoreDataManager.shared.getManga(mangaId: mangaId, context: context),
                  object.libraryObject != nil || object.fileInfo != nil else { return nil as AidokuRunner.Manga? }
            return object.toNewManga()
        }
        if let newManga = try? await source.getMangaUpdate(
            manga: tempManga,
            needsDetails: protectedManga == nil,
            needsChapters: true
        ) {
            let mangaDetails = protectedManga ?? newManga
            await CoreDataManager.shared.container.performBackgroundTask { context in
                CoreDataManager.shared.cacheHistoryData(
                    manga: newManga,
                    mangaId: mangaId,
                    mangaDetails: mangaDetails,
                    chapterIds: chapterIds,
                    context: context
                )
                do {
                    try context.save()
                } catch {
                    LogManager.logger.error("History cache save failed: \(error.localizedDescription)")
                }
            }
            await MainActor.run {
                self.mangaCache[mangaId] = mangaDetails
                if let chapters = newManga.chapters {
                    var newChapterCache = self.chapterCache
                    for chapter in chapters where chapterIds.contains(chapter.key) {
                        let key = ChapterIdentifier(sourceKey: mangaId.sourceKey, mangaKey: mangaId.mangaKey, chapterKey: chapter.key)
                        newChapterCache[key] = chapter
                    }
                    self.chapterCache = newChapterCache
                }
            }
        }
    }
}

// MARK: Processing
extension HistoryView.ViewModel {
    private struct HistoryInfo {
        let chapterId: ChapterIdentifier
        let dateRead: Date?
        let progress: Int16
        let total: Int16
        let completed: Bool
        let manga: AidokuRunner.Manga?
        let chapter: AidokuRunner.Chapter?
        let metadataCached: Bool
        let chaptersCached: Bool
    }

    // fetch history objects from core data and process them into history entries
    // returns the number of history objects found (if less than limit then the end was reached)
    private nonisolated func processHistoryObjects(
        limit: Int,
        offset: Int,
        refreshingDays: Set<Int> = []
    ) async -> Int {
        let historyObj = await CoreDataManager.shared.container.performBackgroundTask { @Sendable context in
            let historyObjects = CoreDataManager.shared.getRecentHistory(
                limit: limit,
                offset: offset,
                context: context
            )
            let chapterIds = historyObjects.map {
                ChapterIdentifier(sourceKey: $0.sourceId, mangaKey: $0.mangaId, chapterKey: $0.chapterId)
            }
            let mangaIds = Array(Set(chapterIds.map(\.mangaIdentifier)))
            let mangaObjects = CoreDataManager.shared.getManga(mangaIds: mangaIds, context: context)
            let cachedMangaObjects = CoreDataManager.shared.getCachedManga(mangaIds: mangaIds, context: context)
            let chapterObjects = CoreDataManager.shared.getChapters(chapterIds: chapterIds, context: context)
            let cachedChapterObjects = CoreDataManager.shared.getCachedChapters(
                chapterIds: chapterIds,
                context: context
            )

            return zip(historyObjects, chapterIds).map { historyObject, chapterId in
                let mangaId = chapterId.mangaIdentifier
                let chapter = chapterObjects[chapterId]?.toNewChapter()
                    ?? historyObject.metadataChapter()
                    ?? cachedChapterObjects[chapterId]?.toChapter()
                return HistoryInfo(
                    chapterId: chapterId,
                    dateRead: historyObject.dateRead,
                    progress: historyObject.progress,
                    total: historyObject.total,
                    completed: historyObject.completed,
                    manga: mangaObjects[mangaId]?.toNewManga() ?? cachedMangaObjects[mangaId]?.toManga(),
                    chapter: chapter,
                    metadataCached: mangaObjects[mangaId].map {
                        !$0.title.isEmpty && ($0.libraryObject != nil || $0.fileInfo != nil || $0.chapterCount > 0)
                    } ?? false,
                    chaptersCached: (mangaObjects[mangaId]?.chapterCount ?? 0) > 0
                        || (cachedMangaObjects[mangaId]?.chaptersCached == true && cachedChapterObjects[chapterId] != nil)
                )
            }
        }

        var modifiedDays = refreshingDays

        var newHistoryData = await historyData
        var newMangaCacheItems: [MangaIdentifier: AidokuRunner.Manga] = [:]
        var newChapterCacheItems: [ChapterIdentifier: AidokuRunner.Chapter] = [:]
        var sourceKeys: Set<String> = []

        for obj in historyObj {
            let readDate = obj.dateRead ?? Date.distantPast
            let endOfDay = Date.endOfDay()
            let isInFuture = readDate > endOfDay
            let endDate = if isInFuture {
                // if the date is in the future, compare the difference to the start of the day instead of end
                Date.startOfDay()
            } else {
                endOfDay
            }
            let days = Calendar.autoupdatingCurrent.dateComponents(
                Set([Calendar.Component.day]),
                from: readDate,
                to: endDate
            ).day ?? 0

            let chapterId = obj.chapterId
            let mangaId = chapterId.mangaIdentifier

            // If manga or chapter is missing, add to queue for background loading
            if !obj.metadataCached || (obj.chapter == nil && !obj.chaptersCached) {
                await addToQueue(mangaId: mangaId, chapterKey: chapterId.chapterKey)
            }

            sourceKeys.insert(obj.chapterId.sourceKey)

            if let manga = obj.manga { newMangaCacheItems[mangaId] = manga }
            if let chapter = obj.chapter { newChapterCacheItems[chapterId] = chapter }

            let newEntry = HistoryEntry(
                chapterId: obj.chapterId,
                date: obj.dateRead ?? Date.distantPast,
                currentPage: obj.completed ? -1 : Int(obj.progress),
                totalPages: Int(obj.total)
            )
            var arr = newHistoryData[days] ?? []
            arr.append(newEntry)
            newHistoryData[days] = arr
            modifiedDays.insert(days)
        }

        // re-sort in case we appended "new" history at the bottom
        for day in modifiedDays {
            newHistoryData[day] = newHistoryData[day]?.sorted { $0.date > $1.date }  // sort by date, most recent first
        }

        var newFilteredHistory = await filteredHistory

        // update data
        for day in modifiedDays {
            newFilteredHistory[day] = HistorySection(
                daysAgo: day,
                entries: await filterDay(entries: newHistoryData[day] ?? [])
            )
        }

        for sourceKey in sourceKeys {
            guard let source = await SourceManager.shared.source(for: sourceKey) else { continue }
            await MainActor.run {
                sourceCache[sourceKey] = source
            }
        }

        await addMangaCacheItems(newMangaCacheItems)
        await addChapterCacheItems(newChapterCacheItems)
        await startMissingMangaQueueIfNeeded()

        await setHistoryData(newHistoryData)
        await setFilteredHistory(newFilteredHistory)

        return historyObj.count
    }

    // filter a day's worth of history entries based on the search query
    // also deduplicates entries by manga, only showing the most recent entry for each manga (with additional count)
    private func filterDay(entries: [HistoryEntry]) -> [HistoryEntry] {
        var newEntries: [HistoryEntry] = []

        var counts: [MangaIdentifier: Int] = [:]  // keyed by manga key

        for entry in entries {
            let mangaId = entry.chapterId.mangaIdentifier
            if let existingCount = counts[mangaId] {
                counts[mangaId] = existingCount + 1
                continue
            }
            if !searchQuery.isEmpty {
                let query = searchQuery.lowercased()
                let manga = mangaCache[mangaId]
                if let manga, manga.title.lowercased().contains(query) {
                    newEntries.append(entry)
                }
            } else {
                newEntries.append(entry)
            }
            counts[mangaId] = 0
        }

        for (i, entry) in newEntries.enumerated() {
            if let additionalCount = counts[entry.chapterId.mangaIdentifier], additionalCount > 0 {
                newEntries[i].additionalEntryCount = additionalCount
            } else {
                newEntries[i].additionalEntryCount = nil
            }
        }

        return newEntries
    }
}

// MARK: Setters
extension HistoryView.ViewModel {
    private func increaseOffset(by value: Int) {
        offset += value
    }

    private func addMangaCacheItems(_ newItems: [MangaIdentifier: AidokuRunner.Manga]) {
        for (key, manga) in newItems where mangaCache[key] == nil {
            mangaCache[key] = manga
        }
    }

    private func addChapterCacheItems(_ newItems: [ChapterIdentifier: AidokuRunner.Chapter]) {
        guard !newItems.isEmpty else { return }
        chapterCache.merge(newItems) { _, new in new }
    }

    private func setHistoryData(_ newHistoryData: [Int: [HistoryEntry]]) {
        historyData = newHistoryData
    }

    private func setFilteredHistory(_ newFilteredHistory: [Int: HistorySection]) {
        filteredHistory = newFilteredHistory
    }
}
