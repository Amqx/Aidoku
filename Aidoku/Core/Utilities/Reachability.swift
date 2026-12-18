//
//  Reachability.swift
//  Aidoku
//
//  Created by Skitty on 6/1/22.
//

import Foundation
import SystemConfiguration
import Network

enum NetworkDataType {
    case none
    case cellular
    case wifi
}

actor Reachability {
    static let shared = Reachability()

    private var observers: [UUID: NWPathMonitor] = [:]
    private let queue = DispatchQueue(label: "ReachabilityMonitorQueue")

    // Long-lived monitor whose latest path is cached for synchronous reads.
    private static let currentType = CurrentConnectionType()
    private static let pathMonitor: NWPathMonitor = {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            currentType.set(connectionType(for: path))
        }
        monitor.start(queue: DispatchQueue(label: "ReachabilityPathMonitorQueue"))
        return monitor
    }()

    private final class CurrentConnectionType: @unchecked Sendable {
        private let lock = NSLock()
        private var value: NetworkDataType?

        // nil until the monitor delivers its first path
        func get() -> NetworkDataType? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func set(_ newValue: NetworkDataType) {
            lock.lock()
            value = newValue
            lock.unlock()
        }
    }

    private nonisolated static func connectionType(for path: NWPath) -> NetworkDataType {
        guard path.status == .satisfied else { return .none }
        return path.usesInterfaceType(.cellular) && !path.usesInterfaceType(.wifi)
            && !path.usesInterfaceType(.wiredEthernet) ? .cellular : .wifi
    }

    /// Starts the shared path monitor. Call early at launch so cached reads are available.
    nonisolated static func start() {
        _ = pathMonitor
    }

    nonisolated static func getConnectionType() -> NetworkDataType {
        _ = pathMonitor // ensure the monitor has been started
        if let type = currentType.get() {
            return type
        }
        // no path has arrived yet; fall back to a synchronous address-based check (no DNS)
        return synchronousConnectionType()
    }

    private nonisolated static func synchronousConnectionType() -> NetworkDataType {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        let reachability = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                SCNetworkReachabilityCreateWithAddress(kCFAllocatorDefault, $0)
            }
        }
        guard let reachability else { return .none }

        var flags = SCNetworkReachabilityFlags()
        SCNetworkReachabilityGetFlags(reachability, &flags)

        guard flags.contains(.reachable) else { return .none }

        return flags.contains(.isWWAN) ? .cellular : .wifi
    }

    func registerConnectionTypeObserver(
        _ handle: @escaping @MainActor @Sendable (NetworkDataType) -> Void
    ) -> UUID {
        let monitor = NWPathMonitor()
        let id = UUID()

        monitor.pathUpdateHandler = { path in
            let connectionType: NetworkDataType
            if path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet) {
                connectionType = .wifi
            } else if path.usesInterfaceType(.cellular) {
                connectionType = .cellular
            } else {
                connectionType = .none
            }
            Task { @MainActor in
                handle(connectionType)
            }
        }

        observers[id] = monitor
        monitor.start(queue: self.queue)

        return id
    }

    func unregisterConnectionTypeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)?.cancel()
    }
}
