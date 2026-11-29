import Foundation
import Network

/// Browses for Android 11+ Wireless Debugging services advertised over Bonjour.
@MainActor
@Observable
final class WirelessDiscovery {
    struct Service: Identifiable, Hashable, Sendable {
        let name: String
        let endpoint: NWEndpoint
        var id: String { name }
    }

    static let connectType = "_adb-tls-connect._tcp"
    static let pairingType = "_adb-tls-pairing._tcp"

    private(set) var connectServices: [Service] = []
    private(set) var pairingServices: [Service] = []
    @ObservationIgnored var onConnectServiceFound: ((Service) -> Void)?
    @ObservationIgnored private var browsers: [NWBrowser] = []

    func start() {
        guard browsers.isEmpty else { return }
        browsers = [browser(Self.connectType) { [weak self] in self?.updateConnect($0) },
                    browser(Self.pairingType) { [weak self] in self?.pairingServices = $0 }]
    }

    func stop() {
        browsers.forEach { $0.cancel() }
        browsers = []
    }

    func connectService(named name: String) -> Service? { connectServices.first { $0.name == name } }

    private func updateConnect(_ services: [Service]) {
        let known = Set(connectServices.map(\.name))
        connectServices = services
        services.filter { !known.contains($0.name) }.forEach { onConnectServiceFound?($0) }
    }

    private func browser(_ type: String, update: @escaping @MainActor ([Service]) -> Void) -> NWBrowser {
        let browser = NWBrowser(for: .bonjour(type: type, domain: nil), using: NWParameters())
        browser.browseResultsChangedHandler = { results, _ in
            let services = results.compactMap { result -> Service? in
                guard case .service(let name, _, _, _) = result.endpoint else { return nil }
                return Service(name: name, endpoint: result.endpoint)
            }
            .sorted { $0.name < $1.name }
            Task { @MainActor in update(services) }
        }
        browser.stateUpdateHandler = { state in
            if case .failed = state { browser.cancel() }
        }
        browser.start(queue: .main)
        return browser
    }
}

/// Turns a Bonjour service endpoint into an IPv4 address and port.
enum ADBServiceResolver {
    static func resolve(_ endpoint: NWEndpoint, timeout: Double = 4) async -> ADBEndpoint? {
        let parameters = NWParameters.tcp
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        let connection = NWConnection(to: endpoint, using: parameters)
        let queue = DispatchQueue(label: "ADBDeck.resolve")
        defer { connection.cancel() }
        guard (try? await connection.open(on: queue, timeout: timeout)) != nil,
              case .hostPort(_, let port) = connection.currentPath?.remoteEndpoint,
              let host = connection.currentPath?.remoteEndpoint.flatMap(host) else { return nil }
        return ADBEndpoint(host: host, port: port.rawValue)
    }

    static func host(_ endpoint: NWEndpoint) -> String? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        let text: String
        switch host {
        case .ipv4(let address): text = "\(address)"
        case .ipv6(let address): text = "\(address)"
        case .name(let name, _): text = name
        @unknown default: return nil
        }
        return text.split(separator: "%").first.map(String.init)
    }
}
