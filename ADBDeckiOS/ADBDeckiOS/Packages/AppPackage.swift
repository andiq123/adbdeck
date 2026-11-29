import Foundation

struct AppVersion: Equatable, Sendable {
    let code: Int64?
    let name: String?

    var display: String {
        if let name, let code { return "\(name) (build \(code))" }
        if let name { return name }
        if let code { return "Build \(code)" }
        return "Unknown"
    }

    static func parse(dumpsys output: String) -> AppVersion {
        var code: Int64?
        var name: String?
        for line in output.split(separator: "\n") {
            let value = line.trimmingCharacters(in: .whitespaces)
            if code == nil, value.hasPrefix("versionCode=") {
                code = Int64(value.dropFirst(12).prefix { $0.isNumber })
            } else if name == nil, value.hasPrefix("versionName=") {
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

/// A package the user picked in Files, unpacked and ready to install.
struct AppPackage: Sendable {
    let sourceName: String
    let displayName: String
    let metadata: APKMetadata
    /// Every APK in the package; for a plain .apk this is just the file itself.
    let apks: [URL]
    let workspace: URL?

    var isSplit: Bool { apks.count > 1 }

    func cleanUp() {
        if let workspace { try? FileManager.default.removeItem(at: workspace) }
    }

    /// Picks the splits that match the device (ABI + screen density), like `bundletool`.
    func selectedAPKs(supportedABIs: String?, density: Int?) throws -> [URL] {
        guard apks.count > 1 else { return apks }
        let names = try SplitSelection.select(apks.map(\.lastPathComponent), supportedABIs: supportedABIs, density: density)
        let chosen = Set(names)
        return apks.filter { chosen.contains($0.lastPathComponent) }
    }

    static let supportedExtensions = ["apk", "apkm", "apks", "xapk", "adbdeck"]

    /// Copies the picked file into the sandbox and reads its manifest.
    static func open(_ picked: URL) throws -> AppPackage {
        let ext = picked.pathExtension.lowercased()
        guard supportedExtensions.contains(ext) else {
            throw ADBError.commandFailed("Choose an .apk, .apkm, .apks, .xapk or .adbdeck file.")
        }
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }

        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("ADBDeck-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        do {
            let local = workspace.appendingPathComponent(picked.lastPathComponent)
            try FileManager.default.copyItem(at: picked, to: local)
            let archive = try ZipArchive(url: local)

            if ext == "apk" {
                let metadata = try manifest(in: archive)
                return AppPackage(sourceName: picked.lastPathComponent, displayName: picked.deletingPathExtension().lastPathComponent,
                                  metadata: metadata, apks: [local], workspace: workspace)
            }

            let apkEntries = archive.entries.filter {
                $0.name.lowercased().hasSuffix(".apk") && !$0.name.contains("/") && !$0.name.hasPrefix(".")
            }
            guard !apkEntries.isEmpty, apkEntries.count <= 256 else {
                throw ADBError.commandFailed("\(picked.lastPathComponent) does not contain any APK files.")
            }
            let total = apkEntries.reduce(Int64(0)) { $0 + $1.uncompressedSize }
            guard total <= 4 * 1024 * 1024 * 1024 else { throw ADBError.commandFailed("The package expands beyond the 4 GB safety limit.") }

            let splitsFolder = workspace.appendingPathComponent("splits", isDirectory: true)
            try FileManager.default.createDirectory(at: splitsFolder, withIntermediateDirectories: true)
            var urls: [URL] = []
            for entry in apkEntries {
                let destination = splitsFolder.appendingPathComponent(entry.name)
                try archive.extract(entry, to: destination)
                urls.append(destination)
            }
            let bundleName = displayName(in: archive)
            try? FileManager.default.removeItem(at: local)

            // Base APK: "base.apk" (APKM/APKS) or "<package>.apk" (XAPK) — the one whose manifest has no split name.
            let baseURL = urls.first { $0.lastPathComponent == "base.apk" }
                ?? urls.first { !$0.lastPathComponent.lowercased().contains("config.") && !$0.lastPathComponent.lowercased().hasPrefix("split") }
                ?? urls[0]
            let metadata = try manifest(in: try ZipArchive(url: baseURL))
            for url in urls where url != baseURL {
                let split = try manifest(in: try ZipArchive(url: url))
                guard split.packageName == metadata.packageName else {
                    throw ADBError.commandFailed("\(url.lastPathComponent) belongs to a different app (\(split.packageName)).")
                }
            }
            let ordered = [baseURL] + urls.filter { $0 != baseURL }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            return AppPackage(sourceName: picked.lastPathComponent,
                              displayName: bundleName ?? picked.deletingPathExtension().lastPathComponent,
                              metadata: metadata, apks: ordered, workspace: workspace)
        } catch {
            try? FileManager.default.removeItem(at: workspace)
            throw error
        }
    }

    private static func manifest(in archive: ZipArchive) throws -> APKMetadata {
        guard let entry = archive.entry(named: "AndroidManifest.xml") else {
            throw ADBError.commandFailed("\(archive.url.lastPathComponent) has no AndroidManifest.xml.")
        }
        return try APKManifest.metadata(in: try archive.data(for: entry, limit: 8 * 1024 * 1024))
    }

    private static func displayName(in archive: ZipArchive) -> String? {
        for name in ["info.json", "manifest.json"] {
            guard let entry = archive.entry(named: name), let data = try? archive.data(for: entry, limit: 1024 * 1024),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if let value = (json["app_name"] ?? json["displayName"] ?? json["name"]) as? String, !value.isEmpty { return value }
        }
        return nil
    }
}

enum SplitSelection {
    private static let abis = ["arm64_v8a", "armeabi_v7a", "x86_64", "x86"]
    private static let densities = ["ldpi": 120, "mdpi": 160, "tvdpi": 213, "hdpi": 240, "xhdpi": 320, "xxhdpi": 480, "xxxhdpi": 640]

    /// Matches both APKM/APKS (`split_config.arm64_v8a.apk`) and XAPK (`config.arm64_v8a.apk`) naming.
    static func select(_ files: [String], supportedABIs: String?, density: Int?) throws -> [String] {
        func matches(_ name: String, _ token: String) -> Bool { name.lowercased().hasSuffix("config.\(token).apk") }
        let abiFiles = files.filter { name in abis.contains { matches(name, $0) } }
        var excluded = Set(abiFiles)
        if !abiFiles.isEmpty {
            let supported = supportedABIs?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "-", with: "_") } ?? []
            guard let token = supported.first(where: { abi in abiFiles.contains { matches($0, abi) } }),
                  let match = abiFiles.first(where: { matches($0, token) }) else {
                throw ADBError.commandFailed("This package has no APK for the device's processor (\(supportedABIs ?? "unknown")).")
            }
            excluded.remove(match)
        }
        let densityFiles = files.compactMap { name -> (String, Int)? in
            densities.first { matches(name, $0.key) }.map { (name, $0.value) }
        }
        excluded.formUnion(densityFiles.map(\.0))
        let target = density ?? 320
        if let chosen = densityFiles.min(by: {
            let lhs = abs($0.1 - target), rhs = abs($1.1 - target)
            return lhs != rhs ? lhs < rhs : $0.1 > $1.1
        }) {
            excluded.remove(chosen.0)
        }
        return files.filter { !excluded.contains($0) }
    }

    static func density(from output: String) -> Int? {
        output.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }.last
    }
}

/// Reads `package`, `versionCode` and `versionName` from a binary AndroidManifest.xml.
enum APKManifest {
    static func metadata(in data: Data) throws -> APKMetadata {
        let data = Data(data) // normalize indices to 0
        guard data.count > 8, data.u16LE(at: 0) == 0x0003 else { throw invalid }
        var offset = Int(data.u16LE(at: 2))
        var strings: [String] = []
        while offset + 8 <= data.count {
            let type = data.u16LE(at: offset)
            let headerSize = data.u16LE(at: offset + 2)
            let chunkSize = Int(data.u32LE(at: offset + 4))
            guard headerSize >= 8, chunkSize >= Int(headerSize), offset + chunkSize <= data.count else { throw invalid }
            if type == 0x0001 { strings = try stringPool(in: data, at: offset) }
            if type == 0x0102, !strings.isEmpty, offset + 36 <= data.count, string(in: data, at: offset + 20, pool: strings) == "manifest" {
                let attributeStart = Int(data.u16LE(at: offset + 24))
                let attributeSize = Int(data.u16LE(at: offset + 26))
                let attributeCount = Int(data.u16LE(at: offset + 28))
                guard attributeSize >= 20 else { throw invalid }
                let start = offset + 16 + attributeStart
                var packageName: String?
                var versionCode: Int64?
                var versionName: String?
                for index in 0..<attributeCount {
                    let attribute = start + index * attributeSize
                    guard attribute + 20 <= offset + chunkSize else { throw invalid }
                    guard let name = string(in: data, at: attribute + 4, pool: strings) else { continue }
                    let raw = string(in: data, at: attribute + 8, pool: strings)
                    let typed = data[attribute + 15] == 0x03 ? string(in: data, at: attribute + 16, pool: strings) : nil
                    switch name {
                    case "package": packageName = raw ?? typed
                    case "versionName": versionName = raw ?? typed
                    case "versionCode": versionCode = Int64(data.u32LE(at: attribute + 16))
                    default: break
                    }
                }
                guard let packageName, validPackageName(packageName) else { throw invalid }
                return APKMetadata(packageName: packageName, version: AppVersion(code: versionCode, name: versionName))
            }
            offset += chunkSize
        }
        throw invalid
    }

    static func validPackageName(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count > 1 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" } }
    }

    private static func string(in data: Data, at offset: Int, pool: [String]) -> String? {
        guard offset + 4 <= data.count else { return nil }
        let index = data.u32LE(at: offset)
        guard index != UInt32.max, Int(index) < pool.count else { return nil }
        return pool[Int(index)]
    }

    private static func stringPool(in data: Data, at offset: Int) throws -> [String] {
        guard offset + 28 <= data.count else { throw invalid }
        let headerSize = Int(data.u16LE(at: offset + 2))
        let count = Int(data.u32LE(at: offset + 8))
        let flags = data.u32LE(at: offset + 16)
        let stringsStart = Int(data.u32LE(at: offset + 20))
        guard headerSize >= 28, count < 1_000_000 else { throw invalid }
        let offsets = offset + headerSize
        let base = offset + stringsStart
        return try (0..<count).map { index in
            guard offsets + index * 4 + 4 <= data.count else { throw invalid }
            var cursor = base + Int(data.u32LE(at: offsets + index * 4))
            if flags & 0x100 != 0 {
                _ = try length8(data, &cursor)
                let length = try length8(data, &cursor)
                guard cursor + length <= data.count else { throw invalid }
                return String(decoding: data[cursor..<cursor + length], as: UTF8.self)
            }
            let length = try length16(data, &cursor)
            guard cursor + length * 2 <= data.count,
                  let value = String(data: data[cursor..<cursor + length * 2], encoding: .utf16LittleEndian) else { throw invalid }
            return value
        }
    }

    private static func length8(_ data: Data, _ cursor: inout Int) throws -> Int {
        guard cursor < data.count else { throw invalid }
        let first = Int(data[cursor]); cursor += 1
        guard first & 0x80 != 0 else { return first }
        guard cursor < data.count else { throw invalid }
        let value = (first & 0x7f) << 8 | Int(data[cursor]); cursor += 1
        return value
    }

    private static func length16(_ data: Data, _ cursor: inout Int) throws -> Int {
        guard cursor + 2 <= data.count else { throw invalid }
        let first = Int(data.u16LE(at: cursor)); cursor += 2
        guard first & 0x8000 != 0 else { return first }
        guard cursor + 2 <= data.count else { throw invalid }
        let second = Int(data.u16LE(at: cursor)); cursor += 2
        return (first & 0x7fff) << 16 | second
    }

    private static var invalid: ADBError { .commandFailed("The APK has an invalid or unreadable Android manifest.") }
}
