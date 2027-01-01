//
//  HistoryWriteTests.swift
//  AidokuTests
//
//  Created by Amqx on 1/1/27.
//

import AidokuRunner
import CoreData
import Foundation
import Testing
@testable import Aidoku

@Suite(.serialized)
struct HistoryWriteTests {
    /// Reaching the end of a chapter completes it and saves the reading position at the same time.
    @Test func concurrentWritesAreAllSaved() async throws {
        let fixture = try HistoryFixture()
        let history = HistoryManager(container: fixture.container)

        for chapter in fixture.chapters {
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<3 {
                    group.addTask {
                        await history.addHistory(mangaId: fixture.manga.identifier, chapters: [chapter], manga: fixture.manga)
                    }
                    group.addTask {
                        await fixture.setProgress(history, chapter: chapter)
                    }
                }
            }
        }

        await fixture.expectAllSaved()
    }

    /// Other parts of the app save the same library object from their own contexts.
    @Test func outsideChangesAreKept() async throws {
        let fixture = try HistoryFixture()
        let history = HistoryManager(container: fixture.container)
        let date = Date(timeIntervalSince1970: 1_000_000)

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for chapter in fixture.chapters {
                    await history.addHistory(mangaId: fixture.manga.identifier, chapters: [chapter], manga: fixture.manga)
                    await fixture.setProgress(history, chapter: chapter)
                }
            }
            group.addTask {
                for index in 1...fixture.chapters.count {
                    await fixture.container.performBackgroundTask { context in
                        context.mergePolicy = NSMergePolicy(merge: .mergeByPropertyObjectTrumpMergePolicyType)
                        let object = CoreDataManager.shared.getLibraryManga(mangaId: fixture.manga.identifier, context: context)
                        object?.lastUpdated = date.addingTimeInterval(TimeInterval(index))
                        try? context.save()
                    }
                }
            }
        }

        await fixture.expectAllSaved()
        let lastUpdated = await fixture.container.performBackgroundTask { context in
            CoreDataManager.shared.getLibraryManga(mangaId: fixture.manga.identifier, context: context)?.lastUpdated
        }
        #expect(lastUpdated == date.addingTimeInterval(TimeInterval(fixture.chapters.count)))
    }
}

private final class HistoryFixture: Sendable {
    static let page = 7

    let container: NSPersistentContainer
    let manga: AidokuRunner.Manga
    let chapters: [AidokuRunner.Chapter] = (1...20).map { .init(key: "\($0)", chapterNumber: Float($0)) }
    private let directory: URL

    init() throws {
        let id = UUID().uuidString
        manga = .init(sourceKey: "source-\(id)", key: "manga", title: "Manga")
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        container = NSPersistentContainer(
            name: "History",
            managedObjectModel: CoreDataManager.shared.container.managedObjectModel
        )
        container.persistentStoreDescriptions = ["Cloud", "Local"].map { [directory] in
            let description = NSPersistentStoreDescription(url: directory.appendingPathComponent("\($0).sqlite"))
            description.configuration = $0
            return description
        }
        var loadError: Error?
        container.loadPersistentStores { _, error in
            loadError = loadError ?? error
        }
        if let loadError {
            throw loadError
        }
        let context = container.newBackgroundContext()
        try context.performAndWait {
            CoreDataManager.shared.addToLibrary(manga: manga, chapters: chapters, context: context)
            try context.save()
        }
    }

    deinit {
        for store in container.persistentStoreCoordinator.persistentStores {
            try? container.persistentStoreCoordinator.remove(store)
        }
        try? FileManager.default.removeItem(at: directory)
    }

    func setProgress(_ history: HistoryManager, chapter: AidokuRunner.Chapter) async {
        await history.setProgress(
            chapterId: .init(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: chapter.key),
            chapter: chapter,
            manga: manga,
            progress: Self.page,
            totalPages: Self.page,
            completed: true
        )
    }

    /// Every chapter should have a single history object with both the completion and the position.
    func expectAllSaved() async {
        let saved = await container.performBackgroundTask { [manga] context in
            CoreDataManager.shared.getHistoryForManga(mangaId: manga.identifier, context: context).map {
                (key: $0.chapterId, completed: $0.completed, progress: Int($0.progress), linked: $0.chapter != nil)
            }
        }
        #expect(saved.map(\.key).sorted() == chapters.map(\.key).sorted())
        #expect(saved.allSatisfy { $0.completed && $0.progress == Self.page && $0.linked })
    }
}
