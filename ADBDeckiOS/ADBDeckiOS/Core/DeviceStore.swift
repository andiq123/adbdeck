import Foundation
import SwiftUI

/// App-wide state: known devices, discovery, and live sessions.
@MainActor
@Observable
final class DeviceStore {
    private(set) var devices: [DeviceRecord] = []
    private(set) var states: [String: ConnectionState] = [:]
    private(set) var sessions: [String: DeviceSession] = [:]
    var selection: String?
    private(set) var isScanning = false
    var errorMessage: String?

    private static let storageKey = "ADBDeck.iOS.devices"

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let saved = try? JSONDecoder().decode([DeviceRecord].self, from: data) {
            devices = saved
            for device in saved { states[device.id] = .offline(nil) }
        }
    }

    func state(for device: DeviceRecord) -> ConnectionState { states[device.id] ?? .discovered }
    func session(for id: String?) -> DeviceSession? { id.flatMap { sessions[$0] } }
    var sortedDevices: [DeviceRecord] {
        devices.sorted {
            let lhs = rank(states[$0.id]), rhs = rank(states[$1.id])
            if lhs != rhs { return lhs < rhs }
            return $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
    }

    private func rank(_ state: ConnectionState?) -> Int {
        switch state {
        case .connected: 0
        case .connecting, .awaitingApproval: 1
        case .discovered: 2
        default: 3
        }
    }

    // MARK: Discovery

    /// Scans the network, then reconnects previously authorized devices automatically.
    func scan() async {
        guard !isScanning else { return }
        isScanning = true
        defer { isScanning = false }
        let found = await NetworkScanner.scan { host in
            await MainActor.run { self.merge(host) }
        }
        let foundIPs = Set(found.map(\.ip))
        for device in devices where device.endpoint.port == 5555 && !foundIPs.contains(device.endpoint.host) {
            if sessions[device.id] == nil { states[device.id] = .offline(nil) }
        }
        let reconnect = devices.filter { device in
            device.authorized && sessions[device.id] == nil && (foundIPs.contains(device.endpoint.host) || device.endpoint.port != 5555)
        }
        await withTaskGroup(of: Void.self) { group in
            for device in reconnect { group.addTask { await self.connect(device.id) } }
        }
        persist()
    }

    private func merge(_ host: NetworkScanner.Host) {
        let endpoint = ADBEndpoint(host: host.ip)
        if let index = devices.firstIndex(where: { $0.endpoint == endpoint }) {
            if let castName = host.castName { devices[index].castName = castName }
            devices[index].lastSeen = .now
        } else {
            devices.append(DeviceRecord(endpoint: endpoint, name: host.castName ?? "Android device", castName: host.castName, lastSeen: .now))
        }
        if sessions[endpoint.id] == nil, states[endpoint.id] != .connecting, states[endpoint.id] != .awaitingApproval {
            states[endpoint.id] = .discovered
        }
    }

    /// Adds a device by IP / hostname[:port] and connects to it.
    @discardableResult
    func add(address: String) async -> String? {
        guard let endpoint = ADBEndpoint(address) else {
            errorMessage = "Enter an IP address or hostname, optionally followed by :port (default 5555)."
            return nil
        }
        if !devices.contains(where: { $0.endpoint == endpoint }) {
            devices.append(DeviceRecord(endpoint: endpoint, name: endpoint.host))
        }
        selection = endpoint.id
        await connect(endpoint.id)
        return endpoint.id
    }

    func forget(_ id: String) {
        disconnect(id)
        devices.removeAll { $0.id == id }
        states[id] = nil
        if selection == id { selection = nil }
        persist()
    }

    // MARK: Connections

    func connect(_ id: String) async {
        guard let device = devices.first(where: { $0.id == id }),
              states[id] != .connecting, states[id] != .awaitingApproval else { return }
        if let existing = sessions[id] {
            if await existing.isAlive() { states[id] = .connected; return }
            sessions[id] = nil
            await existing.connection.disconnect()
        }
        states[id] = .connecting
        let connection = ADBConnection(host: device.endpoint.host, port: device.endpoint.port)
        do {
            try await connection.connect(onAuthorizationPrompt: { [weak self] in
                Task { @MainActor in self?.states[id] = .awaitingApproval }
            })
            let session = DeviceSession(device: device, connection: connection, store: self)
            sessions[id] = session
            states[id] = .connected
            await session.identify()
            update(session.device)
            Task { await session.refreshOverview() }
        } catch {
            await connection.disconnect()
            states[id] = .offline(error.localizedDescription)
            errorMessage = "\(device.displayName): \(error.localizedDescription)"
        }
    }

    func disconnect(_ id: String) {
        if let session = sessions.removeValue(forKey: id) { Task { await session.connection.disconnect() } }
        states[id] = .offline(nil)
    }

    /// Called by a session when its socket drops.
    func connectionLost(_ id: String) {
        if let session = sessions.removeValue(forKey: id) { Task { await session.connection.disconnect() } }
        states[id] = .offline("Connection lost")
    }

    func update(_ device: DeviceRecord) {
        if let index = devices.firstIndex(where: { $0.id == device.id }) { devices[index] = device } else { devices.append(device) }
        persist()
    }

    private func persist() {
        let remembered = devices.filter { $0.authorized || $0.endpoint.port != 5555 || !$0.model.isEmpty }
        if let data = try? JSONEncoder().encode(remembered) { UserDefaults.standard.set(data, forKey: Self.storageKey) }
    }
}
