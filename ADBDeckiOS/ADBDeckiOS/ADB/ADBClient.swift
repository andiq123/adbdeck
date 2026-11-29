import Foundation

/// High-level ADB operations on top of one authenticated connection.
struct ADBClient: Sendable {
    let connection: ADBConnection

    // MARK: Shell

    /// Runs a shell command (`adb shell "<command>"`) and returns its combined output.
    @discardableResult
    func shell(_ command: String, timeout: Double = 30) async throws -> String {
        String(decoding: try await run(service: "shell:\(command)", timeout: timeout), as: UTF8.self)
    }

    /// Runs a command without a PTY so binary output (e.g. `screencap -p`) is not mangled.
    func exec(_ command: String, timeout: Double = 30) async throws -> Data {
        try await run(service: "exec:\(command)", timeout: timeout)
    }

    func reboot(_ target: String = "") async throws {
        let stream = try await connection.open("reboot:\(target)")
        defer { Task { await stream.close() } }
        _ = try? await withTimeout(5, action: "Reboot", onTimeout: { stream.didClose() }) { try await stream.readToEnd() }
    }

    private func run(service: String, timeout: Double) async throws -> Data {
        let stream = try await connection.open(service)
        defer { Task { await stream.close() } }
        return try await withTimeout(timeout, action: "Device command",
                                     onTimeout: { stream.didClose(error: ADBError.timedOut("Device command")) }) {
            try await stream.readToEnd()
        }
    }

    // MARK: Sync (push / pull)

    /// Streams a local file to the device without loading it into memory.
    func push(_ local: URL, to remote: String, mode: Int = 0o644, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        let handle = try FileHandle(forReadingFrom: local)
        defer { try? handle.close() }
        let total = Int64((try? local.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) ?? 0)

        let stream = try await connection.open("sync:")
        defer { Task { await stream.close() } }
        try await stream.write(SyncPacket.request("SEND", "\(remote),\(mode)"))

        var sent: Int64 = 0
        let chunkSize = 64 * 1024
        while true {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else { break }
            var packet = Data("DATA".utf8)
            packet.appendLE(UInt32(chunk.count))
            packet.append(chunk)
            try await stream.write(packet)
            sent += Int64(chunk.count)
            if total > 0 { progress?(Double(sent) / Double(total)) }
        }
        var done = Data("DONE".utf8)
        done.appendLE(UInt32(Date().timeIntervalSince1970))
        try await stream.write(done)

        let response = try await stream.read(exactly: 8)
        let id = String(decoding: response.prefix(4), as: UTF8.self)
        let length = Int(response.u32LE(at: 4))
        if id == "FAIL" {
            let message = String(decoding: try await stream.read(exactly: length), as: UTF8.self)
            throw ADBError.commandFailed("Upload failed: \(message)")
        }
        guard id == "OKAY" else { throw ADBError.protocolError("Unexpected sync response \(id).") }
        try? await stream.write(SyncPacket.request("QUIT", ""))
    }

    /// Downloads a device file to a local URL.
    func pull(_ remote: String, to local: URL, expectedSize: Int64? = nil, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        FileManager.default.createFile(atPath: local.path, contents: nil)
        let handle = try FileHandle(forWritingTo: local)
        defer { try? handle.close() }

        let stream = try await connection.open("sync:")
        defer { Task { await stream.close() } }
        try await stream.write(SyncPacket.request("RECV", remote))
        var received: Int64 = 0
        while true {
            try Task.checkCancellation()
            let header = try await stream.read(exactly: 8)
            let id = String(decoding: header.prefix(4), as: UTF8.self)
            let length = Int(header.u32LE(at: 4))
            switch id {
            case "DATA":
                let chunk = try await stream.read(exactly: length)
                try handle.write(contentsOf: chunk)
                received += Int64(length)
                if let expectedSize, expectedSize > 0 { progress?(Double(received) / Double(expectedSize)) }
            case "DONE":
                try? await stream.write(SyncPacket.request("QUIT", ""))
                return
            case "FAIL":
                let message = String(decoding: try await stream.read(exactly: length), as: UTF8.self)
                throw ADBError.commandFailed("Download failed: \(message)")
            default:
                throw ADBError.protocolError("Unexpected sync response \(id).")
            }
        }
    }

    // MARK: Package install

    /// Installs one APK: upload to /data/local/tmp, then `pm install`.
    func install(apk: URL, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        let remote = "/data/local/tmp/adbdeck-\(UUID().uuidString).apk"
        do {
            try await push(apk, to: remote, progress: { progress?($0 * 0.85) })
            progress?(0.9)
            let output = try await shell("pm install -r \(Shell.quote(remote))", timeout: 300)
            _ = try? await shell("rm -f \(Shell.quote(remote))")
            try InstallOutput.requireSuccess(output)
            progress?(1)
        } catch {
            _ = try? await shell("rm -f \(Shell.quote(remote))")
            throw error
        }
    }

    /// Installs split APKs with an install session (`pm install-create/-write/-commit`).
    func installMultiple(apks: [URL], progress: (@Sendable (Double) -> Void)? = nil) async throws {
        let folder = "/data/local/tmp/adbdeck-\(UUID().uuidString)"
        defer { Task { _ = try? await shell("rm -rf \(Shell.quote(folder))") } }
        _ = try await shell("mkdir -p \(Shell.quote(folder))")
        let sizes = apks.map { Int64((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        let total = max(sizes.reduce(0, +), 1)
        var uploaded: Int64 = 0
        var remotes: [String] = []
        for (index, apk) in apks.enumerated() {
            let remote = "\(folder)/\(index)-\(apk.lastPathComponent)"
            let base = uploaded
            try await push(apk, to: remote, progress: { fraction in
                progress?(Double(base + Int64(Double(sizes[index]) * fraction)) / Double(total) * 0.8)
            })
            uploaded += sizes[index]
            remotes.append(remote)
        }
        progress?(0.85)
        let create = try await shell("pm install-create -r -S \(total)")
        guard let open = create.firstIndex(of: "["), let close = create.firstIndex(of: "]"), open < close,
              let session = Int(create[create.index(after: open)..<close]) else {
            throw ADBError.commandFailed(InstallOutput.details(for: create))
        }
        do {
            for (index, remote) in remotes.enumerated() {
                let output = try await shell("pm install-write -S \(sizes[index]) \(session) split\(index).apk \(Shell.quote(remote))", timeout: 300)
                guard output.localizedCaseInsensitiveContains("success") else { throw ADBError.commandFailed(InstallOutput.details(for: output)) }
            }
            progress?(0.95)
            try InstallOutput.requireSuccess(try await shell("pm install-commit \(session)", timeout: 300))
        } catch {
            _ = try? await shell("pm install-abandon \(session)")
            throw error
        }
        progress?(1)
    }
}

enum SyncPacket {
    static func request(_ id: String, _ argument: String) -> Data {
        var data = Data(id.utf8)
        let bytes = Data(argument.utf8)
        data.appendLE(UInt32(bytes.count))
        data.append(bytes)
        return data
    }
}

enum Shell {
    static func quote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}

enum InstallOutput {
    static func requireSuccess(_ output: String) throws {
        let succeeded = output.split(whereSeparator: \.isNewline).contains {
            $0.trimmingCharacters(in: .whitespaces).localizedCaseInsensitiveCompare("Success") == .orderedSame
        }
        guard succeeded else { throw ADBError.commandFailed(details(for: output)) }
    }

    static func details(for output: String) -> String {
        let value = output.lowercased()
        let reason: String
        if value.contains("install_failed_insufficient_storage") {
            reason = "The device does not have enough free storage. Run Clean Up, then try again."
        } else if value.contains("install_failed_no_matching_abis") {
            reason = "This app does not support the device's processor architecture."
        } else if value.contains("install_failed_older_sdk") {
            reason = "This app requires a newer Android version than the device provides."
        } else if value.contains("install_failed_deprecated_sdk_version") {
            reason = "This app targets an outdated Android API that the device blocks. Get a newer version of the app."
        } else if value.contains("install_failed_missing_split") {
            reason = "This app is missing required split APKs. Install the full .apkm / .xapk bundle instead."
        } else if value.contains("install_failed_update_incompatible") {
            reason = "The installed app uses a different signature. Choose Replace to remove the old app first."
        } else if value.contains("install_failed_version_downgrade") {
            reason = "This package is older than the installed version. Choose Replace to downgrade."
        } else if value.contains("install_parse_failed") || value.contains("failed to parse") {
            reason = "Android could not read this package. It may be damaged or incomplete."
        } else if value.contains("install_failed_verification_failure") || value.contains("install_failed_user_restricted") {
            reason = "The device blocked the install. Allow installs from unknown sources / disable app verification on the device."
        } else {
            reason = "Android rejected the app package."
        }
        let response = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(reason)\n\nDevice response:\n\(response.isEmpty ? "No details returned." : response)"
    }
}
