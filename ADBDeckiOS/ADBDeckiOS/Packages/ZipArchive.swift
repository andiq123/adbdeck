import Compression
import Foundation

/// Minimal read-only ZIP reader (stored + deflate) for APK, APKM, APKS and XAPK files.
struct ZipArchive {
    struct Entry: Hashable {
        let name: String
        let method: UInt16
        let compressedSize: Int64
        let uncompressedSize: Int64
        let localHeaderOffset: Int64
    }

    let url: URL
    let entries: [Entry]

    init(url: URL) throws {
        self.url = url
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let fileSize = Int64(try handle.seekToEnd())
        let tailLength = Int64(min(fileSize, 66 * 1024))
        try handle.seek(toOffset: UInt64(fileSize - tailLength))
        let tail = try handle.read(upToCount: Int(tailLength)) ?? Data()

        // End of central directory: signature 0x06054b50, searched backwards (comment may follow).
        var eocd: Int?
        var index = tail.count - 22
        while index >= 0 {
            if tail.u32LE(at: index) == 0x0605_4b50 { eocd = index; break }
            index -= 1
        }
        guard let eocd else { throw ADBError.commandFailed("\(url.lastPathComponent) is not a valid ZIP-based package.") }
        let count = Int(tail.u16LE(at: eocd + 10))
        let directorySize = Int64(tail.u32LE(at: eocd + 12))
        let directoryOffset = Int64(tail.u32LE(at: eocd + 16))
        guard directoryOffset != 0xffff_ffff, count != 0xffff else {
            throw ADBError.commandFailed("ZIP64 packages larger than 4 GB are not supported on iOS yet.")
        }
        guard directoryOffset + directorySize <= fileSize, count <= 20_000 else {
            throw ADBError.commandFailed("\(url.lastPathComponent) has a damaged ZIP directory.")
        }
        try handle.seek(toOffset: UInt64(directoryOffset))
        let directory = try handle.read(upToCount: Int(directorySize)) ?? Data()

        var parsed: [Entry] = []
        var cursor = 0
        for _ in 0..<count {
            guard cursor + 46 <= directory.count, directory.u32LE(at: cursor) == 0x0201_4b50 else {
                throw ADBError.commandFailed("\(url.lastPathComponent) has a damaged ZIP entry.")
            }
            let method = directory.u16LE(at: cursor + 10)
            let compressed = Int64(directory.u32LE(at: cursor + 20))
            let uncompressed = Int64(directory.u32LE(at: cursor + 24))
            let nameLength = Int(directory.u16LE(at: cursor + 28))
            let extraLength = Int(directory.u16LE(at: cursor + 30))
            let commentLength = Int(directory.u16LE(at: cursor + 32))
            let offset = Int64(directory.u32LE(at: cursor + 42))
            guard cursor + 46 + nameLength <= directory.count else { throw ADBError.commandFailed("Damaged ZIP entry name.") }
            let nameData = directory.subdata(in: (directory.startIndex + cursor + 46)..<(directory.startIndex + cursor + 46 + nameLength))
            let name = String(decoding: nameData, as: UTF8.self)
            parsed.append(Entry(name: name, method: method, compressedSize: compressed, uncompressedSize: uncompressed, localHeaderOffset: offset))
            cursor += 46 + nameLength + extraLength + commentLength
        }
        entries = parsed
    }

    func entry(named name: String) -> Entry? { entries.first { $0.name == name } }

    /// Reads a small entry fully into memory (used for AndroidManifest.xml and JSON metadata).
    func data(for entry: Entry, limit: Int64 = 16 * 1024 * 1024) throws -> Data {
        guard entry.uncompressedSize <= limit else { throw ADBError.commandFailed("\(entry.name) is unexpectedly large.") }
        var result = Data()
        try stream(entry) { result.append($0) }
        return result
    }

    /// Extracts an entry to disk in chunks; safe for large split APKs.
    func extract(_ entry: Entry, to destination: URL) throws {
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        try stream(entry) { try output.write(contentsOf: $0) }
    }

    private func stream(_ entry: Entry, _ sink: (Data) throws -> Void) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(entry.localHeaderOffset))
        guard let header = try handle.read(upToCount: 30), header.count == 30, header.u32LE(at: 0) == 0x0403_4b50 else {
            throw ADBError.commandFailed("Damaged ZIP local header for \(entry.name).")
        }
        let skip = Int(header.u16LE(at: 26)) + Int(header.u16LE(at: 28))
        try handle.seek(toOffset: UInt64(entry.localHeaderOffset) + 30 + UInt64(skip))

        switch entry.method {
        case 0:
            var remaining = entry.compressedSize
            while remaining > 0 {
                let chunk = try handle.read(upToCount: Int(min(remaining, 256 * 1024))) ?? Data()
                guard !chunk.isEmpty else { throw ADBError.commandFailed("\(entry.name) is truncated.") }
                try sink(chunk)
                remaining -= Int64(chunk.count)
            }
        case 8:
            try inflate(handle: handle, compressedSize: entry.compressedSize, sink: sink)
        default:
            throw ADBError.commandFailed("\(entry.name) uses an unsupported compression method (\(entry.method)).")
        }
    }

    /// Raw DEFLATE via Apple's Compression framework (COMPRESSION_ZLIB is raw deflate, no zlib header).
    private func inflate(handle: FileHandle, compressedSize: Int64, sink: (Data) throws -> Void) throws {
        let bufferSize = 256 * 1024
        let streamPointer = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { streamPointer.deallocate() }
        guard compression_stream_init(streamPointer, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw ADBError.commandFailed("Could not start decompression.")
        }
        defer { compression_stream_destroy(streamPointer) }
        let destination = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { destination.deallocate() }

        var remaining = compressedSize
        var input = Data()
        var finished = false
        while !finished {
            if input.isEmpty, remaining > 0 {
                input = try handle.read(upToCount: Int(min(remaining, Int64(bufferSize)))) ?? Data()
                remaining -= Int64(input.count)
                if input.isEmpty { remaining = 0 }
            }
            let flags = remaining == 0 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
            let inputCount = input.count
            let status: compression_status = input.withUnsafeBytes { raw in
                let base = raw.bindMemory(to: UInt8.self).baseAddress
                streamPointer.pointee.src_ptr = base ?? UnsafePointer(destination)
                streamPointer.pointee.src_size = inputCount
                streamPointer.pointee.dst_ptr = destination
                streamPointer.pointee.dst_size = bufferSize
                return compression_stream_process(streamPointer, flags)
            }
            let consumed = inputCount - streamPointer.pointee.src_size
            input = consumed >= inputCount ? Data() : Data(input.dropFirst(consumed))
            let produced = bufferSize - streamPointer.pointee.dst_size
            if produced > 0 { try sink(Data(bytes: destination, count: produced)) }
            switch status {
            case COMPRESSION_STATUS_END: finished = true
            case COMPRESSION_STATUS_OK:
                if remaining == 0, input.isEmpty, produced == 0 { finished = true }
            default: throw ADBError.commandFailed("The package data is corrupt.")
            }
        }
    }
}

extension Data {
    func u16LE(at offset: Int) -> UInt16 {
        let start = startIndex + offset
        return UInt16(self[start]) | UInt16(self[start + 1]) << 8
    }
}
