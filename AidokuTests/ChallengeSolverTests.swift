//
//  ChallengeSolverTests.swift
//  AidokuTests
//
//  Created by Amqx on 12/26/26.
//

import AidokuRunner
import Foundation
import Testing
import ZIPFoundation

@testable import Aidoku

struct ChallengeProfileManagerTests {
    private static let profile = #"{"engine":"webkit","transport":{},"answers":"phone/a.json","challenge_page_answers":"phone/b.json"}"#

    private let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)

    private func archive(_ files: [String: String]) throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent(UUID().uuidString + ".zip")
        let archive = try Archive(url: url, accessMode: .create)
        for (path, contents) in files {
            let data = Data(contents.utf8)
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count)) { position, size in
                data.subdata(in: Int(position)..<Int(position) + size)
            }
        }
        return url
    }

    private func manager(validate: @escaping @Sendable (URL) throws -> Void = { _ in }) -> ChallengeProfileManager {
        .init(directory: root.appendingPathComponent("profiles"), validate: validate)
    }

    @Test func importsOnlyTheProfilesFiles() throws {
        let manager = manager()
        let url = try archive([
            "export/phone.json": Self.profile,
            "export/phone/a.json": "{}",
            "export/phone/b.json": "{}",
            "export/other.txt": "x"
        ])

        #expect(try manager.importArchive(at: url) == "phone")
        #expect(manager.profiles() == ["phone"])
        let imported = try FileManager.default.subpathsOfDirectory(atPath: manager.directory.path)
        #expect(Set(imported) == ["phone", "phone/phone.json", "phone/phone", "phone/phone/a.json", "phone/phone/b.json"])

        // importing it again replaces it
        #expect(try manager.importArchive(at: url) == "phone")
        manager.remove("phone")
        #expect(manager.profiles().isEmpty)
    }

    @Test func rejectsIncompleteAndEscapingProfiles() throws {
        let manager = manager()
        #expect(throws: ChallengeProfileManager.ImportError.self) {
            try manager.importArchive(at: archive(["phone.json": Self.profile, "phone/a.json": "{}"]))
        }
        #expect(throws: ChallengeProfileManager.ImportError.self) {
            try manager.importArchive(at: archive([
                "in/phone.json": #"{"engine":"webkit","transport":{},"answers":"../a.json"}"#,
                "a.json": "{}"
            ]))
        }
        #expect(manager.profiles().isEmpty)
    }

    @Test func rejectsArchivesLargerThanTheyDeclare() throws {
        let size = 40 * 1024 * 1024
        let url = try archive(["phone.json": Self.profile, "phone/a.json": "{}", "phone/b.json": "{}"])
        let bomb = try Archive(url: url, accessMode: .update)
        try bomb.addEntry(with: "bomb", type: .file, uncompressedSize: Int64(size), compressionMethod: .deflate) { _, size in
            Data(count: size)
        }
        // declare one byte in the entry's central directory record
        var data = try Data(contentsOf: url)
        let record = try #require(data.range(of: Data([0x50, 0x4b, 0x01, 0x02]), options: .backwards))
        data.replaceSubrange(record.lowerBound + 24..<record.lowerBound + 28, with: [1, 0, 0, 0])
        try data.write(to: url)
        #expect(try Archive(url: url, accessMode: .read)["bomb"]?.uncompressedSize == 1)

        let error = #expect(throws: ChallengeProfileManager.ImportError.self) { try manager().importArchive(at: url) }
        guard case .notFound = error else {
            Issue.record("unexpected error: \(String(describing: error))")
            return
        }
    }

    @Test func keepsTheOldProfileWhenTheSolverRejectsTheNewOne() throws {
        let url = try archive(["phone.json": Self.profile, "phone/a.json": "{}", "phone/b.json": "{}"])
        _ = try manager().importArchive(at: url)

        // the real solver needs far more than this profile has
        let strict = ChallengeProfileManager(directory: root.appendingPathComponent("profiles"))
        #expect(throws: ChallengeProfileManager.ImportError.self) { try strict.importArchive(at: url) }
        #expect(strict.profiles() == ["phone"])
    }
}

struct SolverClearanceStoreTests {
    private let host = UUID().uuidString.lowercased() + ".invalid"
    private let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)

    private var url: URL { URL(string: "https://\(host)/page")! }

    private func clearance(_ value: String) throws -> HTTPCookie {
        try #require(HTTPCookie(properties: [
            .name: "cf_clearance", .value: value, .domain: "." + host, .path: "/",
            .expires: Date().addingTimeInterval(3600)
        ]))
    }

    @Test func userAgentFollowsTheCookie() throws {
        let store = SolverClearanceStore(cookies: .shared, file: file)
        #expect(store.userAgent(for: url) == nil)
        store.store([try clearance(host + "1")], userAgent: "Safari", for: url)

        let image = try #require(URL(string: "https://img.\(host)/1.jpg"))
        #expect(store.userAgent(for: url) == "Safari")
        #expect(store.userAgent(for: image) == "Safari")
        #expect(try store.userAgent(for: #require(URL(string: "https://example.invalid"))) == nil)
        // it survives a relaunch
        #expect(SolverClearanceStore(cookies: .shared, file: file).userAgent(for: url) == "Safari")

        // the web view replaces the clearance
        HTTPCookieStorage.shared.setCookie(try clearance(host + "2"))
        #expect(store.userAgent(for: url) == nil)
        // and its clearance isn't the solver's to remove
        store.removeClearance(for: url)
        #expect(HTTPCookieStorage.shared.allCookies(for: url)?.count == 1)

        store.store([try clearance(host + "3")], userAgent: "Safari", for: url)
        store.removeClearance(for: url)
        #expect(HTTPCookieStorage.shared.allCookies(for: url)?.isEmpty == true)
    }

    @Test func keepsTheSitesOwnCookies() throws {
        func cookie(_ name: String, _ value: String) throws -> HTTPCookie {
            try #require(HTTPCookie(properties: [.name: name, .value: value, .domain: host, .path: "/"]))
        }
        // not the shared storage, which other tests clear
        let cookies = try #require(URLSessionConfiguration.ephemeral.httpCookieStorage)
        cookies.setCookie(try cookie("session", "login"))
        cookies.setCookie(try cookie("__cf_bm", "old"))

        let solved = [
            try clearance(host), try cookie("session", "visitor"), try cookie("theme", "dark"), try cookie("__cf_bm", "new")
        ]
        SolverClearanceStore(cookies: cookies, file: file).store(solved, userAgent: "Safari", for: url)

        let values = (cookies.allCookies(for: url) ?? []).map { "\($0.name)=\($0.value)" }
        #expect(Set(values) == ["cf_clearance=\(host)", "session=login", "theme=dark", "__cf_bm=new"])
    }

    @Test func findsTheClearanceOfAnUppercaseHost() throws {
        let cookies = try #require(URLSessionConfiguration.ephemeral.httpCookieStorage)
        let store = SolverClearanceStore(cookies: cookies, file: file)
        let uppercase = try #require(URL(string: "https://\(host.uppercased())/page"))
        store.store([try clearance(host)], userAgent: "Safari", for: uppercase)
        #expect(store.userAgent(for: uppercase) == "Safari")
        store.removeClearance(for: uppercase)
        #expect(cookies.allCookies(for: url)?.isEmpty == true)
    }

    @Test func parsesSecureCookiesAfterARedirectToHTTPS() throws {
        let json = #"{"url":"https://\#(host)/","setCookies":["cf_clearance=a; Secure; Path=/; Domain=\#(host)"]}"#
        let requested = try #require(URL(string: "http://\(host)/"))
        #expect(try SolverBrowser.cookies(from: Data(json.utf8), requested: requested).map(\.name) == ["cf_clearance"])
    }

    @Test func solverUserAgentOverridesTheSources() async throws {
        let store = SolverClearanceStore.shared
        store.store([try clearance(host)], userAgent: "Safari", for: url)
        defer { store.removeClearance(for: url) }
        var request = URLRequest(url: url)
        request.setValue("Source", forHTTPHeaderField: "User-Agent")

        let modified = await AidokuRunner.Source.modify(url: url, request: request)
        #expect(modified.value(forHTTPHeaderField: "User-Agent") == "Safari")
        #expect(modified.value(forHTTPHeaderField: "Cookie") == "cf_clearance=\(host)")
    }

    @Test func solverUserAgentFollowsARewrittenImageURL() async throws {
        let store = SolverClearanceStore.shared
        store.store([try clearance(host)], userAgent: "Safari", for: url)
        defer { store.removeClearance(for: url) }
        let original = try #require(URL(string: "https://example.invalid/1.jpg"))
        var request = URLRequest(url: url)
        request.setValue("Source", forHTTPHeaderField: "User-Agent")

        let modified = await AidokuRunner.Source.modify(url: original, request: request)
        #expect(modified.value(forHTTPHeaderField: "User-Agent") == "Safari")
    }

    @Test func solverFinishesTheWebViewChallenge() async throws {
        let handler = CloudflareHandler.shared
        let challenge = Task { [url] in try await handler.handle(request: URLRequest(url: url)) }
        for _ in 0..<100 where await !handler.isChallenging(url) {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(await handler.isChallenging(url))

        // a clearance for another site leaves it alone
        await handler.solverCleared()
        #expect(await handler.isChallenging(url))

        let store = SolverClearanceStore.shared
        store.store([try clearance(host)], userAgent: "Safari", for: url)
        defer { store.removeClearance(for: url) }
        await handler.solverCleared()
        #expect(await !handler.isChallenging(url))

        // the request is sent again, which fails because the host doesn't exist
        await #expect(throws: URLError.self) { try await challenge.value }
    }
}
