//
//  ChallengeSolver.swift
//  Aidoku
//
//  Created by Amqx on 12/26/26.
//

import CFSolve
import Foundation
import WebKit

/// Gets past Cloudflare challenges with the native solver and the profile the user selected.
///
/// Every failure to solve one is reported as nil, so that the caller can use the web view instead.
actor ChallengeSolver {
    static let shared = ChallengeSolver()

    typealias Response = (Data, URLResponse)

    private static let timeout: TimeInterval = 25
    /// How long after a solve a blocked request is assumed to predate it.
    private static let recentSolve: TimeInterval = 30

    private var loaded: (profile: String, browser: SolverBrowser?)?
    private var solves: [String: Task<Bool, Never>] = [:]
    private var solvedAt: [String: Date] = [:]
    // hosts to leave to the web view for now, so that requests don't wait for a solve that will fail
    private var pausedUntil: [String: Date] = [:]

    /// Solves the challenge blocking `request` and sends it again with `send`, which returns nil if
    /// the request is still challenged. Throws only the errors of `send`.
    func solve(
        request: URLRequest,
        send: @Sendable (URLRequest) async throws -> Response?
    ) async throws -> Response? {
        guard
            let url = request.url,
            let host = url.host?.lowercased(),
            let browser = selectedBrowser()
        else {
            // don't leave the web view with a clearance and user agent from a deselected profile
            if let url = request.url {
                SolverClearanceStore.shared.removeClearance(for: url)
            }
            return nil
        }

        // the request may have been sent before another one's solve finished
        if solves[host] == nil, let date = solvedAt[host], -date.timeIntervalSinceNow < Self.recentSolve {
            if let response = try await send(request) {
                return response
            }
        }

        if pausedUntil[host].map({ $0 > Date() }) != true, await clear(url: url, host: host, request: request, browser: browser) {
            // an error here isn't a challenge, so keep the clearance that other requests may be using
            if let response = try await send(request) {
                return response
            }
            LogManager.logger.warn("Cloudflare refused the solver's clearance for \(host)")
            pause(host, minutes: 30)
        }

        solvedAt[host] = nil
        SolverClearanceStore.shared.removeClearance(for: url)
        return nil
    }

    /// Forgets the loaded profile and past failures, after the selection changes.
    func reset() {
        loaded = nil
        pausedUntil = [:]
    }

    private func selectedBrowser() -> SolverBrowser? {
        let profile = AppSettings.browse.challengeProfile.get()
        guard !profile.isEmpty else { return nil }
        if let loaded, loaded.profile == profile {
            return loaded.browser
        }
        var browser: SolverBrowser?
        do {
            browser = try ChallengeProfileManager.shared.load(profile)
        } catch {
            LogManager.logger.error("Failed to load Cloudflare solver profile \(profile): \(error.localizedDescription)")
        }
        loaded = (profile, browser)
        return browser
    }

    /// Solves the challenge at `url`, or waits for the host's solve in progress.
    private func clear(url: URL, host: String, request: URLRequest, browser: SolverBrowser) async -> Bool {
        if let solve = solves[host] {
            return await solve.value
        }
        // the solver can only navigate, so clear the site itself for anything but a GET
        var target = url
        if (request.httpMethod ?? "GET").uppercased() != "GET" {
            target = URL(string: "/", relativeTo: url)?.absoluteURL ?? url
        }
        let solve = Task { [target] in
            let start = Date()
            do {
                let cookies = try await browser.clear(url: target, timeout: Self.timeout)
                SolverClearanceStore.shared.store(cookies, userAgent: browser.userAgent, for: url)
                // finish the web view's challenge first, as it can't finish without its clearance
                await CloudflareHandler.shared.solverCleared()
                await Self.removeWebViewClearance(host: host)
                solvedAt[host] = Date()
                LogManager.logger.info(
                    "Solved Cloudflare challenge for \(host) in \(String(format: "%.1f", -start.timeIntervalSinceNow))s"
                )
                return true
            } catch {
                LogManager.logger.warn("Cloudflare solver failed for \(host): \(error.localizedDescription)")
                switch (error as? SolverBrowser.Failure)?.status {
                    case .network: break
                    case .rejected, .timedOut, .notChallenged: pause(host, minutes: 5)
                    default: pause(host, minutes: 30)
                }
                return false
            }
        }
        solves[host] = solve
        let solved = await solve.value
        solves[host] = nil
        return solved
    }

    private func pause(_ host: String, minutes: Double) {
        pausedUntil[host] = Date().addingTimeInterval(minutes * 60)
    }

    /// Removes the web view's own clearance, which a later fallback could mistake for a new one now
    /// that it is no longer in the shared cookie storage.
    @MainActor
    private static func removeWebViewClearance(host: String) async {
        let store = WKWebsiteDataStore.default().httpCookieStore
        for cookie in await store.allCookies() where cookie.name == SolverClearanceStore.cookieName {
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if host == domain || host.hasSuffix("." + domain) {
                await store.deleteCookie(cookie)
            }
        }
    }
}
