//
//  Archive.swift
//  Aidoku
//
//  Created by Pietro Baiguini on 8/9/26.
//

import Foundation
import ZIPFoundation

extension Archive {
    /// Looks up an entry by path, tolerating the variations archives use for the same file.
    ///
    /// The subscript requires an exact match, so entries written with a `./` prefix or with
    /// percent-encoded characters (common when file names contain spaces or non-ASCII
    /// characters) fail to resolve. This falls back to a case-insensitive comparison against
    /// both the normalised and the percent-decoded path.
    func entry(at path: String) -> Entry? {
        if let entry = self[path] { return entry }
        let target = path.lowercased()
        return first { entry in
            var entryPath = entry.path
            if entryPath.hasPrefix("./") {
                entryPath = String(entryPath.dropFirst(2))
            }
            return entryPath.lowercased() == target
                || (entryPath.removingPercentEncoding ?? entryPath).lowercased() == target
        }
    }
}

/// An open archive paired with a precomputed path index, so repeated entry lookups
/// don't re-read the central directory. Resolves paths with the same rules as `Archive.entry(at:)`.
///
/// Not thread-safe; callers must serialise access (e.g. by owning it from an actor).
final class IndexedArchive {
    let archive: Archive
    private var exactEntries: [String: Entry] = [:]
    private var looseEntries: [String: Entry] = [:]

    init(url: URL) throws {
        archive = try Archive(url: url, accessMode: .read)
        for entry in archive {
            let path = entry.path
            if exactEntries[path] == nil {
                exactEntries[path] = entry
            }
            var normalized = path
            if normalized.hasPrefix("./") {
                normalized = String(normalized.dropFirst(2))
            }
            // first match in archive order wins, same as the linear scan
            let lowered = normalized.lowercased()
            if looseEntries[lowered] == nil {
                looseEntries[lowered] = entry
            }
            let decoded = (normalized.removingPercentEncoding ?? normalized).lowercased()
            if looseEntries[decoded] == nil {
                looseEntries[decoded] = entry
            }
        }
    }

    func entry(at path: String) -> Entry? {
        exactEntries[path] ?? looseEntries[path.lowercased()]
    }
}
