import Foundation
import Network

/// Observes system network reachability via `NWPathMonitor` and notifies on the main queue
/// whenever connectivity transitions to `.satisfied`, switches active interfaces while satisfied,
/// or drops to unsatisfied (e.g., entering an elevator / basement).
final class NetworkMonitor {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.simpleoss.chronicle.network", qos: .utility)
    private var lastStatus: NWPath.Status?
    private var lastInterfaceTypes: Set<NWInterface.InterfaceType> = []
    private var started = false

    var onNetworkRecovered: ((String) -> Void)?
    var onNetworkLost: (() -> Void)?

    func start() {
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let previousStatus = self.lastStatus
            let previousInterfaces = self.lastInterfaceTypes
            let currentInterfaces = Set(path.availableInterfaces.map(\.type))

            self.lastStatus = path.status
            self.lastInterfaceTypes = currentInterfaces

            guard let previousStatus else { return }
            if path.status == .satisfied {
                if previousStatus != .satisfied || currentInterfaces != previousInterfaces {
                    let desc = Self.describe(interfaces: currentInterfaces)
                    DispatchQueue.main.async { [weak self] in
                        self?.onNetworkRecovered?(desc)
                    }
                }
            } else if previousStatus == .satisfied {
                DispatchQueue.main.async { [weak self] in
                    self?.onNetworkLost?()
                }
            }
        }
        monitor.start(queue: queue)
    }

    func stop() {
        guard started else { return }
        started = false
        monitor.cancel()
    }

    deinit {
        monitor.cancel()
    }

    private static func describe(interfaces: Set<NWInterface.InterfaceType>) -> String {
        var names: [String] = []
        if interfaces.contains(.wifi) { names.append("wifi") }
        if interfaces.contains(.cellular) { names.append("cellular") }
        if interfaces.contains(.wiredEthernet) { names.append("ethernet") }
        if interfaces.contains(.other) { names.append("tunnel/other") }
        return names.isEmpty ? "online" : names.joined(separator: "+")
    }
}
