//
//  ReaderTemporaryPageStore.swift
//  Aidoku
//
//  Created by skitty on 8/23/26.
//

import AidokuRunner
import Foundation
import ZIPFoundation

actor ReaderTemporaryPageStore {
    private static let sessionsDirectory = FileManager.default.cachesDirectory
        .appendingPathComponent("ReaderSessions", isDirectory: true)

    private let directory: URL

    private struct ArchiveEntryKey: Hashable {
        let archiveURL: URL
        let path: String
    }

    private var extractedArchiveEntries: [ArchiveEntryKey: URL] = [:]
    // open archives with entry indexes, so each page doesn't reopen and rescan the archive
    private var openArchives: [URL: IndexedArchive] = [:]
    private var openArchiveOrder: [URL] = []
    private static let maxOpenArchives = 4

    init() {
        directory = Self.sessionsDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        directory.createDirectory()
    }

    // nonisolated so encoding and writing for different pages can run concurrently;
    // it only touches the immutable session directory
    nonisolated func store(
        _ image: PlatformImage,
        chapterKey: String,
        pageIndex: Int
    ) -> URL? {
        guard let data = image.pngData() else {
            return nil
        }

        let fileExtension = "png"
        let filename = "\(chapterKey.hashValue)-\(pageIndex).\(fileExtension)"
        let url = directory.appendingPathComponent(filename)

        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    func storeArchiveEntry(
        from archiveURL: URL,
        path: String
    ) -> URL? {
        let key = ArchiveEntryKey(archiveURL: archiveURL, path: path)

        if let cachedURL = extractedArchiveEntries[key], cachedURL.exists {
            return cachedURL
        }

        let fileExtension = URL(fileURLWithPath: path).pathExtension
        let fileURL = directory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(fileExtension)

        do {
            let indexed: IndexedArchive
            if let existing = openArchives[archiveURL] {
                indexed = existing
            } else {
                indexed = try IndexedArchive(url: archiveURL)
                openArchives[archiveURL] = indexed
            }
            // keep only the most recently used archives open
            openArchiveOrder.removeAll { $0 == archiveURL }
            openArchiveOrder.append(archiveURL)
            while openArchiveOrder.count > Self.maxOpenArchives {
                openArchives.removeValue(forKey: openArchiveOrder.removeFirst())
            }
            let archive = indexed.archive
            guard let entry = indexed.entry(at: path) else {
                return nil
            }

            // set 250mb limit per page
            let maxPageSize = 250 * 1024 * 1024
            guard entry.uncompressedSize <= maxPageSize else {
                let size = ByteCountFormatter.string(fromByteCount: Int64(entry.uncompressedSize), countStyle: .file)
                LogManager.logger.error("Skipping oversized archive entry: \(path) (\(size))")
                return nil
            }

            _ = try archive.extract(entry, to: fileURL, skipCRC32: true)
            extractedArchiveEntries[key] = fileURL

            return fileURL
        } catch {
            LogManager.logger.error("Failed to extract archive entry \(path): \(error)")
            fileURL.removeItem()
            return nil
        }
    }

    func removeAll() {
        extractedArchiveEntries.removeAll()
        openArchives.removeAll()
        openArchiveOrder.removeAll()
        directory.removeItem()
        directory.createDirectory()
    }

    private static let trashPrefix = "ReaderSessions-trash-"

    /// Removes all sessions without blocking the caller on the recursive delete.
    ///
    /// The sessions directory is renamed synchronously (cheap) so a new session can be created
    /// immediately, and the renamed copies, including leftovers from an interrupted cleanup,
    /// are deleted on a utility queue.
    static func removeAllSessions() {
        let fileManager = FileManager.default
        let parent = sessionsDirectory.deletingLastPathComponent()
        if sessionsDirectory.exists {
            let trash = parent.appendingPathComponent(trashPrefix + UUID().uuidString, isDirectory: true)
            if (try? fileManager.moveItem(at: sessionsDirectory, to: trash)) == nil {
                // rename failed; delete in place synchronously so we don't race a new session
                sessionsDirectory.removeItem()
            }
        }
        DispatchQueue.global(qos: .utility).async {
            let items = (try? FileManager.default.contentsOfDirectory(
                at: parent,
                includingPropertiesForKeys: nil
            )) ?? []
            for item in items where item.lastPathComponent.hasPrefix(trashPrefix) {
                item.removeItem()
            }
        }
    }
}
