//
//  CoreDataManager+Migration.swift
//  Aidoku
//
//  Created by Amqx on 12/25/26.
//

import AidokuRunner
import CoreData

extension CoreDataManager {
    /// Move or copy a manga's library entry, read chapters and trackers to another manga.
    ///
    /// Nothing is saved, so that the caller can apply all of it at once.
    /// - Parameters:
    ///   - copy: Keep the old manga's data. Otherwise, the old manga is replaced by the new one.
    ///   - removeOld: Remove the old manga from the library after copying, keeping its history.
    /// - Returns: If a library entry had to be created for the new manga.
    func migrateManga(
        copy: Bool,
        removeOld: Bool = false,
        from oldManga: AidokuRunner.Manga,
        to newManga: AidokuRunner.Manga,
        chapters: [AidokuRunner.Chapter],
        context: NSManagedObjectContext
    ) -> Bool {
        let oldId = oldManga.identifier
        let newId = newManga.identifier

        let oldHistory = getHistoryForManga(mangaId: oldId, context: context)

        guard oldId != newId else {
            // everything is already in place, and removing the old data would remove the new.
            // the source may have changed its chapter keys though, so carry over what was read under old ones
            let newChapterKeys = Set(chapters.map(\.key))
            let highestRead = getHighestReadForMigration(
                history: oldHistory.filter { $0.completed && !newChapterKeys.contains($0.chapterId) }
            )
            let addedToLibrary = storeMigratedManga(newManga, chapters: chapters, context: context)
            if let highestRead {
                markMigratedChapters(chapters, upTo: highestRead, mangaId: newId, context: context)
            }
            return addedToLibrary
        }

        // needs the old chapters, so check before they're removed
        let highestRead = getHighestReadForMigration(history: oldHistory)

        let addedToLibrary: Bool
        if copy {
            let categories = getCategories(mangaId: oldId, context: context)
            addedToLibrary = storeMigratedManga(newManga, chapters: chapters, context: context)
            addCategoriesToManga(mangaId: newId, categories: categories, context: context)
        } else {
            addedToLibrary = replaceManga(oldId, with: newManga, chapters: chapters, context: context)
        }

        if let highestRead {
            markMigratedChapters(chapters, upTo: highestRead, mangaId: newId, context: context)
        }
        migrateTracks(copy: copy, from: oldId, to: newId, context: context)

        if copy && removeOld {
            removeFromLibrary(ids: [oldId], context: context)
        }
        return addedToLibrary
    }

    /// Update a manga with fetched data, adding it to the library if it isn't in it already.
    /// - Returns: If the manga was added to the library.
    private func storeMigratedManga(
        _ manga: AidokuRunner.Manga,
        chapters: [AidokuRunner.Chapter],
        context: NSManagedObjectContext
    ) -> Bool {
        // manga outside of the library have rows as well, so the row existing isn't enough
        let inLibrary = getManga(mangaId: manga.identifier, context: context)?.libraryObject != nil
        if !inLibrary {
            addToLibrary(manga: manga, chapters: chapters, context: context)
            addToDefaultCategory(mangaId: manga.identifier, context: context)
        } else if !chapters.isEmpty {
            setChapters(chapters, mangaId: manga.identifier, context: context)
        }
        // existing rows aren't updated by addToLibrary
        getManga(mangaId: manga.identifier, context: context)?.load(from: manga)
        return !inLibrary
    }

    /// Replace a manga with another, which takes over its library entry unless it already has its own.
    /// - Returns: If a new library entry was created.
    private func replaceManga(
        _ oldId: MangaIdentifier,
        with newManga: AidokuRunner.Manga,
        chapters: [AidokuRunner.Chapter],
        context: NSManagedObjectContext
    ) -> Bool {
        let oldObject = getManga(mangaId: oldId, context: context)
        let newObject = getManga(mangaId: newManga.identifier, context: context)

        if let oldObject, newObject == nil, oldObject.libraryObject != nil, oldObject.fileInfo == nil {
            // reuse the row, which also keeps edited details and chapter filters
            oldObject.load(from: newManga)
        } else {
            if newObject?.libraryObject == nil, let oldObject, let libraryObject = oldObject.libraryObject {
                // move the entry off of the old row before it's removed, keeping its categories and dates
                let targetObject = newObject ?? createManga(newManga, context: context)
                libraryObject.manga = targetObject
                moveUserChanges(from: oldObject, to: targetObject)
            }
            removeManga(mangaId: oldId, context: context)
        }
        let addedToLibrary = storeMigratedManga(newManga, chapters: chapters, context: context)

        removeChapters(mangaId: oldId, context: context)
        // without chapters there's nothing to carry the history over to, so don't lose it
        if !chapters.isEmpty {
            removeHistory(mangaId: oldId, context: context)
        }
        return addedToLibrary
    }

    /// Carry over edited details and chapter filters, unless the other manga already has its own.
    private func moveUserChanges(from oldObject: MangaObject, to newObject: MangaObject) {
        let ownKeys = EditedKeys(rawValue: newObject.editedKeys)
        let movedKeys = EditedKeys(rawValue: oldObject.editedKeys).subtracting(ownKeys)

        if movedKeys.contains(.title) { newObject.title = oldObject.title }
        if movedKeys.contains(.authors) { newObject.author = oldObject.author }
        if movedKeys.contains(.artists) { newObject.artist = oldObject.artist }
        if movedKeys.contains(.description) { newObject.desc = oldObject.desc }
        if movedKeys.contains(.tags) { newObject.tags = oldObject.tags }
        if movedKeys.contains(.cover) { newObject.cover = oldObject.cover }
        if movedKeys.contains(.url) { newObject.url = oldObject.url }
        if movedKeys.contains(.status) { newObject.status = oldObject.status }
        if movedKeys.contains(.contentRating) { newObject.nsfw = oldObject.nsfw }
        if movedKeys.contains(.viewer) { newObject.viewer = oldObject.viewer }
        if movedKeys.contains(.neverUpdate) { newObject.neverUpdate = oldObject.neverUpdate }
        newObject.editedKeys = ownKeys.union(movedKeys).rawValue

        let hasOwnFilters = newObject.chapterFlags != 0
            || newObject.langFilter != nil
            || !(newObject.scanlatorFilter ?? []).isEmpty
        if !hasOwnFilters {
            newObject.chapterFlags = oldObject.chapterFlags
            newObject.langFilter = oldObject.langFilter
            newObject.scanlatorFilter = oldObject.scanlatorFilter
        }
    }

    /// Get the highest completed chapter number, or the highest volume number if there are none.
    private func getHighestReadForMigration(history: [HistoryObject]) -> Float? {
        let highestChapter = history
            .compactMap { $0.completed ? $0.chapter?.chapter?.floatValue : nil }
            .max()
        if let highestChapter, highestChapter != -1 {
            return highestChapter
        }
        // try finding max volume read instead, in case of no chapters
        return history.compactMap { $0.chapter?.volume?.floatValue }.max()
    }

    private func markMigratedChapters(
        _ chapters: [AidokuRunner.Chapter],
        upTo highestRead: Float,
        mangaId: MangaIdentifier,
        context: NSManagedObjectContext
    ) {
        var chaptersToMark = chapters.filter { $0.chapterNumber ?? .greatestFiniteMagnitude <= highestRead }
        if chaptersToMark.isEmpty {
            // fall back to using volume numbers instead, in case the source we're migrating to uses volumes
            chaptersToMark = chapters.filter { $0.volumeNumber ?? .greatestFiniteMagnitude <= highestRead }
        }
        setCompleted(
            chapterIds: chaptersToMark.map {
                .init(sourceKey: mangaId.sourceKey, mangaKey: mangaId.mangaKey, chapterKey: $0.key)
            },
            context: context
        )
    }

    private func migrateTracks(
        copy: Bool,
        from oldId: MangaIdentifier,
        to newId: MangaIdentifier,
        context: NSManagedObjectContext
    ) {
        for item in getTracks(mangaId: oldId, context: context) {
            guard
                let trackId = item.id,
                let trackerId = item.trackerId,
                !hasTrack(trackerId: trackerId, mangaId: newId, context: context),
                let tracker = TrackerManager.getTracker(id: trackerId),
                tracker.canRegister(mangaId: newId)
            else {
                if !copy {
                    context.delete(item)
                }
                continue
            }

            if !copy {
                item.sourceId = newId.sourceKey
                item.mangaId = newId.mangaKey
            } else if !(tracker is EnhancedTracker) {
                // enhanced tracker items identify the series on its own server, so the new one gets
                // bound to its own after saving instead
                createTrack(
                    id: trackId,
                    trackerId: trackerId,
                    mangaId: newId,
                    title: item.title,
                    context: context
                )
            }
        }
    }
}
