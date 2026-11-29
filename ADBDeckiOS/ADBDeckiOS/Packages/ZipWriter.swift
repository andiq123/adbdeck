import Foundation

/// Writes an uncompressed (stored) ZIP. APKs are already compressed, so storing is fastest and smallest-effort.
/// Used for `.adbdeck` app clones, which the macOS ADB Deck can install too.
enum ZipWriter {
    static func write(_ files: [(name: String, url: URL)], to destination: URL) throws {
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        var directory = Data()
        var offset: UInt32 = 0
        for file in files {
            let name = Data(file.name.utf8)
            let (crc, size) = try checksum(file.url)
            guard size < UInt64(UInt32.max), UInt64(offset) + size < UInt64(UInt32.max) else {
                throw ADBError.commandFailed("App clones larger than 4 GB aren't supported.")
            }
            var local = Data()
            local.appendLE(0x0403_4b50)
            local.appendLE16(20); local.appendLE16(0x0800); local.appendLE16(0)   // version, UTF-8 flag, stored
            local.appendLE16(0); local.appendLE16(0x21)                            // time, date (1980-01-01)
            local.appendLE(crc); local.appendLE(UInt32(size)); local.appendLE(UInt32(size))
            local.appendLE16(UInt16(name.count)); local.appendLE16(0)
            local.append(name)
            try output.write(contentsOf: local)
            let input = try FileHandle(forReadingFrom: file.url)
            while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty { try output.write(contentsOf: chunk) }
            try input.close()

            directory.appendLE(0x0201_4b50)
            directory.appendLE16(20); directory.appendLE16(20); directory.appendLE16(0x0800); directory.appendLE16(0)
            directory.appendLE16(0); directory.appendLE16(0x21)
            directory.appendLE(crc); directory.appendLE(UInt32(size)); directory.appendLE(UInt32(size))
            directory.appendLE16(UInt16(name.count)); directory.appendLE16(0); directory.appendLE16(0)
            directory.appendLE16(0); directory.appendLE16(0); directory.appendLE(0)
            directory.appendLE(offset)
            directory.append(name)
            offset += UInt32(local.count) + UInt32(size)
        }
        var end = Data()
        end.appendLE(0x0605_4b50)
        end.appendLE16(0); end.appendLE16(0)
        end.appendLE16(UInt16(files.count)); end.appendLE16(UInt16(files.count))
        end.appendLE(UInt32(directory.count)); end.appendLE(offset)
        end.appendLE16(0)
        try output.write(contentsOf: directory + end)
    }

    private static let table: [UInt32] = (0..<256).map { index in
        (0..<8).reduce(UInt32(index)) { crc, _ in crc & 1 == 1 ? 0xEDB8_8320 ^ (crc >> 1) : crc >> 1 }
    }

    static func crc32(_ data: Data, seed: UInt32 = 0) -> UInt32 {
        var crc = ~seed
        for byte in data { crc = table[Int((crc ^ UInt32(byte)) & 0xff)] ^ (crc >> 8) }
        return ~crc
    }

    private static func checksum(_ url: URL) throws -> (UInt32, UInt64) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var crc: UInt32 = 0
        var size: UInt64 = 0
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            crc = crc32(chunk, seed: crc)
            size += UInt64(chunk.count)
        }
        return (crc, size)
    }
}

extension Data {
    mutating func appendLE16(_ value: UInt16) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
