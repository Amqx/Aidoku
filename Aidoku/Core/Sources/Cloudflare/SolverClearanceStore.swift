//
//  SolverClearanceStore.swift
//  Aidoku
//
//  Created by Amqx on 12/26/26.
//

import Foundation

/// Remembers which user agent each of the native solver's clearance cookies was issued to.
///
/// Cloudflare only accepts a clearance from that user agent. Records are looked up by the cookie's
/// value, so one stops applying as soon as its cookie expires, is cleared, or is replaced.
final class SolverClearanceStore: @unchecked Sendable {
    static let shared = SolverClearanceStore(
        cookies: .shared,
        file: FileManager.default.applicationSupportDirectory.appendingPathComponent("SolverClearances.json")
    )

    static let cookieName = "cf_clearance"

    private let cookies: HTTPCookieStorage
    private let file: URL
    private let lock = NSLock()
    // user agents by clearance cookie value
    private var userAgents: [String: String]

    init(cookies: HTTPCookieStorage, file: URL) {
        self.cookies = cookies
        self.file = file
        userAgents = (try? Data(contentsOf: file))
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }

    /// The user agent requests to `url` must send, if the solver cleared its site.
    func userAgent(for url: URL) -> String? {
        let userAgents = lock.withLock { self.userAgents }
        guard !userAgents.isEmpty else { return nil }
        return clearances(for: url).lazy.compactMap { userAgents[$0.value] }.first
    }

    /// Stores the cookies of a solve for `url`, replacing the site's previous clearance.
    ///
    /// The solver visits the site as a new visitor, so the site's own cookies are only added if they
    /// are missing. Replacing them would log the user out.
    func store(_ newCookies: [HTTPCookie], userAgent: String, for url: URL) {
        clearances(for: url).forEach(cookies.deleteCookie)
        let existing = cookies.cookies ?? []
        for cookie in newCookies {
            let isCloudflare = ["cf_", "_cf", "__cf"].contains { cookie.name.hasPrefix($0) }
            let exists = existing.contains {
                $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path
            }
            if isCloudflare || !exists {
                cookies.setCookie(cookie)
            }
        }

        let stored = Set((cookies.cookies ?? []).filter { $0.name == Self.cookieName }.map(\.value))
        update { userAgents in
            userAgents = userAgents.filter { stored.contains($0.key) }
            for cookie in newCookies where cookie.name == Self.cookieName {
                userAgents[cookie.value] = userAgent
            }
        }
    }

    /// Removes a clearance the solver got for `url`. Those from the web view are left alone.
    func removeClearance(for url: URL) {
        update { userAgents in
            for cookie in clearances(for: url) where userAgents.removeValue(forKey: cookie.value) != nil {
                cookies.deleteCookie(cookie)
            }
        }
    }

    private func clearances(for url: URL) -> [HTTPCookie] {
        (cookies.allCookies(for: url) ?? []).filter { $0.name == Self.cookieName }
    }

    private func update(_ change: (inout [String: String]) -> Void) {
        lock.withLock {
            let old = userAgents
            change(&userAgents)
            guard userAgents != old else { return }
            try? JSONEncoder().encode(userAgents).write(to: file, options: .atomic)
        }
    }
}
