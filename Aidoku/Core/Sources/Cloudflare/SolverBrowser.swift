//
//  SolverBrowser.swift
//  Aidoku
//
//  Created by Amqx on 12/26/26.
//

import CFSolve
import Foundation

/// A browser profile loaded by the native Cloudflare solver.
final class SolverBrowser: @unchecked Sendable {
    struct Failure: LocalizedError {
        let status: CFSStatus
        let message: String

        var errorDescription: String? { message }
    }

    /// The user agent the solver sends, which requests using its clearances must send too.
    let userAgent: String

    // the solver allows concurrent use
    private let browser: OpaquePointer

    init(profile: URL) throws {
        var error: UnsafeMutablePointer<CChar>?
        guard let browser = cfs_browser_load(profile.path, &error) else {
            defer { cfs_string_free(error) }
            throw Failure(status: .config, message: error.map { String(cString: $0) } ?? "")
        }
        guard let userAgent = cfs_browser_user_agent(browser) else {
            cfs_browser_free(browser)
            throw Failure(status: .config, message: "the profile has no user agent")
        }
        defer { cfs_string_free(userAgent) }
        self.browser = browser
        self.userAgent = String(cString: userAgent)
    }

    deinit {
        cfs_browser_free(browser)
    }

    /// Clears the challenge page at `url` and returns the cookies the site set.
    func clear(url: URL, timeout: TimeInterval) async throws -> [HTTPCookie] {
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<Result<Data, Failure>, Never>) in
            let context = Unmanaged.passRetained(ContinuationBox(continuation)).toOpaque()
            let task = cfs_clear(browser, url.absoluteString, UInt32(timeout * 1000), context) { context, status, text in
                guard let context else { return }
                let box = Unmanaged<ContinuationBox>.fromOpaque(context).takeRetainedValue()
                let text = String(cString: text)
                box.continuation.resume(returning: status == .OK
                    ? .success(Data(text.utf8))
                    : .failure(Failure(status: status, message: text)))
            }
            cfs_task_free(task)
        }

        return try Self.cookies(from: result.get(), requested: url)
    }

    /// The cookies in a successful solve's JSON.
    static func cookies(from clearance: Data, requested: URL) throws -> [HTTPCookie] {
        struct Clearance: Decodable {
            let url: String
            let setCookies: [String]
        }
        let clearance = try JSONDecoder().decode(Clearance.self, from: clearance)
        // the page that set them, since secure cookies are dropped for an http url that was redirected
        let url = URL(string: clearance.url) ?? requested
        // parsed one at a time, since the commas in expiration dates make a joined header ambiguous
        return clearance.setCookies.flatMap {
            HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": $0], for: url)
        }
    }

    private final class ContinuationBox {
        let continuation: CheckedContinuation<Result<Data, Failure>, Never>

        init(_ continuation: CheckedContinuation<Result<Data, Failure>, Never>) {
            self.continuation = continuation
        }
    }
}
