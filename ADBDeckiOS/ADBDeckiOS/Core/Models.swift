import Foundation
import Network
import SwiftUI

// MARK: - Endpoint

struct ADBEndpoint: Hashable, Codable, Sendable {
    let host: String
    let port: UInt16
    var id: String { port == 5555 ? host : "\(host):\(port)" }

    init(host: String, port: UInt16 = 5555) {
        self.host = host
        self.port = port
    }

    init?(_ address: String, defaultPort: UInt16 = 5555) {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count) else { return nil }
        let host = String(parts[0]).lowercased()
        var port = defaultPort
        if parts.count == 2 {
            guard let parsed = UInt16(parts[1]), parsed > 0 else { return nil }
            port = parsed
        }
        if host.allSatisfy({ $0.isNumber || $0 == "." }) {
            guard IPv4Address(host) != nil else { return nil }
        } else {
            guard !host.isEmpty, host.utf8.count <= 253,
                  host.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." }) else { return nil }
        }
        self.host = host
        self.port = port
    }
}

// MARK: - Device

enum ConnectionState: Equatable, Sendable {
    case discovered      // port open, not connected yet
    case connecting
    case awaitingApproval
    case connected
    case offline(String?)

    var label: String {
        switch self {
        case .discovered: "Tap to connect"
        case .connecting: "Connecting…"
        case .awaitingApproval: "Allow on device"
        case .connected: "Connected"
        case .offline(let reason): reason == nil ? "Offline" : "Unavailable"
        }
    }

    var color: Color {
        switch self {
        case .connected: .green
        case .connecting, .awaitingApproval: .orange
        case .discovered: .blue
        case .offline: .secondary
        }
    }
}

enum DeviceKind: Sendable, Equatable {
    case fireTV, television, phone, tablet, automotive, watch, android

    var supportsPersistentHome: Bool { self == .fireTV || self == .television }
    var isTV: Bool { self == .fireTV || self == .television }

    var symbol: String {
        switch self {
        case .fireTV: "flame.fill"
        case .television: "tv.fill"
        case .phone: "iphone"
        case .tablet: "ipad"
        case .automotive: "car.fill"
        case .watch: "applewatch"
        case .android: "display"
        }
    }

    var color: Color {
        switch self {
        case .fireTV: .orange
        case .television: .blue
        case .phone: .teal
        case .tablet: .cyan
        case .automotive: .indigo
        case .watch: .mint
        case .android: .green
        }
    }
}

/// A remembered or discovered Android device.
struct DeviceRecord: Identifiable, Hashable, Codable, Sendable {
    var endpoint: ADBEndpoint
    var name: String
    var manufacturer: String = ""
    var model: String = ""
    var androidVersion: String?
    var apiLevel: String?
    var abis: String?
    var characteristics: String?
    var castName: String?
    var authorized = false
    var lastSeen: Date?

    var id: String { endpoint.id }

    var displayName: String { castName ?? (name.isEmpty ? endpoint.host : name) }

    var subtitle: String {
        let values = [manufacturer, model].filter { !$0.isEmpty }
        if values.count == 2, model.lowercased().hasPrefix(manufacturer.lowercased()) { return model }
        return values.isEmpty ? endpoint.id : values.joined(separator: " · ")
    }

    var kind: DeviceKind {
        let text = "\(name) \(manufacturer) \(model) \(castName ?? "")".lowercased()
        let traits = characteristics?.lowercased() ?? ""
        if model.uppercased().hasPrefix("AFT") || text.contains("fire tv") { return .fireTV }
        if traits.contains("automotive") { return .automotive }
        if traits.contains("watch") { return .watch }
        if traits.contains("tablet") { return .tablet }
        if traits.contains("phone") { return .phone }
        if manufacturer.lowercased() == "amazon" { return .fireTV }
        if traits.contains("tv") || text.contains("tv") || text.contains("chromecast") || text.contains("shield") || text.contains("onn") || castName != nil { return .television }
        return .android
    }

    var typeLabel: String {
        let text = "\(name) \(manufacturer) \(model)".lowercased()
        switch kind {
        case .fireTV: return "Fire TV"
        case .phone: return "Android Phone"
        case .tablet: return "Android Tablet"
        case .watch: return "Wear OS"
        case .automotive: return "Android Automotive"
        case .android: return "Android Device"
        case .television:
            if text.contains("onn") { return "onn. Google TV" }
            if text.contains("xiaomi") || text.contains("mi tv") { return "Xiaomi TV" }
            if text.contains("nvidia") || text.contains("shield") { return "NVIDIA Shield" }
            if text.contains("chromecast") || manufacturer.lowercased() == "google" { return "Google TV" }
            if text.contains("sony") || text.contains("bravia") { return "Sony Google TV" }
            if text.contains("tcl") { return "TCL Google TV" }
            if text.contains("hisense") { return "Hisense TV" }
            if text.contains("philips") { return "Philips Android TV" }
            return "Android TV"
        }
    }

    var architectureLabel: String? {
        guard let primary = abis?.split(separator: ",").first.map(String.init) else { return nil }
        return switch primary {
        case "arm64-v8a": "ARM64 (64-bit)"
        case "armeabi-v7a": "ARMv7 (32-bit)"
        case "x86_64": "x86_64"
        default: primary
        }
    }
}

// MARK: - Health

struct DeviceStorage: Equatable, Sendable {
    let total: Int64
    let used: Int64
    let free: Int64
    var usedFraction: Double { total > 0 ? min(max(Double(used) / Double(total), 0), 1) : 0 }
    var isLow: Bool { total > 0 && Double(free) / Double(total) < 0.15 }

    static func parse(df output: String) -> DeviceStorage? {
        guard let line = output.split(separator: "\n").last(where: { $0.first == "/" }) else { return nil }
        let fields = line.split(whereSeparator: \.isWhitespace)
        guard fields.count >= 4, let total = Int64(fields[1]), let used = Int64(fields[2]), let free = Int64(fields[3]) else { return nil }
        return DeviceStorage(total: total * 1024, used: used * 1024, free: free * 1024)
    }
}

struct CPUTicks: Equatable, Sendable {
    let total: Int64
    let idle: Int64
}

struct DevicePerformance: Equatable, Sendable {
    var cpuFraction: Double?
    let memoryTotal: Int64
    let memoryUsed: Int64
    let ticks: CPUTicks
    var memoryFraction: Double { memoryTotal > 0 ? Double(memoryUsed) / Double(memoryTotal) : 0 }

    static func parse(_ output: String, previous: CPUTicks?) -> DevicePerformance? {
        let lines = output.split(separator: "\n")
        guard let cpuLine = lines.first(where: { $0.hasPrefix("cpu ") }) else { return nil }
        let values = cpuLine.split(whereSeparator: \.isWhitespace).dropFirst().prefix(8).compactMap { Int64($0) }
        func memory(_ name: String) -> Int64? {
            lines.first { $0.hasPrefix(name) }?.split(whereSeparator: \.isWhitespace).dropFirst().first.flatMap { Int64($0) }
        }
        guard values.count >= 5, let total = memory("MemTotal:"), total > 0 else { return nil }
        let available = memory("MemAvailable:") ?? ["MemFree:", "Buffers:", "Cached:"].compactMap(memory).reduce(0, +)
        let ticks = CPUTicks(total: values.reduce(0, +), idle: values[3] + values[4])
        var cpu: Double?
        if let previous, ticks.total > previous.total {
            let delta = Double(ticks.total - previous.total)
            cpu = min(max((delta - Double(ticks.idle - previous.idle)) / delta, 0), 1)
        }
        return DevicePerformance(cpuFraction: cpu, memoryTotal: total * 1024,
                                 memoryUsed: max(total - min(max(available, 0), total), 0) * 1024, ticks: ticks)
    }
}

enum PowerState: String, Sendable {
    case awake = "Awake", asleep = "Asleep", dozing = "Dozing", unknown = "Unknown"

    static func parse(_ output: String) -> PowerState {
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

enum PowerAction: String, CaseIterable, Identifiable, Sendable {
    case sleep, wake, restart, recovery, bootloader, download, shutdown

    var id: Self { self }
    var title: String {
        switch self {
        case .sleep: "Sleep"
        case .wake: "Wake"
        case .restart: "Restart"
        case .recovery: "Restart to Recovery"
        case .bootloader: "Restart to Bootloader"
        case .download: "Restart to Download Mode"
        case .shutdown: "Shut Down"
        }
    }
    var symbol: String {
        switch self {
        case .sleep: "moon.zzz.fill"
        case .wake: "sun.max.fill"
        case .restart: "arrow.clockwise"
        case .recovery: "cross.case.fill"
        case .bootloader: "terminal.fill"
        case .download: "arrow.down.to.line"
        case .shutdown: "power"
        }
    }
    var disconnects: Bool { ![.sleep, .wake].contains(self) }

    /// Download Mode is Samsung-only; everything else works on any Android device.
    static func available(for device: DeviceRecord) -> [PowerAction] {
        allCases.filter { $0 != .download || device.manufacturer.lowercased().contains("samsung") }
    }
    var warning: String {
        switch self {
        case .restart: "The device disconnects while Android restarts."
        case .recovery: "The device restarts into Recovery. A remote may not work there."
        case .bootloader: "The device restarts into its bootloader. A USB cable may be needed to continue."
        case .download: "The Samsung device restarts into Download Mode. A USB cable is needed to leave it."
        case .shutdown: "The device turns off and can't be started again over the network."
        case .sleep, .wake: ""
        }
    }
}

struct CleanupResult: Identifiable, Equatable {
    let id = UUID()
    let storageRecovered: Int64?
    let memoryReleased: Int64?
    let appsStopped: Int
}

// MARK: - Apps

struct DeviceApp: Identifiable, Hashable, Sendable {
    let packageName: String
    let isSystem: Bool
    var isEnabled = true
    var storage: AppStorage?
    var installedAt: Date?
    var updatedAt: Date?
    var id: String { packageName }

    private static let knownNames = [
        "com.amazon.firetv.youtube": "YouTube", "com.google.android.youtube.tv": "YouTube",
        "com.disney.disneyplus": "Disney+", "com.netflix.ninja": "Netflix", "com.netflix.mediaclient": "Netflix",
        "com.spotify.tv.android": "Spotify", "com.stremio.one": "Stremio", "org.smarttube.stable": "SmartTube",
        "org.xbmc.kodi": "Kodi", "com.plexapp.android": "Plex", "tv.twitch.android.app": "Twitch",
        "com.amazon.avod.thirdpartyclient": "Prime Video", "com.hbo.hbonow": "Max",
        "com.spocky.projengmenu": "Projectivy Launcher", "me.efesser.flauncher": "FLauncher",
        "com.wolf.firelauncher": "Wolf Launcher", "ca.dstudio.atvlauncher.free": "ATV Launcher",
        "com.teslacoilsw.launcher": "Nova Launcher", "com.google.android.apps.tv.launcherx": "Google TV Home",
        "com.amazon.tv.launcher": "Fire TV Home", "com.android.vending": "Google Play Store",
        "com.termux": "Termux", "org.videolan.vlc": "VLC", "com.mxtech.videoplayer.ad": "MX Player"
    ]

    var displayName: String {
        if let name = Self.knownNames[packageName] { return name }
        return packageName.split(separator: ".").last.map(String.init)?.replacingOccurrences(of: "_", with: " ").capitalized ?? packageName
    }

    var symbol: String {
        let value = packageName.lowercased()
        if ["launcher", "home"].contains(where: value.contains) { return "square.grid.2x2.fill" }
        if ["youtube", "netflix", "video", "twitch", "stremio", "disney", "prime", "plex", "kodi", "vlc", "player", "hbo", "avod"].contains(where: value.contains) { return "play.rectangle.fill" }
        if ["spotify", "music", "audio"].contains(where: value.contains) { return "music.note" }
        if ["vpn", "security"].contains(where: value.contains) { return "lock.shield.fill" }
        if ["browser", "chrome", "firefox"].contains(where: value.contains) { return "globe" }
        if ["download", "loader"].contains(where: value.contains) { return "arrow.down.circle.fill" }
        if ["game", "geforce"].contains(where: value.contains) { return "gamecontroller.fill" }
        if ["settings", "tools", "adb"].contains(where: value.contains) { return "wrench.and.screwdriver.fill" }
        return isSystem ? "gearshape.2.fill" : "app.fill"
    }

    var tint: Color {
        let palette: [Color] = [.blue, .purple, .pink, .orange, .teal, .indigo, .green, .red, .cyan, .mint]
        let hash = packageName.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0x7fff_ffff }
        return isSystem ? .gray : palette[hash % palette.count]
    }
}

struct AppPermission: Identifiable, Hashable, Sendable {
    let name: String
    let granted: Bool
    var id: String { name }
    var shortName: String {
        (name.split(separator: ".").last.map(String.init) ?? name).replacingOccurrences(of: "_", with: " ").capitalized
    }
}

struct AppInspection: Equatable, Sendable {
    let version: AppVersion
    let minSDK: String?
    let targetSDK: String?
    let installedAt: String?
    let isStopped: Bool
    let permissions: [AppPermission]

    static func parse(_ output: String) -> AppInspection {
        var minSDK: String?, targetSDK: String?, installed: String?
        var isStopped = false
        var inUserZero = false, inRuntime = false
        var permissions: [AppPermission] = []
        func token(_ name: String, _ line: String) -> String? {
            line.split(whereSeparator: \.isWhitespace).first { $0.hasPrefix("\(name)=") }.map { String($0.dropFirst(name.count + 1)) }
        }
        for raw in output.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if minSDK == nil, line.contains("versionCode=") {
                minSDK = token("minSdk", line)
                targetSDK = token("targetSdk", line)
            }
            if installed == nil, line.hasPrefix("firstInstallTime=") { installed = String(line.dropFirst(17)) }
            if line.hasPrefix("User 0:") {
                inUserZero = true; inRuntime = false
                isStopped = line.contains("stopped=true")
                continue
            }
            if inUserZero, line.hasPrefix("User "), !line.hasPrefix("User 0:") { break }
            if inUserZero, line == "runtime permissions:" { inRuntime = true; continue }
            if inRuntime, line.hasPrefix("android.permission."), let separator = line.range(of: ": granted=") {
                permissions.append(AppPermission(name: String(line[..<separator.lowerBound]), granted: line[separator.upperBound...].hasPrefix("true")))
            }
        }
        return AppInspection(version: AppVersion.parse(dumpsys: output), minSDK: minSDK, targetSDK: targetSDK,
                             installedAt: installed, isStopped: isStopped, permissions: permissions.sorted { $0.shortName < $1.shortName })
    }
}

enum AppSafety {
    static let protectedPackages: Set<String> = [
        "android", "com.android.systemui", "com.android.settings", "com.android.shell",
        "com.android.providers.settings", "com.android.permissioncontroller",
        "com.google.android.permissioncontroller", "com.google.android.packageinstaller",
        HomeHelper.packageName
    ]

    static func disableReason(for package: String, currentLauncherPackage: String?) -> String? {
        if protectedPackages.contains(package) { return "Android needs this package to run." }
        if currentLauncherPackage == package { return "Choose another Home launcher before disabling the current one." }
        return nil
    }
}

struct AppStorage: Hashable, Sendable {
    let code: Int64
    let data: Int64
    let cache: Int64
    var isEstimate = false
    var total: Int64 { code + data + cache }
}

enum AppSort: String, CaseIterable, Identifiable, Sendable {
    case name = "Name", size = "Size", installed = "Recently Installed", updated = "Recently Updated"
    var id: Self { self }
    var symbol: String {
        switch self {
        case .name: "textformat"
        case .size: "internaldrive"
        case .installed: "calendar.badge.plus"
        case .updated: "arrow.triangle.2.circlepath"
        }
    }

    func sorted(_ apps: [DeviceApp]) -> [DeviceApp] {
        apps.sorted { lhs, rhs in
            switch self {
            case .name: break
            case .size where lhs.storage?.total != rhs.storage?.total: return (lhs.storage?.total ?? -1) > (rhs.storage?.total ?? -1)
            case .installed where lhs.installedAt != rhs.installedAt: return (lhs.installedAt ?? .distantPast) > (rhs.installedAt ?? .distantPast)
            case .updated where lhs.updatedAt != rhs.updatedAt: return (lhs.updatedAt ?? .distantPast) > (rhs.updatedAt ?? .distantPast)
            default: break
            }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }
}

enum AppStorageParser {
    /// Parses `dumpsys diskstats` (Package Names / App Sizes / App Data Sizes / Cache Sizes JSON arrays).
    static func diskstats(_ output: String) -> [String: AppStorage] {
        func line(_ prefix: String) -> Data? {
            output.split(separator: "\n").first { $0.hasPrefix(prefix) }
                .map { Data($0.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces).utf8) }
        }
        guard let names = line("Package Names:").flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String] }),
              let code = line("App Sizes:").flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [NSNumber] }),
              let data = line("App Data Sizes:").flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [NSNumber] }),
              let cache = line("Cache Sizes:").flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [NSNumber] }) else { return [:] }
        let count = min(names.count, code.count, data.count, cache.count)
        var result: [String: AppStorage] = [:]
        for index in 0..<count {
            result[names[index]] = AppStorage(code: code[index].int64Value, data: data[index].int64Value, cache: cache[index].int64Value)
        }
        return result
    }

    /// Parses `<package>\t<bytes>` lines (APK size fallback when diskstats lacks an app).
    static func apkSizes(_ output: String) -> [String: AppStorage] {
        var result: [String: AppStorage] = [:]
        for line in output.split(separator: "\n") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            if fields.count == 2, let bytes = Int64(fields[1]), bytes > 0 {
                result[String(fields[0])] = AppStorage(code: bytes, data: 0, cache: 0, isEstimate: true)
            }
        }
        return result
    }

    /// Parses `firstInstallTime=` / `lastUpdateTime=` from `dumpsys package packages`.
    static func dates(_ output: String) -> [String: (installed: Date?, updated: Date?)] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var result: [String: (installed: Date?, updated: Date?)] = [:]
        var package: String?
        for raw in output.split(separator: "\n") {
            let line = String(raw)
            if line.hasPrefix("  Package ["), let end = line.firstIndex(of: "]") {
                package = String(line[line.index(line.startIndex, offsetBy: 11)..<end])
                continue
            }
            guard let package else { continue }
            let field = line.trimmingCharacters(in: .whitespaces)
            if field.hasPrefix("firstInstallTime="), let date = formatter.date(from: String(field.dropFirst(17))) {
                result[package, default: (nil, nil)].installed = max(result[package]?.installed ?? .distantPast, date)
            } else if field.hasPrefix("lastUpdateTime="), let date = formatter.date(from: String(field.dropFirst(15))) {
                result[package, default: (nil, nil)].updated = max(result[package]?.updated ?? .distantPast, date)
            }
        }
        return result
    }
}

struct MediaSessionInfo: Equatable, Sendable {
    let packageName: String
    let state: String
    let title: String?
    var isPlaying: Bool { state == "Playing" }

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
                let value = String(line[range.upperBound...].split(separator: ",", maxSplits: 1).first ?? "")
                title = value.isEmpty ? nil : value
            }
        }
        return MediaSessionInfo(packageName: package, state: state, title: title)
    }
}

enum ActivityParser {
    private static let recent = try! NSRegularExpression(pattern: #"(?:A=\d+:|I=)([A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z0-9_]+)+)"#)

    static func recents(_ output: String, limit: Int = 12) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for line in output.split(separator: "\n") where line.contains("Recent #") {
            let text = String(line)
            guard let match = recent.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range(at: 1), in: text) else { continue }
            let package = String(text[range])
            if seen.insert(package).inserted { result.append(package) }
            if result.count == limit { break }
        }
        return result
    }

    private static let current = try! NSRegularExpression(pattern: #"([A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z0-9_]+)+)/"#)

    static func foreground(_ output: String) -> String? {
        for line in output.split(separator: "\n") where line.contains("ResumedActivity") {
            let text = String(line)
            if let match = current.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               let range = Range(match.range(at: 1), in: text) { return String(text[range]) }
        }
        return nil
    }
}

// MARK: - Launchers

struct DeviceLauncher: Identifiable, Hashable, Sendable {
    let component: String
    let name: String
    var id: String { component }
    var packageName: String { String(component.split(separator: "/", maxSplits: 1).first ?? "") }
    var isFallback: Bool {
        let value = component.lowercased()
        return value.contains("fallbackhome") || value.contains("recoveryactivity") || value.contains("firehomestarter")
    }
    var isStock: Bool {
        packageName.hasPrefix("com.amazon.") || packageName == "com.google.android.apps.tv.launcherx" || packageName == "com.google.android.tvlauncher"
    }
}

enum LauncherParser {
    private static let pattern = try! NSRegularExpression(pattern: #"([A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z0-9_]+)+/[A-Za-z0-9_.$]+)"#)
    static let homeIntent = "-a android.intent.action.MAIN -c android.intent.category.HOME"

    static func components(_ output: String) -> [String] {
        var seen = Set<String>()
        return output.split(separator: "\n").compactMap { line in
            let text = String(line)
            guard let match = pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range(at: 1), in: text) else { return nil }
            let value = String(text[range])
            return seen.insert(value).inserted ? value : nil
        }
    }
}

/// On-device accessibility helper that keeps a custom launcher as Home on Fire TV / Google TV.
enum HomeHelper {
    static let packageName = "com.andi.adbdeck.helper"
    static let service = "\(packageName)/\(packageName).HomeRedirectService"
    static let enabledSetting = "adbdeck_launcher_enabled"
    static let componentSetting = "adbdeck_launcher_component"
    static let originalSetting = "adbdeck_original_launcher_component"

    static func accessibilityServices(_ current: String, enabling: Bool) -> String {
        var services = current.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ":").map(String.init).filter { !$0.isEmpty && $0 != "null" && $0 != service }
        if enabling { services.append(service) }
        return services.joined(separator: ":")
    }
}

// MARK: - Files

struct RemoteFile: Identifiable, Hashable, Sendable {
    let name: String
    let path: String
    let size: Int64
    let modified: String
    let isDirectory: Bool
    let isLink: Bool
    var folderSize: Int64?
    var id: String { path }

    var symbol: String {
        if isDirectory { return "folder.fill" }
        let ext = (name as NSString).pathExtension.lowercased()
        if ["jpg", "jpeg", "png", "gif", "webp", "heic"].contains(ext) { return "photo.fill" }
        if ["mp4", "mkv", "avi", "mov", "webm"].contains(ext) { return "film.fill" }
        if ["mp3", "m4a", "wav", "flac", "ogg"].contains(ext) { return "music.note" }
        if ["apk", "apkm", "apks", "xapk"].contains(ext) { return "shippingbox.fill" }
        if ["zip", "rar", "7z", "tar", "gz"].contains(ext) { return "archivebox.fill" }
        return "doc.fill"
    }

    static func join(_ directory: String, _ name: String) -> String {
        directory == "/" ? "/\(name)" : "\(directory.hasSuffix("/") ? String(directory.dropLast()) : directory)/\(name)"
    }

    static func parent(of path: String) -> String {
        guard path != "/" else { return "/" }
        let parent = (path as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\n")
    }

    /// Parses toybox `ls -la` output.
    static func parse(_ output: String, in directory: String) -> [RemoteFile] {
        output.split(separator: "\n").compactMap { raw in
            let fields = raw.split(maxSplits: 7, whereSeparator: \.isWhitespace)
            guard fields.count == 8, let type = fields[0].first, "dl-".contains(type) else { return nil }
            var name = String(fields[7])
            let isLink = type == "l"
            if isLink, let arrow = name.range(of: " -> ") { name = String(name[..<arrow.lowerBound]) }
            guard name != ".", name != ".." else { return nil }
            return RemoteFile(name: name, path: join(directory, name), size: Int64(fields[4]) ?? 0,
                              modified: "\(fields[5]) \(fields[6])", isDirectory: type == "d" || isLink, isLink: isLink)
        }.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}

enum FolderAccess: Equatable, Sendable {
    case unknown, readWrite, readOnly, denied
    var label: String {
        switch self {
        case .unknown: "Checking access"
        case .readWrite: "Read & write"
        case .readOnly: "Read only"
        case .denied: "Access denied"
        }
    }
    var symbol: String {
        switch self {
        case .unknown: "ellipsis.circle"
        case .readWrite: "lock.open.fill"
        case .readOnly: "lock.fill"
        case .denied: "exclamationmark.lock.fill"
        }
    }
}

struct FileClipboard: Equatable, Sendable {
    enum Operation: String, Sendable { case copy = "Copy", move = "Move" }
    let file: RemoteFile
    let operation: Operation
}

/// Folder shortcuts shown in the Files screen.
enum FileLocation: String, CaseIterable, Identifiable {
    case storage = "/sdcard", downloads = "/sdcard/Download", movies = "/sdcard/Movies", media = "/sdcard/Android/media"
    case appData = "/sdcard/Android/data", temp = "/data/local/tmp", root = "/"
    var id: Self { self }
    var title: String {
        switch self {
        case .storage: "Internal Storage"
        case .downloads: "Downloads"
        case .movies: "Movies"
        case .media: "Android Media"
        case .appData: "App Data"
        case .temp: "ADB Temporary Files"
        case .root: "System Root"
        }
    }
    var symbol: String {
        switch self {
        case .storage: "internaldrive"
        case .downloads: "arrow.down.circle"
        case .movies: "film"
        case .media: "photo.on.rectangle"
        case .appData: "shippingbox"
        case .temp: "hammer"
        case .root: "externaldrive.badge.exclamationmark"
        }
    }
}

// MARK: - Remote input

enum RemoteKey: String, CaseIterable, Sendable {
    case up = "KEYCODE_DPAD_UP", down = "KEYCODE_DPAD_DOWN", left = "KEYCODE_DPAD_LEFT", right = "KEYCODE_DPAD_RIGHT"
    case select = "KEYCODE_DPAD_CENTER", back = "KEYCODE_BACK", home = "KEYCODE_HOME", menu = "KEYCODE_MENU"
    case playPause = "KEYCODE_MEDIA_PLAY_PAUSE", rewind = "KEYCODE_MEDIA_REWIND", forward = "KEYCODE_MEDIA_FAST_FORWARD"
    case volumeUp = "KEYCODE_VOLUME_UP", volumeDown = "KEYCODE_VOLUME_DOWN", mute = "KEYCODE_VOLUME_MUTE"
    case power = "KEYCODE_POWER", recents = "KEYCODE_APP_SWITCH", search = "KEYCODE_SEARCH", settings = "KEYCODE_SETTINGS"
}

enum TextInput {
    static func command(for text: String) throws -> String {
        guard !text.isEmpty else { throw ADBError.commandFailed("Enter text to send.") }
        guard text.count <= 500 else { throw ADBError.commandFailed("Send up to 500 characters at a time.") }
        guard text.unicodeScalars.allSatisfy({ $0 == "\n" || (0x20...0x7e).contains($0.value) }) else {
            throw ADBError.commandFailed("ADB text input supports plain keyboard characters only (no emoji or accents).")
        }
        var commands: [String] = []
        var chunk = ""
        func flush() {
            guard !chunk.isEmpty else { return }
            commands.append("input text \(Shell.quote(chunk))")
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

extension Int64 {
    var bytes: String { ByteCountFormatter.string(fromByteCount: self, countStyle: .file) }
}
