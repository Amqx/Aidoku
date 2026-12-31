//
//  ReaderPagedViewModel.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 8/15/22.
//

import Foundation
import AidokuRunner

@MainActor
class ReaderPagedViewModel {
    let source: AidokuRunner.Source?
    let manga: AidokuRunner.Manga
    let temporaryPageStore: ReaderTemporaryPageStore?

    var chapter: AidokuRunner.Chapter?
    var pages: [Page] = []

    var preloadedChapter: AidokuRunner.Chapter?
    var preloadedPages: [Page] = []

    init(
        source: AidokuRunner.Source?,
        manga: AidokuRunner.Manga,
        temporaryPageStore: ReaderTemporaryPageStore? = nil
    ) {
        self.source = source
        self.manga = manga
        self.temporaryPageStore = temporaryPageStore
    }

    func loadPages(chapter: AidokuRunner.Chapter) async {
        let previousChapter = self.chapter
        self.chapter = chapter
        if preloadedChapter == chapter {
            pages = preloadedPages
            preloadedPages = []
            preloadedChapter = nil
        } else {
            // keep the previous chapter's pages in case it's opened again
            if let previousChapter, previousChapter != chapter, !pages.isEmpty {
                preloadedChapter = previousChapter
                preloadedPages = pages
            }
            pages = await getPages(chapter: chapter)
        }
    }

    @discardableResult
    func preload(chapter: AidokuRunner.Chapter) async -> [Page] {
        guard preloadedChapter != chapter else { return preloadedPages }
        preloadedChapter = nil
        let pages = await getPages(chapter: chapter)
        preloadedPages = pages
        // pages that failed to load are fetched again next time, e.g. after the source's captcha was solved
        preloadedChapter = pages.isEmpty ? nil : chapter
        return pages
    }

    private func getPages(chapter: AidokuRunner.Chapter) async -> [Page] {
        let sourceId = source?.key ?? manga.sourceKey
        let identifier = ChapterIdentifier(
            sourceKey: sourceId,
            mangaKey: manga.key,
            chapterKey: chapter.key
        )
        let isDownloaded = DownloadManager.shared.isChapterDownloaded(chapter: identifier)
        if isDownloaded {
            return await DownloadManager.shared.getDownloadedPages(for: identifier)
                .map {
                    $0.toOld(sourceId: sourceId, chapterId: chapter.key)
                }
        } else {
            guard var sourcePages = try? await source?.getPageList(
                manga: manga,
                chapter: chapter
            ) else {
                return []
            }

            let total = sourcePages.count
            var pages = [Page?](repeating: nil, count: total)
            let temporaryPageStore = temporaryPageStore
            let chapterKey = chapter.key

            // encode images concurrently (bounded), keeping page order by index
            let maxConcurrent = 4
            await withTaskGroup(of: (Int, Page).self) { group in
                var running = 0
                // iterate in reverse so pages with image data are dropped
                while let sourcePage = sourcePages.popLast() {
                    let index = sourcePages.count
                    var page = sourcePage.toOld(
                        sourceId: sourceId,
                        chapterId: chapterKey
                    )
                    guard let temporaryPageStore, let image = page.image else {
                        pages[index] = page
                        continue
                    }
                    if running >= maxConcurrent, let (doneIndex, donePage) = await group.next() {
                        pages[doneIndex] = donePage
                        running -= 1
                    }
                    page.image = nil
                    let storedPage = page
                    group.addTask {
                        var page = storedPage
                        if let fileURL = temporaryPageStore.store(
                            image,
                            chapterKey: chapterKey,
                            pageIndex: index
                        ) {
                            page.imageURL = fileURL.absoluteString
                        } else {
                            // keep the in-memory image if it could not be stored
                            page.image = image
                        }
                        return (index, page)
                    }
                    running += 1
                }
                for await (index, page) in group {
                    pages[index] = page
                }
            }

            return pages.compactMap { $0 }
        }
    }
}
