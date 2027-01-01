//
//  HistoryManager.swift
//  Aidoku
//
//  Created by Skitty on 1/9/23.
//

import AidokuRunner
import CoreData

final class HistoryManager: Sendable {
    static let shared = HistoryManager()

    private static let maxSaveAttempts = 5

    /// The context used for all history writes, so that they run one at a time.
    ///
    /// The reader can save its position and complete a chapter at the same moment, which touches the same objects.
    private let context: NSManagedObjectContext

    init(container: NSPersistentContainer = CoreDataManager.shared.container) {
        context = container.newBackgroundContext()
    }

    /// Applies and saves changes after any earlier history writes have finished.
    ///
    /// Objects can still be changed elsewhere (such as by a library refresh or iCloud import), in which case
    /// the changes are redone from the current data instead of overwriting it.
    /// - Returns: The result of the changes, or `nil` if they couldn't be saved.
    private func write<T: Sendable>(
        _ name: String,
        changes: @escaping @Sendable (NSManagedObjectContext) -> T
    ) async -> T? {
        await context.perform { [context] in
            // don't hold on to objects between writes, since they'd become stale
            defer { context.reset() }
            for attempt in 1...Self.maxSaveAttempts {
                let result = changes(context)
                guard context.hasChanges else { return result }
                do {
                    try context.save()
                    return result
                } catch {
                    let isConflict = (error as? CocoaError)?.code == .managedObjectMerge
                    guard isConflict, attempt < Self.maxSaveAttempts else {
                        LogManager.logger.error("HistoryManager.\(name): \(error)")
                        return nil
                    }
                    context.reset()
                }
            }
            return nil
        }
    }
}

extension HistoryManager {
    func setProgress(
        chapterId: ChapterIdentifier,
        chapter: AidokuRunner.Chapter,
        manga: AidokuRunner.Manga,
        progress: Int,
        totalPages: Int? = nil,
        scrollPosition: Double? = nil,
        completed: Bool
    ) async {
        let mangaId = chapterId.mangaIdentifier
        let saved: Void? = await write("setProgress") { context in
            CoreDataManager.shared.cacheMetadataIfMissing(manga: manga, context: context)
            CoreDataManager.shared.setRead(mangaId: mangaId, context: context)
            let historyObject = CoreDataManager.shared.setProgress(
                progress,
                chapterId: chapterId,
                totalPages: totalPages,
                scrollPosition: scrollPosition,
                context: context
            )
            historyObject.loadChapterMetadata(from: chapter)
        }
        guard saved != nil else { return }
        NotificationCenter.default.post(name: .historySet, object: (chapterId, progress))
        if !completed {
            Task {
                // update page trackers with progress
                await TrackerManager.shared.setProgress(
                    mangaId: mangaId,
                    chapter: chapter,
                    progress: .init(completed: false, page: progress)
                )
            }
        }
    }

    struct ReadingSessionData {
        let startDate: Date
        let endDate: Date
        let pagesRead: Int
    }

    func addSession(chapterId: ChapterIdentifier, data: ReadingSessionData) async {
        _ = await write("addSession") { context in
            CoreDataManager.shared.createSession(
                chapterId: chapterId,
                data: data,
                context: context
            )
        }
    }

    func addHistory(
        mangaId: MangaIdentifier,
        chapters: [AidokuRunner.Chapter],
        manga: AidokuRunner.Manga? = nil,
        date: Date = Date(),
        skipTracker: Tracker? = nil
    ) async {
        // mark each manga as read
        let success = await write("addHistory") { context in
            if let manga {
                CoreDataManager.shared.cacheMetadataIfMissing(manga: manga, context: context)
            }
            // mark chapters as read
            var chapterMetadata: [ChapterIdentifier: AidokuRunner.Chapter] = [:]
            for chapter in chapters {
                let chapterId = ChapterIdentifier(
                    sourceKey: mangaId.sourceKey,
                    mangaKey: mangaId.mangaKey,
                    chapterKey: chapter.key
                )
                chapterMetadata[chapterId] = chapter
            }
            let success = CoreDataManager.shared.setCompleted(
                chapterIds: Array(chapterMetadata.keys),
                chapterMetadata: chapterMetadata,
                date: date,
                context: context
            )
            if success {
                CoreDataManager.shared.setRead(
                    mangaId: mangaId,
                    date: date,
                    context: context
                )
            }
            return success
        }
        guard success == true else { return }
        NotificationCenter.default.post(
            name: .historyAdded,
            object: chapters.map {
                ChapterIdentifier(sourceKey: mangaId.sourceKey, mangaKey: mangaId.mangaKey, chapterKey: $0.key)
            }
        )
        Task {
            if AppSettings.tracking.updateAfterReading.get() {
                // update tracker with chapter with largest number
                if let maxChapter = chapters.max(by: { $0.chapterNumber ?? 0 < $1.chapterNumber ?? 0 }) {
                    await TrackerManager.shared.setCompleted(
                        mangaId: mangaId,
                        chapter: maxChapter,
                        skipTracker: skipTracker
                    )
                }
            }

            await TrackerManager.shared.setProgress(
                mangaId: mangaId,
                chapters: chapters,
                progress: .init(completed: true, page: 0)
            )
        }
    }

    func removeHistory(chapterIds: [ChapterIdentifier]) async {
        guard !chapterIds.isEmpty else { return }
        await CoreDataManager.shared.removeHistory(chapterIds: chapterIds)
        NotificationCenter.default.post(name: .historyRemoved, object: chapterIds)
        Task {
            await TrackerManager.shared.setProgress(
                mangaId: chapterIds[0].mangaIdentifier,
                chapters: chapterIds.map { .init(key: $0.chapterKey) },
                progress: .init(completed: false, page: 0)
            )
        }
    }

    func removeHistory(mangaId: MangaIdentifier) async {
        let saved: Void? = await write("removeHistory") { context in
            CoreDataManager.shared.removeHistory(mangaId: mangaId, context: context)
        }
        guard saved != nil else { return }
        NotificationCenter.default.post(name: .historyRemoved, object: mangaId)
        Task {
            let chapters = await CoreDataManager.shared.getChapters(mangaId: mangaId)
            await TrackerManager.shared.setProgress(
                mangaId: mangaId,
                chapters: chapters.map { $0.toNew() },
                progress: .init(completed: false, page: 0)
            )
        }
    }
}
