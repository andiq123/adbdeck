import CryptoKit
import Foundation
import Security

/// Self-signed X.509 certificate for an RSA key, shaped like AOSP's `GenerateX509Certificate`
/// (v3, C=US/O=Android/CN=Adb, CA basic constraints, 10-year lifetime, SHA-256 with RSA).
/// The serial is derived from the key, since the Keychain treats certificates with the same
/// issuer and serial as duplicates.
enum ADBCertificate {
    static func make(privateKey: SecKey, notBefore: Date = Date()) throws -> Data {
        guard let publicKey = SecKeyCopyPublicKey(privateKey),
              let pkcs1 = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else {
            throw ADBError.protocolError("Could not read the ADB public key.")
        }
        let sha256WithRSA = DEREncoder.sequence(DEREncoder.oid("1.2.840.113549.1.1.11"), DEREncoder.null)
        let name = DEREncoder.sequence(
            DEREncoder.set(DEREncoder.sequence(DEREncoder.oid("2.5.4.6"), DEREncoder.printable("US"))),
            DEREncoder.set(DEREncoder.sequence(DEREncoder.oid("2.5.4.10"), DEREncoder.utf8("Android"))),
            DEREncoder.set(DEREncoder.sequence(DEREncoder.oid("2.5.4.3"), DEREncoder.utf8("Adb")))
        )
        let spki = DEREncoder.sequence(DEREncoder.sequence(DEREncoder.oid("1.2.840.113549.1.1.1"), DEREncoder.null), DEREncoder.bitString(pkcs1))
        let keyIdentifier = Data(Insecure.SHA1.hash(data: pkcs1))
        let serial = SHA256.hash(data: pkcs1).prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } & 0x7fff_ffff_ffff_ffff
        let extensions = DEREncoder.sequence(
            DEREncoder.sequence(DEREncoder.oid("2.5.29.19"), DEREncoder.boolean(true), DEREncoder.octetString(DEREncoder.sequence(DEREncoder.boolean(true)))),
            DEREncoder.sequence(DEREncoder.oid("2.5.29.15"), DEREncoder.boolean(true), DEREncoder.octetString(DEREncoder.tlv(0x03, Data([0x01, 0x86])))),
            DEREncoder.sequence(DEREncoder.oid("2.5.29.14"), DEREncoder.octetString(DEREncoder.octetString(keyIdentifier)))
        )
        let tbs = DEREncoder.sequence(
            DEREncoder.tlv(0xa0, DEREncoder.integer(2)),
            DEREncoder.integer(serial),
            sha256WithRSA,
            name,
            DEREncoder.sequence(DEREncoder.time(notBefore), DEREncoder.time(notBefore.addingTimeInterval(10 * 365 * 24 * 60 * 60))),
            name,
            spki,
            DEREncoder.tlv(0xa3, extensions)
        )
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(privateKey, .rsaSignatureMessagePKCS1v15SHA256, tbs as CFData, &error) as Data? else {
            throw ADBError.protocolError("Could not sign the TLS certificate: \(error?.takeRetainedValue().localizedDescription ?? "unknown error")")
        }
        return DEREncoder.sequence(tbs, sha256WithRSA, DEREncoder.bitString(signature))
    }

    /// Stores `privateKey` and its certificate in the Keychain and returns the resulting identity.
    static func identity(for privateKey: SecKey, label: String) throws -> SecIdentity {
        guard let publicKey = SecKeyCopyPublicKey(privateKey),
              let publicData = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else {
            throw ADBError.protocolError("Could not read the ADB public key.")
        }
        if let existing = storedIdentity(publicKey: publicData) { return existing }

        guard let certificate = SecCertificateCreateWithData(nil, try make(privateKey: privateKey) as CFData) else {
            throw ADBError.protocolError("Could not create the TLS certificate.")
        }
        let keyStatus = SecItemAdd([kSecClass as String: kSecClassKey,
                                    kSecValueRef as String: privateKey,
                                    kSecAttrLabel as String: label,
                                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] as CFDictionary, nil)
        let certificateStatus = SecItemAdd([kSecClass as String: kSecClassCertificate,
                                            kSecValueRef as String: certificate,
                                            kSecAttrLabel as String: label] as CFDictionary, nil)
        guard [errSecSuccess, errSecDuplicateItem].contains(keyStatus), [errSecSuccess, errSecDuplicateItem].contains(certificateStatus),
              let identity = storedIdentity(publicKey: publicData) else {
            throw ADBError.protocolError("Could not store the TLS identity in the Keychain (\(keyStatus), \(certificateStatus)).")
        }
        return identity
    }

    static func deleteIdentity(label: String) {
        SecItemDelete([kSecClass as String: kSecClassKey, kSecAttrLabel as String: label] as CFDictionary)
        SecItemDelete([kSecClass as String: kSecClassCertificate, kSecAttrLabel as String: label] as CFDictionary)
    }

    private static func storedIdentity(publicKey: Data) -> SecIdentity? {
        var result: CFTypeRef?
        let query: [String: Any] = [kSecClass as String: kSecClassIdentity,
                                    kSecReturnRef as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitAll]
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let identities = result as? [SecIdentity] else { return nil }
        return identities.first { identity in
            var key: SecKey?
            guard SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess, let key,
                  let pub = SecKeyCopyPublicKey(key) else { return false }
            return SecKeyCopyExternalRepresentation(pub, nil) as Data? == publicKey
        }
    }
}

/// Minimal DER encoder for the certificate fields above.
enum DEREncoder {
    static func tlv(_ tag: UInt8, _ content: Data) -> Data {
        var data = Data([tag])
        if content.count < 0x80 {
            data.append(UInt8(content.count))
        } else {
            let length = withUnsafeBytes(of: UInt32(content.count).bigEndian) { Data($0) }.drop { $0 == 0 }
            data.append(0x80 | UInt8(length.count))
            data.append(contentsOf: length)
        }
        data.append(content)
        return data
    }

    static func sequence(_ items: Data...) -> Data { tlv(0x30, items.reduce(Data(), +)) }
    static func set(_ items: Data...) -> Data { tlv(0x31, items.reduce(Data(), +)) }
    static let null = Data([0x05, 0x00])
    static func boolean(_ value: Bool) -> Data { tlv(0x01, Data([value ? 0xff : 0x00])) }
    static func octetString(_ data: Data) -> Data { tlv(0x04, data) }
    static func bitString(_ data: Data) -> Data { tlv(0x03, Data([0]) + data) }
    static func printable(_ text: String) -> Data { tlv(0x13, Data(text.utf8)) }
    static func utf8(_ text: String) -> Data { tlv(0x0c, Data(text.utf8)) }

    static func integer(_ value: UInt64) -> Data {
        var bytes = withUnsafeBytes(of: value.bigEndian) { [UInt8]($0) }
        while bytes.count > 1, bytes[0] == 0, bytes[1] & 0x80 == 0 { bytes.removeFirst() }
        if bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
        return tlv(0x02, Data(bytes))
    }

    static func oid(_ dotted: String) -> Data {
        let parts = dotted.split(separator: ".").compactMap { UInt64($0) }
        var body = Data([UInt8(parts[0] * 40 + parts[1])])
        for var value in parts.dropFirst(2) {
            var chunk = [UInt8(value & 0x7f)]
            value >>= 7
            while value > 0 {
                chunk.insert(UInt8(value & 0x7f) | 0x80, at: 0)
                value >>= 7
            }
            body.append(contentsOf: chunk)
        }
        return tlv(0x06, body)
    }

    /// UTCTime through 2049, GeneralizedTime afterwards (RFC 5280 §4.1.2.5).
    static func time(_ date: Date) -> Data {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        let year = Calendar(identifier: .gregorian).dateComponents(in: formatter.timeZone, from: date).year ?? 2000
        formatter.dateFormat = year < 2050 ? "yyMMddHHmmss'Z'" : "yyyyMMddHHmmss'Z'"
        return tlv(year < 2050 ? 0x17 : 0x18, Data(formatter.string(from: date).utf8))
    }
}
