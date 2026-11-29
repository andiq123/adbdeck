import Compression
import Foundation

extension Data {
    mutating func put16(_ value: UInt16) { Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) } }
    mutating func put32(_ value: UInt32) { Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) } }
}

enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { index in
        (0..<8).reduce(UInt32(index)) { crc, _ in crc & 1 == 1 ? 0xEDB8_8320 ^ (crc >> 1) : crc >> 1 }
    }

    static func checksum(_ data: Data) -> UInt32 {
        ~data.reduce(UInt32.max) { table[Int(($0 ^ UInt32($1)) & 0xff)] ^ ($0 >> 8) }
    }
}

/// Raw DEFLATE (no zlib header), as stored in ZIP method 8.
func rawDeflate(_ data: Data) -> Data {
    let capacity = data.count + data.count / 10 + 1024
    var output = Data(count: capacity)
    let written = output.withUnsafeMutableBytes { dst in
        data.withUnsafeBytes { src in
            compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, capacity,
                                      src.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, COMPRESSION_ZLIB)
        }
    }
    precondition(written > 0, "deflate failed")
    return output.prefix(written)
}

/// Builds ZIP archives byte by byte (stored + deflate), with optional local extra field and archive comment.
struct ZipBuilder {
    struct Item {
        let name: String
        let data: Data
        let deflate: Bool
    }

    var items: [Item] = []
    var localExtra = Data()
    var comment = ""

    mutating func add(_ name: String, _ data: Data, deflate: Bool = false) {
        items.append(Item(name: name, data: data, deflate: deflate))
    }

    func build() -> Data {
        var archive = Data()
        var central = Data()
        for item in items {
            let name = Data(item.name.utf8)
            let payload = item.deflate ? rawDeflate(item.data) : item.data
            let crc = CRC32.checksum(item.data)
            let method: UInt16 = item.deflate ? 8 : 0
            let offset = UInt32(archive.count)

            archive.put32(0x0403_4b50)
            archive.put16(20); archive.put16(0); archive.put16(method)
            archive.put16(0); archive.put16(0x21)
            archive.put32(crc); archive.put32(UInt32(payload.count)); archive.put32(UInt32(item.data.count))
            archive.put16(UInt16(name.count)); archive.put16(UInt16(localExtra.count))
            archive.append(name); archive.append(localExtra); archive.append(payload)

            central.put32(0x0201_4b50)
            central.put16(20); central.put16(20); central.put16(0); central.put16(method)
            central.put16(0); central.put16(0x21)
            central.put32(crc); central.put32(UInt32(payload.count)); central.put32(UInt32(item.data.count))
            central.put16(UInt16(name.count)); central.put16(0); central.put16(0)
            central.put16(0); central.put16(0); central.put32(0)
            central.put32(offset)
            central.append(name)
        }
        let directoryOffset = UInt32(archive.count)
        archive.append(central)
        archive.put32(0x0605_4b50)
        archive.put16(0); archive.put16(0)
        archive.put16(UInt16(items.count)); archive.put16(UInt16(items.count))
        archive.put32(UInt32(central.count)); archive.put32(directoryOffset)
        let commentData = Data(comment.utf8)
        archive.put16(UInt16(commentData.count))
        archive.append(commentData)
        return archive
    }
}

/// Minimal binary AndroidManifest.xml (AXML) builder.
enum AXMLBuilder {
    struct Attribute {
        let name: UInt32
        let raw: UInt32
        let type: UInt8
        let data: UInt32
    }

    static let none = UInt32.max

    static func stringPool(_ strings: [String], utf8: Bool) -> Data {
        var body = Data()
        var offsets: [UInt32] = []
        func length8(_ value: Int) {
            if value > 0x7f { body.append(UInt8(0x80 | (value >> 8))); body.append(UInt8(value & 0xff)) } else { body.append(UInt8(value)) }
        }
        for string in strings {
            offsets.append(UInt32(body.count))
            if utf8 {
                let bytes = Array(string.utf8)
                length8(string.utf16.count)
                length8(bytes.count)
                body.append(contentsOf: bytes)
                body.append(0)
            } else {
                let units = Array(string.utf16)
                if units.count > 0x7fff {
                    body.put16(UInt16(0x8000 | (units.count >> 16))); body.put16(UInt16(units.count & 0xffff))
                } else {
                    body.put16(UInt16(units.count))
                }
                units.forEach { body.put16($0) }
                body.put16(0)
            }
        }
        while body.count % 4 != 0 { body.append(0) }
        let headerSize = 28
        let stringsStart = headerSize + offsets.count * 4
        var chunk = Data()
        chunk.put16(0x0001); chunk.put16(UInt16(headerSize)); chunk.put32(UInt32(stringsStart + body.count))
        chunk.put32(UInt32(strings.count)); chunk.put32(0)
        chunk.put32(utf8 ? 0x100 : 0); chunk.put32(UInt32(stringsStart)); chunk.put32(0)
        offsets.forEach { chunk.put32($0) }
        chunk.append(body)
        return chunk
    }

    static func resourceMap(_ ids: [UInt32]) -> Data {
        var chunk = Data()
        chunk.put16(0x0180); chunk.put16(8); chunk.put32(UInt32(8 + ids.count * 4))
        ids.forEach { chunk.put32($0) }
        return chunk
    }

    static func startElement(name: UInt32, attributes: [Attribute]) -> Data {
        var chunk = Data()
        chunk.put16(0x0102); chunk.put16(16); chunk.put32(UInt32(36 + attributes.count * 20))
        chunk.put32(1); chunk.put32(none)
        chunk.put32(none); chunk.put32(name)
        chunk.put16(20); chunk.put16(20); chunk.put16(UInt16(attributes.count))
        chunk.put16(0); chunk.put16(0); chunk.put16(0)
        for attribute in attributes {
            chunk.put32(none); chunk.put32(attribute.name); chunk.put32(attribute.raw)
            chunk.put16(8); chunk.append(0); chunk.append(attribute.type); chunk.put32(attribute.data)
        }
        return chunk
    }

    static func document(_ chunks: [Data]) -> Data {
        let body = chunks.reduce(Data(), +)
        var data = Data()
        data.put16(0x0003); data.put16(8); data.put32(UInt32(8 + body.count))
        data.append(body)
        return data
    }

    /// A manifest with `package`, `versionCode` (int) and `versionName` (string).
    static func manifest(package: String = "com.example.app", versionCode: UInt32 = 42, versionName: String = "1.2.3",
                         utf8: Bool = true, rawVersionName: Bool = true) -> Data {
        let strings = ["versionCode", "versionName", "manifest", "package", package, versionName]
        return document([
            stringPool(strings, utf8: utf8),
            resourceMap([0x0101_021b, 0x0101_021c]),
            startElement(name: 2, attributes: [
                Attribute(name: 3, raw: 4, type: 0x03, data: 4),
                Attribute(name: 0, raw: none, type: 0x10, data: versionCode),
                Attribute(name: 1, raw: rawVersionName ? 5 : none, type: 0x03, data: 5)
            ])
        ])
    }
}

enum DER {
    static func length(_ count: Int) -> Data {
        if count < 0x80 { return Data([UInt8(count)]) }
        var bytes: [UInt8] = []
        var value = count
        while value > 0 { bytes.insert(UInt8(value & 0xff), at: 0); value >>= 8 }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }

    static func integer(_ bigEndian: [UInt8]) -> Data {
        var bytes = Array(bigEndian.drop { $0 == 0 })
        if bytes.isEmpty { bytes = [0] }
        if bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
        return Data([0x02]) + length(bytes.count) + Data(bytes)
    }

    static func rsaPublicKey(modulus: [UInt8], exponent: UInt32) -> Data {
        let exponentBytes = withUnsafeBytes(of: exponent.bigEndian) { Array($0) }
        let body = integer(modulus) + integer(exponentBytes)
        return Data([0x30]) + length(body.count) + body
    }
}

func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("ADBDeckTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}
