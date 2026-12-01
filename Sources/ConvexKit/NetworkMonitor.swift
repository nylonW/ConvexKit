import Foundation
#if canImport(Network)
import Network

/// Watches Apple's `NWPathMonitor` and invokes a reconnect callback whenever
/// network connectivity recovers or transitions between interfaces (for example
/// Wi-Fi ↔ cellular), so the client reconnects immediately instead of waiting
/// out exponential backoff or a server inactivity timeout.
final class NetworkMonitor: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.convexkit.network-monitor", qos: .utility)
    private let lock = NSLock()
    private var lastSatisfied: Bool?
    private var lastInterfaceTypes: Set<NWInterface.InterfaceType> = []
    private let onReconnectNeeded: @Sendable (String) -> Void

    init(onReconnectNeeded: @escaping @Sendable (String) -> Void) {
        self.onReconnectNeeded = onReconnectNeeded
        monitor.pathUpdateHandler = { [weak self] path in
            self?.handle(path)
        }
        monitor.start(queue: queue)
    }

    deinit {
        monitor.cancel()
    }

    private func handle(_ path: NWPath) {
        let isSatisfied = path.status == .satisfied
        let interfaces = Self.interfaceTypes(of: path)

        let reason: String? = lock.withLock {
            let previousSatisfied = lastSatisfied
            let previousInterfaces = lastInterfaceTypes
            lastSatisfied = isSatisfied
            lastInterfaceTypes = interfaces

            // First observation simply establishes baseline.
            guard let previousSatisfied else { return nil }
            guard isSatisfied else { return nil }

            if !previousSatisfied {
                return "NetworkRecovered"
            }
            if interfaces != previousInterfaces {
                return "NetworkInterfaceChanged"
            }
            return nil
        }

        if let reason {
            onReconnectNeeded(reason)
        }
    }

    private static func interfaceTypes(of path: NWPath) -> Set<NWInterface.InterfaceType> {
        var types: Set<NWInterface.InterfaceType> = []
        for type: NWInterface.InterfaceType in [.wifi, .cellular, .wiredEthernet, .loopback, .other] {
            if path.usesInterfaceType(type) {
                types.insert(type)
            }
        }
        return types
    }
}
#else
/// No-op stub on non-Apple platforms without `Network.framework`.
final class NetworkMonitor: Sendable {
    init(onReconnectNeeded: @escaping @Sendable (String) -> Void) {
        _ = onReconnectNeeded
    }
}
#endif
