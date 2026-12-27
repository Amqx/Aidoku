//
//  ChallengeProfileManager.swift
//  Aidoku
//
//  Created by Amqx on 12/26/26.
//

import Foundation
import ZIPFoundation

/// Stores the browser profiles the user imported for the native Cloudflare solver.
///
/// A profile is a JSON file and the answer files it names by relative path. Each is kept in a
/// directory with the profile's name.
struct ChallengeProfileManager: Sendable {
    static let shared = ChallengeProfileManager(
        directory: FileManager.default.applicationSupportDirectory
            .appendingPathComponent("ChallengeProfiles", isDirectory: true)
    )

    enum ImportError: LocalizedError {
        case notFound
        case unusable(String)

        var errorDescription: String? {
            switch self {
                case .notFound: NSLocalizedString("CHALLENGE_PROFILE_NOT_FOUND")
                case .unusable(let reason): NSLocalizedString("CHALLENGE_PROFILE_UNUSABLE") + "\n\n" + reason
            }
        }
    }

    /// The part of a profile that names its other files.
    private struct Profile: Decodable {
        struct Transport: Decodable {}

        let engine: String
        let transport: Transport
        let answers: String?
        let challenge_page_answers: String?

        var files: [String] {
            [answers, challenge_page_answers].compactMap { $0 }
        }
    }

    private static let maxArchiveSize = 32 * 1024 * 1024

    let directory: URL
    /// Throws if the solver can't use the profile at a URL.
    var validate: @Sendable (URL) throws -> Void = { _ = try SolverBrowser(profile: $0) }

    func profiles() -> [String] {
        let contents = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return (contents ?? [])
            .filter { FileManager.default.fileExists(atPath: file(for: $0.lastPathComponent).path) }
            .map(\.lastPathComponent)
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    func load(_ name: String) throws -> SolverBrowser {
        try SolverBrowser(profile: file(for: name))
    }

    func remove(_ name: String) {
        directory.appendingPathComponent(name, isDirectory: true).removeItem()
    }

    /// Imports the profile in a zip archive, replacing one with the same name. Returns its name.
    func importArchive(at url: URL) throws -> String {
        let fileManager = FileManager.default
        let temporary = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { temporary.removeItem() }
        let extracted = temporary.appendingPathComponent("archive", isDirectory: true)
        try fileManager.createDirectory(at: extracted, withIntermediateDirectories: true)

        // measure what the entries inflate to, since the sizes they declare can be wrong
        let archive = try Archive(url: url, accessMode: .read)
        var size = 0
        for entry in archive {
            _ = try archive.extract(entry, skipCRC32: true) { data in
                size += data.count
                guard size <= Self.maxArchiveSize else { throw ImportError.notFound }
            }
        }
        try fileManager.unzipItem(at: url, to: extracted)

        guard let (source, profile) = findProfile(in: extracted) else { throw ImportError.notFound }

        // copy only the files the profile uses
        let name = source.deletingPathExtension().lastPathComponent
        let staged = temporary.appendingPathComponent(name, isDirectory: true)
        try fileManager.createDirectory(at: staged, withIntermediateDirectories: true)
        try fileManager.copyItem(at: source, to: staged.appendingPathComponent(source.lastPathComponent))
        for path in Set(profile.files) {
            let file = source.deletingLastPathComponent().appendingPathComponent(path)
            guard
                !path.hasPrefix("/"),
                !path.split(separator: "/").contains(".."),
                fileManager.fileExists(atPath: file.path)
            else {
                throw ImportError.notFound
            }
            let destination = staged.appendingPathComponent(path)
            try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fileManager.copyItem(at: file, to: destination)
        }

        do {
            try validate(staged.appendingPathComponent(source.lastPathComponent))
        } catch {
            throw ImportError.unusable(error.localizedDescription)
        }

        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        remove(name)
        try fileManager.moveItem(at: staged, to: directory.appendingPathComponent(name, isDirectory: true))
        return name
    }

    private func file(for name: String) -> URL {
        directory.appendingPathComponent(name, isDirectory: true).appendingPathComponent(name + ".json")
    }

    private func findProfile(in directory: URL) -> (URL, Profile)? {
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        for case let file as URL in files ?? .init() where file.pathExtension == "json" {
            if
                let data = try? Data(contentsOf: file),
                let profile = try? JSONDecoder().decode(Profile.self, from: data)
            {
                return (file, profile)
            }
        }
        return nil
    }
}
