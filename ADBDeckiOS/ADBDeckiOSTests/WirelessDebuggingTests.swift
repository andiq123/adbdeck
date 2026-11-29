import CryptoKit
import Security
import XCTest
@testable import ADB_Deck

private func hex(_ string: String) -> Data { Data(SPAKE2.hex(string)) }
private func hexString<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
    bytes.map { String(format: "%02x", $0) }.joined()
}

/// Known-answer values produced by BoringSSL itself (SPAKE2_*, HKDF, EVP_aead_aes_128_gcm,
/// x25519_sc_reduce) with fixed entropy, using AOSP's role names and a 6-digit code + 64-byte exporter.
private enum BoringSSLVectors {
    static let password = hex("313233343536030a11181f262d343b424950575e656c737a81888f969da4abb2b9c0c7ced5dce3eaf1f8ff060d141b222930373e454c535a61686f767d848b9299a0a7aeb5bc")
    static let clientRandom = SPAKE2.hex("010e1b2835424f5c697683909daab7c4d1deebf805121f2c394653606d7a8794a1aebbc8d5e2effc091623303d4a5764717e8b98a5b2bfccd9e6f3000d1a2734")
    static let serverRandom = SPAKE2.hex("fffaf5f0ebe6e1dcd7d2cdc8c3beb9b4afaaa5a09b96918c87827d78736e69645f5a55504b46413c37322d28231e19140f0a0500fbf6f1ece7e2ddd8d3cec9c4")
    static let clientMessage = "e9000fe11daef4c5955e157af4331519d7f1c739cb49977d97173af9cb7c4490"
    static let serverMessage = "edede7ddce838165ee5641e4c704ba821f627b9681a41c0cb1d1b1ef72f62a25"
    static let clientPrivate = "38f6150df52ea2eb911f9246c9ba5980ea2312fa46a2da2f31c3740bac3a3d0b"
    static let passwordScalar = "d8c3626e3875ea4a963c322fde9a08713446dfea427439ad7bff6d8b5061d77f"
    static let sharedKey = "35393b8418dbc0da49cdfa0d067a7857176cdcef78f95f2fbe5833f1cee31510ae4c6a87fd6a263945e2609c3507bdd480156f20de6520cc5edf17d45169b7b9"
    static let aesKey = "4d5dcf9b35726b2c39298f369d36caf8"
    static let sealedPeerInfoSHA256 = ["f75b57372dadff92775489b71a27f681cc2242526e452095bf8ec542b2b7e12f",
                                       "e0fca020530db8af05b6877249847012d1620ce4eae96919b138e8ed38857f15"]
    static let reduced = "73a62f1f0d47e15bcd0cc7fd31ed06180c5d2154bf52595463b97a073770260e"
}

final class Ed25519Tests: XCTestCase {
    func testSquareRootOfMinusOne() {
        let square = FieldMath.square(FieldMath.sqrtMinusOne)
        XCTAssertEqual(FieldMath.pack(square), FieldMath.pack(FieldMath.sub(FieldMath.zero, FieldMath.one)))
    }

    func testBasePointRoundTrips() {
        XCTAssertEqual(hexString(Ed25519.Point.base.encoded), "58" + String(repeating: "66", count: 31))
        XCTAssertEqual(Ed25519.Point.identity.encoded, [1] + [UInt8](repeating: 0, count: 31))
    }

    func testRFC8032PublicKey() throws {
        let seed = hex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60")
        XCTAssertEqual(hexString(publicKey(seed: seed)), "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a")
    }

    func testScalarMultiplicationMatchesCryptoKit() throws {
        for _ in 0..<4 {
            let key = Curve25519.Signing.PrivateKey()
            XCTAssertEqual(Data(publicKey(seed: key.rawRepresentation)), key.publicKey.rawRepresentation)
        }
    }

    func testGroupLaws() {
        let b = Ed25519.Point.base
        let two = [UInt8(2)] + [UInt8](repeating: 0, count: 31)
        let three = [UInt8(3)] + [UInt8](repeating: 0, count: 31)
        XCTAssertTrue((b + b).isEqual(to: b.multiplied(by: two)))
        XCTAssertTrue((b + b + b - b).isEqual(to: b.multiplied(by: two)))
        XCTAssertTrue(b.multiplied(by: three).isEqual(to: b.multiplied(by: two) + b))
        XCTAssertTrue(b.multiplied(by: Ed25519.Scalar.order).isEqual(to: .identity))
        XCTAssertTrue((b - b).isEqual(to: .identity))
    }

    func testDecodingRejectsPointsOffTheCurve() {
        var rejected = 0
        for y in UInt8(2)..<UInt8(40) {
            let bytes = [y] + [UInt8](repeating: 0, count: 31)
            if let point = Ed25519.Point(encoded: bytes) {
                XCTAssertEqual(point.encoded, bytes)
            } else {
                rejected += 1
            }
        }
        XCTAssertGreaterThan(rejected, 5)
        XCTAssertNil(Ed25519.Point(encoded: [UInt8](repeating: 0, count: 31)))
    }

    func testSPAKEPointsMatchBoringSSL() {
        XCTAssertEqual(hexString(SPAKE2.m.encoded), "5ada7e4bf6ddd9adb6626d32131c6b5c51a1e347a3478f53cfcf441b88eed12e")
        XCTAssertEqual(hexString(SPAKE2.n.encoded), "10e3df0ae37d8e7a99b5fe74b44672103dbddcbd06af680d71329a11693bc778")
    }

    func testScalarReduceMatchesBoringSSL() {
        let wide = (0..<64).map { UInt8(0xff - $0) }
        XCTAssertEqual(hexString(Ed25519.Scalar.reduce(wide)), BoringSSLVectors.reduced)
        XCTAssertEqual(Ed25519.Scalar.reduce(Ed25519.Scalar.order + [UInt8](repeating: 0, count: 32)), [UInt8](repeating: 0, count: 32))
    }

    private func publicKey(seed: Data) -> [UInt8] {
        var scalar = [UInt8](SHA512.hash(data: seed).prefix(32))
        scalar[0] &= 248
        scalar[31] &= 127
        scalar[31] |= 64
        return Ed25519.Point.base.multiplied(by: scalar).encoded
    }
}

final class SPAKE2Tests: XCTestCase {
    private func pair() -> (SPAKE2, SPAKE2) {
        let client = SPAKE2(role: .alice, myName: ADBPairingSession.clientName, theirName: ADBPairingSession.serverName,
                            password: BoringSSLVectors.password, random: BoringSSLVectors.clientRandom)
        let server = SPAKE2(role: .bob, myName: ADBPairingSession.serverName, theirName: ADBPairingSession.clientName,
                            password: BoringSSLVectors.password, random: BoringSSLVectors.serverRandom)
        return (client, server)
    }

    func testMessagesMatchBoringSSL() {
        let (client, server) = pair()
        XCTAssertEqual(hexString(client.privateKey), BoringSSLVectors.clientPrivate)
        XCTAssertEqual(hexString(client.passwordScalar), BoringSSLVectors.passwordScalar)
        XCTAssertEqual(hexString(client.message), BoringSSLVectors.clientMessage)
        XCTAssertEqual(hexString(server.message), BoringSSLVectors.serverMessage)
    }

    func testSharedKeyMatchesBoringSSL() throws {
        let (client, server) = pair()
        XCTAssertEqual(hexString(try client.sharedKey(theirMessage: hex(BoringSSLVectors.serverMessage))), BoringSSLVectors.sharedKey)
        XCTAssertEqual(hexString(try server.sharedKey(theirMessage: hex(BoringSSLVectors.clientMessage))), BoringSSLVectors.sharedKey)
    }

    func testRandomSessionsAgreeOnlyWithTheSamePassword() throws {
        let password = Data("654321".utf8) + Data(repeating: 7, count: 64)
        let client = SPAKE2(role: .alice, myName: ADBPairingSession.clientName, theirName: ADBPairingSession.serverName, password: password)
        let server = SPAKE2(role: .bob, myName: ADBPairingSession.serverName, theirName: ADBPairingSession.clientName, password: password)
        XCTAssertEqual(try client.sharedKey(theirMessage: server.message), try server.sharedKey(theirMessage: client.message))

        let impostor = SPAKE2(role: .bob, myName: ADBPairingSession.serverName, theirName: ADBPairingSession.clientName, password: Data("000000".utf8))
        XCTAssertNotEqual(try client.sharedKey(theirMessage: impostor.message), try impostor.sharedKey(theirMessage: client.message))
    }

    func testRejectsInvalidPeerMessages() {
        let (client, _) = pair()
        XCTAssertThrowsError(try client.sharedKey(theirMessage: Data(count: 31)))
        XCTAssertThrowsError(try client.sharedKey(theirMessage: Data([2] + [UInt8](repeating: 0, count: 31))))
    }
}

final class PairingCipherTests: XCTestCase {
    func testHKDFMatchesRFC5869EmptySaltVector() {
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(repeating: 0x0b, count: 22)), salt: Data(), info: Data(), outputByteCount: 42)
        XCTAssertEqual(key.withUnsafeBytes { hexString($0) },
                       "8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d9d201395faa4b61a96c8")
    }

    func testKeyAndCiphertextMatchBoringSSL() throws {
        var cipher = ADBPairingCipher(keyMaterial: hex(BoringSSLVectors.sharedKey))
        XCTAssertEqual(cipher.key.withUnsafeBytes { hexString($0) }, BoringSSLVectors.aesKey)
        let info = ADBPeerInfo(kind: .rsaPublicKey, value: Data("QUFBQQ== test@host".utf8))
        for expected in BoringSSLVectors.sealedPeerInfoSHA256 {
            let sealed = try cipher.encrypt(info.encoded)
            XCTAssertEqual(sealed.count, ADBPeerInfo.size + 16)
            XCTAssertEqual(hexString(SHA256.hash(data: sealed)), expected)
        }
    }

    func testDecryptsInSequenceAndRejectsTampering() throws {
        let material = Data(repeating: 9, count: 64)
        var sender = ADBPairingCipher(keyMaterial: material)
        var receiver = ADBPairingCipher(keyMaterial: material)
        let first = try sender.encrypt(Data("one".utf8)), second = try sender.encrypt(Data("two".utf8))
        XCTAssertEqual(try receiver.decrypt(first), Data("one".utf8))
        var tampered = second
        tampered[0] ^= 1
        XCTAssertThrowsError(try receiver.decrypt(tampered)) { XCTAssertEqual($0 as? ADBPairingError, .wrongCode) }
        XCTAssertEqual(try receiver.decrypt(second), Data("two".utf8))
    }
}

final class PairingSessionTests: XCTestCase {
    func testPeerInfoEncoding() throws {
        let info = ADBPeerInfo(kind: .deviceGUID, value: Data("adb-1234-abcd".utf8))
        let encoded = info.encoded
        XCTAssertEqual(encoded.count, 8192)
        XCTAssertEqual(encoded.first, 1)
        XCTAssertEqual(try ADBPeerInfo(decoding: encoded), info)
        XCTAssertEqual(ADBPeerInfo(kind: .rsaPublicKey, value: Data(repeating: 0x41, count: 9000)).encoded.last, 0)
        XCTAssertThrowsError(try ADBPeerInfo(decoding: Data(count: 100)))
    }

    func testPacketHeaders() throws {
        let packet = ADBPairingSession.packet(.peerInfo, Data(count: 300))
        XCTAssertEqual(Array(packet.prefix(6)), [1, 1, 0, 0, 1, 0x2c])
        XCTAssertEqual(try ADBPairingSession.payloadLength(header: packet.prefix(6), expecting: .peerInfo), 300)
        XCTAssertThrowsError(try ADBPairingSession.payloadLength(header: packet.prefix(6), expecting: .spake2))
        XCTAssertThrowsError(try ADBPairingSession.payloadLength(header: Data([2, 0, 0, 0, 0, 32]), expecting: .spake2))
        XCTAssertThrowsError(try ADBPairingSession.payloadLength(header: Data([1, 0, 0, 0, 0, 0]), expecting: .spake2))
        XCTAssertThrowsError(try ADBPairingSession.payloadLength(header: Data([1, 1, 0, 0, 0x40, 1]), expecting: .peerInfo))
    }

    func testCodeValidation() {
        XCTAssertThrowsError(try ADBPairingSession(role: .alice, code: "12345", exportedKeyMaterial: Data()))
        XCTAssertThrowsError(try ADBPairingSession(role: .alice, code: "12a456", exportedKeyMaterial: Data()))
        XCTAssertNoThrow(try ADBPairingSession(role: .alice, code: "123 456", exportedKeyMaterial: Data()))
    }

    func testClientAndServerExchangePeerInfo() throws {
        let material = Data((0..<64).map { UInt8($0) })
        var client = try ADBPairingSession(role: .alice, code: "482913", exportedKeyMaterial: material)
        var server = try ADBPairingSession(role: .bob, code: "482913", exportedKeyMaterial: material)
        try client.receiveSPAKEMessage(server.spakeMessage)
        try server.receiveSPAKEMessage(client.spakeMessage)
        let key = ADBPeerInfo(kind: .rsaPublicKey, value: Data("QUFB adbdeck@ios".utf8))
        let guid = ADBPeerInfo(kind: .deviceGUID, value: Data("adb-SERIAL-xyz".utf8))
        XCTAssertEqual(try server.open(try client.seal(key)), key)
        XCTAssertEqual(try client.open(try server.seal(guid)), guid)
    }

    func testWrongCodeOrExporterFailsToDecrypt() throws {
        let material = Data(repeating: 1, count: 64)
        for (code, serverMaterial) in [("111112", material), ("111111", Data(repeating: 2, count: 64))] {
            var client = try ADBPairingSession(role: .alice, code: "111111", exportedKeyMaterial: material)
            var server = try ADBPairingSession(role: .bob, code: code, exportedKeyMaterial: serverMaterial)
            try client.receiveSPAKEMessage(server.spakeMessage)
            try server.receiveSPAKEMessage(client.spakeMessage)
            XCTAssertThrowsError(try client.open(try server.seal(ADBPeerInfo(kind: .deviceGUID, value: Data("x".utf8))))) {
                XCTAssertEqual($0 as? ADBPairingError, .wrongCode)
            }
        }
    }
}

final class CertificateTests: XCTestCase {
    private func randomKey() throws -> SecKey {
        var error: Unmanaged<CFError>?
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits as String: 2048]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else { throw error!.takeRetainedValue() as Error }
        return key
    }

    func testDEREncoding() {
        XCTAssertEqual(DEREncoder.oid("1.2.840.113549.1.1.11"), Data([0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0b]))
        XCTAssertEqual(DEREncoder.oid("2.5.29.19"), Data([0x06, 0x03, 0x55, 0x1d, 0x13]))
        XCTAssertEqual(DEREncoder.integer(1), Data([0x02, 0x01, 0x01]))
        XCTAssertEqual(DEREncoder.integer(128), Data([0x02, 0x02, 0x00, 0x80]))
        XCTAssertEqual(DEREncoder.integer(0x0100), Data([0x02, 0x02, 0x01, 0x00]))
        XCTAssertEqual(DEREncoder.tlv(0x04, Data(count: 200)).prefix(3), Data([0x04, 0x81, 200]))
        XCTAssertEqual(DEREncoder.tlv(0x04, Data(count: 300)).prefix(4), Data([0x04, 0x82, 0x01, 0x2c]))
        XCTAssertEqual(DEREncoder.time(Date(timeIntervalSince1970: 1_700_000_000)), DEREncoder.tlv(0x17, Data("231114221320Z".utf8)))
        XCTAssertEqual(DEREncoder.time(Date(timeIntervalSince1970: 2_600_000_000)), DEREncoder.tlv(0x18, Data("20520522141320Z".utf8)))
    }

    func testCertificateParsesAndIsSelfSigned() throws {
        let key = try randomKey()
        let der = try ADBCertificate.make(privateKey: key)
        let certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData))
        XCTAssertEqual(SecCertificateCopySubjectSummary(certificate) as String?, "Adb")

        let publicKey = try XCTUnwrap(SecKeyCopyPublicKey(key))
        let certificateKey = try XCTUnwrap(SecCertificateCopyKey(certificate))
        XCTAssertEqual(SecKeyCopyExternalRepresentation(certificateKey, nil) as Data?, SecKeyCopyExternalRepresentation(publicKey, nil) as Data?)

        let (tbs, signature) = try split(der)
        XCTAssertTrue(SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256, tbs as CFData, signature as CFData, nil))

        let policy = SecPolicyCreateBasicX509()
        var trust: SecTrust?
        XCTAssertEqual(SecTrustCreateWithCertificates(certificate, policy, &trust), errSecSuccess)
        SecTrustSetAnchorCertificates(trust!, [certificate] as CFArray)
        XCTAssertTrue(SecTrustEvaluateWithError(trust!, nil))
    }

    func testKeychainIdentityIsReused() throws {
        let label = "ADBDeckTests.identity"
        ADBCertificate.deleteIdentity(label: label)
        defer { ADBCertificate.deleteIdentity(label: label) }
        let key = try randomKey()
        let identity = try ADBCertificate.identity(for: key, label: label)
        var identityKey: SecKey?
        XCTAssertEqual(SecIdentityCopyPrivateKey(identity, &identityKey), errSecSuccess)
        let expected = SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(key)!, nil) as Data?
        XCTAssertEqual(SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(identityKey!)!, nil) as Data?, expected)

        let again = try ADBCertificate.identity(for: key, label: label)
        var certificate: SecCertificate?, againCertificate: SecCertificate?
        SecIdentityCopyCertificate(identity, &certificate)
        SecIdentityCopyCertificate(again, &againCertificate)
        XCTAssertEqual(SecCertificateCopyData(certificate!) as Data, SecCertificateCopyData(againCertificate!) as Data)
    }

    /// Splits `Certificate ::= SEQUENCE { tbs, algorithm, BIT STRING signature }`.
    private func split(_ der: Data) throws -> (Data, Data) {
        let bytes = [UInt8](der)
        func element(at index: Int) -> (start: Int, contentStart: Int, end: Int) {
            var cursor = index + 1
            var length = Int(bytes[cursor]); cursor += 1
            if length & 0x80 != 0 {
                let count = length & 0x7f
                length = bytes[cursor..<cursor + count].reduce(0) { $0 << 8 | Int($1) }
                cursor += count
            }
            return (index, cursor, cursor + length)
        }
        let outer = element(at: 0)
        let tbs = element(at: outer.contentStart)
        let algorithm = element(at: tbs.end)
        let signature = element(at: algorithm.end)
        XCTAssertEqual(signature.end, bytes.count)
        return (Data(bytes[tbs.start..<tbs.end]), Data(bytes[signature.contentStart + 1..<signature.end]))
    }
}
