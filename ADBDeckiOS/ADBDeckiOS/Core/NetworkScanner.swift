import Foundation
import Network

/// Finds ADB-enabled devices on the local /24 (port 5555) and names Google Cast devices.
enum NetworkScanner {
    struct Host: Sendable, Hashable {
        let ip: String
        var castName: String?
    }

    static func localIPv4() -> String? {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(interfaces) }
        var fallback: String?
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = pointer.pointee
            guard let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  interface.ifa_flags & UInt32(IFF_UP) != 0, interface.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            let name = String(cString: interface.ifa_name)
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: buffer)
            if name == "en0" { return ip }          // Wi-Fi on iPhone/iPad
            if name.hasPrefix("en") { fallback = fallback ?? ip }
        }
        return fallback
    }

    /// Scans the local subnet; `onFound` streams hosts as soon as their ADB port answers.
    static func scan(onFound: @escaping @Sendable (Host) async -> Void) async -> [Host] {
        guard let ip = localIPv4() else { return [] }
        let prefix = ip.split(separator: ".").dropLast().joined(separator: ".")
        var found: [Host] = []
        for batchStart in stride(from: 1, through: 254, by: 32) {
            if Task.isCancelled { break }
            await withTaskGroup(of: Host?.self) { group in
                for suffix in batchStart...min(batchStart + 31, 254) {
                    let candidate = "\(prefix).\(suffix)"
                    guard candidate != ip else { continue }
                    group.addTask {
                        guard await portOpen(candidate, 5555) else { return nil }
                        var host = Host(ip: candidate)
                        if await portOpen(candidate, 8008, timeout: 0.4) { host.castName = await castName(candidate) }
                        return host
                    }
                }
                for await host in group {
                    guard let host else { continue }
                    found.append(host)
                    await onFound(host)
                }
            }
        }
        return found
    }

    static func portOpen(_ ip: String, _ port: UInt16, timeout: Double = 0.6) async -> Bool {
        await withCheckedContinuation { continuation in
            let connection = NWConnection(host: NWEndpoint.Host(ip), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            let queue = DispatchQueue(label: "ADBDeck.probe")
            let gate = OneShotGate()
            let finish: @Sendable (Bool) -> Void = { result in
                guard gate.claim() else { return }
                connection.cancel()
                continuation.resume(returning: result)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(true)
                case .failed, .cancelled, .waiting: finish(false)
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { finish(false) }
        }
    }

    /// Friendly name from a Google Cast receiver (Google TV, Chromecast, onn., Shield…).
    static func castName(_ ip: String) async -> String? {
        guard let url = URL(string: "http://\(ip):8008/setup/eureka_info?params=name") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 1
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (json["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }
}
