import Security
import XCTest
@testable import ADB_Deck

final class ADBMessageTests: XCTestCase {
    func testEncodedHeaderRoundTrips() throws {
        let payload = Data("host::features=shell_v2\0".utf8)
        let message = ADBMessage(.cnxn, 0x0100_0001, 256 * 1024, payload)
        let encoded = message.encoded
        XCTAssertEqual(encoded.count, ADBMessage.headerSize + payload.count)
        XCTAssertEqual(encoded.suffix(payload.count), payload)
        XCTAssertEqual(encoded.u32LE(at: 0), ADBMessage.Command.cnxn.rawValue)
        XCTAssertEqual(Array(encoded.prefix(4)), Array("CNXN".utf8))
        XCTAssertEqual(encoded.u32LE(at: 12), UInt32(payload.count))
        XCTAssertEqual(encoded.u32LE(at: 16), payload.reduce(UInt32(0)) { $0 + UInt32($1) })
        XCTAssertEqual(encoded.u32LE(at: 20), ~ADBMessage.Command.cnxn.rawValue)

        let header = try ADBMessage.decodeHeader(encoded.prefix(ADBMessage.headerSize))
        XCTAssertEqual(header.command, .cnxn)
        XCTAssertEqual(header.arg0, 0x0100_0001)
        XCTAssertEqual(header.arg1, 256 * 1024)
        XCTAssertEqual(header.length, payload.count)
    }

    func testEveryCommandRoundTripsFromSlices() throws {
        let commands: [ADBMessage.Command] = [.cnxn, .auth, .open, .okay, .clse, .wrte, .stls]
        for (index, command) in commands.enumerated() {
            var stream = Data([0xAA, 0xBB, 0xCC])
            stream.append(ADBMessage(command, UInt32(index), UInt32.max).encoded)
            let header = try ADBMessage.decodeHeader(stream.dropFirst(3))
            XCTAssertEqual(header.command, command)
            XCTAssertEqual(header.arg0, UInt32(index))
            XCTAssertEqual(header.arg1, UInt32.max)
            XCTAssertEqual(header.length, 0)
        }
    }

    func testRejectsCorruptHeaders() {
        let good = ADBMessage(.okay, 1, 2).encoded
        var badMagic = good
        badMagic[20] ^= 0xFF
        XCTAssertThrowsError(try ADBMessage.decodeHeader(badMagic))

        var unknown = Data()
        [0x1234_5678, 0, 0, 0, 0, ~UInt32(0x1234_5678)].forEach { unknown.put32($0) }
        XCTAssertThrowsError(try ADBMessage.decodeHeader(unknown))

        XCTAssertThrowsError(try ADBMessage.decodeHeader(good.prefix(23)))

        var oversized = Data()
        let wrte = ADBMessage.Command.wrte.rawValue
        [wrte, 1, 1, 16 * 1024 * 1024 + 1, 0, ~wrte].forEach { oversized.put32($0) }
        XCTAssertThrowsError(try ADBMessage.decodeHeader(oversized))
    }
}

final class DeviceBannerTests: XCTestCase {
    func testParsesDeviceProperties() {
        let banner = DeviceBanner(Data("device::ro.product.name=foo;ro.product.model=AFTMM;ro.product.device=bar;features=shell_v2\0".utf8))
        XCTAssertEqual(banner.product, "foo")
        XCTAssertEqual(banner.model, "AFTMM")
        XCTAssertEqual(banner.device, "bar")
        XCTAssertEqual(banner.properties["features"], "shell_v2")
        XCTAssertEqual(banner.properties.count, 4)
    }

    func testMalformedBannersAreEmpty() {
        XCTAssertTrue(DeviceBanner(Data()).properties.isEmpty)
        XCTAssertTrue(DeviceBanner(Data("device::".utf8)).properties.isEmpty)
        XCTAssertTrue(DeviceBanner(Data("garbage".utf8)).properties.isEmpty)
        XCTAssertEqual(DeviceBanner(Data("device::features=a=b;broken".utf8)).properties, ["features": "a=b"])
    }
}

final class ADBKeyTests: XCTestCase {
    private func randomRSAKey() throws -> SecKey {
        var error: Unmanaged<CFError>?
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits as String: 2048]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw error!.takeRetainedValue() as Error
        }
        return key
    }

    private func words(_ data: Data, from word: Int, count: Int) -> [UInt32] {
        (0..<count).map { data.u32LE(at: (word + $0) * 4) }
    }

    func testAndroidKeyStructIsMathematicallyCorrect() throws {
        let key = try randomRSAKey()
        let der = try XCTUnwrap(SecKeyCopyExternalRepresentation(try XCTUnwrap(SecKeyCopyPublicKey(key)), nil) as Data?)
        let (modulus, exponent) = try ADBKey.parsePKCS1PublicKey(der)
        XCTAssertEqual(modulus.count, 256)
        XCTAssertEqual(exponent, 65537)

        let blob = try ADBKey.androidKeyStruct(modulus: modulus, exponent: exponent)
        XCTAssertEqual(blob.count, 524)
        XCTAssertEqual(blob.u32LE(at: 0), 64)
        XCTAssertEqual(blob.u32LE(at: 520), 65537)

        let n0inv = blob.u32LE(at: 4)
        let n = words(blob, from: 2, count: 64)
        let rr = words(blob, from: 66, count: 64)

        let expectedN = (0..<64).map { index -> UInt32 in
            let bytes = modulus[(modulus.count - 4 * index - 4)..<(modulus.count - 4 * index)]
            return bytes.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        }
        XCTAssertEqual(n, expectedN)
        XCTAssertEqual(n[0] &* n0inv, 0xFFFF_FFFF, "n0inv must be -1/n[0] mod 2^32")
        XCTAssertTrue(BigNum.less(rr, n), "rr must be reduced mod n")

        // Montgomery reduction of rr = R^2 mod n must give R mod n. With n in [2^2047, 2^2048), R mod n = 2^2048 - n.
        XCTAssertEqual(BigNum.montgomeryReduce(rr, n: n, n0inv: n0inv), BigNum.negate(n))
        // Independent schoolbook check: (R mod n)^2 mod n == rr.
        let rModN = BigNum.negate(n)
        XCTAssertEqual(BigNum.mod(BigNum.multiply(rModN, rModN), n), rr)
    }

    func testKeyEncodingRejectsBadInput() {
        XCTAssertThrowsError(try ADBKey.androidKeyStruct(modulus: [UInt8](repeating: 0xFF, count: 257), exponent: 3))
        XCTAssertThrowsError(try ADBKey.parsePKCS1PublicKey(Data()))
        XCTAssertThrowsError(try ADBKey.parsePKCS1PublicKey(Data([0x31, 0x00])))
        XCTAssertThrowsError(try ADBKey.parsePKCS1PublicKey(Data([0x30, 0x84, 0x00])))
        let parsed = try? ADBKey.parsePKCS1PublicKey(DER.rsaPublicKey(modulus: [0x00, 0xC3, 0x01], exponent: 3))
        XCTAssertEqual(parsed?.modulus, [0xC3, 0x01])
        XCTAssertEqual(parsed?.exponent, 3)
    }

    func testSharedKeySignsTokensVerifiableWithItsPublicKey() throws {
        let token = Data((0..<20).map { _ in UInt8.random(in: 0...255) })
        let signature: Data
        let encoded: Data
        do {
            signature = try ADBKey.shared.sign(token: token)
            encoded = try ADBKey.shared.androidPublicKey()
        } catch {
            throw XCTSkip("ADB identity key unavailable in this test host: \(error)")
        }
        XCTAssertEqual(signature.count, 256)

        let text = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertTrue(text.hasSuffix(" adbdeck@ios\0"))
        let blob = try XCTUnwrap(Data(base64Encoded: String(text.prefix { $0 != " " })))
        XCTAssertEqual(blob.count, 524)
        let limbs = words(blob, from: 2, count: 64)
        let modulus = limbs.reversed().flatMap { withUnsafeBytes(of: $0.bigEndian) { Array($0) } }
        let der = DER.rsaPublicKey(modulus: modulus, exponent: blob.u32LE(at: 520))
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPublic]
        let publicKey = try XCTUnwrap(SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil))
        var error: Unmanaged<CFError>?
        XCTAssertTrue(SecKeyVerifySignature(publicKey, .rsaSignatureDigestPKCS1v15SHA1, token as CFData, signature as CFData, &error),
                      String(describing: error?.takeRetainedValue()))
        XCTAssertEqual(ADBKey.shared.fingerprint().count, 19)
    }
}

/// Tiny little-endian 32-bit-limb bignum helpers, used only to check ADBKey independently.
enum BigNum {
    static func less(_ a: [UInt32], _ b: [UInt32]) -> Bool {
        let count = max(a.count, b.count)
        for i in stride(from: count - 1, through: 0, by: -1) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x < y }
        }
        return false
    }

    static func negate(_ n: [UInt32]) -> [UInt32] {
        var result = n.map { ~$0 }
        for i in result.indices {
            let (sum, overflow) = result[i].addingReportingOverflow(1)
            result[i] = sum
            if !overflow { break }
        }
        return result
    }

    static func subtract(_ a: inout [UInt32], _ b: [UInt32]) {
        var borrow: UInt32 = 0
        for i in a.indices {
            let y = i < b.count ? b[i] : 0
            let (d1, o1) = a[i].subtractingReportingOverflow(y)
            let (d2, o2) = d1.subtractingReportingOverflow(borrow)
            a[i] = d2
            borrow = (o1 || o2) ? 1 : 0
        }
    }

    static func multiply(_ a: [UInt32], _ b: [UInt32]) -> [UInt32] {
        var result = [UInt32](repeating: 0, count: a.count + b.count)
        for i in a.indices {
            var carry: UInt64 = 0
            for j in b.indices {
                let value = UInt64(result[i + j]) + UInt64(a[i]) * UInt64(b[j]) + carry
                result[i + j] = UInt32(truncatingIfNeeded: value)
                carry = value >> 32
            }
            result[i + b.count] = UInt32(carry)
        }
        return result
    }

    /// Binary long division remainder.
    static func mod(_ a: [UInt32], _ n: [UInt32]) -> [UInt32] {
        var remainder = [UInt32](repeating: 0, count: n.count + 1)
        for bit in stride(from: a.count * 32 - 1, through: 0, by: -1) {
            var carry = (a[bit / 32] >> UInt32(bit % 32)) & 1
            for i in remainder.indices {
                let next = remainder[i] >> 31
                remainder[i] = remainder[i] << 1 | carry
                carry = next
            }
            if !less(remainder, n) { subtract(&remainder, n) }
        }
        return Array(remainder.prefix(n.count))
    }

    /// REDC(t) = t * R^-1 mod n with R = 2^(32 * n.count), the way AOSP's verifier uses n0inv.
    static func montgomeryReduce(_ t: [UInt32], n: [UInt32], n0inv: UInt32) -> [UInt32] {
        let count = n.count
        var acc = t + [UInt32](repeating: 0, count: 2 * count + 1 - t.count)
        for i in 0..<count {
            let m = acc[i] &* n0inv
            var carry: UInt64 = 0
            for j in 0..<count {
                let value = UInt64(acc[i + j]) + UInt64(m) * UInt64(n[j]) + carry
                acc[i + j] = UInt32(truncatingIfNeeded: value)
                carry = value >> 32
            }
            var k = i + count
            while carry != 0, k < acc.count {
                let value = UInt64(acc[k]) + carry
                acc[k] = UInt32(truncatingIfNeeded: value)
                carry = value >> 32
                k += 1
            }
        }
        var result = Array(acc[count...])
        if !less(result, n) { subtract(&result, n) }
        return Array(result.prefix(count))
    }
}
