//
//  MigrationTests.swift
//  AidokuTests
//
//  Created by Amqx on 12/25/26.
//

import AidokuRunner
import CoreData
import Foundation
import Testing
@testable import Aidoku

@Suite(.serialized)
struct MigrationTests {
    enum Mode: CaseIterable {
        case migrate
        case copy
        case migrateWithHistory

        var copy: Bool { self != .migrate }
        var forceRemove: Bool { self == .migrateWithHistory }
        var keepsOld: Bool { self == .copy }
    }

    // MARK: Failed fetches

    @Test(arguments: Mode.allCases)
    func failedFetchLeavesSeriesUntouched(mode: Mode) async throws {
        let fixture = try MigrationFixture()
        let series = ["a", "b", "c"].map { fixture.manga(fixture.oldSource, $0) }
        for manga in series {
            await fixture.addToLibrary(manga, categories: ["Shared"], readUpTo: 3)
        }
        let failing = series[1]
        fixture.runner.fail(key: "b")
        fixture.setReadingMode("webtoon", for: failing)
        let before = await fixture.snapshot(failing.identifier)

        let failed = await fixture.migrate(mode, series.map { ($0, fixture.manga(fixture.newSource, $0.key)) })

        #expect(failed == [failing.identifier])
        #expect(await fixture.snapshot(failing.identifier) == before)
        #expect(before.completed.count == 3)
        let target = fixture.manga(fixture.newSource, "b")
        #expect(await !fixture.snapshot(target.identifier).inLibrary)
        #expect(fixture.readingMode(for: failing) == "webtoon")
        #expect(fixture.readingMode(for: target) == nil)
        for key in ["a", "c"] {
            #expect(await fixture.snapshot(fixture.manga(fixture.newSource, key).identifier).completed == ["1", "2", "3"])
        }
    }

    @Test func failedFetchWithSuppliedChaptersSkipsSeries() async throws {
        let fixture = try MigrationFixture()
        let old = fixture.manga(fixture.oldSource, "a")
        await fixture.addToLibrary(old, readUpTo: 2)
        fixture.runner.fail(key: "a")
        let before = await fixture.snapshot(old.identifier)

        let failed = await fixture.migrate(
            .migrate,
            [(old, fixture.manga(fixture.newSource, "a"))],
            withChapters: [old.identifier: fixture.chapters]
        )
        #expect(failed == [old.identifier])
        #expect(await fixture.snapshot(old.identifier) == before)
    }

    @Test func onlySeriesWithTargetsAreReportedInOrder() async throws {
        let fixture = try MigrationFixture()
        let series = ["nil-chapters", "no-target", "missing-source"].map { fixture.manga(fixture.oldSource, $0) }
        for manga in series {
            await fixture.addToLibrary(manga, readUpTo: 2)
        }
        fixture.runner.setChapters(nil, key: "nil-chapters")
        let before = await fixture.snapshots(series)

        let failed = await fixture.migrate(.migrate, [
            (series[0], fixture.manga(fixture.newSource, "nil-chapters")),
            (series[1], nil),
            (series[2], fixture.manga("unloaded", "missing-source"))
        ])
        #expect(failed == [series[0].identifier, series[2].identifier])
        #expect(await fixture.snapshots(series) == before)
    }

    @Test func emptyChapterListKeepsOldHistory() async throws {
        let fixture = try MigrationFixture()
        let old = fixture.manga(fixture.oldSource, "a")
        let new = fixture.manga(fixture.newSource, "a")
        await fixture.addToLibrary(old, readUpTo: 3)
        fixture.runner.setChapters([], key: "a")

        #expect(await fixture.migrate(.migrate, [(old, new)]).isEmpty)
        #expect(await fixture.snapshot(new.identifier).inLibrary)
        #expect(await fixture.snapshot(old.identifier).completed.count == 3)
    }

    // MARK: Shared rows

    @Test(arguments: Mode.allCases)
    func seriesSharingCategoryKeepEverything(mode: Mode) async throws {
        let fixture = try MigrationFixture()
        await fixture.withLoggedInTracker { trackerId in
            let series = (0..<40).map { fixture.manga(fixture.oldSource, "series-\($0)") }
            for manga in series {
                await fixture.addToLibrary(manga, categories: ["Shared"], readUpTo: 3, trackerId: trackerId)
            }
            let failed = await fixture.migrate(mode, series.map { ($0, fixture.manga(fixture.newSource, $0.key)) })

            #expect(failed.isEmpty)
            for manga in series {
                let new = await fixture.snapshot(fixture.manga(fixture.newSource, manga.key).identifier)
                #expect(new.inLibrary)
                #expect(new.categories == ["Shared"])
                #expect(new.chapters.count == 5)
                #expect(new.completed == ["1", "2", "3"])
                #expect(new.tracks == [manga.key])
                let old = await fixture.snapshot(manga.identifier)
                #expect(old.inLibrary == mode.keepsOld)
                #expect(old.tracks.isEmpty == !mode.keepsOld)
                #expect(old.completed.isEmpty == !mode.copy)
            }
        }
    }

    @Test(arguments: Mode.allCases)
    func seriesCanShareTarget(mode: Mode) async throws {
        let fixture = try MigrationFixture()
        let first = fixture.manga(fixture.oldSource, "first")
        let second = fixture.manga(fixture.oldSource, "second")
        let target = fixture.manga(fixture.newSource, "target")
        await fixture.addToLibrary(first, categories: ["One"], readUpTo: 2)
        await fixture.addToLibrary(second, categories: ["Two"], readUpTo: 4)

        #expect(await fixture.migrate(mode, [(first, target), (second, target)]).isEmpty)
        let result = await fixture.snapshot(target.identifier)
        #expect(result.rows == 1)
        #expect(result.inLibrary)
        #expect(result.completed == ["1", "2", "3", "4"])
        #expect(result.categories == (mode.copy ? ["One", "Two"] : ["One"]))
        for old in [first, second] {
            #expect(await fixture.snapshot(old.identifier).inLibrary == mode.keepsOld)
        }
        #expect(await fixture.libraryCount() == (mode.keepsOld ? 3 : 1))
    }

    // MARK: Saving

    @Test(arguments: Mode.allCases)
    func failedSaveChangesNothing(mode: Mode) async throws {
        let fixture = try MigrationFixture()
        let old = fixture.manga(fixture.oldSource, "a")
        let new = fixture.manga(fixture.newSource, "a")
        await fixture.addToLibrary(old, categories: ["Shared"], readUpTo: 3)
        fixture.setReadingMode("webtoon", for: old)
        let before = await fixture.snapshot(old.identifier)

        // an invalid object makes the whole save fail
        let observer = fixture.onMigrationSave { context in
            guard let object = context.registeredObjects.first(where: { $0 is MangaObject && !$0.isDeleted }) else { return }
            object.setValue(nil, forKey: "title")
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let failed = await fixture.migrate(mode, [(old, new)])

        #expect(failed == [old.identifier])
        #expect(await fixture.snapshot(old.identifier) == before)
        #expect(await fixture.snapshot(new.identifier).rows == 0)
        #expect(fixture.readingMode(for: old) == "webtoon")
        #expect(fixture.readingMode(for: new) == nil)
    }

    @Test(arguments: Mode.allCases)
    func conflictingSaveIsKeptAndRetried(mode: Mode) async throws {
        let fixture = try MigrationFixture()
        let old = fixture.manga(fixture.oldSource, "a")
        let new = fixture.manga(fixture.newSource, "a")
        let other = fixture.manga(fixture.oldSource, "other")
        await fixture.addToLibrary(old, categories: ["Shared"], readUpTo: 3)
        await fixture.addToLibrary(other)

        // another context changes the same rows between our fetch and save
        let attempts = Counter()
        let observer = fixture.onMigrationSave { _ in
            guard attempts.increment() == 1 else { return }
            fixture.saveFromOtherContext { context in
                let manager = CoreDataManager.shared
                manager.createCategory(title: "Late", context: context)
                manager.addCategoriesToManga(mangaId: old.identifier, categories: ["Late"], context: context)
                manager.addCategoriesToManga(mangaId: other.identifier, categories: ["Shared"], context: context)
                manager.getCategory(title: "Shared", context: context)?.sort = 7
                manager.getManga(mangaId: old.identifier, context: context)?.chapterFlags = 1
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        #expect(await fixture.migrate(mode, [(old, new)]).isEmpty)
        #expect(attempts.value > 1)
        let result = await fixture.snapshot(new.identifier)
        #expect(result.categories == ["Late", "Shared"])
        #expect(result.completed == ["1", "2", "3"])
        #expect(await fixture.snapshot(other.identifier).categories == ["Shared"])
    }

    @Test func progressNeverDecreases() async throws {
        let fixture = try MigrationFixture()
        let series = (0..<12).map { fixture.manga(fixture.oldSource, "\($0)") }
        for manga in series {
            await fixture.addToLibrary(manga)
        }
        fixture.runner.fail(key: "3")
        let progress = ProgressRecorder()
        await fixture.migrate(
            .copy,
            series.map { ($0, $0.key == "5" ? nil : fixture.manga(fixture.newSource, $0.key)) },
            progressReport: { progress.append($0) }
        )
        let values = progress.values
        #expect(values.count == series.count * 2)
        #expect(values == values.sorted())
        #expect(values.last == 1)
    }

    // MARK: Matching keys

    @Test(arguments: Mode.allCases)
    func sameKeyInDifferentSourcesIsNotSwapped(mode: Mode) async throws {
        let fixture = try MigrationFixture()
        let first = fixture.manga(fixture.oldSource, "same")
        let second = fixture.manga(fixture.otherSource, "same")
        await fixture.addToLibrary(first, readUpTo: 1)
        await fixture.addToLibrary(second, readUpTo: 4)
        let firstTarget = fixture.manga(fixture.newSource, "first-target")
        let secondTarget = fixture.manga(fixture.newSource, "second-target")

        #expect(await fixture.migrate(mode, [(first, firstTarget), (second, secondTarget)]).isEmpty)
        #expect(await fixture.snapshot(firstTarget.identifier).completed == ["1"])
        #expect(await fixture.snapshot(secondTarget.identifier).completed == ["1", "2", "3", "4"])
    }

    @Test func existingTargetWithSameKeyIsNotDuplicated() async throws {
        let fixture = try MigrationFixture()
        let old = fixture.manga(fixture.oldSource, "same")
        let new = fixture.manga(fixture.newSource, "same")
        await fixture.addToLibrary(old, categories: ["Old"], readUpTo: 2)
        await fixture.addToLibrary(new, categories: ["New"])

        #expect(await fixture.migrate(.migrate, [(old, new)]).isEmpty)
        let result = await fixture.snapshot(new.identifier)
        #expect(result.rows == 1)
        #expect(result.categories == ["New"])
        #expect(result.completed == ["1", "2"])
        #expect(await fixture.snapshot(old.identifier).rows == 0)
        #expect(await fixture.libraryCount() == 1)
    }

    @Test(arguments: Mode.allCases)
    func migratingOntoItselfKeepsSeries(mode: Mode) async throws {
        let fixture = try MigrationFixture()
        let manga = fixture.manga(fixture.oldSource, "a")
        await fixture.addToLibrary(manga, categories: ["Shared"], readUpTo: 3)
        fixture.setReadingMode("webtoon", for: manga)
        let before = await fixture.snapshot(manga.identifier)

        #expect(await fixture.migrate(mode, [(manga, manga)]).isEmpty)
        var after = await fixture.snapshot(manga.identifier)
        #expect(after.title == "Fetched a")
        #expect(after.description == "Fetched")
        after.title = before.title
        after.description = before.description
        #expect(after == before)
        #expect(after.inLibrary)
        #expect(fixture.readingMode(for: manga) == "webtoon")
    }

    @Test(arguments: Mode.allCases)
    func migratingOntoItselfWithNewChapterKeysKeepsProgress(mode: Mode) async throws {
        let fixture = try MigrationFixture()
        let manga = fixture.manga(fixture.oldSource, "a")
        await fixture.addToLibrary(manga, categories: ["Shared"], readUpTo: 3)
        fixture.runner.setChapters((1...5).map { .init(key: "new-\($0)", chapterNumber: Float($0)) }, key: "a")

        #expect(await fixture.migrate(mode, [(manga, manga)]).isEmpty)
        let result = await fixture.snapshot(manga.identifier)
        #expect(result.inLibrary)
        #expect(result.categories == ["Shared"])
        #expect(result.chapters == ["new-1", "new-2", "new-3", "new-4", "new-5"])
        // the old history is kept, since it has the original read dates
        #expect(result.completed == ["1", "2", "3", "new-1", "new-2", "new-3"])
    }

    // MARK: Existing rows

    @Test(arguments: Mode.allCases)
    func targetOutsideLibraryIsUpdatedAndAdded(mode: Mode) async throws {
        let fixture = try MigrationFixture()
        let old = fixture.manga(fixture.oldSource, "a")
        let new = fixture.manga(fixture.newSource, "a")
        await fixture.addToLibrary(old, categories: ["Shared"], readUpTo: 2)
        let dateAdded = await fixture.snapshot(old.identifier).dateAdded
        await fixture.perform { context in
            let manager = CoreDataManager.shared
            var cached = new
            cached.title = "Edited"
            cached.description = "Outdated"
            cached.chapters = [.init(key: "outdated")]
            manager.cacheMetadata(manga: cached, mangaId: new.identifier, context: context)
            manager.getManga(mangaId: new.identifier, context: context)?.editedKeys = EditedKeys.title.rawValue
        }

        #expect(await fixture.migrate(mode, [(old, new)]).isEmpty)
        let result = await fixture.snapshot(new.identifier)
        #expect(result.rows == 1)
        #expect(result.inLibrary)
        #expect(result.title == "Edited")
        #expect(result.description == "Fetched")
        #expect(result.chapters == ["1", "2", "3", "4", "5"])
        #expect(result.completed == ["1", "2"])
        #expect(result.categories == ["Shared"])
        if !mode.copy {
            // the old library entry was moved, instead of a new one being created
            #expect(result.dateAdded == dateAdded)
        }
        #expect(await fixture.snapshot(old.identifier).inLibrary == mode.keepsOld)
    }

    @Test(arguments: Mode.allCases)
    func targetInLibraryKeepsItsLibraryData(mode: Mode) async throws {
        let fixture = try MigrationFixture()
        let old = fixture.manga(fixture.oldSource, "a")
        let new = fixture.manga(fixture.newSource, "b")
        await fixture.addToLibrary(old, categories: ["Old"], readUpTo: 2)
        await fixture.addToLibrary(new, categories: ["New"])
        let date = Date(timeIntervalSince1970: 1_000_000)
        await fixture.perform { context in
            CoreDataManager.shared.getLibraryManga(mangaId: new.identifier, context: context)?.dateAdded = date
        }

        #expect(await fixture.migrate(mode, [(old, new)]).isEmpty)
        let result = await fixture.snapshot(new.identifier)
        #expect(result.dateAdded == date)
        #expect(result.title == "Fetched b")
        #expect(result.completed == ["1", "2"])
        #expect(result.categories == (mode.copy ? ["New", "Old"] : ["New"]))
        #expect(await fixture.snapshot(old.identifier).inLibrary == mode.keepsOld)
    }

    @Test func migratingReusesRowWithEdits() async throws {
        let fixture = try MigrationFixture()
        let old = fixture.manga(fixture.oldSource, "a")
        let new = fixture.manga(fixture.newSource, "b")
        await fixture.addToLibrary(old, categories: ["Shared"], readUpTo: 2)
        fixture.setReadingMode("webtoon", for: old)
        await fixture.perform { context in
            let object = CoreDataManager.shared.getManga(mangaId: old.identifier, context: context)
            object?.title = "Edited"
            object?.editedKeys = EditedKeys.title.rawValue
        }
        #expect(await fixture.migrate(.migrate, [(old, new)]).isEmpty)
        let result = await fixture.snapshot(new.identifier)
        #expect(result.title == "Edited")
        #expect(result.description == "Fetched")
        #expect(result.categories == ["Shared"])
        #expect(await fixture.snapshot(old.identifier).rows == 0)
        #expect(await fixture.libraryCount() == 1)
        #expect(fixture.readingMode(for: old) == nil)
        #expect(fixture.readingMode(for: new) == "webtoon")
    }

    @Test func migratingToViewedTargetKeepsEditsAndFilters() async throws {
        let fixture = try MigrationFixture()
        let old = fixture.manga(fixture.oldSource, "a")
        let new = fixture.manga(fixture.newSource, "a")
        await fixture.addToLibrary(old, categories: ["Shared"], readUpTo: 2)
        await fixture.perform { context in
            let manager = CoreDataManager.shared
            let object = manager.getManga(mangaId: old.identifier, context: context)
            object?.title = "Edited"
            object?.cover = "edited-cover"
            object?.editedKeys = EditedKeys([.title, .cover]).rawValue
            object?.chapterFlags = 3
            object?.langFilter = "en"
            object?.scanlatorFilter = ["Group"]
            // opening a series outside of the library stores a row for it
            manager.cacheMetadata(manga: new, mangaId: new.identifier, context: context)
        }

        #expect(await fixture.migrate(.migrate, [(old, new)]).isEmpty)
        let result = await fixture.snapshot(new.identifier)
        #expect(result.rows == 1)
        #expect(result.title == "Edited")
        #expect(result.description == "Fetched")
        #expect(result.categories == ["Shared"])
        await fixture.perform { context in
            let object = CoreDataManager.shared.getManga(mangaId: new.identifier, context: context)
            #expect(object?.cover == "edited-cover")
            #expect(object?.editedKeys == EditedKeys([.title, .cover]).rawValue)
            #expect(object?.chapterFlags == 3)
            #expect(object?.langFilter == "en")
            #expect(object?.scanlatorFilter == ["Group"])
        }
    }

    @Test func copyPostsLibraryNotifications() async throws {
        let fixture = try MigrationFixture()
        let old = fixture.manga(fixture.oldSource, "a")
        let new = fixture.manga(fixture.newSource, "a")
        await fixture.addToLibrary(old)
        let added = Counter()
        let removed = Counter()
        let observers = [(Notification.Name.addToLibrary, new, added), (.removeFromLibrary, old, removed)].map { name, manga, counter in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) {
                if $0.object as? MangaIdentifier == manga.identifier { counter.increment() }
            }
        }
        defer { observers.forEach(NotificationCenter.default.removeObserver) }

        #expect(await fixture.migrate(.migrateWithHistory, [(old, new)]).isEmpty)
        #expect(added.value == 1)
        #expect(removed.value == 1)
    }
}

// MARK: - Support

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }

    @discardableResult
    func increment() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Float] = []

    var values: [Float] { lock.withLock { recorded } }

    func append(_ value: Float) {
        lock.withLock { recorded.append(value) }
    }
}

private final class MigrationSourceRunner: AidokuRunner.Runner, @unchecked Sendable {
    let features: AidokuRunner.SourceFeatures = .init()

    private let lock = NSLock()
    private var failingKeys: Set<String> = []
    private var chapters: [String: [AidokuRunner.Chapter]?] = [:]
    private let defaultChapters: [AidokuRunner.Chapter]

    init(defaultChapters: [AidokuRunner.Chapter]) {
        self.defaultChapters = defaultChapters
    }

    func fail(key: String) {
        lock.withLock { _ = failingKeys.insert(key) }
    }

    func setChapters(_ value: [AidokuRunner.Chapter]?, key: String) {
        lock.withLock { _ = chapters.updateValue(value, forKey: key) }
    }

    func getSearchMangaList(query: String?, page: Int, filters: [AidokuRunner.FilterValue]) async throws -> AidokuRunner.MangaPageResult {
        .init(entries: [], hasNextPage: false)
    }

    func getMangaUpdate(manga: AidokuRunner.Manga, needsDetails: Bool, needsChapters: Bool) async throws -> AidokuRunner.Manga {
        try lock.withLock {
            guard !failingKeys.contains(manga.key) else { throw SourceError.networkError }
            var manga = manga
            manga.title = "Fetched \(manga.key)"
            manga.description = "Fetched"
            if needsChapters {
                manga.chapters = chapters[manga.key] ?? defaultChapters
            }
            return manga
        }
    }

    func getPageList(manga: AidokuRunner.Manga, chapter: AidokuRunner.Chapter) async throws -> [AidokuRunner.Page] {
        []
    }

    func store<T: Sendable>(value _: T) async throws -> Int32 {
        0
    }

    func remove(value _: Int32) async throws {}
}

/// A separate store and set of sources, so the tests never write to the app's library.
private final class MigrationFixture: @unchecked Sendable {
    struct Snapshot: Equatable {
        var rows: Int
        var title: String?
        var description: String?
        var inLibrary: Bool
        var dateAdded: Date?
        var categories: [String]
        var chapters: [String]
        var completed: [String]
        var datesRead: [Date?]
        var tracks: [String]
    }

    private let id = UUID().uuidString
    private let directory: URL
    let container: NSPersistentContainer
    let runner: MigrationSourceRunner
    let chapters: [AidokuRunner.Chapter] = (1...5).map { .init(key: "\($0)", chapterNumber: Float($0)) }

    var oldSource: String { "old-\(id)" }
    var otherSource: String { "other-\(id)" }
    var newSource: String { "new-\(id)" }

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        container = NSPersistentContainer(
            name: "Migration",
            managedObjectModel: CoreDataManager.shared.container.managedObjectModel
        )
        container.persistentStoreDescriptions = ["Cloud", "Local"].map { [directory] in
            let description = NSPersistentStoreDescription(url: directory.appendingPathComponent("\($0).sqlite"))
            description.configuration = $0
            return description
        }
        runner = MigrationSourceRunner(defaultChapters: chapters)
        var loadError: Error?
        container.loadPersistentStores { _, error in
            loadError = loadError ?? error
        }
        if let loadError {
            throw loadError
        }
    }

    deinit {
        for store in container.persistentStoreCoordinator.persistentStores {
            try? container.persistentStoreCoordinator.remove(store)
        }
        try? FileManager.default.removeItem(at: directory)
        for key in UserDefaults.standard.dictionaryRepresentation().keys
        where key.hasPrefix("Reader.readingMode.") && key.contains(id) {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    func manga(_ sourceKey: String, _ key: String) -> AidokuRunner.Manga {
        .init(sourceKey: sourceKey, key: key, title: "Stored \(key)")
    }

    @discardableResult
    func migrate(
        _ mode: MigrationTests.Mode,
        _ series: [(AidokuRunner.Manga, AidokuRunner.Manga?)],
        withChapters: [MangaIdentifier: [AidokuRunner.Chapter]] = [:],
        progressReport: (@Sendable (Float) -> Void)? = nil
    ) async -> [MangaIdentifier] {
        var targets: [MangaIdentifier: AidokuRunner.Manga?] = [:]
        for (old, new) in series {
            targets.updateValue(new, forKey: old.identifier)
        }
        let sources = Dictionary(uniqueKeysWithValues: [oldSource, otherSource, newSource].map {
            ($0, AidokuRunner.Source(
                url: nil,
                key: $0,
                name: $0,
                version: 1,
                languages: ["multi"],
                contentRating: .safe,
                runner: runner
            ))
        })
        return await MangaManager.shared.migrate(
            copy: mode.copy,
            forceRemoveFromLibrary: mode.forceRemove,
            fromSeries: series.map(\.0),
            toSeries: targets,
            withChapters: withChapters,
            progressReport: progressReport,
            container: container,
            sourceProvider: { sources[$0] }
        )
    }

    func perform(_ block: @escaping @Sendable (NSManagedObjectContext) -> Void) async {
        await container.performBackgroundTask { context in
            context.transactionAuthor = "test"
            block(context)
            do {
                try context.save()
            } catch {
                Issue.record(error)
            }
        }
    }

    func saveFromOtherContext(_ block: @escaping (NSManagedObjectContext) -> Void) {
        let context = container.newBackgroundContext()
        context.performAndWait {
            context.transactionAuthor = "test"
            block(context)
            do {
                try context.save()
            } catch {
                Issue.record(error)
            }
        }
    }

    /// Calls the block just before the migration saves, on its context's queue.
    func onMigrationSave(_ block: @escaping (NSManagedObjectContext) -> Void) -> any NSObjectProtocol {
        let coordinator = container.persistentStoreCoordinator
        return NotificationCenter.default.addObserver(
            forName: .NSManagedObjectContextWillSave, object: nil, queue: nil
        ) { notification in
            guard
                let context = notification.object as? NSManagedObjectContext,
                context.persistentStoreCoordinator === coordinator,
                context.transactionAuthor != "test"
            else { return }
            block(context)
        }
    }

    func addToLibrary(
        _ manga: AidokuRunner.Manga,
        categories: [String] = [],
        readUpTo: Int = 0,
        trackerId: String? = nil
    ) async {
        await perform { [chapters] context in
            let manager = CoreDataManager.shared
            manager.addToLibrary(manga: manga, chapters: chapters, context: context)
            for category in categories where !manager.hasCategory(title: category, context: context) {
                manager.createCategory(title: category, context: context)
            }
            manager.addCategoriesToManga(mangaId: manga.identifier, categories: categories, context: context)
            manager.setCompleted(
                chapterIds: chapters.prefix(readUpTo).map {
                    .init(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: $0.key)
                },
                date: Date(timeIntervalSince1970: 1_000),
                context: context
            )
            if let trackerId {
                manager.createTrack(id: manga.key, trackerId: trackerId, mangaId: manga.identifier, title: nil, context: context)
            }
        }
    }

    func snapshot(_ mangaId: MangaIdentifier) async -> Snapshot {
        await container.performBackgroundTask { context in
            let manager = CoreDataManager.shared
            let object = manager.getManga(mangaId: mangaId, context: context)
            let history = manager.getHistoryForManga(mangaId: mangaId, context: context)
                .filter(\.completed)
                .sorted { $0.chapterId < $1.chapterId }
            return Snapshot(
                rows: manager.getManga(context: context).filter { $0.identifier == mangaId }.count,
                title: object?.title,
                description: object?.desc,
                inLibrary: manager.hasLibraryManga(mangaId: mangaId, context: context),
                dateAdded: object?.libraryObject?.dateAdded,
                categories: manager.getCategories(mangaId: mangaId, context: context).compactMap(\.title).sorted(),
                chapters: manager.getChapters(mangaId: mangaId, context: context).map(\.id),
                completed: history.map(\.chapterId),
                datesRead: history.map(\.dateRead),
                tracks: manager.getTracks(mangaId: mangaId, context: context).compactMap(\.id)
            )
        }
    }

    func snapshots(_ series: [AidokuRunner.Manga]) async -> [Snapshot] {
        var result: [Snapshot] = []
        for manga in series {
            result.append(await snapshot(manga.identifier))
        }
        return result
    }

    func libraryCount() async -> Int {
        await container.performBackgroundTask { context in
            (try? context.count(for: LibraryMangaObject.fetchRequest())) ?? -1
        }
    }

    func readingMode(for manga: AidokuRunner.Manga) -> String? {
        UserDefaults.standard.string(forKey: "Reader.readingMode.\(manga.identifier)")
    }

    func setReadingMode(_ mode: String, for manga: AidokuRunner.Manga) {
        UserDefaults.standard.set(mode, forKey: "Reader.readingMode.\(manga.identifier)")
    }

    /// Only trackers that are logged in can have their items migrated.
    func withLoggedInTracker(_ body: (String) async -> Void) async {
        let trackerId = "bangumi"
        let key = "Tracker.\(trackerId).token"
        let previous = UserDefaults.standard.string(forKey: key)
        UserDefaults.standard.set("test", forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        await body(trackerId)
    }
}
