import Foundation
import Network

/// What the OS reported about the device's network, as far as recovery cares.
enum NetworkPathEvent: Equatable {
    /// The default network was lost, or moved to a different interface (for example Wi-Fi to
    /// cellular). An established session starts recovering at once.
    case lostOrChanged
    /// A usable network appeared after none. A recovery that is pausing between attempts starts
    /// the next attempt at once; the recovery window is never extended.
    case available
}

/// OS network change reports, behind a seam so tests are not driven by the build machine's real
/// network.
protocol NetworkPathMonitoring: AnyObject, Sendable {
    func start(onEvent: @escaping @Sendable (NetworkPathEvent) -> Void)
    func stop()
}

/// Ignores the network. Used by clients built for tests.
final class NoopNetworkPathMonitor: NetworkPathMonitoring, @unchecked Sendable {
    func start(onEvent: @escaping @Sendable (NetworkPathEvent) -> Void) {}
    func stop() {}
}

/// `NWPathMonitor`-backed reports. The first update after `start` only records the current
/// network; later updates are compared with the previous one, and only a loss, an interface
/// change or a network becoming usable is reported.
final class SystemNetworkPathMonitor: NetworkPathMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var monitor: NWPathMonitor?
    private let queue = DispatchQueue(label: "com.bandwidth.rtc.network-path")
    private var lastSatisfied: Bool?
    private var lastInterfaces: [NWInterface.InterfaceType] = []

    func start(onEvent: @escaping @Sendable (NetworkPathEvent) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        monitor?.cancel()
        lastSatisfied = nil
        lastInterfaces = []
        let newMonitor = NWPathMonitor()
        newMonitor.pathUpdateHandler = { [weak self] path in
            guard let event = self?.classify(path) else {
                return
            }
            Logger.shared.info("Network path changed: \(event)")
            onEvent(event)
        }
        newMonitor.start(queue: queue)
        monitor = newMonitor
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        monitor?.cancel()
        monitor = nil
    }

    private func classify(_ path: NWPath) -> NetworkPathEvent? {
        lock.lock()
        defer { lock.unlock() }
        let satisfied = path.status == .satisfied
        let interfaces = path.availableInterfaces.map { $0.type }
        defer {
            lastSatisfied = satisfied
            lastInterfaces = interfaces
        }
        guard let wasSatisfied = lastSatisfied else {
            return nil
        }
        if !satisfied {
            return wasSatisfied ? .lostOrChanged : nil
        }
        if !wasSatisfied {
            return .available
        }
        // Still usable: only a change of the primary interface (the first one listed) matters
        if interfaces.first != lastInterfaces.first {
            return .lostOrChanged
        }
        return nil
    }
}
