//
//  MangaInfo.swift
//  Aidoku
//
//  Created by Skitty on 8/7/22.
//

import Foundation

struct MangaInfo: Hashable, Sendable {
    let id: MangaIdentifier

    var coverUrl: URL?
    var title: String?
    var author: String?

    var url: URL?

    var unread: Int = 0
    var downloads: Int = 0

    // chapter filters carried from the manga object so unread counts don't need a second fetch
    var langFilter: String?
    var scanlatorFilter: [String]?

    static func == (lhs: MangaInfo, rhs: MangaInfo) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    /// Whether everything shown for this item (title, cover, badges) matches another item with the same id.
    func hasSameDisplayContent(as other: MangaInfo) -> Bool {
        coverUrl == other.coverUrl
            && title == other.title
            && author == other.author
            && url == other.url
            && unread == other.unread
            && downloads == other.downloads
    }

    func toManga() -> Manga {
        Manga(
            sourceId: id.sourceKey,
            id: id.mangaKey,
            title: title,
            author: author,
            coverUrl: coverUrl,
            url: url
        )
    }
}
