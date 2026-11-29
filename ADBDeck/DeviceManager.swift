import Foundation
import AppKit
import Network
import Observation
import SwiftUI
import Darwin

struct UploadItem: Sendable {
    let url: URL
    let bytes: Int64
    let largestFile: Int64
    let isDirectory: Bool

    static func prepare(_ urls: [URL]) throws -> [UploadItem] {
        var names = Set<String>()
        return try urls.map { url in
            guard url.isFileURL, RemoteFiles.validName(url.lastPathComponent), names.insert(url.lastPathComponent).inserted else {
                throw ADBError.commandFailed("Choose local files with distinct names. Nothing has been uploaded.")
            }
            var bytes: Int64 = 0
            var largest: Int64 = 0
            func measure(_ path: URL) throws -> Bool {
                let info = try FileManager.default.attributesOfItem(atPath: path.path)
                let type = info[.type] as? FileAttributeType
                guard type == .typeRegular || type == .typeDirectory else {
                    throw ADBError.commandFailed("\(path.lastPathComponent) is a link or special file. Select the original file instead.")
                }
                guard FileManager.default.isReadableFile(atPath: path.path) else {
                    throw ADBError.commandFailed("macOS cannot read \(path.lastPathComponent). Check its permissions or download it from iCloud first.")
                }
                let size = type == .typeRegular ? (info[.size] as? NSNumber)?.int64Value ?? 0 : 0
                let sum = bytes.addingReportingOverflow(size)
                guard !sum.overflow else { throw ADBError.commandFailed("The selected files are too large to measure.") }
                bytes = sum.partialValue
                largest = max(largest, size)
                return type == .typeDirectory
            }
            let directory = try measure(url)
            if directory {
                var enumerationError: Error?
                guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil, errorHandler: { _, error in
                    enumerationError = error
                    return false
                }) else { throw ADBError.commandFailed("Cannot read folder \(url.lastPathComponent).") }
                for case let child as URL in enumerator { _ = try measure(child) }
                if let enumerationError { throw enumerationError }
            }
            return UploadItem(url: url, bytes: bytes, largestFile: largest, isDirectory: directory)
        }
    }

    static func validateCapacity(total: Int64, largestFile: Int64, free: Int64, fileSystem: String) throws {
        guard total <= free else {
            throw ADBError.commandFailed("Not enough space in this destination: \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file)) needed, \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)) available. Free space or choose another storage volume.")
        }
        if ["vfat", "msdos", "fat", "fat32"].contains(fileSystem.lowercased()), largestFile > 4_294_967_295 {
            throw ADBError.commandFailed("This destination uses FAT32, which cannot store a single file of 4 GiB or larger. Choose internal storage or a compatible exFAT volume.")
        }
    }
}

// Native ADB does the file I/O. A PTY enables its progress output; only a 64 KiB log tail is retained.
final class UploadProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        if let process, process.isRunning { process.terminate() }
    }

    private func start(_ process: Process) throws {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { throw CancellationError() }
        try process.run()
        self.process = process
    }

    static func fraction(in text: String) -> Double? {
        let pattern = #"\[\s*([0-9]{1,3})%\]"#
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).last,
              let range = Range(match.range(at: 1), in: text),
              let percent = Double(text[range]), (0...100).contains(percent) else { return nil }
        return percent / 100
    }

    func run(binary: URL, arguments: [String], progress: @escaping @Sendable (Double) -> Void) async throws {
        try await Task.detached(priority: .userInitiated) { [self] in
            var master: Int32 = -1
            var slave: Int32 = -1
            var size = winsize(ws_row: 24, ws_col: 240, ws_xpixel: 0, ws_ypixel: 0)
            guard openpty(&master, &slave, nil, nil, &size) == 0 else {
                throw ADBError.commandFailed("Could not open the transfer progress channel.")
            }
            let terminal = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
            defer { close(master); try? terminal.close() }
            let child = Process()
            child.executableURL = binary
            child.arguments = arguments
            child.standardInput = FileHandle.nullDevice
            child.standardOutput = terminal
            child.standardError = terminal
            var environment = ProcessInfo.processInfo.environment
            environment["TERM"] = "xterm"
            child.environment = environment
            try start(child)
            try terminal.close()
            var tail = Data()
            var buffer = [UInt8](repeating: 0, count: 8192)
            var lastOutput = ProcessInfo.processInfo.systemUptime
            var lastFraction: Double = -1
            var timedOut = false
            while true {
                var descriptor = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
                let ready = poll(&descriptor, 1, 1000)
                if ready < 0, errno == EINTR { continue }
                if ready > 0 {
                    let count = read(master, &buffer, buffer.count)
                    if count <= 0 { break }
                    lastOutput = ProcessInfo.processInfo.systemUptime
                    tail.append(contentsOf: buffer.prefix(count))
                    if tail.count > 65_536 { tail = Data(tail.suffix(65_536)) }
                    if let value = Self.fraction(in: String(decoding: tail, as: UTF8.self)), value > lastFraction {
                        lastFraction = value
                        progress(value)
                    }
                } else if !child.isRunning { break }
                if ProcessInfo.processInfo.systemUptime - lastOutput > 120 {
                    timedOut = true
                    cancel()
                }
            }
            child.waitUntilExit()
            if timedOut { throw ADBError.commandFailed("No transfer response for two minutes. Check the device and Wi-Fi connection, then retry.") }
            let wasCancelled = lock.withLock { process = nil; return cancelled }
            if wasCancelled { throw CancellationError() }
            guard child.terminationStatus == 0 else {
                throw ADBError.commandFailed("Upload failed (ADB exit \(child.terminationStatus)).\n\nDevice response:\n\(String(decoding: tail, as: UTF8.self))")
            }
        }.value
    }
}

private final class OneShot: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !fired else { return false }
        fired = true
        return true
    }
}

private final class ProcessBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        lock.unlock()
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }

    var snapshot: Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

private final class CastServiceCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var models: [String: String] = [:]

    func add(identifier: String, model: String) {
        lock.lock()
        models[identifier] = model
        lock.unlock()
    }

    var snapshot: [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return models
    }
}

enum ADBProgress {
    static func fraction(in text: String) -> Double? {
        let characters = Array(text)
        for percentIndex in characters.indices.reversed() where characters[percentIndex] == "%" {
            var index = percentIndex
            var digits = ""
            while index > characters.startIndex {
                index = characters.index(before: index)
                let character = characters[index]
                if character.isNumber { digits.insert(character, at: digits.startIndex) }
                else if digits.isEmpty { continue }
                else { break }
            }
            if let value = Double(digits), (0...100).contains(value) { return value / 100 }
        }
        return nil
    }
}

enum ADBState: String, Codable, Sendable {
    case connected = "Connected"
    case unauthorized = "Authorize on device"
    case available = "ADB available"
    case offline = "Offline"
    case disabled = "ADB off"
    case unknown = "Unknown"
    case unavailable = "Recovery or bootloader"

    var isUsable: Bool { self == .connected }
}

enum DeviceKind: Sendable, Equatable {
    case fireTV, television, phone, tablet, automotive, watch, androidDevice, cast
    case router, raspberryPi, printer, camera, computer, network

    var supportsPersistentHome: Bool { self == .fireTV || self == .television }

    var symbol: String {
        switch self {
        case .fireTV: "flame.fill"
        case .television, .cast: "tv.fill"
        case .phone: "iphone"
        case .tablet: "ipad"
        case .automotive: "car.fill"
        case .watch: "clock.fill"
        case .androidDevice: "display"
        case .router: "wifi.router.fill"
        case .raspberryPi, .computer: "desktopcomputer"
        case .printer: "printer.fill"
        case .camera: "video.fill"
        case .network: "network"
        }
    }

    var color: Color {
        switch self {
        case .fireTV: .orange
        case .television, .cast: .blue
        case .phone: .teal
        case .tablet: .cyan
        case .automotive: .orange
        case .watch: .mint
        case .androidDevice: .blue
        case .router: .purple
        case .raspberryPi: .pink
        case .printer: .green
        case .camera: .red
        case .computer: .indigo
        case .network: .secondary
        }
    }
}

/// A network endpoint is separate from an opaque USB/emulator ADB serial.
struct ADBEndpoint: Equatable, Sendable {
    let host: String
    let port: UInt16
    var serial: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }
    var deviceID: String { port == 5555 ? host : serial }

    init?(_ address: String, defaultPort: UInt16? = 5555) {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        var host: String
        var port = defaultPort
        if text.hasPrefix("[") {
            guard let end = text.firstIndex(of: "]") else { return nil }
            host = String(text[text.index(after: text.startIndex)..<end])
            let suffix = text[text.index(after: end)...]
            if !suffix.isEmpty {
                guard suffix.hasPrefix(":"), let parsed = UInt16(suffix.dropFirst()) else { return nil }
                port = parsed
            }
            guard IPv6Address(String(host.split(separator: "%").first ?? "")) != nil else { return nil }
        } else {
            let parts = text.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count <= 2 else { return nil }
            host = String(parts[0])
            if parts.count == 2 {
                guard let parsed = UInt16(parts[1]) else { return nil }
                port = parsed
            }
            if host.allSatisfy({ $0.isNumber || $0 == "." }) {
                guard IPv4Address(host) != nil else { return nil }
            } else {
                let labels = host.split(separator: ".", omittingEmptySubsequences: false)
                guard host.utf8.count <= 253, labels.allSatisfy({ label in
                    !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-" &&
                    label.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
                }) else { return nil }
                host = host.lowercased()
            }
        }
        guard !host.isEmpty, let port, port > 0 else { return nil }
        self.host = host
        self.port = port
    }
}

enum ADBDeviceList {
    static func parse(_ output: String) -> [AndroidDevice] {
        output.split(separator: "\n").compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 2 else { return nil }
            let state: ADBState
            switch fields[1] {
            case "device": state = .connected
            case "unauthorized": state = .unauthorized
            case "offline": state = .offline
            case "recovery", "sideload", "bootloader": state = .unavailable
            default: return nil
            }
            let serial = String(fields[0])
            let endpoint = ADBEndpoint(serial, defaultPort: nil)
            let model = fields.first { $0.hasPrefix("model:") }.map { String($0.dropFirst(6)).replacingOccurrences(of: "_", with: " ") }
            return AndroidDevice(id: endpoint?.deviceID ?? serial, adbPort: endpoint?.port ?? 5555,
                                 transportSerial: endpoint == nil ? serial : nil,
                                 name: model ?? serial, manufacturer: "Unknown", model: model ?? "Unknown",
                                 adbState: state, isAndroidLikely: true, hasCast: false)
        }
    }
}

struct AndroidDevice: Identifiable, Hashable, Sendable {
    let id: String
    var adbPort: UInt16 = 5555
    var transportSerial: String? = nil
    var name: String
    var manufacturer: String
    var model: String
    var macAddress: String?
    var adbState: ADBState
    var isAndroidLikely: Bool
    var hasCast: Bool
    var supportedABIs: String? = nil
    var androidVersion: String? = nil
    var apiLevel: String? = nil
    var androidCharacteristics: String? = nil
    var connectionError: String? = nil
    var openPorts: Set<UInt16> = []
    var isGateway = false

    var serial: String {
        transportSerial ?? ADBEndpoint(id, defaultPort: adbPort)?.serial ?? "[\(id)]:\(adbPort)"
    }

    var recommendedAPKArchitecture: String? {
        guard let primary = supportedABIs?.split(separator: ",").first.map(String.init) else { return nil }
        return switch primary {
        case "arm64-v8a": "ARM64 · arm64-v8a (64-bit)"
        case "armeabi-v7a": "ARMv7 · armeabi-v7a (32-bit)"
        case "x86_64": "Intel · x86_64 (64-bit)"
        case "x86": "Intel · x86 (32-bit)"
        default: primary
        }
    }

    var subtitle: String {
        let values = [manufacturer, model].filter { !$0.isEmpty && $0 != "Unknown" }
        if values.count == 2, model.lowercased().hasPrefix(manufacturer.lowercased()) { return model }
        return values.joined(separator: " · ")
    }

    var kind: DeviceKind {
        let text = "\(name) \(manufacturer) \(model)".lowercased()
        let characteristics = androidCharacteristics?.lowercased() ?? ""
        if model.uppercased().hasPrefix("AFT") || text.contains("fire tv") { return .fireTV }
        if characteristics.contains("automotive") { return .automotive }
        if characteristics.contains("watch") { return .watch }
        if characteristics.contains("tablet") { return .tablet }
        if characteristics.contains("phone") { return .phone }
        if characteristics.contains("tv") || text.contains("tv") || text.contains("chromecast") || text.contains("shield") || text.contains("onn.") { return .television }
        if isAndroidLikely { return hasCast ? .television : .androidDevice }
        if hasCast { return .cast }
        if isGateway { return .router }
        if Self.raspberryPiPrefixes.contains(where: { macAddress?.uppercased().hasPrefix($0) == true }) { return .raspberryPi }
        if openPorts.contains(9100) || openPorts.contains(631) { return .printer }
        if openPorts.contains(554) { return .camera }
        if openPorts.contains(62078) || openPorts.contains(445) || openPorts.contains(22) { return .computer }
        return .network
    }

    var symbol: String { kind.symbol }
    var kindColor: Color { kind.color }

    var typeLabel: String? {
        switch kind {
        case .phone: return "Android Phone"
        case .tablet: return "Android Tablet"
        case .watch: return "Wear OS"
        case .automotive: return "Android Automotive"
        case .androidDevice: return "Android Device"
        default: break
        }
        let text = "\(name) \(manufacturer) \(model)".lowercased()
        if kind == .fireTV { return "Fire TV" }
        if text.contains("onn") {
            if text.contains("plus") { return "onn. 4K Plus" }
            if text.contains("4k") { return "onn. 4K" }
            return "onn. Google TV"
        }
        if text.contains("xiaomi") || text.contains("mi tv") { return text.contains("stick") ? "Xiaomi Mi TV Stick" : "Xiaomi TV" }
        if text.contains("chromecast") || text.contains("google tv") || manufacturer.lowercased() == "google" { return "Google TV" }
        if text.contains("nvidia") || text.contains("shield") { return "NVIDIA Shield" }
        if text.contains("sony") || text.contains("bravia") { return "Sony Google TV" }
        if text.contains("tcl") { return "TCL Google TV" }
        if text.contains("hisense") { return "Hisense Google TV" }
        if text.contains("philips") { return "Philips Android TV" }
        if text.contains("samsung") { return "Samsung TV" }
        if text.contains("webos") || text.contains(" lg ") || manufacturer.lowercased() == "lg" { return "LG TV" }
        if text.contains("roku") { return "Roku" }
        let characteristics = androidCharacteristics?.lowercased() ?? ""
        if characteristics.contains("automotive") { return "Android Automotive" }
        if characteristics.contains("watch") { return "Wear OS" }
        if characteristics.contains("tablet") { return "Android Tablet" }
        if characteristics.contains("phone") { return "Android Phone" }
        if characteristics.contains("tv") { return hasCast ? "Android TV · Cast" : "Android TV" }
        if isAndroidLikely { return hasCast ? "Android TV · Cast" : "Android Device" }
        if hasCast { return "Google Cast" }
        return switch kind {
        case .router: "Likely Router"
        case .raspberryPi: "Likely Raspberry Pi"
        case .printer: "Likely Printer"
        case .camera: "Likely Camera / Streamer"
        case .computer where openPorts.contains(62078): "Likely Apple Device"
        case .computer: "Likely Computer / Server"
        default: "Network Device"
        }
    }

    private static let raspberryPiPrefixes = ["B8:27:EB", "DC:A6:32", "E4:5F:01", "D8:3A:DD", "28:CD:C1", "2C:CF:67"]

    var supportsDownloadMode: Bool {
        "\(name) \(manufacturer) \(model)".localizedCaseInsensitiveContains("samsung")
    }

    var listPriority: Int {
        switch adbState {
        case .connected: 0
        case .unauthorized: 1
        case .available: 2
        case .offline: 3
        case .disabled where isAndroidLikely: 4
        case .disabled, .unknown, .unavailable: 5
        }
    }

    static func sidebarOrder(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.listPriority != rhs.listPriority { return lhs.listPriority < rhs.listPriority }
        let lhsIdentified = lhs.manufacturer != "Unknown"
        let rhsIdentified = rhs.manufacturer != "Unknown"
        if lhsIdentified != rhsIdentified { return lhsIdentified }
        if lhs.name != rhs.name { return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending }
        return lhs.id.localizedStandardCompare(rhs.id) == .orderedAscending
    }
}

enum DevicePowerState: String, Sendable {
    case awake = "Screen awake"
    case asleep = "Screen asleep"
    case dozing = "Screen dozing"
    case unknown = "Screen state unavailable"

    static func parse(_ output: String) -> Self {
        let value = output.lowercased()
        if value.contains("mwakefulness=awake") || value.contains("state=on") { return .awake }
        if value.contains("mwakefulness=asleep") || value.contains("state=off") { return .asleep }
        if value.contains("mwakefulness=dozing") || value.contains("mwakefulness=dreaming") { return .dozing }
        return .unknown
    }

    var symbol: String {
        switch self {
        case .awake: "sun.max.fill"
        case .asleep: "moon.zzz.fill"
        case .dozing: "moon.stars.fill"
        case .unknown: "power.circle"
        }
    }
}

enum DevicePowerAction: String, Identifiable, Sendable {
    case sleep, wake, restart, recovery, bootloader, download, shutdown

    var id: Self { self }
    var title: String {
        switch self {
        case .sleep: "Sleep screen"
        case .wake: "Wake screen"
        case .restart: "Restart"
        case .recovery: "Restart in Recovery"
        case .bootloader: "Restart in Bootloader / Fastboot"
        case .download: "Restart in Download Mode"
        case .shutdown: "Shut Down"
        }
    }
    var symbol: String {
        switch self {
        case .sleep: "moon.zzz.fill"
        case .wake: "sun.max.fill"
        case .restart: "arrow.clockwise.circle.fill"
        case .recovery: "cross.case.fill"
        case .bootloader: "terminal.fill"
        case .download: "arrow.down.to.line"
        case .shutdown: "power"
        }
    }
    var requiresConfirmation: Bool { ![.sleep, .wake].contains(self) }
    var disconnects: Bool { requiresConfirmation }
    var confirmation: String {
        switch self {
        case .restart: "The device will disconnect while Android restarts."
        case .recovery: "The device will restart in Recovery. A remote may not work there."
        case .bootloader: "The device will restart in its bootloader or Fastboot interface. A USB connection may be required to continue."
        case .download: "The Samsung device will restart in Download Mode. A USB connection may be required to exit or continue."
        case .shutdown: "The device will turn off and cannot be started again through ADB."
        case .sleep, .wake: ""
        }
    }

    func arguments(serial: String) -> [String] {
        switch self {
        case .sleep: ["-s", serial, "shell", "input keyevent KEYCODE_SLEEP"]
        case .wake: ["-s", serial, "shell", "input keyevent KEYCODE_WAKEUP"]
        case .restart: ["-s", serial, "reboot"]
        case .recovery: ["-s", serial, "reboot", "recovery"]
        case .bootloader: ["-s", serial, "reboot", "bootloader"]
        case .download: ["-s", serial, "reboot", "download"]
        case .shutdown: ["-s", serial, "shell", "reboot -p"]
        }
    }
}

struct AppStorage: Hashable, Sendable {
    let code: Int64
    let data: Int64
    let cache: Int64
    var isEstimate = false
    var total: Int64 { code + data + cache }
}

struct DeviceStorage: Equatable, Sendable {
    let total: Int64
    let used: Int64
    let free: Int64
    let apps: Int64
    let refreshedAt: Date

    var usedFraction: Double { total > 0 ? min(max(Double(used) / Double(total), 0), 1) : 0 }
    var isLow: Bool { total > 0 && Double(free) / Double(total) < 0.15 }
}

struct CPUTicks: Equatable, Sendable {
    let total: Int64
    let idle: Int64
}

struct PerformanceSample: Equatable, Sendable {
    let cpu: CPUTicks
    let memoryTotal: Int64
    let memoryAvailable: Int64
}

struct DevicePerformance: Equatable, Sendable {
    let cpuFraction: Double?
    let memoryTotal: Int64
    let memoryUsed: Int64
    let refreshedAt: Date
}

struct DeviceApp: Identifiable, Hashable, Sendable {
    let packageName: String
    let isSystem: Bool
    var isEnabled = true
    var storage: AppStorage? = nil
    var installedAt: Date? = nil
    var updatedAt: Date? = nil
    var id: String { packageName }

    private static let knownNames = [
        "com.amazon.firetv.youtube": "YouTube",
        "com.disney.disneyplus": "Disney+",
        "com.netflix.ninja": "Netflix",
        "com.spotify.tv.android": "Spotify",
        "com.stremio.one": "Stremio",
        "org.smarttube.stable": "SmartTube",
        "net.mullvad.mullvadvpn": "Mullvad VPN",
        "tv.twitch.android.app": "Twitch",
        "tv.twitch.android.viewer": "Twitch"
    ]

    var displayName: String {
        if let name = Self.knownNames[packageName] { return name }
        return packageName.split(separator: ".").last.map(String.init)?.replacingOccurrences(of: "_", with: " ").capitalized ?? packageName
    }

    var symbol: String {
        let value = packageName.lowercased()
        if ["youtube", "netflix", "video", "twitch", "stremio", "disney", "prime"].contains(where: value.contains) { return "play.rectangle.fill" }
        if ["spotify", "music", "audio"].contains(where: value.contains) { return "music.note" }
        if ["vpn", "security"].contains(where: value.contains) { return "shield.fill" }
        if ["browser", "chrome", "firefox"].contains(where: value.contains) { return "globe" }
        if ["download", "loader"].contains(where: value.contains) { return "arrow.down.circle.fill" }
        if ["cast", "receiver"].contains(where: value.contains) { return "airplayvideo" }
        if ["game", "geforce"].contains(where: value.contains) { return "gamecontroller.fill" }
        if ["settings", "tools", "adb"].contains(where: value.contains) { return "wrench.and.screwdriver.fill" }
        return isSystem ? "gearshape.2.fill" : "app.fill"
    }

    var category: String? {
        let value = packageName.lowercased()
        if ["youtube", "netflix", "video", "twitch", "stremio", "disney", "prime"].contains(where: value.contains) { return "Video" }
        if ["spotify", "music", "audio"].contains(where: value.contains) { return "Music" }
        if ["vpn", "security"].contains(where: value.contains) { return "VPN" }
        if ["browser", "chrome", "firefox"].contains(where: value.contains) { return "Browser" }
        if ["download", "loader"].contains(where: value.contains) { return "Downloader" }
        if ["cast", "receiver"].contains(where: value.contains) { return "Casting" }
        if ["game", "geforce"].contains(where: value.contains) { return "Game" }
        if ["settings", "tools", "adb"].contains(where: value.contains) { return "Utility" }
        return nil
    }
}

struct AppPermission: Identifiable, Hashable, Sendable {
    let name: String
    let granted: Bool
    var id: String { name }
    var shortName: String { name.split(separator: ".").last.map(String.init) ?? name }
}

struct AppInspection: Equatable, Sendable {
    let versionName: String?
    let versionCode: String?
    let minSDK: String?
    let targetSDK: String?
    let isStopped: Bool
    let isSuspended: Bool
    let enabledState: String
    let permissions: [AppPermission]
    let supportsCacheOnlyClear: Bool
}

enum AppInspectionParser {
    static func parse(_ output: String, supportsCacheOnlyClear: Bool) -> AppInspection {
        var versionName: String?
        var versionCode: String?
        var minSDK: String?
        var targetSDK: String?
        var isStopped = false
        var isSuspended = false
        var enabledState = "Default"
        var inUserZero = false
        var inRuntimePermissions = false
        var permissions: [AppPermission] = []

        for rawLine in output.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if versionName == nil, line.hasPrefix("versionName=") { versionName = value(after: "versionName=", in: line) }
            if versionCode == nil, line.contains("versionCode=") {
                versionCode = token("versionCode", in: line)
                minSDK = token("minSdk", in: line)
                targetSDK = token("targetSdk", in: line)
            }
            if line.hasPrefix("User 0:") {
                inUserZero = true
                inRuntimePermissions = false
                isStopped = line.contains("stopped=true")
                isSuspended = line.contains("suspended=true")
                enabledState = switch token("enabled", in: line) {
                case "1": "Enabled"
                case "2", "3", "4": "Disabled"
                default: "Default"
                }
                continue
            }
            if inUserZero, line.hasPrefix("User "), !line.hasPrefix("User 0:") { break }
            if inUserZero, line == "runtime permissions:" { inRuntimePermissions = true; continue }
            if inRuntimePermissions, line.hasPrefix("android.permission."), let separator = line.range(of: ": granted=") {
                permissions.append(AppPermission(name: String(line[..<separator.lowerBound]), granted: line[separator.upperBound...].hasPrefix("true")))
            }
        }
        return AppInspection(versionName: versionName, versionCode: versionCode, minSDK: minSDK, targetSDK: targetSDK, isStopped: isStopped, isSuspended: isSuspended, enabledState: enabledState, permissions: permissions.sorted { $0.shortName < $1.shortName }, supportsCacheOnlyClear: supportsCacheOnlyClear)
    }

    private static func token(_ name: String, in line: String) -> String? {
        line.split(whereSeparator: \.isWhitespace).first { $0.hasPrefix("\(name)=") }.map { String($0.dropFirst(name.count + 1)) }
    }

    private static func value(after prefix: String, in line: String) -> String? {
        String(line.dropFirst(prefix.count)).nilIfEmpty
    }
}

struct ScreenCapture: Equatable, Sendable {
    let data: Data
    let width: Int
    let height: Int
    let capturedAt: Date
}

enum ScreenGeometry {
    static func devicePoint(at location: CGPoint, in viewSize: CGSize, imageSize: CGSize) -> CGPoint? {
        guard viewSize.width > 0, viewSize.height > 0, imageSize.width > 0, imageSize.height > 0 else { return nil }
        let scale = min(viewSize.width / imageSize.width, viewSize.height / imageSize.height)
        let rendered = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        let origin = CGPoint(x: (viewSize.width - rendered.width) / 2, y: (viewSize.height - rendered.height) / 2)
        guard location.x >= origin.x, location.y >= origin.y, location.x <= origin.x + rendered.width, location.y <= origin.y + rendered.height else { return nil }
        return CGPoint(x: (location.x - origin.x) / scale, y: (location.y - origin.y) / scale)
    }
}

struct MediaSessionInfo: Equatable, Sendable {
    let packageName: String
    let state: String
    let title: String?
}

enum MediaSessionParser {
    static func parse(_ output: String) -> MediaSessionInfo? {
        let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let header = lines.first(where: { $0.hasPrefix("Media button session is ") }),
              let package = header.dropFirst("Media button session is ".count).split(separator: "/").first.map(String.init) else { return nil }
        var inSession = false
        var state = "Idle"
        var title: String?
        for line in lines {
            if line.hasPrefix("package=") {
                if inSession { break }
                inSession = line == "package=\(package)"
            } else if inSession, line.contains("state=PlaybackState") {
                if line.contains("PLAYING(3)") || line.contains("{state=3,") { state = "Playing" }
                else if line.contains("PAUSED(2)") || line.contains("{state=2,") { state = "Paused" }
                else if line.contains("BUFFERING(6)") || line.contains("{state=6,") { state = "Buffering" }
            } else if inSession, let range = line.range(of: "description="), !line.contains("description=null") {
                title = String(line[range.upperBound...].split(separator: ",", maxSplits: 1).first ?? "").nilIfEmpty
            }
        }
        return MediaSessionInfo(packageName: package, state: state, title: title)
    }
}

enum ActivityParser {
    private static let currentPattern = try! NSRegularExpression(
        pattern: #"([A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z0-9_]+)+)/"#
    )
    private static let recentPattern = try! NSRegularExpression(
        pattern: #"(?:A=\d+:|I=)([A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z0-9_]+)+)"#
    )

    static func foreground(_ output: String) -> String? {
        output.split(separator: "\n").lazy
            .filter { $0.contains("mResumedActivity") || $0.contains("topResumedActivity") || $0.contains("ResumedActivity") }
            .compactMap { capture(in: String($0), with: currentPattern) }
            .first
    }

    static func recents(_ output: String, limit: Int = 12) -> [String] {
        var seen = Set<String>()
        return output.split(separator: "\n").compactMap { line in
            guard line.contains("Recent #"), let package = capture(in: String(line), with: recentPattern), seen.insert(package).inserted else { return nil }
            return package
        }.prefix(limit).map { $0 }
    }

    private static func capture(in text: String, with expression: NSRegularExpression) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = expression.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let capture = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[capture])
    }
}

struct DeviceLauncher: Identifiable, Hashable, Sendable {
    let component: String
    let name: String
    var id: String { component }
    var packageName: String { String(component.split(separator: "/", maxSplits: 1).first ?? "") }
    var isFallback: Bool {
        let value = component.lowercased()
        return value.contains("fallbackhome") || value.contains("recoveryactivity") || value.contains("firehomestarter")
    }
    var isPlatformHome: Bool {
        let package = packageName.lowercased()
        return package.hasPrefix("com.amazon.") || package == "com.google.android.apps.tv.launcherx" || package == "com.google.android.tvlauncher"
    }
}

struct LauncherRedirect: Equatable, Sendable {
    let deviceID: String
    let serial: String
    let launcher: DeviceLauncher
}

enum LauncherCompatibility {
    static func requiresGooglePlayLicense(_ packageDump: String) -> Bool {
        packageDump.localizedCaseInsensitiveContains("com.pairip.licensecheck")
    }
}

enum FireTVHomeHelper {
    static let packageName = "com.andi.adbdeck.helper"
    static let service = "\(packageName)/\(packageName).HomeRedirectService"
    static let enabledSetting = "adbdeck_launcher_enabled"
    static let componentSetting = "adbdeck_launcher_component"
    static let originalSetting = "adbdeck_original_launcher_component"

    /// A component saved in Settings.Secure; `settings get` prints "null" when the key is unset.
    static func storedComponent(_ output: String) -> String? {
        let value = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty || value == "null" ? nil : value
    }

    static func accessibilityServices(_ current: String, enabling: Bool) -> String {
        var services = current.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ":").map(String.init).filter { !$0.isEmpty && $0 != "null" && $0 != service }
        if enabling { services.append(service) }
        return services.joined(separator: ":")
    }
}

enum AppControlSafety {
    private static let protectedPackages: Set<String> = [
        "android", "com.android.systemui", "com.android.settings", "com.android.shell",
        "com.android.providers.settings", "com.android.permissioncontroller",
        "com.google.android.permissioncontroller", "com.google.android.packageinstaller",
        FireTVHomeHelper.packageName
    ]

    static func disableReason(for package: String, currentLauncher: String?) -> String? {
        if protectedPackages.contains(package) { return "Android requires this package for core device operation." }
        if currentLauncher == package { return "Choose another Home launcher before disabling the current one." }
        return nil
    }
}

enum LauncherParser {
    private static let pattern = try! NSRegularExpression(pattern: #"([A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z0-9_]+)+/[A-Za-z0-9_.$]+)"#)
    private static let knownNames = [
        "com.amazon.tv.launcher": "Fire TV Home",
        "com.amazon.firehomestarter": "Fire TV Home Starter",
        "com.google.android.apps.tv.launcherx": "Google TV Home",
        "com.android.tv.settings": "Android Fallback Home",
        "com.amazon.tv.settings.v2": "Fire TV Fallback Home"
    ]

    static func components(_ output: String) -> [String] {
        var seen = Set<String>()
        return output.split(separator: "\n").compactMap { line in
            let text = String(line)
            let range = NSRange(text.startIndex..., in: text)
            guard let match = pattern.firstMatch(in: text, range: range), let valueRange = Range(match.range(at: 1), in: text) else { return nil }
            let value = String(text[valueRange])
            return seen.insert(value).inserted ? value : nil
        }
    }

    static func name(for component: String, apps: [DeviceApp]) -> String {
        let package = String(component.split(separator: "/", maxSplits: 1).first ?? "")
        return apps.first { $0.packageName == package }?.displayName ?? knownNames[package] ?? DeviceApp(packageName: package, isSystem: false).displayName
    }
}

struct AppDates: Equatable, Sendable {
    var installed: Date?
    var updated: Date?
}

enum PackageMetadataParser {
    static func dates(_ output: String) -> [String: AppDates] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var result: [String: AppDates] = [:]
        var package: String?
        for rawLine in output.split(separator: "\n") {
            let line = String(rawLine)
            if line.hasPrefix("  Package ["), let end = line.firstIndex(of: "]") {
                package = String(line[line.index(line.startIndex, offsetBy: 11)..<end])
                continue
            }
            guard let package else { continue }
            let field = line.trimmingCharacters(in: .whitespaces)
            if field.hasPrefix("firstInstallTime=") {
                if let date = formatter.date(from: String(field.dropFirst(17))) {
                    result[package, default: AppDates()].installed = max(result[package]?.installed ?? .distantPast, date)
                }
            } else if field.hasPrefix("lastUpdateTime=") {
                if let date = formatter.date(from: String(field.dropFirst(15))) {
                    result[package, default: AppDates()].updated = max(result[package]?.updated ?? .distantPast, date)
                }
            }
        }
        return result
    }
}

enum StorageParser {
    static func capacity(_ output: String, appBytes: Int64 = 0) -> DeviceStorage? {
        guard let line = output.split(separator: "\n").last(where: { $0.first == "/" }) else { return nil }
        let fields = line.split(whereSeparator: \.isWhitespace)
        guard fields.count >= 4,
              let total = Int64(fields[1]),
              let used = Int64(fields[2]),
              let free = Int64(fields[3]) else { return nil }
        return DeviceStorage(total: total * 1024, used: used * 1024, free: free * 1024, apps: appBytes, refreshedAt: Date())
    }

    static func appStorage(_ output: String) -> [String: AppStorage] {
        guard let packages = strings(after: "Package Names:", in: output),
              let code = integers(after: "App Sizes:", in: output),
              let data = integers(after: "App Data Sizes:", in: output),
              let cache = integers(after: "Cache Sizes:", in: output) else { return [:] }
        let count = [packages.count, code.count, data.count, cache.count].min() ?? 0
        return Dictionary(uniqueKeysWithValues: (0..<count).map {
            (packages[$0], AppStorage(code: code[$0], data: data[$0], cache: cache[$0]))
        })
    }

    static func apkStorage(_ output: String) -> [String: AppStorage] {
        Dictionary(uniqueKeysWithValues: output.split(separator: "\n").compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2, let bytes = Int64(fields[1]), bytes > 0 else { return nil }
            return (String(fields[0]), AppStorage(code: bytes, data: 0, cache: 0, isEstimate: true))
        })
    }

    private static func value(after prefix: String, in output: String) -> String? {
        output.split(separator: "\n").first(where: { $0.hasPrefix(prefix) }).map {
            String($0.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
    }

    private static func strings(after prefix: String, in output: String) -> [String]? {
        guard let value = value(after: prefix, in: output), let data = value.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String]
    }

    private static func integers(after prefix: String, in output: String) -> [Int64]? {
        guard let value = value(after: prefix, in: output), let data = value.data(using: .utf8),
              let numbers = try? JSONSerialization.jsonObject(with: data) as? [NSNumber] else { return nil }
        return numbers.map(\.int64Value)
    }
}

enum PerformanceParser {
    static func sample(_ output: String) -> PerformanceSample? {
        let lines = output.split(separator: "\n")
        guard let cpuLine = lines.first(where: { $0.hasPrefix("cpu ") }) else { return nil }
        let values = cpuLine.split(whereSeparator: \.isWhitespace).dropFirst().prefix(8).compactMap { Int64($0) }
        guard values.count >= 5,
              let totalMemory = memory(named: "MemTotal:", in: lines),
              totalMemory > 0 else { return nil }
        let availableMemory = memory(named: "MemAvailable:", in: lines) ??
            ["MemFree:", "Buffers:", "Cached:"].compactMap { memory(named: $0, in: lines) }.reduce(0, +)
        return PerformanceSample(
            cpu: CPUTicks(total: values.reduce(0, +), idle: values[3] + values[4]),
            memoryTotal: totalMemory * 1024,
            memoryAvailable: min(max(availableMemory, 0), totalMemory) * 1024
        )
    }

    static func performance(_ sample: PerformanceSample, after previous: CPUTicks?) -> DevicePerformance {
        let cpu: Double?
        if let previous {
            let total = sample.cpu.total - previous.total
            let idle = sample.cpu.idle - previous.idle
            cpu = total > 0 ? min(max(Double(total - idle) / Double(total), 0), 1) : nil
        } else {
            cpu = nil
        }
        return DevicePerformance(
            cpuFraction: cpu,
            memoryTotal: sample.memoryTotal,
            memoryUsed: max(sample.memoryTotal - sample.memoryAvailable, 0),
            refreshedAt: Date()
        )
    }

    private static func memory(named name: String, in lines: [Substring]) -> Int64? {
        lines.first(where: { $0.hasPrefix(name) })?.split(whereSeparator: \.isWhitespace).dropFirst().first.flatMap { Int64($0) }
    }
}

struct RemoteFile: Identifiable, Hashable, Sendable {
    let name: String
    let path: String
    let size: Int64
    let modified: String
    let permissions: String
    let isDirectory: Bool
    let isLink: Bool
    var measuredSize: Int64? = nil

    var id: String { path }
    var symbol: String {
        if isDirectory { return "folder.fill" }
        let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
        if ["jpg", "jpeg", "png", "gif", "webp"].contains(ext) { return "photo.fill" }
        if ["mp4", "mkv", "avi", "mov", "webm"].contains(ext) { return "film.fill" }
        if ["mp3", "m4a", "wav", "flac", "ogg"].contains(ext) { return "music.note" }
        if ext == "apk" { return "shippingbox.fill" }
        if ["zip", "rar", "7z", "tar", "gz"].contains(ext) { return "archivebox.fill" }
        return "doc.fill"
    }
}

enum RemoteFileAccess: Equatable, Sendable {
    case checking, readWrite, readOnly, denied, unavailable

    var label: String {
        switch self {
        case .checking: "Checking access"
        case .readWrite: "Read & write"
        case .readOnly: "Read only"
        case .denied: "Access denied"
        case .unavailable: "Unavailable"
        }
    }

    var symbol: String {
        switch self {
        case .checking: "ellipsis.circle"
        case .readWrite: "lock.open.fill"
        case .readOnly: "lock.fill"
        case .denied, .unavailable: "exclamationmark.lock.fill"
        }
    }
}

enum RemoteFiles {
    static let protectedRoots: Set<String> = ["/", "/data", "/product", "/sdcard", "/storage", "/system", "/vendor"]

    static func joined(_ directory: String, _ name: String) -> String {
        directory == "/" ? "/\(name)" : "\(directory.hasSuffix("/") ? directory.dropLast() : Substring(directory))/\(name)"
    }

    static func parent(of path: String) -> String {
        guard path != "/" else { return "/" }
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
        return parent.isEmpty ? "/" : parent
    }

    static func locationName(for path: String) -> String {
        if path == "/" { return "System root" }
        if path == "/sdcard/Download" || path.hasPrefix("/sdcard/Download/") { return "Downloads" }
        if path == "/sdcard/Android/media" || path.hasPrefix("/sdcard/Android/media/") { return "Android media" }
        if path == "/sdcard/Android" || path.hasPrefix("/sdcard/Android/") { return "Android data" }
        if path == "/data/local/tmp" || path.hasPrefix("/data/local/tmp/") { return "ADB temporary files" }
        if path == "/sdcard" || path.hasPrefix("/sdcard/") { return "Internal storage" }
        return URL(fileURLWithPath: path).lastPathComponent.nilIfEmpty ?? "Device files"
    }

    static func shouldMeasureFolderSizes(in path: String) -> Bool {
        path == "/sdcard" || path.hasPrefix("/sdcard/")
    }

    static func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\n")
    }

    static func parse(_ output: String, in directory: String) -> [RemoteFile] {
        output.split(separator: "\n").compactMap { raw in
            let fields = raw.split(maxSplits: 7, whereSeparator: \.isWhitespace)
            guard fields.count == 8, fields[0].first.map({ "dl-".contains($0) }) == true else { return nil }
            var name = String(fields[7])
            let permissions = String(fields[0])
            let isLink = permissions.first == "l"
            if isLink, let arrow = name.range(of: " -> ") { name = String(name[..<arrow.lowerBound]) }
            guard name != ".", name != ".." else { return nil }
            return RemoteFile(
                name: name,
                path: joined(directory, name),
                size: Int64(fields[4]) ?? 0,
                modified: "\(fields[5]) \(fields[6])",
                permissions: permissions,
                isDirectory: permissions.first == "d",
                isLink: isLink
            )
        }.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    static func directorySizes(_ output: String) -> [String: Int64] {
        Dictionary(uniqueKeysWithValues: output.split(separator: "\n").compactMap { line in
            let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard fields.count == 2, let kilobytes = Int64(fields[0]) else { return nil }
            return (String(fields[1]), kilobytes * 1024)
        })
    }
}

enum RemoteInput {
    static func command(for text: String) throws -> String {
        guard !text.isEmpty else { throw ADBError.commandFailed("Enter or paste text to send.") }
        guard text.count <= 500 else { throw ADBError.commandFailed("Text input is limited to 500 characters at a time.") }
        guard text.unicodeScalars.allSatisfy({ $0 == "\n" || (0x20...0x7e).contains($0.value) }) else {
            throw ADBError.commandFailed("ADB text input supports standard keyboard characters only. Remove emoji, accents, or tabs and try again.")
        }

        var commands: [String] = []
        var chunk = ""
        func flush() {
            guard !chunk.isEmpty else { return }
            commands.append("input text \(RemoteFiles.shellQuote(chunk))")
            chunk = ""
        }
        for character in text {
            switch character {
            case " ": flush(); commands.append("input keyevent KEYCODE_SPACE")
            case "\n": flush(); commands.append("input keyevent KEYCODE_ENTER")
            default: chunk.append(character)
            }
        }
        flush()
        return commands.joined(separator: "; ")
    }
}

struct RemoteClipboard: Equatable, Sendable {
    enum Operation: String, Sendable { case copy = "Copy", move = "Move" }
    let file: RemoteFile
    let operation: Operation
}

struct TransferStatus: Equatable {
    var title: String
    var detail: String
    var fraction: Double?
}

struct OperationFailure: Identifiable, Equatable {
    let id = UUID()
    let operation: String
    let details: String
    let device: AndroidDevice?

    var summary: String {
        splitDetails.summary
    }

    var technicalDetails: String? {
        splitDetails.technical
    }

    private var splitDetails: (summary: String, technical: String?) {
        let marker = "\n\nDevice response:\n"
        if let range = details.range(of: marker) {
            return (String(details[..<range.lowerBound]), String(details[range.upperBound...]).nilIfEmpty)
        }
        let parts = details.components(separatedBy: "\n\n")
        guard parts.count > 1 else { return (details, nil) }
        if details.hasPrefix("Command:") {
            return (parts.dropFirst().joined(separator: "\n\n"), parts[0].nilIfEmpty)
        }
        return (parts[0], parts.dropFirst().joined(separator: "\n\n").nilIfEmpty)
    }
}

struct OptimizationResult: Identifiable, Equatable {
    let id = UUID()
    let storageRecovered: Int64?
    let memoryReleased: Int64?

    init(freeBefore: Int64?, freeAfter: Int64?, memoryBefore: Int64?, memoryAfter: Int64?) {
        storageRecovered = freeBefore.flatMap { before in freeAfter.map { max($0 - before, 0) } }
        memoryReleased = memoryBefore.flatMap { before in memoryAfter.map { max(before - $0, 0) } }
    }
}

struct InstallRequest: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    let packageName: String
    let incoming: AppVersion
    let installed: AppVersion

    var isUpdate: Bool { incoming.code.map { new in installed.code.map { new > $0 } } == true }
    var isSameVersion: Bool { incoming.code != nil && incoming.code == installed.code }
    var actionTitle: String { isUpdate ? "Update" : isSameVersion ? "Reinstall" : "Replace" }
    var mode: InstallMode { isUpdate || isSameVersion ? .update : .replace }

    var summary: String {
        let comparison = isUpdate ? "A newer version is ready to install." : isSameVersion ? "This version is already installed." : incoming.code != nil && installed.code != nil ? "This package is older than the installed app." : "The package version could not be compared safely."
        let consequence = mode == .update
            ? "\(actionTitle) keeps the app and its data."
            : "Replace removes the installed app and all of its data first. If installation fails, the old app cannot be restored."
        return "\(comparison)\n\nInstalled: \(installed.display)\nSelected: \(incoming.display)\n\n\(consequence)"
    }
}

enum InstallMode: Sendable { case new, update, replace }

struct AppVersion: Equatable, Sendable {
    let code: Int64?
    let name: String?

    var display: String {
        if let name, let code { return "\(name) (build \(code))" }
        if let name { return name }
        if let code { return "Build \(code)" }
        return "Unknown"
    }
}

enum PackageVersionParser {
    static func version(_ output: String) -> AppVersion {
        var code: Int64?
        var name: String?
        for line in output.split(separator: "\n") {
            let value = line.trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("versionCode=") {
                code = Int64(value.dropFirst(12).prefix { $0.isNumber })
            } else if value.hasPrefix("versionName=") {
                let parsed = String(value.dropFirst(12))
                name = parsed == "null" || parsed.isEmpty ? nil : parsed
            }
        }
        return AppVersion(code: code, name: name)
    }
}

struct APKMetadata: Equatable, Sendable {
    let packageName: String
    let version: AppVersion
}

enum APKManifest {
    static func packageName(in data: Data) throws -> String {
        try metadata(in: data).packageName
    }

    static func metadata(in data: Data) throws -> APKMetadata {
        guard data.u16(at: 0) == 0x0003 else { throw invalid }
        var offset = Int(data.u16(at: 2) ?? 8)
        var strings: [String] = []
        while offset + 8 <= data.count {
            guard let type = data.u16(at: offset), let headerSize = data.u16(at: offset + 2),
                  let chunkSize = data.u32(at: offset + 4), headerSize >= 8, chunkSize >= UInt32(headerSize),
                  offset + Int(chunkSize) <= data.count else { throw invalid }
            if type == 0x0001 { strings = try stringPool(in: data, at: offset) }
            if type == 0x0102, !strings.isEmpty, data.string(at: offset + 20, from: strings) == "manifest",
               let attributeStart = data.u16(at: offset + 24), let attributeSize = data.u16(at: offset + 26),
               let attributeCount = data.u16(at: offset + 28), attributeSize >= 20 {
                let start = offset + 16 + Int(attributeStart)
                var packageName: String?
                var versionCode: Int64?
                var versionName: String?
                for index in 0..<Int(attributeCount) {
                    let attribute = start + index * Int(attributeSize)
                    guard attribute + 20 <= offset + Int(chunkSize) else { throw invalid }
                    guard let name = data.string(at: attribute + 4, from: strings) else { continue }
                    let raw = data.string(at: attribute + 8, from: strings)
                    let typed = data[attribute + 15] == 0x03 ? data.string(at: attribute + 16, from: strings) : nil
                    switch name {
                    case "package": packageName = raw ?? typed
                    case "versionName": versionName = raw ?? typed
                    case "versionCode": versionCode = data.u32(at: attribute + 16).map(Int64.init)
                    default: break
                    }
                }
                guard let packageName, validPackageName(packageName) else { throw invalid }
                return APKMetadata(packageName: packageName, version: AppVersion(code: versionCode, name: versionName))
            }
            offset += Int(chunkSize)
        }
        throw invalid
    }

    private static func stringPool(in data: Data, at offset: Int) throws -> [String] {
        guard let headerSize = data.u16(at: offset + 2), let count = data.u32(at: offset + 8),
              let flags = data.u32(at: offset + 16), let stringsStart = data.u32(at: offset + 20), headerSize >= 28 else { throw invalid }
        let offsets = offset + Int(headerSize)
        let base = offset + Int(stringsStart)
        return try (0..<Int(count)).map { index in
            guard let relative = data.u32(at: offsets + index * 4) else { throw invalid }
            var cursor = base + Int(relative)
            if flags & 0x100 != 0 {
                _ = try data.length8(at: &cursor)
                let length = try data.length8(at: &cursor)
                guard cursor + length <= data.count, let value = String(data: data[cursor..<cursor + length], encoding: .utf8) else { throw invalid }
                return value
            }
            let length = try data.length16(at: &cursor)
            guard cursor + length * 2 <= data.count,
                  let value = String(data: data[cursor..<cursor + length * 2], encoding: .utf16LittleEndian) else { throw invalid }
            return value
        }
    }

    static func validPackageName(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count > 1 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" } }
    }

    private static var invalid: ADBError { .commandFailed("The APK has an invalid or unreadable Android manifest.") }
}

private extension Data {
    func u16(at offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= count else { return nil }
        return UInt16(self[offset]) | UInt16(self[offset + 1]) << 8
    }

    func u32(at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= count else { return nil }
        return UInt32(self[offset]) | UInt32(self[offset + 1]) << 8 | UInt32(self[offset + 2]) << 16 | UInt32(self[offset + 3]) << 24
    }

    func string(at offset: Int, from pool: [String]) -> String? {
        guard let index = u32(at: offset), index != UInt32.max, Int(index) < pool.count else { return nil }
        return pool[Int(index)]
    }

    func length8(at cursor: inout Int) throws -> Int {
        guard cursor < count else { throw ADBError.commandFailed("The APK manifest string table is truncated.") }
        let first = Int(self[cursor]); cursor += 1
        guard first & 0x80 != 0 else { return first }
        guard cursor < count else { throw ADBError.commandFailed("The APK manifest string table is truncated.") }
        let value = (first & 0x7f) << 8 | Int(self[cursor]); cursor += 1
        return value
    }

    func length16(at cursor: inout Int) throws -> Int {
        guard let first = u16(at: cursor) else { throw ADBError.commandFailed("The APK manifest string table is truncated.") }
        cursor += 2
        guard first & 0x8000 != 0 else { return Int(first) }
        guard let second = u16(at: cursor) else { throw ADBError.commandFailed("The APK manifest string table is truncated.") }
        cursor += 2
        return Int(first & 0x7fff) << 16 | Int(second)
    }
}

enum AppBackup {
    struct Manifest: Codable, Equatable {
        let formatVersion: Int
        let packageName: String
        let displayName: String
        let files: [String]
    }

    static let manifestName = "manifest.json"

    static func safeName(_ value: String) -> String {
        let name = value.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return name.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "Android App"
    }

    static func apkURLs(for manifest: Manifest, in directory: URL) throws -> [URL] {
        guard manifest.formatVersion == 1, APKManifest.validPackageName(manifest.packageName), !manifest.files.isEmpty,
              manifest.files.count <= 256, Set(manifest.files).count == manifest.files.count else {
            throw ADBError.commandFailed("This ADB Deck app package has an invalid manifest.")
        }
        var totalSize = 0
        return try manifest.files.map { name in
            guard name == URL(fileURLWithPath: name).lastPathComponent,
                  URL(fileURLWithPath: name).pathExtension.lowercased() == "apk" else {
                throw ADBError.commandFailed("The app package contains an unsafe file name.")
            }
            let url = directory.appendingPathComponent(name)
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? 0) > 0 else {
                throw ADBError.commandFailed("The app package is missing \(name).")
            }
            totalSize += values.fileSize ?? 0
            guard totalSize <= 4 * 1024 * 1024 * 1024 else {
                throw ADBError.commandFailed("The app package is unexpectedly large.")
            }
            return url
        }
    }
}

enum APKM {
    private static let ABIs = ["arm64_v8a", "armeabi_v7a", "x86_64", "x86"]
    private static let densities = ["ldpi": 120, "mdpi": 160, "tvdpi": 213, "hdpi": 240, "xhdpi": 320, "xxhdpi": 480, "xxxhdpi": 640]

    struct Info: Decodable {
        let appName: String?

        enum CodingKeys: String, CodingKey { case appName = "app_name" }
    }

    static func apkNames(in directory: URL) throws -> [String] {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { URL(fileURLWithPath: $0).pathExtension.lowercased() == "apk" }
            .sorted {
                if $0 == "base.apk" { return true }
                if $1 == "base.apk" { return false }
                return $0.localizedStandardCompare($1) == .orderedAscending
            }
        guard names.contains("base.apk") else {
            throw ADBError.commandFailed("This APKM package has no base.apk component.")
        }
        return names
    }

    static func displayName(in directory: URL, fallback: String) -> String {
        let url = directory.appendingPathComponent("info.json")
        return (try? JSONDecoder().decode(Info.self, from: Data(contentsOf: url)).appName)?.nilIfEmpty ?? fallback
    }

    static func selectedFiles(from files: [String], supportedABIs: String?, density: Int?) throws -> [String] {
        let abiFiles = files.filter { name in ABIs.contains { name.contains("split_config.\($0).apk") } }
        var excluded = Set(abiFiles)
        if !abiFiles.isEmpty {
            let supported = supportedABIs?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "-", with: "_") } ?? []
            guard let token = supported.first(where: { abi in abiFiles.contains { $0.contains("split_config.\(abi).apk") } }),
                  let match = abiFiles.first(where: { $0.contains("split_config.\(token).apk") }) else {
                throw ADBError.commandFailed("This APKM package does not include an APK for the device’s processor architecture (\(supportedABIs ?? "unknown")).")
            }
            excluded.remove(match)
        }

        let densityFiles = files.compactMap { name -> (String, Int)? in
            guard let match = densities.first(where: { name.contains("split_config.\($0.key).apk") }) else { return nil }
            return (name, match.value)
        }
        excluded.formUnion(densityFiles.map(\.0))
        if let chosen = densityFiles.min(by: { abs($0.1 - (density ?? 320)) < abs($1.1 - (density ?? 320)) }) {
            excluded.remove(chosen.0)
        }
        return files.filter { !excluded.contains($0) }
    }

    static func density(from output: String) -> Int? {
        output.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }.last
    }
}

enum ADBError: LocalizedError {
    case binaryMissing
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .binaryMissing: "ADB is missing from the app bundle."
        case .commandFailed(let message): message.isEmpty ? "ADB command failed." : message
        }
    }
}

enum InstallOutput {
    static func requireSuccess(_ output: String, removedExistingApp: Bool = false) throws {
        let succeeded = output.split(separator: "\n").contains {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).localizedCaseInsensitiveCompare("Success") == .orderedSame
        }
        guard succeeded else { throw ADBError.commandFailed(details(for: output, removedExistingApp: removedExistingApp)) }
    }

    static func details(for output: String, removedExistingApp: Bool = false) -> String {
        let value = output.lowercased()
        let reason: String
        if value.contains("install_failed_insufficient_storage") {
            reason = "The device does not have enough free storage. Free some space, then try again."
        } else if value.contains("install_failed_no_matching_abis") {
            reason = "This app does not support the device’s processor architecture."
        } else if value.contains("install_failed_older_sdk") {
            reason = "This app requires a newer Android version than the device provides."
        } else if value.contains("install_failed_deprecated_sdk_version") {
            reason = "This app targets an outdated Android API that the device blocks for security. Download a newer version from the app’s official source; choosing a different processor architecture will not fix this. The device’s exact API requirement is shown below."
        } else if value.contains("install_failed_missing_split") {
            reason = "This app is missing required APK components. Install its complete .adbdeck package instead."
        } else if value.contains("install_failed_update_incompatible") {
            reason = "The installed app and this package use different signatures. Choose Replace to remove the old app first."
        } else if value.contains("install_failed_version_downgrade") {
            reason = "This package is older than the installed version. Choose Replace if you want to downgrade."
        } else if value.contains("install_parse_failed") || value.contains("failed to parse") {
            reason = "Android could not read this package. It may be damaged or incomplete."
        } else if value.contains("unauthorized") {
            reason = "The device has not authorized this Mac. Accept the debugging prompt on the device, then retry."
        } else if value.contains("device offline") || value.contains("no devices/emulators") {
            reason = "The device disconnected during installation. Reconnect it, then retry."
        } else {
            reason = "Android rejected the app package."
        }
        let replacement = removedExistingApp ? "\n\nThe previous app and its local data were already removed." : ""
        let response = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(reason)\(replacement)\n\nDevice response:\n\(response.isEmpty ? "No details returned." : response)"
    }
}

/// Owns one child process so cancellation and timeouts cannot affect another ADB client.
final class CommandProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false
    private var timedOut = false

    func cancel(timedOut: Bool = false) {
        lock.withLock {
            cancelled = true
            self.timedOut = self.timedOut || timedOut
            guard let process, process.isRunning else { return }
            process.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
    }

    func run(binary: URL, arguments: [String], timeout: TimeInterval,
             progress: (@Sendable (Double) -> Void)? = nil) async throws -> (Data, Data) {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await Task.detached(priority: .userInitiated) { [self] in
                let child = Process()
                let stdout = Pipe()
                let stderr = Pipe()
                let output = ProcessBuffer()
                let errors = ProcessBuffer()
                child.executableURL = binary
                child.arguments = arguments
                child.standardInput = FileHandle.nullDevice
                child.standardOutput = stdout
                child.standardError = stderr
                try lock.withLock {
                    if cancelled { throw CancellationError() }
                    try child.run()
                    process = child
                }
                let deadline = DispatchWorkItem { self.cancel(timedOut: true) }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
                defer { deadline.cancel(); lock.withLock { process = nil } }
                let readers = DispatchGroup()
                for (pipe, buffer) in [(stdout, output), (stderr, errors)] {
                    readers.enter()
                    DispatchQueue.global().async {
                        defer { readers.leave(); try? pipe.fileHandleForReading.close() }
                        while true {
                            let data = pipe.fileHandleForReading.availableData
                            if data.isEmpty { break }
                            buffer.append(data)
                            if let progress, let value = ADBProgress.fraction(in: String(decoding: data, as: UTF8.self)) { progress(value) }
                        }
                    }
                }
                child.waitUntilExit()
                await withCheckedContinuation { continuation in
                    readers.notify(queue: .global()) { continuation.resume() }
                }
                let state = lock.withLock { (cancelled, timedOut) }
                if state.1 { throw ADBError.commandFailed("ADB did not respond within \(Int(timeout)) seconds. Check the device connection and try again.") }
                if state.0 { throw CancellationError() }
                guard child.terminationStatus == 0 else {
                    let safeArguments = arguments.first == "pair" ? Array(arguments.prefix(2)) + ["<redacted>"] : arguments
                    throw ADBError.commandFailed("Command: adb \(safeArguments.joined(separator: " "))\nExit code: \(child.terminationStatus)\n\n\(errors.text)\(output.text)")
                }
                return (output.snapshot, errors.snapshot)
            }.value
        } onCancel: {
            self.cancel()
        }
    }
}

struct ADBClient: Sendable {
    static var binaryURL: URL? {
        if let bundled = Bundle.main.url(forResource: "adb", withExtension: nil, subdirectory: "platform-tools") {
            return bundled
        }
        return ["/opt/homebrew/bin/adb", "/usr/local/bin/adb"]
            .map(URL.init(fileURLWithPath:))
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    func run(_ arguments: [String]) async throws -> String {
        try await runStreaming(arguments, timeout: 120)
    }

    func runData(_ arguments: [String]) async throws -> Data {
        guard let binary = Self.binaryURL else { throw ADBError.binaryMissing }
        return try await CommandProcess().run(binary: binary, arguments: arguments, timeout: 120).0
    }

    func connect(_ serial: String) async throws -> String {
        let output = try await runStreaming(["connect", serial], timeout: 15)
        guard output.lowercased().contains("connected to") else { throw ADBError.commandFailed(output) }
        return output
    }

    func runStreaming(_ arguments: [String], timeout: TimeInterval = 3600, progress: (@Sendable (Double) -> Void)? = nil) async throws -> String {
        guard let binary = Self.binaryURL else { throw ADBError.binaryMissing }
        let (stdout, stderr) = try await CommandProcess().run(binary: binary, arguments: arguments, timeout: timeout, progress: progress)
        return String(decoding: stdout + stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct NetworkDiscovery {
    struct CastDetails: Sendable {
        let name: String?
        let identifier: String?
    }

    struct Host: Sendable {
        let ip: String
        var mac: String?
        var adbOpen = false
        var castOpen = false
        var castName: String?
        var castModel: String?
        var adbPort: UInt16?
        var openPorts: Set<UInt16> = []
        var isGateway = false
    }

    static func discover() async -> [Host] {
        let prefix = localIPv4()?.split(separator: ".").dropLast().joined(separator: ".")

        var serviceHosts: [String: Host] = [:]
        for endpoint in await adbMDNSServices() {
            serviceHosts[endpoint.ip] = Host(ip: endpoint.ip, adbOpen: true, adbPort: endpoint.port)
        }
        // ponytail: /24 batches cap open sockets; add adaptive subnet scheduling only if larger networks are required.
        if let prefix {
            for batchStart in stride(from: 1, through: 254, by: 24) {
                await withTaskGroup(of: Host?.self) { group in
                    for suffix in batchStart...min(batchStart + 23, 254) {
                        let ip = "\(prefix).\(suffix)"
                        group.addTask {
                            async let adb = portOpen(ip: ip, port: 5555)
                            async let cast = portOpen(ip: ip, port: 8008)
                            let result = await (adb, cast)
                            guard result.0 || result.1 else { return nil }
                            return Host(ip: ip, adbOpen: result.0, castOpen: result.1, adbPort: result.0 ? 5555 : nil)
                        }
                    }
                    for await host in group {
                        guard let host else { continue }
                        if var existing = serviceHosts[host.ip] {
                            existing.adbOpen = existing.adbOpen || host.adbOpen
                            existing.castOpen = existing.castOpen || host.castOpen
                            existing.adbPort = existing.adbPort ?? host.adbPort
                            serviceHosts[host.ip] = existing
                        } else {
                            serviceHosts[host.ip] = host
                        }
                    }
                }
            }

        }

        async let arpTask = arpTable()
        async let gatewayTask = defaultGateway()
        let (arp, gateway) = await (arpTask, gatewayTask)
        for (ip, mac) in arp {
            if serviceHosts[ip] != nil {
                serviceHosts[ip]?.mac = mac
            } else {
                serviceHosts[ip] = Host(ip: ip, mac: mac)
            }
        }

        let fingerprints = await fingerprint(Array(serviceHosts.keys))
        for (ip, ports) in fingerprints { serviceHosts[ip]?.openPorts = ports }
        if let gateway { serviceHosts[gateway]?.isGateway = true }

        let castModels = await castServiceModels()
        for ip in serviceHosts.values.filter({ $0.castOpen }).map(\.ip) {
            let details = await castDetails(ip: ip)
            serviceHosts[ip]?.castName = details.name
            if let identifier = details.identifier?.replacingOccurrences(of: "-", with: "").lowercased() {
                serviceHosts[ip]?.castModel = castModels[identifier].map(normalizedCastModel)
            }
        }
        return serviceHosts.values.sorted { ipParts($0.ip).lexicographicallyPrecedes(ipParts($1.ip)) }
    }

    static func localIPv4() -> String? {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(interfaces) }
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = pointer.pointee
            guard let address = interface.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET),
                  interface.ifa_flags & UInt32(IFF_UP) != 0,
                  interface.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  String(cString: interface.ifa_name).hasPrefix("en") else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            return String(cString: buffer)
        }
        return nil
    }

    static func parseADBMDNS(_ output: String) -> [(ip: String, port: UInt16)] {
        output.split(separator: "\n").compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 3,
                  fields[1] == "_adb._tcp" || fields[1] == "_adb-tls-connect._tcp",
                  let endpoint = ADBEndpoint(String(fields[2]), defaultPort: nil) else { return nil }
            return (endpoint.host, endpoint.port)
        }
    }

    private static func adbMDNSServices() async -> [(ip: String, port: UInt16)] {
        guard let output = try? await ADBClient().run(["mdns", "services"]) else { return [] }
        return parseADBMDNS(output)
    }

    static func portOpen(ip: String, port: UInt16) async -> Bool {
        await withCheckedContinuation { continuation in
            let connection = NWConnection(host: NWEndpoint.Host(ip), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            let queue = DispatchQueue(label: "ADBDeck.probe.\(ip).\(port)")
            let oneShot = OneShot()
            let finish: @Sendable (Bool) -> Void = { result in
                guard oneShot.claim() else { return }
                connection.cancel()
                continuation.resume(returning: result)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(true)
                case .failed, .cancelled: finish(false)
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + .milliseconds(550)) { finish(false) }
        }
    }

    static func castDetails(ip: String) async -> CastDetails {
        guard let url = URL(string: "http://\(ip):8008/setup/eureka_info?params=name,ssdp") else { return CastDetails(name: nil, identifier: nil) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 1
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return CastDetails(name: nil, identifier: nil) }
        return CastDetails(name: json["name"] as? String, identifier: json["ssdp_udn"] as? String)
    }

    static func castServiceModels() async -> [String: String] {
        await withCheckedContinuation { continuation in
            let browser = NWBrowser(for: .bonjour(type: "_googlecast._tcp", domain: "local."), using: .tcp)
            let queue = DispatchQueue(label: "ADBDeck.cast-browser")
            let collector = CastServiceCollector()
            let oneShot = OneShot()
            let finish: @Sendable () -> Void = {
                guard oneShot.claim() else { return }
                browser.cancel()
                continuation.resume(returning: collector.snapshot)
            }
            browser.browseResultsChangedHandler = { results, _ in
                for result in results {
                    guard case let .service(instance, _, _, _) = result.endpoint,
                          let separator = instance.lastIndex(of: "-") else { continue }
                    let identifier = String(instance[instance.index(after: separator)...]).lowercased()
                    let model = String(instance[..<separator]).replacingOccurrences(of: "-", with: " ")
                    guard identifier.count >= 16, !model.isEmpty else { continue }
                    collector.add(identifier: identifier, model: model)
                }
            }
            browser.stateUpdateHandler = { state in if case .failed = state { finish() } }
            browser.start(queue: queue)
            queue.asyncAfter(deadline: .now() + .milliseconds(700), execute: finish)
        }
    }

    static func arpTable() async -> [String: String] {
        await Task.detached {
            let process = Process()
            let pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/arp")
            process.arguments = ["-an"]
            process.standardOutput = pipe
            guard (try? process.run()) != nil else { return [:] }
            process.waitUntilExit()
            return parseARP(String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }.value
    }

    static func parseDefaultGateway(_ output: String) -> String? {
        output.split(separator: "\n").lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.hasPrefix("gateway:") }?
            .split(separator: ":", maxSplits: 1).last.map { String($0).trimmingCharacters(in: .whitespaces) }
    }

    static func defaultGateway() async -> String? {
        await Task.detached {
            let process = Process()
            let pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/sbin/route")
            process.arguments = ["-n", "get", "default"]
            process.standardOutput = pipe
            guard (try? process.run()) != nil else { return nil }
            process.waitUntilExit()
            return parseDefaultGateway(String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }.value
    }

    static func fingerprint(_ ips: [String]) async -> [String: Set<UInt16>] {
        let ports: [UInt16] = [22, 445, 554, 631, 9100, 62078]
        return await withTaskGroup(of: (String, UInt16, Bool).self, returning: [String: Set<UInt16>].self) { group in
            for ip in ips { for port in ports { group.addTask { (ip, port, await portOpen(ip: ip, port: port)) } } }
            var result: [String: Set<UInt16>] = [:]
            for await (ip, port, isOpen) in group where isOpen { result[ip, default: []].insert(port) }
            return result
        }
    }

    static func parseARP(_ output: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in output.split(separator: "\n") where !line.contains("incomplete") {
            let fields = line.split(separator: " ")
            guard fields.count >= 4 else { continue }
            let ip = fields[1].trimmingCharacters(in: CharacterSet(charactersIn: "()"))
            let mac = String(fields[3])
            let octets = ipParts(ip)
            guard octets.count == 4, (0..<224).contains(octets[0]), octets[3] != 255, mac.contains(":") else { continue }
            result[ip] = mac
        }
        return result
    }

    static func ipParts(_ ip: String) -> [Int] { ip.split(separator: ".").compactMap { Int($0) } }

    static func normalizedCastModel(_ model: String) -> String {
        let value = model.lowercased()
        if value.contains("onn") && value.contains("plus") { return "onn. 4K Plus Streaming" }
        if value.contains("onn") && value.contains("4k") { return "onn. 4K Streaming" }
        if value.contains("mi tv stick") { return "Xiaomi Mi TV Stick" }
        return model
    }
}

private extension Collection {
    var nilIfEmpty: Self? { isEmpty ? nil : self }
}

@MainActor
@Observable
final class DeviceManager {
    var devices: [AndroidDevice] = []
    var selection: String?
    var apps: [DeviceApp] = []
    var isRefreshing = false
    var isWorking = false
    var isUploading = false
    var isCancellingUpload = false
    @ObservationIgnored private var uploadTask: Task<Void, Never>?
    @ObservationIgnored private var uploadProcess: UploadProcess?
    var statusMessage = "Ready"
    var showSystemApps = false
    var transfer: TransferStatus?
    var files: [RemoteFile] = []
    var currentPath = "/sdcard"
    var currentPathAccess = RemoteFileAccess.checking
    var fileClipboard: RemoteClipboard?
    var lastError: OperationFailure?
    var optimizationResult: OptimizationResult?
    var pendingReplacement: InstallRequest?
    var storage: DeviceStorage?
    var performance: DevicePerformance?
    var performanceError: String?
    var powerState = DevicePowerState.unknown
    var isLoadingFolderSizes = false
    var recentlyAddedApps: Set<String> = []
    var removingApps: Set<String> = []
    var foregroundPackage: String?
    var recentPackages: [String] = []
    var isLoadingActivity = false
    var launchers: [DeviceLauncher] = []
    var launcherPackages: Set<String> = []
    var currentLauncher: String?
    var isLoadingLaunchers = false
    var launcherRedirect: LauncherRedirect?
    var launcherOperationComponent: String?
    var screenCapture: ScreenCapture?
    var isCapturingScreen = false
    var screenCaptureError: String?
    var appInspection: AppInspection?
    var isLoadingInspection = false
    var mediaSession: MediaSessionInfo?

    private let adb = ADBClient()
    private var previousCPU: [String: CPUTicks] = [:]
    private var folderSizeRequestID = UUID()
    private var appLoadRequestID = UUID()
    private var loadedAppsDeviceID: String?
    private var loadedSystemAppsSetting = false

    var selectedDevice: AndroidDevice? { devices.first { $0.id == selection } }

    func refresh() async {
        guard !isRefreshing, !isWorking else { return }
        isRefreshing = true
        let ownsActivity = beginActivity("Locating devices", detail: "Scanning the local network")
        defer { isRefreshing = false; endActivity(ownsActivity) }
        statusMessage = "Checking USB, emulators, and the local network…"
        async let discovery = NetworkDiscovery.discover()
        var results: [AndroidDevice] = []
        do {
            results = ADBDeviceList.parse(try await adb.run(["devices", "-l"]))
            for index in results.indices {
                if results[index].adbState.isUsable { await enrichWithADB(&results[index], reportFailure: false) }
            }
            devices = results.sorted(by: AndroidDevice.sidebarOrder)
            if selection == nil { selection = devices.first?.id }
        } catch { report(error, operation: "Read ADB devices") }
        let hosts = await discovery

        for host in hosts {
            var device = AndroidDevice(
                id: ADBEndpoint(host.ip.contains(":") ? "[\(host.ip)]" : host.ip, defaultPort: host.adbPort ?? 5555)?.deviceID ?? host.ip,
                adbPort: host.adbPort ?? 5555,
                name: host.castName ?? "Device \(host.ip.split(separator: ".").last ?? "")",
                manufacturer: estimateBrand(from: [host.castName, host.castModel].compactMap { $0 }.joined(separator: " "), macAddress: host.mac),
                model: host.castModel ?? (host.castOpen ? "Google Cast device" : "Unknown"),
                macAddress: host.mac,
                adbState: host.adbOpen ? .available : .disabled,
                isAndroidLikely: host.adbOpen || host.castOpen,
                hasCast: host.castOpen,
                openPorts: host.openPorts,
                isGateway: host.isGateway
            )
            if let index = results.firstIndex(where: { $0.serial == device.serial }) {
                results[index].macAddress = host.mac
                results[index].hasCast = host.castOpen
                results[index].openPorts = host.openPorts
                results[index].isGateway = host.isGateway
                applyRememberedIdentity(to: &results[index])
                rememberIdentity(results[index])
                continue
            }
            applyRememberedIdentity(to: &device)
            if host.adbOpen { await enrichWithADB(&device, reportFailure: false) }
            results.append(device)
        }

        for address in UserDefaults.standard.stringArray(forKey: "manualEndpoints") ?? [] {
            guard let endpoint = ADBEndpoint(address), !results.contains(where: { $0.serial == endpoint.serial }) else { continue }
            var device = AndroidDevice(id: endpoint.deviceID, adbPort: endpoint.port, name: endpoint.host,
                                       manufacturer: "Unknown", model: "Unknown", adbState: .offline, isAndroidLikely: true, hasCast: false)
            applyRememberedIdentity(to: &device)
            await enrichWithADB(&device, reportFailure: false)
            results.append(device)
        }
        results.sort(by: AndroidDevice.sidebarOrder)
        withAnimation(.snappy) { devices = results }
        if selection == nil || !results.contains(where: { $0.id == selection }) {
            selection = results.first { $0.isAndroidLikely }?.id ?? results.first?.id
        }
        isRefreshing = false
        statusMessage = "Found \(results.count) device\(results.count == 1 ? "" : "s")"
        await loadApps()
    }

    func addDevice(_ address: String) async {
        guard !isWorking, !isRefreshing else { return }
        guard let endpoint = ADBEndpoint(address) else {
            report(ADBError.commandFailed("Enter an IP address or hostname, optionally followed by a port. Use [IPv6]:port for IPv6."), operation: "Add device")
            return
        }
        let ownsActivity = beginActivity("Connecting to \(endpoint.host)", detail: "Checking ADB availability")
        defer { endActivity(ownsActivity) }
        var device = AndroidDevice(id: endpoint.deviceID, adbPort: endpoint.port, name: endpoint.host, manufacturer: "Unknown", model: "Unknown", adbState: .available, isAndroidLikely: true, hasCast: false)
        await enrichWithADB(&device)
        if let index = devices.firstIndex(where: { $0.id == device.id }) { devices[index] = device } else { devices.append(device) }
        devices.sort(by: AndroidDevice.sidebarOrder)
        if device.adbState == .connected || device.adbState == .unauthorized {
            var endpoints = UserDefaults.standard.stringArray(forKey: "manualEndpoints") ?? []
            if !endpoints.contains(endpoint.serial) { endpoints.append(endpoint.serial) }
            UserDefaults.standard.set(endpoints, forKey: "manualEndpoints")
        }
        selection = device.id
        await loadApps()
    }

    func pairDevice(_ address: String, code: String) async throws {
        guard !isWorking, !isRefreshing else { throw ADBError.commandFailed("Wait for the current operation to finish.") }
        guard let endpoint = ADBEndpoint(address, defaultPort: nil), code.utf8.count == 6,
              code.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw ADBError.commandFailed("Enter the pairing address, port, and six-digit code shown on the device.")
        }
        let ownsActivity = beginActivity("Pairing device", detail: endpoint.host)
        defer { endActivity(ownsActivity) }
        let output = try await adb.runStreaming(["pair", endpoint.serial, code], timeout: 30)
        guard output.localizedCaseInsensitiveContains("successfully paired") else { throw ADBError.commandFailed(output) }
        statusMessage = "Paired. Connect using the port on the Wireless debugging screen."
    }

    func connectSelected() async {
        guard !isWorking, !isRefreshing, var device = selectedDevice else { return }
        let ownsActivity = beginActivity("Connecting to \(device.name)", detail: device.serial)
        defer { endActivity(ownsActivity) }
        await enrichWithADB(&device)
        if let index = devices.firstIndex(where: { $0.id == device.id }) { devices[index] = device }
        await loadApps()
    }

    func restartADBServer() async {
        guard !isWorking, !isRefreshing else { return }
        let ownsActivity = beginActivity("Restarting ADB", detail: "Reconnecting device transports")
        do {
            _ = try await adb.runStreaming(["kill-server"], timeout: 15)
            _ = try await adb.runStreaming(["start-server"], timeout: 15)
        } catch {
            report(error, operation: "Restart ADB")
            endActivity(ownsActivity)
            return
        }
        endActivity(ownsActivity)
        await refresh()
    }

    func loadApps() async {
        let requestID = UUID()
        appLoadRequestID = requestID
        let includeSystem = showSystemApps
        guard let device = selectedDevice, device.adbState.isUsable else {
            storage = nil
            apps = []
            loadedAppsDeviceID = nil
            return
        }
        let isSameList = loadedAppsDeviceID == device.id && loadedSystemAppsSetting == includeSystem
        let previousPackages = isSameList ? Set(apps.map(\.packageName)) : []
        let previousStorage = isSameList ? Dictionary(uniqueKeysWithValues: apps.compactMap { app in
            app.storage.map { (app.packageName, $0) }
        }) : [:]
        if !isSameList {
            storage = nil
            apps = []
            recentlyAddedApps = []
            removingApps = []
        }
        let ownsActivity = beginActivity("Loading apps", detail: "Reading packages from \(device.name)")
        defer { endActivity(ownsActivity) }
        do {
            async let userTask = packages(on: device, system: false)
            async let metadataTask = try? adb.run(["-s", device.serial, "shell", "dumpsys package packages | grep -E '^  Package \\[|firstInstallTime=|lastUpdateTime='"])
            async let launcherTask = try? adb.run(["-s", device.serial, "shell", "cmd package query-activities --brief --components --query-flags 0x200 -a android.intent.action.MAIN -c android.intent.category.HOME"])
            async let currentLauncherTask = try? adb.run(["-s", device.serial, "shell", "cmd package resolve-activity --brief --components -a android.intent.action.MAIN -c android.intent.category.HOME"])
            async let disabledTask = try? adb.run(["-s", device.serial, "shell", "pm list packages -d --user 0"])
            let system = includeSystem ? try await packages(on: device, system: true) : []
            let user = try await userTask
            let metadataOutput: String? = await metadataTask
            let launcherOutput: String? = await launcherTask
            let currentLauncherOutput: String? = await currentLauncherTask
            let disabledOutput: String? = await disabledTask
            let dates = PackageMetadataParser.dates(metadataOutput ?? "")
            let disabled = Set((disabledOutput ?? "").split(separator: "\n").compactMap { $0.hasPrefix("package:") ? String($0.dropFirst(8)) : nil })
            guard selectedDevice?.id == device.id, appLoadRequestID == requestID, !Task.isCancelled else { return }
            launcherPackages = Set(LauncherParser.components(launcherOutput ?? "").map { String($0.split(separator: "/", maxSplits: 1).first ?? "") })
            currentLauncher = LauncherParser.components(currentLauncherOutput ?? "").first
            var loaded: [DeviceApp] = user + system
            for index in loaded.indices {
                loaded[index].isEnabled = !disabled.contains(loaded[index].packageName)
                loaded[index].installedAt = dates[loaded[index].packageName]?.installed
                loaded[index].updatedAt = dates[loaded[index].packageName]?.updated
            }
            var snapshot: (device: DeviceStorage, apps: [String: AppStorage])?
            do {
                snapshot = try await storageSnapshot(on: device, apps: loaded)
            } catch {
                report(error, operation: "Read storage")
            }
            guard selectedDevice?.id == device.id, appLoadRequestID == requestID, !Task.isCancelled else { return }
            for index in loaded.indices {
                loaded[index].storage = snapshot?.apps[loaded[index].packageName] ?? previousStorage[loaded[index].packageName]
            }
            loaded.sort { $0.packageName.localizedCaseInsensitiveCompare($1.packageName) == .orderedAscending }
            let added = previousPackages.isEmpty ? [] : Set(loaded.map(\.packageName)).subtracting(previousPackages)
            withAnimation(.smooth) {
                apps = loaded
                if let snapshot { storage = snapshot.device }
                recentlyAddedApps.formUnion(added)
            }
            loadedAppsDeviceID = device.id
            loadedSystemAppsSetting = includeSystem
            statusMessage = "Loaded \(apps.count) app\(apps.count == 1 ? "" : "s")"
            if !added.isEmpty {
                statusMessage = "Added \(added.count) app\(added.count == 1 ? "" : "s")"
                Task {
                    try? await Task.sleep(for: .seconds(3))
                    guard selectedDevice?.id == device.id, appLoadRequestID == requestID, !Task.isCancelled else { return }
                    withAnimation(.smooth) { recentlyAddedApps.subtract(added) }
                }
            }
        } catch {
            guard selectedDevice?.id == device.id, appLoadRequestID == requestID else { return }
            report(error, operation: "Load apps")
        }
    }

    @discardableResult
    func loadStorage() async -> Bool {
        guard let device = selectedDevice, device.adbState.isUsable else { storage = nil; return false }
        let ownsActivity = beginActivity("Reading storage", detail: device.name)
        defer { endActivity(ownsActivity) }
        do {
            let snapshot = try await storageSnapshot(on: device, apps: apps)
            guard selectedDevice?.id == device.id else { return false }
            storage = snapshot.device
            apps = apps.map { app in
                var app = app
                app.storage = snapshot.apps[app.packageName]
                return app
            }
            return true
        } catch {
            report(error, operation: "Read storage")
            return false
        }
    }

    func loadPerformance() async {
        guard !isWorking, !isRefreshing else { return }
        guard let device = selectedDevice, device.adbState.isUsable else {
            performance = nil
            performanceError = nil
            powerState = .unknown
            return
        }
        do {
            let output = try await adb.run(["-s", device.serial, "shell", "grep '^cpu ' /proc/stat; grep -E '^(MemTotal|MemAvailable|MemFree|Buffers|Cached):' /proc/meminfo; dumpsys power | grep -E 'mWakefulness=|Display Power: state=' || true"])
            guard let sample = PerformanceParser.sample(output) else {
                throw ADBError.commandFailed("Android returned an unsupported CPU or memory report.\n\n\(output)")
            }
            guard selectedDevice?.id == device.id else { return }
            performance = PerformanceParser.performance(sample, after: previousCPU[device.id])
            powerState = DevicePowerState.parse(output)
            previousCPU[device.id] = sample.cpu
            performanceError = nil
        } catch {
            guard selectedDevice?.id == device.id else { return }
            performance = nil
            performanceError = error.localizedDescription
        }
    }

    func performPowerAction(_ action: DevicePowerAction) async {
        guard let device = selectedDevice, device.adbState.isUsable else {
            report(ADBError.commandFailed("Select and connect an authorized ADB device first."), operation: action.title)
            return
        }
        guard action != .download || device.supportsDownloadMode else {
            report(ADBError.commandFailed("Download Mode is vendor-specific and is only offered for identified Samsung devices."), operation: action.title)
            return
        }
        let ownsActivity = beginActivity(action.title, detail: action.disconnects ? "Preparing \(device.name)" : "Sending to \(device.name)", fraction: 0.2)
        defer { endActivity(ownsActivity) }
        do {
            _ = try await adb.run(action.arguments(serial: device.serial))
            transfer?.fraction = 1
            if action.disconnects {
                markOffline(device.id)
                statusMessage = "\(action.title) sent to \(device.name)"
            } else {
                powerState = action == .wake ? .awake : .asleep
                statusMessage = "\(action.title) sent to \(device.name)"
            }
        } catch {
            if action.disconnects, error.localizedDescription.localizedCaseInsensitiveContains("error: closed") {
                markOffline(device.id)
                statusMessage = "\(action.title) sent to \(device.name)"
            } else {
                report(error, operation: "\(action.title) \(device.name)")
            }
        }
    }

    private func markOffline(_ deviceID: String) {
        if let index = devices.firstIndex(where: { $0.id == deviceID }) { devices[index].adbState = .offline }
        apps = []
        files = []
        storage = nil
        performance = nil
        performanceError = nil
        powerState = .unknown
        loadedAppsDeviceID = nil
    }

    func optimizeDevice() async {
        guard let device = selectedDevice, device.adbState.isUsable else {
            report(ADBError.commandFailed("Select and connect an authorized ADB device before optimizing it."), operation: "Optimize device")
            return
        }
        let freeBefore = storage?.free
        let memoryBefore = performance?.memoryUsed
        optimizationResult = nil
        let ownsActivity = beginActivity("Optimizing \(device.name)", detail: "Closing cached background apps", fraction: 0.15)
        do {
            _ = try await adb.run(["-s", device.serial, "shell", "am kill-all"])
            if let storage, storage.isLow {
                transfer?.detail = "Reclaiming temporary cache space"
                transfer?.fraction = 0.5
                let targetFreeBytes = max(storage.total / 5, storage.free)
                _ = try await adb.run(["-s", device.serial, "shell", "pm trim-caches \(targetFreeBytes)"])
            } else {
                transfer?.detail = "Storage is healthy; temporary caches kept"
                transfer?.fraction = 0.65
            }
            transfer?.detail = "Refreshing storage and memory"
            transfer?.fraction = 0.85
            endActivity(ownsActivity)
            guard await loadStorage() else { return }
            await loadPerformance()
            guard selectedDevice?.id == device.id else { return }
            optimizationResult = OptimizationResult(
                freeBefore: freeBefore,
                freeAfter: storage?.free,
                memoryBefore: memoryBefore,
                memoryAfter: performance?.memoryUsed
            )
            statusMessage = "Optimized \(device.name)"
        } catch {
            endActivity(ownsActivity)
            report(error, operation: "Optimize \(device.name)")
        }
    }

    func sendText(_ text: String) async {
        guard let device = selectedDevice, device.adbState.isUsable else {
            report(ADBError.commandFailed("Select and connect an authorized ADB device before sending text."), operation: "Send text")
            return
        }
        do {
            let command = try RemoteInput.command(for: text)
            let ownsActivity = beginActivity("Sending text", detail: "To the focused field on \(device.name)")
            defer { endActivity(ownsActivity) }
            _ = try await adb.run(["-s", device.serial, "shell", command])
            statusMessage = "Sent text to \(device.name)"
        } catch {
            report(error, operation: "Send text to \(device.name)")
        }
    }

    func sendKey(_ keyCode: String, named name: String) async {
        guard let device = selectedDevice, device.adbState.isUsable else {
            report(ADBError.commandFailed("Select and connect an authorized ADB device before sending a key."), operation: "Send \(name)")
            return
        }
        let ownsActivity = beginActivity("Sending \(name)", detail: device.name)
        defer { endActivity(ownsActivity) }
        do {
            _ = try await adb.run(["-s", device.serial, "shell", "input keyevent \(keyCode)"])
            statusMessage = "Sent \(name) to \(device.name)"
        } catch {
            report(error, operation: "Send \(name) to \(device.name)")
        }
    }

    func captureScreen() async {
        guard let device = selectedDevice, device.adbState.isUsable, !isCapturingScreen else { return }
        isCapturingScreen = true
        defer { isCapturingScreen = false }
        do {
            let data = try await adb.runData(["-s", device.serial, "exec-out", "screencap", "-p"])
            guard !data.isEmpty else {
                throw ADBError.commandFailed("The device did not provide a screen image. Protected video, such as DRM playback, or this device's firmware may block capture. Remote controls still work.")
            }
            guard let bitmap = NSBitmapImageRep(data: data), bitmap.pixelsWide > 0, bitmap.pixelsHigh > 0 else {
                throw ADBError.commandFailed("The device returned an unreadable screen image.")
            }
            guard selectedDevice?.id == device.id else { return }
            screenCapture = ScreenCapture(data: data, width: bitmap.pixelsWide, height: bitmap.pixelsHigh, capturedAt: .now)
            screenCaptureError = nil
        } catch {
            screenCaptureError = error.localizedDescription
            statusMessage = "Screen capture failed"
        }
    }

    func loadMediaSession() async {
        guard let device = selectedDevice, device.adbState.isUsable else { mediaSession = nil; return }
        do {
            let output = try await adb.run(["-s", device.serial, "shell", "dumpsys media_session"])
            guard selectedDevice?.id == device.id else { return }
            mediaSession = MediaSessionParser.parse(output)
        } catch { mediaSession = nil }
    }

    func tapScreen(x: Int, y: Int) async {
        guard let device = selectedDevice, let capture = screenCapture, device.adbState.isUsable else { return }
        let x = min(max(x, 0), capture.width - 1)
        let y = min(max(y, 0), capture.height - 1)
        do {
            _ = try await adb.run(["-s", device.serial, "shell", "input tap \(x) \(y)"])
            try? await Task.sleep(for: .milliseconds(180))
            await captureScreen()
        } catch { report(error, operation: "Tap device screen") }
    }

    func loadInspection(for app: DeviceApp) async {
        guard let device = selectedDevice, device.adbState.isUsable, !isLoadingInspection else { return }
        isLoadingInspection = true
        appInspection = nil
        defer { isLoadingInspection = false }
        do {
            async let detailsTask = adb.run(["-s", device.serial, "shell", "dumpsys package \(RemoteFiles.shellQuote(app.packageName))"])
            async let helpTask = adb.run(["-s", device.serial, "shell", "pm help; exit 0"])
            let (details, help) = try await (detailsTask, helpTask)
            guard selectedDevice?.id == device.id else { return }
            appInspection = AppInspectionParser.parse(details, supportsCacheOnlyClear: help.contains("--cache-only"))
            statusMessage = "Inspected \(app.displayName)"
        } catch { report(error, operation: "Inspect \(app.displayName)") }
    }

    func setAppEnabled(_ app: DeviceApp, enabled: Bool) async {
        guard let device = selectedDevice, device.adbState.isUsable, app.isSystem else { return }
        let currentHomePackage = currentLauncher.map { String($0.split(separator: "/", maxSplits: 1).first ?? "") }
        if !enabled, let reason = AppControlSafety.disableReason(for: app.packageName, currentLauncher: currentHomePackage) {
            report(ADBError.commandFailed(reason), operation: "Disable \(app.displayName)")
            return
        }
        let verb = enabled ? "Enable" : "Disable"
        let ownsActivity = beginActivity("\(verb) system app", detail: app.displayName, fraction: 0.2)
        defer { endActivity(ownsActivity) }
        do {
            let command = enabled ? "pm enable --user 0" : "pm disable-user --user 0"
            _ = try await adb.run(["-s", device.serial, "shell", "\(command) \(RemoteFiles.shellQuote(app.packageName))"])
            transfer?.fraction = 0.8
            if let index = apps.firstIndex(where: { $0.packageName == app.packageName }) {
                withAnimation(.smooth) { apps[index].isEnabled = enabled }
            }
            await loadInspection(for: app)
            transfer?.fraction = 1
            statusMessage = "\(enabled ? "Enabled" : "Disabled") \(app.displayName)"
        } catch { report(error, operation: "\(verb) \(app.displayName)") }
    }

    func setPermission(_ permission: AppPermission, granted: Bool, for app: DeviceApp) async {
        guard let device = selectedDevice, device.adbState.isUsable else { return }
        let verb = granted ? "Grant" : "Revoke"
        let ownsActivity = beginActivity("\(verb) permission", detail: permission.shortName)
        defer { endActivity(ownsActivity) }
        do {
            _ = try await adb.run(["-s", device.serial, "shell", "pm \(granted ? "grant" : "revoke") --user 0 \(RemoteFiles.shellQuote(app.packageName)) \(RemoteFiles.shellQuote(permission.name))"])
            await loadInspection(for: app)
            statusMessage = "\(granted ? "Granted" : "Revoked") \(permission.shortName)"
        } catch { report(error, operation: "\(verb) \(permission.shortName)") }
    }

    func clearCache(for app: DeviceApp) async {
        guard let device = selectedDevice, device.adbState.isUsable, appInspection?.supportsCacheOnlyClear == true else { return }
        await clearPackage(app, command: "pm clear --user 0 --cache-only", title: "Clear cache")
    }

    func clearData(for app: DeviceApp) async {
        guard selectedDevice?.adbState.isUsable == true else { return }
        await clearPackage(app, command: "pm clear --user 0", title: "Clear app data")
    }

    private func clearPackage(_ app: DeviceApp, command: String, title: String) async {
        guard let device = selectedDevice else { return }
        let ownsActivity = beginActivity(title, detail: app.displayName)
        defer { endActivity(ownsActivity) }
        do {
            let output = try await adb.run(["-s", device.serial, "shell", "\(command) \(RemoteFiles.shellQuote(app.packageName))"])
            guard output.split(separator: "\n").contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines) == "Success" }) else {
                throw ADBError.commandFailed("Android did not confirm the operation.\n\nDevice response:\n\(output.nilIfEmpty ?? "No details returned.")")
            }
            await loadInspection(for: app)
            _ = await loadStorage()
            statusMessage = "\(title) completed for \(app.displayName)"
        } catch { report(error, operation: "\(title) for \(app.displayName)") }
    }

    func install(_ url: URL, mode: InstallMode = .new) async {
        guard let device = selectedDevice, device.adbState.isUsable else {
            report(ADBError.commandFailed("Select and connect an authorized ADB device before installing an app."), operation: "Install app")
            return
        }
        lastError = nil
        let fileExtension = url.pathExtension.lowercased()
        guard ["apk", "apkm", "adbdeck"].contains(fileExtension) else {
            report(ADBError.commandFailed("Choose an .apk, .apkm, or .adbdeck app package."), operation: "Open \(url.lastPathComponent)")
            return
        }
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? 0) > 0 else {
            report(ADBError.commandFailed("The selected package is empty, unavailable, or is not a regular file."), operation: "Open \(url.lastPathComponent)")
            return
        }
        let ownsActivity = beginActivity("Checking \(url.lastPathComponent)", detail: "Validating package on \(device.name)")
        let packageName: String
        var removedExistingApp = false
        do {
            let metadata = try await packageMetadata(in: url)
            packageName = metadata.packageName
            let output = try await adb.run(["-s", device.serial, "shell", "pm", "list", "packages", packageName])
            let installed = output.split(separator: "\n").contains("package:\(packageName)")
            if installed && mode == .new {
                let details = try await adb.run(["-s", device.serial, "shell", "dumpsys package \(RemoteFiles.shellQuote(packageName))"])
                endActivity(ownsActivity)
                pendingReplacement = InstallRequest(url: url, packageName: packageName, incoming: metadata.version, installed: PackageVersionParser.version(details))
                return
            }
            if installed && mode == .replace {
                transfer = TransferStatus(title: "Replacing \(packageName)", detail: "Removing the installed app and its data", fraction: nil)
                let uninstall = try await adb.run(["-s", device.serial, "uninstall", packageName])
                try InstallOutput.requireSuccess(uninstall)
                removedExistingApp = true
                withAnimation(.smooth) { apps.removeAll { $0.packageName == packageName } }
            }
        } catch {
            endActivity(ownsActivity)
            report(error, operation: "Validate \(url.lastPathComponent)")
            return
        }
        endActivity(ownsActivity)
        if fileExtension == "adbdeck" || fileExtension == "apkm" {
            await installSplitPackage(url, packageName: packageName, removedExistingApp: removedExistingApp, on: device)
            return
        }
        isWorking = true
        let serial = device.serial
        let remote = "/data/local/tmp/adbdeck-\(UUID().uuidString).apk"
        transfer = TransferStatus(title: "Installing \(url.lastPathComponent)", detail: "Uploading to \(device.name)", fraction: nil)
        statusMessage = "Installing \(url.lastPathComponent)…"
        do {
            _ = try await adb.runStreaming(["-s", serial, "push", url.path, remote], progress: progressHandler(from: 0, to: 0.88))
            transfer = TransferStatus(title: "Installing \(url.lastPathComponent)", detail: "Verifying package on \(device.name)", fraction: 0.92)
            let output = try await adb.run(["-s", serial, "shell", "pm", "install", "-r", remote])
            try InstallOutput.requireSuccess(output, removedExistingApp: removedExistingApp)
            try await verifyInstalled(packageName, on: device)
            _ = try? await adb.run(["-s", serial, "shell", "rm", remote])
            transfer?.fraction = 1
            statusMessage = "Installed \(url.lastPathComponent)"
            await loadApps()
        } catch {
            _ = try? await adb.run(["-s", serial, "shell", "rm", remote])
            report(installationError(error, removedExistingApp: removedExistingApp), operation: "Install \(url.lastPathComponent)")
        }
        try? await Task.sleep(for: .milliseconds(450))
        transfer = nil
        isWorking = false
    }

    private func packageMetadata(in archive: URL) async throws -> APKMetadata {
        if archive.pathExtension.lowercased() == "adbdeck" {
            return try await validatedBackup(at: archive)
        }
        if archive.pathExtension.lowercased() == "apkm" {
            return try await validatedAPKM(at: archive)
        }
        return try APKManifest.metadata(in: await archiveEntry("AndroidManifest.xml", in: archive))
    }

    private func validateArchivePaths(_ archive: URL) async throws {
        let entries = try await runLocalOutput("/usr/bin/unzip", ["-Z1", archive.path])
        let paths = entries.split(separator: "\n")
        guard paths.count <= 512, paths.allSatisfy({ entry in
            !entry.hasPrefix("/") && !entry.split(separator: "/", omittingEmptySubsequences: false).contains("..")
        }) else { throw ADBError.commandFailed("The app package contains an unsafe file path.") }
        let summary = try await runLocalOutput("/usr/bin/unzip", ["-Z", "-t", archive.path]).split(separator: " ")
        if let marker = summary.firstIndex(where: { $0.hasPrefix("uncompressed") }), marker >= 2,
           let bytes = Int64(summary[marker - 2]), bytes > 4 * 1024 * 1024 * 1024 {
            throw ADBError.commandFailed("The app package expands beyond the 4 GB safety limit.")
        }
    }

    private func validatedBackup(at archive: URL) async throws -> APKMetadata {
        try await validateArchivePaths(archive)

        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("ADBDeck-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        try await runLocal("/usr/bin/ditto", ["-x", "-k", archive.path, workspace.path])
        let manifestURL = workspace.appendingPathComponent(AppBackup.manifestName)
        guard FileManager.default.isReadableFile(atPath: manifestURL.path) else {
            throw ADBError.commandFailed("This file is not an ADB Deck app package: \(AppBackup.manifestName) is missing.")
        }
        let manifest: AppBackup.Manifest
        do {
            manifest = try JSONDecoder().decode(AppBackup.Manifest.self, from: Data(contentsOf: manifestURL))
        } catch {
            throw ADBError.commandFailed("The ADB Deck package manifest is damaged or unreadable.")
        }
        let apks = try AppBackup.apkURLs(for: manifest, in: workspace)
        var baseMetadata: APKMetadata?
        for apk in apks {
            let metadata = try APKManifest.metadata(in: await archiveEntry("AndroidManifest.xml", in: apk))
            guard metadata.packageName == manifest.packageName else {
                throw ADBError.commandFailed("\(apk.lastPathComponent) belongs to \(metadata.packageName), not \(manifest.packageName).")
            }
            if apk.lastPathComponent == "base.apk" || baseMetadata == nil { baseMetadata = metadata }
        }
        guard let baseMetadata else { throw ADBError.commandFailed("The app package has no readable APK components.") }
        return baseMetadata
    }

    private func validatedAPKM(at archive: URL) async throws -> APKMetadata {
        try await validateArchivePaths(archive)
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("ADBDeck-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        try await runLocal("/usr/bin/ditto", ["-x", "-k", archive.path, workspace.path])
        let names = try APKM.apkNames(in: workspace)
        let base = workspace.appendingPathComponent("base.apk")
        let metadata = try APKManifest.metadata(in: await archiveEntry("AndroidManifest.xml", in: base))
        let manifest = AppBackup.Manifest(formatVersion: 1, packageName: metadata.packageName,
                                          displayName: APKM.displayName(in: workspace, fallback: metadata.packageName), files: names)
        for apk in try AppBackup.apkURLs(for: manifest, in: workspace) {
            let component = try APKManifest.metadata(in: await archiveEntry("AndroidManifest.xml", in: apk))
            guard component.packageName == metadata.packageName else {
                throw ADBError.commandFailed("\(apk.lastPathComponent) belongs to a different Android app.")
            }
        }
        return metadata
    }

    private func archiveEntry(_ entry: String, in archive: URL) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            let stdout = Pipe()
            let stderr = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            process.arguments = ["-p", archive.path, entry]
            process.standardOutput = stdout
            process.standardError = stderr
            try process.run()
            let limit = 8 * 1024 * 1024
            let data = try stdout.fileHandleForReading.read(upToCount: limit + 1) ?? Data()
            if data.count > limit {
                process.terminate()
                process.waitUntilExit()
                throw ADBError.commandFailed("The app package manifest is unexpectedly large.")
            }
            process.waitUntilExit()
            guard process.terminationStatus == 0, !data.isEmpty else {
                let message = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                throw ADBError.commandFailed(message.nilIfEmpty ?? "The app package does not contain \(entry).")
            }
            return data
        }.value
    }

    func download(_ app: DeviceApp, to directory: URL) async -> URL? {
        guard let device = selectedDevice, device.adbState.isUsable else { return nil }
        isWorking = true
        let serial = device.serial
        transfer = TransferStatus(title: "Downloading \(app.displayName)", detail: "Reading package paths", fraction: nil)
        statusMessage = "Downloading \(app.packageName)…"
        do {
            let output = try await adb.run(["-s", serial, "shell", "pm", "path", app.packageName])
            let paths = output.split(separator: "\n").compactMap { line -> String? in
                guard line.hasPrefix("package:") else { return nil }
                return String(line.dropFirst(8))
            }
            guard !paths.isEmpty else { throw ADBError.commandFailed("The device did not return an APK path.") }

            let name = AppBackup.safeName(app.displayName)
            let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("ADBDeck-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: workspace) }
            for (index, remote) in paths.enumerated() {
                let fileName = paths.count == 1 ? "\(app.packageName).apk" : URL(fileURLWithPath: remote).lastPathComponent
                let local = workspace.appendingPathComponent(fileName)
                transfer?.detail = paths.count == 1 ? "Downloading APK" : "Downloading \(index + 1) of \(paths.count) APKs"
                let start = Double(index) / Double(paths.count)
                let end = paths.count == 1 ? 1 : Double(index + 1) / Double(paths.count + 1)
                _ = try await adb.runStreaming(["-s", serial, "pull", remote, local.path], progress: progressHandler(from: start, to: end))
            }
            let destination: URL
            if paths.count == 1 {
                destination = availableURL(named: name, extension: "apk", in: directory)
                try FileManager.default.moveItem(at: workspace.appendingPathComponent("\(app.packageName).apk"), to: destination)
            } else {
                let files = paths.map { URL(fileURLWithPath: $0).lastPathComponent }
                let manifest = AppBackup.Manifest(formatVersion: 1, packageName: app.packageName, displayName: app.displayName, files: files)
                let data = try JSONEncoder().encode(manifest)
                try data.write(to: workspace.appendingPathComponent(AppBackup.manifestName), options: .atomic)
                destination = availableURL(named: name, extension: "adbdeck", in: directory)
                transfer?.detail = "Bundling \(paths.count) APK components"
                try await runLocal("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", workspace.path, destination.path])
            }
            transfer?.fraction = 1
            statusMessage = "Saved installable \(destination.lastPathComponent)"
            try? await Task.sleep(for: .milliseconds(450))
            transfer = nil
            isWorking = false
            return destination
        } catch {
            report(error, operation: "Download \(app.displayName) APK")
            transfer = nil
            isWorking = false
            return nil
        }
    }

    private func installSplitPackage(_ archive: URL, packageName: String, removedExistingApp: Bool, on device: AndroidDevice) async {
        isWorking = true
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("ADBDeck-\(UUID().uuidString)", isDirectory: true)
        transfer = TransferStatus(title: "Installing \(archive.deletingPathExtension().lastPathComponent)", detail: "Opening app package", fraction: 0.05)
        statusMessage = "Installing \(archive.lastPathComponent)…"
        do {
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: workspace) }
            try await validateArchivePaths(archive)
            try await runLocal("/usr/bin/ditto", ["-x", "-k", archive.path, workspace.path])
            let isAPKM = archive.pathExtension.lowercased() == "apkm"
            let manifest: AppBackup.Manifest
            if isAPKM {
                let names = try APKM.apkNames(in: workspace)
                manifest = AppBackup.Manifest(formatVersion: 1, packageName: packageName,
                                              displayName: APKM.displayName(in: workspace, fallback: packageName), files: names)
            } else {
                let manifestURL = workspace.appendingPathComponent(AppBackup.manifestName)
                guard FileManager.default.isReadableFile(atPath: manifestURL.path) else {
                    throw ADBError.commandFailed("This file is not an ADB Deck app package.")
                }
                manifest = try JSONDecoder().decode(AppBackup.Manifest.self, from: Data(contentsOf: manifestURL))
            }
            var apks = try AppBackup.apkURLs(for: manifest, in: workspace)
            if isAPKM {
                let densityOutput = try? await adb.run(["-s", device.serial, "shell", "wm", "density"])
                let selected = try APKM.selectedFiles(from: apks.map(\.lastPathComponent), supportedABIs: device.supportedABIs,
                                                      density: densityOutput.flatMap(APKM.density))
                let selectedNames = Set(selected)
                apks = apks.filter { selectedNames.contains($0.lastPathComponent) }
            }
            transfer = TransferStatus(title: "Installing \(manifest.displayName)", detail: "Sending \(apks.count) APK components to \(device.name)", fraction: 0.2)
            let output = try await adb.runStreaming(["-s", device.serial, "install-multiple", "-r"] + apks.map(\.path), progress: progressHandler(from: 0.2, to: 1))
            try InstallOutput.requireSuccess(output, removedExistingApp: removedExistingApp)
            try await verifyInstalled(packageName, on: device)
            transfer?.fraction = 1
            statusMessage = "Installed \(manifest.displayName)"
            await loadApps()
        } catch {
            report(installationError(error, removedExistingApp: removedExistingApp), operation: "Install \(archive.lastPathComponent)")
        }
        try? await Task.sleep(for: .milliseconds(450))
        transfer = nil
        isWorking = false
    }

    private func availableURL(named name: String, extension fileExtension: String, in directory: URL) -> URL {
        let first = directory.appendingPathComponent(name).appendingPathExtension(fileExtension)
        guard FileManager.default.fileExists(atPath: first.path) else { return first }
        for number in 2...999 {
            let candidate = directory.appendingPathComponent("\(name) \(number)").appendingPathExtension(fileExtension)
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return directory.appendingPathComponent("\(name) \(UUID().uuidString)").appendingPathExtension(fileExtension)
    }

    private func runLocal(_ executable: String, _ arguments: [String]) async throws {
        _ = try await runLocalOutput(executable, arguments)
    }

    private func runLocalOutput(_ executable: String, _ arguments: [String]) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            let pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw ADBError.commandFailed(output.nilIfEmpty ?? "Could not create or open the app package.")
            }
            return output
        }.value
    }

    func uninstall(_ app: DeviceApp) async {
        guard let device = selectedDevice else { return }
        let ownsActivity = beginActivity("Removing \(app.displayName)", detail: "From \(device.name)")
        _ = withAnimation(.smooth) { removingApps.insert(app.packageName) }
        defer {
            endActivity(ownsActivity)
            _ = withAnimation(.smooth) { removingApps.remove(app.packageName) }
        }
        do {
            _ = try await adb.run(["-s", device.serial, "uninstall", app.packageName])
            try? await Task.sleep(for: .milliseconds(450))
            withAnimation(.smooth) { apps.removeAll { $0.packageName == app.packageName } }
            statusMessage = "Removed \(app.displayName)"
            await loadApps()
        } catch { report(error, operation: "Remove \(app.displayName)") }
    }

    func launch(_ app: DeviceApp) async {
        guard let device = selectedDevice else { return }
        let ownsActivity = beginActivity("Opening \(app.displayName)", detail: "On \(device.name)")
        defer { endActivity(ownsActivity) }
        do {
            _ = try await adb.run(["-s", device.serial, "shell", "monkey -p \(app.packageName) -c android.intent.category.LAUNCHER 1"])
            statusMessage = "Opened \(app.displayName)"
            try? await Task.sleep(for: .milliseconds(250))
            await loadActivity()
        } catch { report(error, operation: "Open \(app.displayName)") }
    }

    func loadActivity() async {
        guard let device = selectedDevice, device.adbState.isUsable else {
            foregroundPackage = nil
            recentPackages = []
            return
        }
        guard !isLoadingActivity else { return }
        isLoadingActivity = true
        defer { isLoadingActivity = false }
        do {
            async let currentTask = adb.run(["-s", device.serial, "shell", "dumpsys activity activities"])
            async let recentTask = adb.run(["-s", device.serial, "shell", "dumpsys activity recents"])
            let (currentOutput, recentOutput) = try await (currentTask, recentTask)
            guard selectedDevice?.id == device.id else { return }
            let installed = Set(apps.map(\.packageName))
            let current = ActivityParser.foreground(currentOutput).flatMap { installed.contains($0) ? $0 : nil }
            let recent = ActivityParser.recents(recentOutput).filter { installed.contains($0) && $0 != current }
            withAnimation(.smooth) {
                foregroundPackage = current
                recentPackages = recent
            }
            statusMessage = current.map { "\(DeviceApp(packageName: $0, isSystem: false).displayName) is open" } ?? "No managed app is in front"
        } catch {
            report(error, operation: "Read device activity")
        }
    }

    func backgroundCurrentApp() async {
        guard let device = selectedDevice, device.adbState.isUsable else { return }
        let ownsActivity = beginActivity("Backgrounding app", detail: device.name)
        defer { endActivity(ownsActivity) }
        do {
            _ = try await adb.run(["-s", device.serial, "shell", "input keyevent KEYCODE_HOME"])
            try? await Task.sleep(for: .milliseconds(250))
            await loadActivity()
            statusMessage = "Moved the current app to the background"
        } catch {
            report(error, operation: "Background current app")
        }
    }

    func forceQuit(_ app: DeviceApp) async {
        guard let device = selectedDevice, device.adbState.isUsable else { return }
        let ownsActivity = beginActivity("Force quitting \(app.displayName)", detail: device.name)
        defer { endActivity(ownsActivity) }
        do {
            _ = try await adb.run(["-s", device.serial, "shell", "am force-stop \(RemoteFiles.shellQuote(app.packageName))"])
            try? await Task.sleep(for: .milliseconds(250))
            await loadActivity()
            statusMessage = "Force quit \(app.displayName)"
        } catch {
            report(error, operation: "Force quit \(app.displayName)")
        }
    }

    func loadLaunchers() async {
        guard let device = selectedDevice, device.adbState.isUsable else {
            launchers = []
            currentLauncher = nil
            return
        }
        guard !isLoadingLaunchers else { return }
        isLoadingLaunchers = true
        defer { isLoadingLaunchers = false }
        do {
            let intent = "-a android.intent.action.MAIN -c android.intent.category.HOME"
            async let choicesTask = adb.run(["-s", device.serial, "shell", "cmd package query-activities --brief --components --query-flags 0x200 \(intent)"])
            async let currentTask = adb.run(["-s", device.serial, "shell", "cmd package resolve-activity --brief --components \(intent)"])
            let (choicesOutput, currentOutput) = try await (choicesTask, currentTask)
            guard selectedDevice?.id == device.id else { return }
            let current = LauncherParser.components(currentOutput).first
            launchers = LauncherParser.components(choicesOutput)
                .map { DeviceLauncher(component: $0, name: LauncherParser.name(for: $0, apps: apps)) }
                .sorted {
                    if ($0.component == current) != ($1.component == current) { return $0.component == current }
                    if $0.isFallback != $1.isFallback { return !$0.isFallback }
                    return $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }
            currentLauncher = current
            launcherPackages = Set(launchers.map(\.packageName))
            await loadPersistentLauncherRedirect(on: device)
            statusMessage = "Found \(launchers.filter { !$0.isFallback }.count) launcher\(launchers.filter { !$0.isFallback }.count == 1 ? "" : "s")"
        } catch { report(error, operation: "Detect launchers") }
    }

    func setDefaultLauncher(_ launcher: DeviceLauncher) async {
        guard let device = selectedDevice, device.adbState.isUsable else { return }
        guard launchers.contains(launcher), !launcher.isFallback else {
            report(ADBError.commandFailed("Android recovery and starter activities cannot be selected as the everyday launcher."), operation: "Change launcher")
            return
        }
        let ownsActivity = beginActivity("Changing launcher", detail: launcher.name, fraction: 0.2)
        defer { endActivity(ownsActivity) }
        do {
            let output = try await adb.run(["-s", device.serial, "shell", "cmd package set-home-activity --user 0 \(RemoteFiles.shellQuote(launcher.component))"])
            transfer?.fraction = 0.7
            try? await Task.sleep(for: .milliseconds(500))
            let intent = "-a android.intent.action.MAIN -c android.intent.category.HOME"
            let resolved = try await adb.run(["-s", device.serial, "shell", "cmd package resolve-activity --brief --components \(intent)"])
            let actual = LauncherParser.components(resolved).first
            guard actual == launcher.component else {
                let note = device.kind == .fireTV ? "Fire OS refused the default-home change. Amazon firmware may lock Fire TV Home; ADB Deck did not disable protected system packages." : "Android kept \(actual ?? "an unknown launcher") as the default."
                throw ADBError.commandFailed("\(note)\n\nRequested: \(launcher.component)\nDevice response: \(output.isEmpty ? "No response" : output)")
            }
            transfer?.fraction = 0.9
            _ = try await adb.run(["-s", device.serial, "shell", "input keyevent KEYCODE_HOME"])
            currentLauncher = launcher.component
            transfer?.fraction = 1
            statusMessage = "\(launcher.name) is now the default launcher"
        } catch { report(error, operation: "Use \(launcher.name)") }
    }

    func enablePersistentLauncherRedirect(_ launcher: DeviceLauncher) async {
        guard let device = selectedDevice, device.adbState.isUsable, device.kind.supportsPersistentHome,
              launchers.contains(launcher), !launcher.isFallback else { return }
        launcherOperationComponent = launcher.component
        let ownsActivity = beginActivity("Enabling persistent Home", detail: launcher.name, fraction: 0.1)
        defer {
            launcherOperationComponent = nil
            endActivity(ownsActivity)
        }
        var rollbackHelper = false
        do {
            let packageDump = try await adb.run(["-s", device.serial, "shell", "dumpsys package \(RemoteFiles.shellQuote(launcher.packageName))"])
            if LauncherCompatibility.requiresGooglePlayLicense(packageDump) {
                let vending = try await adb.run(["-s", device.serial, "shell", "pm list packages com.android.vending"])
                guard vending.contains("package:com.android.vending") else {
                    throw ADBError.commandFailed("\(launcher.name) requires Google Play licensing, but Fire OS has no Google Play licensing service. Forcing it as Home would leave the device on its license-error screen. Use a direct Fire TV-compatible launcher build instead.")
                }
            }
            guard let helper = Bundle.main.url(forResource: "ADBDeckFireTVHelper", withExtension: "apk") else {
                throw ADBError.commandFailed("The persistent Home helper is missing from this ADB Deck build.")
            }
            transfer?.detail = "Installing the on-device Home helper"
            let installOutput = try await adb.runStreaming(["-s", device.serial, "install", "-r", helper.path], progress: progressHandler(from: 0.12, to: 0.55))
            try InstallOutput.requireSuccess(installOutput)
            try? await Task.sleep(for: .milliseconds(500))
            transfer?.fraction = 0.58
            let currentServices = try await adb.run(["-s", device.serial, "shell", "settings get secure enabled_accessibility_services"])
            let services = FireTVHomeHelper.accessibilityServices(currentServices, enabling: true)
            // Keep the first saved original: switching launchers twice must still restore the stock Home.
            let savedOriginal = try await adb.run(["-s", device.serial, "shell", "settings get secure \(FireTVHomeHelper.originalSetting)"])
            if FireTVHomeHelper.storedComponent(savedOriginal) == nil {
                let resolvedHome = try await adb.run(["-s", device.serial, "shell", "cmd package resolve-activity --brief --components -a android.intent.action.MAIN -c android.intent.category.HOME"])
                if let original = currentLauncher ?? LauncherParser.components(resolvedHome).first,
                   !original.hasPrefix(launcher.packageName + "/"), !original.hasPrefix(FireTVHomeHelper.packageName + "/") {
                    _ = try await adb.run(["-s", device.serial, "shell", "settings put secure \(FireTVHomeHelper.originalSetting) \(RemoteFiles.shellQuote(original))"])
                }
            }
            rollbackHelper = true
            _ = try await adb.run(["-s", device.serial, "shell", "settings put secure \(FireTVHomeHelper.componentSetting) \(RemoteFiles.shellQuote(launcher.component))"])
            _ = try await adb.run(["-s", device.serial, "shell", "settings put secure \(FireTVHomeHelper.enabledSetting) 1"])
            _ = try await adb.run(["-s", device.serial, "shell", "settings put secure enabled_accessibility_services \(RemoteFiles.shellQuote(services))"])
            _ = try await adb.run(["-s", device.serial, "shell", "settings put secure accessibility_enabled 1"])
            var helperIsBound = false
            for _ in 0..<12 {
                let accessibility = try await adb.run(["-s", device.serial, "shell", "dumpsys accessibility"])
                if accessibility.contains("label=ADB Deck Home redirect") {
                    helperIsBound = true
                    break
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard helperIsBound else {
                throw ADBError.commandFailed("Android installed the Home helper but did not start its accessibility service. The helper was disabled and the original Home app was restored.")
            }
            _ = try? await adb.run(["-s", device.serial, "shell", "dumpsys deviceidle whitelist +\(FireTVHomeHelper.packageName)"])
            _ = try? await adb.run(["-s", device.serial, "shell", "cmd package set-home-activity --user 0 \(RemoteFiles.shellQuote(launcher.component))"])
            transfer?.fraction = 0.78
            _ = try await adb.run(["-s", device.serial, "shell", "input keyevent KEYCODE_HOME"])
            try? await Task.sleep(for: .milliseconds(900))
            let activity = try await adb.run(["-s", device.serial, "shell", "dumpsys activity activities"])
            guard ActivityParser.foreground(activity) == launcher.packageName else {
                throw ADBError.commandFailed("The on-device helper could not redirect Home to \(launcher.name). The helper was disabled and the original Home app was restored.")
            }
            launcherRedirect = LauncherRedirect(deviceID: device.id, serial: device.serial, launcher: launcher)
            transfer?.fraction = 1
            statusMessage = "\(launcher.name) will persist as Home without this Mac"
        } catch {
            // Any failure once the helper is being configured (including a timed-out command) restores Home exactly once.
            if rollbackHelper { await disablePersistentLauncherRedirect(on: device) }
            report(error, operation: "Enable persistent \(launcher.name)")
        }
    }

    func disablePersistentLauncherRedirect() async {
        guard let redirect = launcherRedirect,
              let device = devices.first(where: { $0.id == redirect.deviceID }) else { return }
        launcherOperationComponent = redirect.launcher.component
        let ownsActivity = beginActivity("Restoring Home", detail: redirect.launcher.name, fraction: 0.2)
        defer {
            launcherOperationComponent = nil
            endActivity(ownsActivity)
        }
        await disablePersistentLauncherRedirect(on: device)
        transfer?.fraction = 1
        launcherRedirect = nil
        statusMessage = "Restored the original Home app"
    }

    private func disablePersistentLauncherRedirect(on device: AndroidDevice) async {
        let currentServices = (try? await adb.run(["-s", device.serial, "shell", "settings get secure enabled_accessibility_services"])) ?? ""
        let original = FireTVHomeHelper.storedComponent((try? await adb.run(["-s", device.serial, "shell", "settings get secure \(FireTVHomeHelper.originalSetting)"])) ?? "")
        let services = FireTVHomeHelper.accessibilityServices(currentServices, enabling: false)
        _ = try? await adb.run(["-s", device.serial, "shell", "settings put secure \(FireTVHomeHelper.enabledSetting) 0"])
        if services.isEmpty {
            _ = try? await adb.run(["-s", device.serial, "shell", "settings delete secure enabled_accessibility_services"])
            _ = try? await adb.run(["-s", device.serial, "shell", "settings put secure accessibility_enabled 0"])
        } else {
            _ = try? await adb.run(["-s", device.serial, "shell", "settings put secure enabled_accessibility_services \(RemoteFiles.shellQuote(services))"])
        }
        _ = try? await adb.run(["-s", device.serial, "shell", "am force-stop \(FireTVHomeHelper.packageName)"])
        let fallback = device.kind == .fireTV ? "com.amazon.tv.launcher/.ui.HomeActivity_vNext" : nil
        if let home = original ?? fallback {
            _ = try? await adb.run(["-s", device.serial, "shell", "cmd package set-home-activity --user 0 \(RemoteFiles.shellQuote(home))"])
        }
        _ = try? await adb.run(["-s", device.serial, "shell", "settings delete secure \(FireTVHomeHelper.componentSetting)"])
        _ = try? await adb.run(["-s", device.serial, "shell", "settings delete secure \(FireTVHomeHelper.originalSetting)"])
        _ = try? await adb.run(["-s", device.serial, "shell", "input keyevent KEYCODE_HOME"])
    }

    private func loadPersistentLauncherRedirect(on device: AndroidDevice) async {
        guard device.kind.supportsPersistentHome else { launcherRedirect = nil; return }
        async let enabledTask = try? adb.run(["-s", device.serial, "shell", "settings get secure \(FireTVHomeHelper.enabledSetting)"])
        async let componentTask = try? adb.run(["-s", device.serial, "shell", "settings get secure \(FireTVHomeHelper.componentSetting)"])
        async let servicesTask = try? adb.run(["-s", device.serial, "shell", "settings get secure enabled_accessibility_services"])
        let (enabled, component, services) = await (enabledTask, componentTask, servicesTask)
        let selected = component?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard enabled?.trimmingCharacters(in: .whitespacesAndNewlines) == "1",
              services?.contains(FireTVHomeHelper.service) == true,
              let selected, let launcher = launchers.first(where: { $0.component == selected }) else {
            launcherRedirect = nil
            return
        }
        launcherRedirect = LauncherRedirect(deviceID: device.id, serial: device.serial, launcher: launcher)
    }

    func loadFiles(at path: String? = nil) async {
        guard let device = selectedDevice, device.adbState.isUsable else { files = []; return }
        let target = path ?? currentPath
        guard target.hasPrefix("/"), !target.contains("\n") else { statusMessage = "Invalid device path"; return }
        currentPath = target
        currentPathAccess = .checking
        files = []
        folderSizeRequestID = UUID()
        isLoadingFolderSizes = false
        let ownsActivity = beginActivity("Opening folder", detail: target)
        defer { endActivity(ownsActivity) }
        do {
            let quoted = RemoteFiles.shellQuote(target)
            let command = "if [ ! -r \(quoted) ]; then echo 'Permission denied' >&2; exit 1; fi; ls -la \(quoted)/ || exit $?; if [ -w \(quoted) ]; then echo '__ADBDECK_ACCESS__:rw'; else echo '__ADBDECK_ACCESS__:ro'; fi"
            let output = try await adb.run(["-s", device.serial, "shell", command])
            guard selectedDevice?.id == device.id, currentPath == target else { return }
            currentPathAccess = output.contains("__ADBDECK_ACCESS__:rw") ? .readWrite : .readOnly
            withAnimation(.smooth) { files = RemoteFiles.parse(output, in: target) }
            statusMessage = "Loaded \(files.count) item\(files.count == 1 ? "" : "s")"
            let folders = files.filter { $0.isDirectory }.map(\.path)
            if !folders.isEmpty, RemoteFiles.shouldMeasureFolderSizes(in: target) {
                let requestID = UUID()
                folderSizeRequestID = requestID
                Task { await loadFolderSizes(folders, for: device, at: target, requestID: requestID) }
            }
        } catch {
            if selectedDevice?.id == device.id, currentPath == target {
                let details = error.localizedDescription.lowercased()
                let denied = details.contains("permission denied") || details.contains("access denied")
                currentPathAccess = denied ? .denied : .unavailable
                if denied {
                    statusMessage = "Android protects \(RemoteFiles.locationName(for: target))"
                    return
                }
            }
            report(error, operation: "Browse \(target)")
        }
    }

    private func loadFolderSizes(_ folders: [String], for device: AndroidDevice, at path: String, requestID: UUID) async {
        guard folderSizeRequestID == requestID else { return }
        isLoadingFolderSizes = true
        defer {
            if folderSizeRequestID == requestID { isLoadingFolderSizes = false }
        }
        let arguments = folders.map(RemoteFiles.shellQuote).joined(separator: " ")
        guard let output = try? await adb.run(["-s", device.serial, "shell", "timeout 8 du -sk \(arguments) 2>/dev/null; true"]),
              folderSizeRequestID == requestID,
              selectedDevice?.id == device.id,
              currentPath == path else { return }
        let sizes = RemoteFiles.directorySizes(output)
        withAnimation(.smooth) {
            files = files.map { file in
                var updated = file
                updated.measuredSize = sizes[file.path]
                return updated
            }
        }
    }

    func createFolder(named name: String) async {
        guard RemoteFiles.validName(name) else { statusMessage = "Enter a valid folder name"; return }
        await mutateFiles("mkdir \(RemoteFiles.shellQuote(RemoteFiles.joined(currentPath, name)))", success: "Created \(name)")
    }

    func rename(_ file: RemoteFile, to name: String) async {
        guard RemoteFiles.validName(name) else { statusMessage = "Enter a valid name"; return }
        let destination = RemoteFiles.joined(RemoteFiles.parent(of: file.path), name)
        await moveOrCopy(file, to: destination, operation: .move)
    }

    func delete(_ file: RemoteFile) async {
        guard !RemoteFiles.protectedRoots.contains(file.path) else { statusMessage = "ADB Deck will not remove a device storage root"; return }
        await mutateFiles("rm -rf \(RemoteFiles.shellQuote(file.path))", success: "Removed \(file.name)")
    }

    func putOnClipboard(_ file: RemoteFile, operation: RemoteClipboard.Operation) {
        fileClipboard = RemoteClipboard(file: file, operation: operation)
        statusMessage = "\(operation.rawValue) \(file.name), then open a destination and paste"
    }

    func pasteFiles() async {
        guard let item = fileClipboard else { return }
        let destination = RemoteFiles.joined(currentPath, item.file.name)
        if await moveOrCopy(item.file, to: destination, operation: item.operation), item.operation == .move {
            fileClipboard = nil
        }
    }

    func upload(_ urls: [URL]) {
        guard !isWorking, !isRefreshing, !urls.isEmpty, let device = selectedDevice, device.adbState.isUsable,
              currentPathAccess == .readWrite else { return }
        let destination = currentPath
        isWorking = true
        isUploading = true
        isCancellingUpload = false
        lastError = nil
        transfer = TransferStatus(title: "Preparing upload", detail: "Checking files for \(device.name) · \(destination)", fraction: nil)
        uploadTask = Task { await performUpload(urls, to: destination, on: device) }
    }

    func cancelUpload() {
        guard isUploading else { return }
        isCancellingUpload = true
        transfer?.detail = "Cancelling and removing the incomplete upload…"
        uploadTask?.cancel()
        uploadProcess?.cancel()
    }

    private func performUpload(_ urls: [URL], to destination: String, on device: AndroidDevice) async {
        let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
        var staging: String?
        var completed = 0
        defer {
            scoped.forEach { $0.stopAccessingSecurityScopedResource() }
            uploadProcess = nil
            uploadTask = nil
            transfer = nil
            isUploading = false
            isCancellingUpload = false
            isWorking = false
        }
        do {
            let items = try await Task.detached(priority: .userInitiated) { try UploadItem.prepare(urls) }.value
            try Task.checkCancellation()
            var total: Int64 = 0
            for item in items {
                let sum = total.addingReportingOverflow(item.bytes)
                guard !sum.overflow else { throw ADBError.commandFailed("The selected files are too large to measure.") }
                total = sum.partialValue
            }
            let quotedDestination = RemoteFiles.shellQuote(destination)
            let capacityOutput = try await adb.run(["-s", device.serial, "shell", "timeout 10 df -k \(quotedDestination)"])
            guard let capacity = StorageParser.capacity(capacityOutput) else {
                throw ADBError.commandFailed("Cannot verify free space in \(destination). Reconnect the device and retry.")
            }
            let fs = (try? await adb.run(["-s", device.serial, "shell", "timeout 10 stat -f -c %T \(quotedDestination)"]))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            try UploadItem.validateCapacity(total: total, largestFile: items.map(\.largestFile).max() ?? 0, free: capacity.free, fileSystem: fs)
            // Check every name before sending anything. Existing files are never overwritten implicitly.
            for item in items {
                try Task.checkCancellation()
                let target = RemoteFiles.shellQuote(RemoteFiles.joined(destination, item.url.lastPathComponent))
                _ = try await adb.run(["-s", device.serial, "shell", "if [ -e \(target) ] || [ -L \(target) ]; then echo 'Destination already exists. Rename the local file or choose another folder.' >&2; exit 1; fi"])
            }
            guard let binary = ADBClient.binaryURL else { throw ADBError.binaryMissing }
            let started = Date()
            var completedBytes: Int64 = 0
            for (index, item) in items.enumerated() {
                try Task.checkCancellation()
                let temporary = RemoteFiles.joined(destination, ".adbdeck-upload-\(UUID().uuidString)")
                _ = try await adb.run(["-s", device.serial, "shell", "mkdir \(RemoteFiles.shellQuote(temporary))"])
                staging = temporary
                let remote = RemoteFiles.joined(temporary, item.url.lastPathComponent)
                let runner = UploadProcess()
                uploadProcess = runner
                let offset = completedBytes
                let totalBytes = total
                let title = "Uploading \(index + 1) of \(items.count) · \(item.url.lastPathComponent)"
                transfer = TransferStatus(title: title, detail: "To \(device.name) · \(destination)", fraction: total > 0 ? Double(offset) / Double(total) : nil)
                statusMessage = title
                try Task.checkCancellation()
                try await runner.run(binary: binary, arguments: ["-s", device.serial, "push", item.url.path, remote]) { [weak self] fraction in
                    Task { @MainActor [weak self] in
                        guard let self, self.uploadProcess === runner, !self.isCancellingUpload else { return }
                        let sent = offset + Int64(Double(item.bytes) * min(1, max(0, fraction)))
                        let elapsed = max(0.1, Date().timeIntervalSince(started))
                        let rate = Double(sent) / elapsed
                        let format: (Int64) -> String = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
                        self.transfer?.fraction = totalBytes > 0 ? min(0.99, Double(sent) / Double(totalBytes)) : nil
                        self.transfer?.detail = "≈ \(format(sent)) of \(format(totalBytes)) · \(format(Int64(rate)))/s · \(device.name)"
                    }
                }
                uploadProcess = nil
                try Task.checkCancellation()
                transfer?.detail = "Verifying \(item.url.lastPathComponent)…"
                if !item.isDirectory {
                    let size = try await adb.run(["-s", device.serial, "shell", "timeout 10 stat -c %s \(RemoteFiles.shellQuote(remote))"])
                    guard Int64(size.trimmingCharacters(in: .whitespacesAndNewlines)) == item.bytes else {
                        throw ADBError.commandFailed("Uploaded size does not match \(item.url.lastPathComponent). The incomplete file was not published. Retry with an unchanged local file.")
                    }
                }
                try Task.checkCancellation()
                let source = RemoteFiles.shellQuote(remote)
                let target = RemoteFiles.shellQuote(RemoteFiles.joined(destination, item.url.lastPathComponent))
                _ = try await adb.run(["-s", device.serial, "shell", "if [ -e \(target) ] || [ -L \(target) ]; then echo 'Destination already exists' >&2; exit 1; fi; mv -n -T \(source) \(target) && [ ! -e \(source) ]"])
                completed += 1
                completedBytes += item.bytes
                _ = try await adb.run(["-s", device.serial, "shell", "rmdir \(RemoteFiles.shellQuote(temporary))"])
                staging = nil
            }
            transfer?.fraction = 1
            transfer?.detail = "Uploaded \(completed) item\(completed == 1 ? "" : "s") to \(device.name)"
            statusMessage = transfer?.detail ?? "Upload complete"
        } catch {
            var cleanupDetails = ""
            if let temporary = staging {
                do {
                    // Cleanup must outlive cancellation of the transfer task.
                    _ = try await Task.detached { [adb] in
                        try await adb.run(["-s", device.serial, "shell", "timeout 10 rm -rf \(RemoteFiles.shellQuote(temporary))"])
                    }.value
                } catch {
                    cleanupDetails = "\n\nCould not remove \(temporary) on \(device.name). Reconnect and delete this temporary folder.\n\(error.localizedDescription)"
                }
            }
            statusMessage = "\(error is CancellationError ? "Upload cancelled" : "Upload stopped") · \(completed) item(s) completed"
            if !(error is CancellationError) || !cleanupDetails.isEmpty {
                lastError = OperationFailure(operation: "Upload to \(device.name)", details: "\(completed) item(s) completed before this error.\n\n\(error.localizedDescription)\(cleanupDetails)", device: device)
            }
        }
        let outcome = statusMessage
        await Task { @MainActor in
            if selectedDevice?.id == device.id, currentPath == destination {
                transfer?.detail = "Refreshing destination…"
                await loadFiles(at: destination)
                if let output = try? await adb.run(["-s", device.serial, "shell", "timeout 10 df -k /data"]),
                   selectedDevice?.id == device.id,
                   let fresh = StorageParser.capacity(output, appBytes: storage?.apps ?? 0) { storage = fresh }
            }
        }.value
        statusMessage = outcome
    }

    func download(_ file: RemoteFile, to directory: URL) async -> URL? {
        guard let device = selectedDevice, device.adbState.isUsable else { return nil }
        let destination = directory.appendingPathComponent(file.name)
        isWorking = true
        transfer = TransferStatus(title: "Downloading \(file.name)", detail: "To \(directory.path)", fraction: nil)
        statusMessage = "Downloading \(file.name)…"
        do {
            _ = try await adb.runStreaming(["-s", device.serial, "pull", file.path, destination.path], progress: progressHandler(from: 0, to: 1))
            transfer?.fraction = 1
            statusMessage = "Saved \(file.name)"
            try? await Task.sleep(for: .milliseconds(350))
            transfer = nil
            isWorking = false
            return destination
        } catch {
            report(error, operation: "Download \(file.name)")
            transfer = nil
            isWorking = false
            return nil
        }
    }

    @discardableResult
    private func moveOrCopy(_ file: RemoteFile, to destination: String, operation: RemoteClipboard.Operation) async -> Bool {
        guard file.path != destination else { statusMessage = "Source and destination are the same"; return false }
        let source = RemoteFiles.shellQuote(file.path)
        let target = RemoteFiles.shellQuote(destination)
        let command = "if [ -e \(target) ]; then echo 'Destination already exists' >&2; exit 1; fi; \(operation == .copy ? "cp -R" : "mv") \(source) \(target)"
        return await mutateFiles(command, success: "\(operation == .copy ? "Copied" : "Moved") \(file.name)")
    }

    @discardableResult
    private func mutateFiles(_ command: String, success: String) async -> Bool {
        guard let device = selectedDevice, device.adbState.isUsable else { return false }
        let ownsActivity = beginActivity(success, detail: "On \(device.name)")
        defer { endActivity(ownsActivity) }
        do {
            _ = try await adb.run(["-s", device.serial, "shell", command])
            statusMessage = success
            await loadFiles()
            await loadStorage()
        } catch {
            report(error, operation: success)
            return false
        }
        return true
    }

    private func enrichWithADB(_ device: inout AndroidDevice, reportFailure: Bool = true) async {
        device.connectionError = nil
        do {
            let serial = device.serial
            var list = ADBDeviceList.parse(try await adb.run(["devices", "-l"]))
            if device.transportSerial == nil,
               !list.contains(where: { $0.serial == serial && $0.adbState != .offline }) {
                if list.contains(where: { $0.serial == serial && $0.adbState == .offline }) {
                    _ = try await adb.runStreaming(["disconnect", serial], timeout: 15)
                }
                do { _ = try await adb.connect(serial) }
                catch {
                    list = ADBDeviceList.parse((try? await adb.run(["devices", "-l"])) ?? "")
                    guard list.contains(where: { $0.serial == serial && $0.adbState != .offline }) else { throw error }
                }
                list = ADBDeviceList.parse(try await adb.run(["devices", "-l"]))
            }
            guard let transport = list.first(where: { $0.serial == serial }) else {
                device.adbState = .offline
                return
            }
            device.adbState = transport.adbState
            guard transport.adbState.isUsable else {
                if transport.adbState == .unauthorized { statusMessage = "Approve ADB on \(device.name)" }
                return
            }
            device.adbState = .connected
            device.isAndroidLikely = true
            let props = try await adb.run(["-s", serial, "shell", "printf '%s|%s|%s|%s|%s|%s|%s' \"$(getprop ro.product.manufacturer)\" \"$(getprop ro.product.model)\" \"$(getprop ro.product.device)\" \"$(getprop ro.product.cpu.abilist | grep . || getprop ro.product.cpu.abi)\" \"$(getprop ro.build.version.release)\" \"$(getprop ro.build.version.sdk)\" \"$(getprop ro.build.characteristics)\""])
            let parts = props.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            if parts.count == 7 {
                device.manufacturer = parts[0].isEmpty ? device.manufacturer : parts[0]
                device.model = parts[1].isEmpty ? device.model : parts[1]
                device.name = parts[1].isEmpty ? device.name : parts[1]
                device.supportedABIs = parts[3].nilIfEmpty
                device.androidVersion = parts[4].nilIfEmpty
                device.apiLevel = parts[5].nilIfEmpty
                device.androidCharacteristics = parts[6].nilIfEmpty
                rememberIdentity(device)
            }
        } catch {
            device.adbState = .offline
            device.connectionError = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            if reportFailure { report(error, operation: "Connect to \(device.id)") }
        }
    }

    private func report(_ error: Error, operation: String) {
        guard !(error is CancellationError) else { return }
        let details = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        lastError = OperationFailure(operation: operation, details: details.isEmpty ? "The operation failed without an error message." : details, device: selectedDevice)
        statusMessage = "\(operation) failed"
    }

    private func verifyInstalled(_ packageName: String, on device: AndroidDevice) async throws {
        let output = try await adb.run(["-s", device.serial, "shell", "pm", "path", packageName])
        guard output.split(separator: "\n").contains(where: {
            let line = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return line.hasPrefix("package:") && line.hasSuffix(".apk")
        }) else {
            throw ADBError.commandFailed("Android reported success, but \(packageName) could not be found on the device afterward.\n\nDevice response:\n\(output.nilIfEmpty ?? "No package path returned.")")
        }
    }

    private func installationError(_ error: Error, removedExistingApp: Bool) -> Error {
        let message = error.localizedDescription
        if !message.contains("Device response:"), message.lowercased().contains("install_") {
            return ADBError.commandFailed(InstallOutput.details(for: message, removedExistingApp: removedExistingApp))
        }
        guard removedExistingApp, !message.contains("already removed") else { return error }
        return ADBError.commandFailed("\(message)\n\nThe previous app and its local data were already removed.")
    }

    private func packages(on device: AndroidDevice, system: Bool) async throws -> [DeviceApp] {
        let flag = system ? "-s" : "-3"
        let output = try await adb.run(["-s", device.serial, "shell", "pm list packages \(flag)"])
        return output.split(separator: "\n").compactMap { line in
            guard line.hasPrefix("package:") else { return nil }
            return DeviceApp(packageName: String(line.dropFirst(8)), isSystem: system)
        }
    }

    private func storageSnapshot(on device: AndroidDevice, apps listedApps: [DeviceApp]) async throws -> (device: DeviceStorage, apps: [String: AppStorage]) {
        let serial = device.serial
        async let capacityTask = adb.run(["-s", serial, "shell", "df -k /data"])
        async let statsTask = try? adb.run(["-s", serial, "shell", "dumpsys diskstats"])
        let (capacityOutput, statsOutput) = try await (capacityTask, statsTask)
        var appStorage = StorageParser.appStorage(statsOutput ?? "")
        let missing = listedApps.filter { !$0.isSystem && appStorage[$0.packageName] == nil }.map(\.packageName)
        if !missing.isEmpty {
            let commands = missing.map {
                let package = RemoteFiles.shellQuote($0)
                return "du -sk $(pm path \(package) | cut -d: -f2) 2>/dev/null | awk -v p=\(package) '{s+=$1} END {if(s) print p \"\\t\" s*1024}'"
            }
            let boundedCommand = "timeout 8 sh -c \(RemoteFiles.shellQuote(commands.joined(separator: "; ")))"
            if let output = try? await adb.run(["-s", serial, "shell", boundedCommand]) {
                appStorage.merge(StorageParser.apkStorage(output)) { current, _ in current }
            }
        }
        guard let capacity = StorageParser.capacity(capacityOutput, appBytes: appStorage.values.reduce(0) { $0 + $1.total }) else {
            throw ADBError.commandFailed("Android returned an unsupported storage report.\n\n\(capacityOutput)")
        }
        return (capacity, appStorage)
    }

    private func progressHandler(from start: Double, to end: Double) -> @Sendable (Double) -> Void {
        { [weak self] value in
            Task { @MainActor [weak self] in
                let next = start + min(max(value, 0), 1) * (end - start)
                if let current = self?.transfer?.fraction, current > next { return }
                self?.transfer?.fraction = next
            }
        }
    }

    @discardableResult
    private func beginActivity(_ title: String, detail: String, fraction: Double? = nil) -> Bool {
        isWorking = true
        statusMessage = "\(title)…"
        guard transfer == nil else { return false }
        withAnimation(.smooth) { transfer = TransferStatus(title: title, detail: detail, fraction: fraction) }
        return true
    }

    private func endActivity(_ owned: Bool) {
        guard owned else { return }
        withAnimation(.smooth) { transfer = nil }
        isWorking = false
    }

    private func estimateBrand(from name: String?, macAddress: String? = nil) -> String {
        let text = name?.lowercased() ?? ""
        if text.contains("xiaomi") || text.hasPrefix("mi ") { return "Xiaomi" }
        if text.contains("fire") { return "Amazon" }
        if text.contains("onn") { return "onn." }
        if text.contains("chromecast") || text.contains("google") { return "Google" }
        if macAddress?.uppercased().hasPrefix("C0:95:CF") == true { return "Amazon" }
        return "Unknown"
    }

    private func applyRememberedIdentity(to device: inout AndroidDevice) {
        guard let mac = device.macAddress,
              let identity = UserDefaults.standard.dictionary(forKey: "ADBDeck.device.\(mac.lowercased())") as? [String: String] else { return }
        if let manufacturer = identity["manufacturer"] { device.manufacturer = manufacturer }
        if let model = identity["model"] { device.model = model }
        if device.name.hasPrefix("Device ") || device.name == device.serial || device.name == device.id {
            device.name = identity["name"] ?? device.model
            if device.name == device.serial || device.name == device.id { device.name = device.model }
        }
        device.androidCharacteristics = identity["characteristics"] ?? device.androidCharacteristics
    }

    private func rememberIdentity(_ device: AndroidDevice) {
        guard let mac = device.macAddress, device.manufacturer != "Unknown" else { return }
        UserDefaults.standard.set([
            "manufacturer": device.manufacturer,
            "model": device.model,
            "name": device.name,
            "characteristics": device.androidCharacteristics ?? ""
        ], forKey: "ADBDeck.device.\(mac.lowercased())")
    }
}
