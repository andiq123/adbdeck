import Foundation
import Security

/// The RSA identity this iPhone/iPad presents to Android ("Allow USB debugging?" fingerprint).
/// The private key lives in the Keychain, so the device only asks for approval once.
final class ADBKey: @unchecked Sendable {
    static let shared = ADBKey()

    private let lock = NSLock()
    private var cached: SecKey?
    private static let service = "com.andi.adbdeck.ios.adbkey"
    private static let account = "rsa-2048"

    func privateKey() throws -> SecKey {
        lock.lock(); defer { lock.unlock() }
        if let cached { return cached }
        if let stored = Self.loadStoredKey() { cached = stored; return stored }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error),
              let data = SecKeyCopyExternalRepresentation(key, &error) as Data? else {
            throw ADBError.protocolError("Could not create the ADB identity key: \(error?.takeRetainedValue().localizedDescription ?? "unknown error")")
        }
        Self.store(data)
        cached = key
        return key
    }

    /// Signs the 20-byte AUTH token exactly like `adb` does (RSA PKCS#1 v1.5 with a SHA-1 DigestInfo).
    func sign(token: Data) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(try privateKey(), .rsaSignatureDigestPKCS1v15SHA1, token as CFData, &error) as Data? else {
            throw ADBError.protocolError("Could not sign the ADB auth token: \(error?.takeRetainedValue().localizedDescription ?? "unknown error")")
        }
        return signature
    }

    /// Android's `RSAPublicKey` struct, base64-encoded, followed by a user label and a NUL terminator.
    func androidPublicKey(label: String = "adbdeck@ios") throws -> Data {
        guard let publicKey = SecKeyCopyPublicKey(try privateKey()),
              let der = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else {
            throw ADBError.protocolError("Could not read the ADB public key.")
        }
        let (modulus, exponent) = try Self.parsePKCS1PublicKey(der)
        let encoded = try Self.androidKeyStruct(modulus: modulus, exponent: exponent).base64EncodedString()
        return Data("\(encoded) \(label)\u{0}".utf8)
    }

    /// Short fingerprint shown in Settings so users can match the prompt on their TV.
    func fingerprint() -> String {
        guard let key = try? androidPublicKey() else { return "Unavailable" }
        var hash: UInt64 = 14695981039346656037
        for byte in key { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        return String(format: "%016llX", hash).enumerated().map { $0.offset > 0 && $0.offset % 4 == 0 ? " \($0.element)" : "\($0.element)" }.joined()
    }

    /// The same RSA key wrapped in a self-signed certificate, for Wireless Debugging TLS.
    func tlsIdentity() throws -> SecIdentity {
        try ADBCertificate.identity(for: try privateKey(), label: Self.service)
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        cached = nil
        SecItemDelete(Self.query as CFDictionary)
        ADBCertificate.deleteIdentity(label: Self.service)
    }

    // MARK: - Keychain

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private static func loadStoredKey() -> SecKey? {
        var search = query
        search[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(search as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate
        ]
        return SecKeyCreateWithData(data as CFData, attributes as CFDictionary, nil)
    }

    private static func store(_ data: Data) {
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }

    // MARK: - Key encoding

    /// Parses a PKCS#1 `RSAPublicKey ::= SEQUENCE { modulus INTEGER, publicExponent INTEGER }`.
    static func parsePKCS1PublicKey(_ der: Data) throws -> (modulus: [UInt8], exponent: UInt32) {
        let bytes = [UInt8](der)
        var index = 0
        func length() throws -> Int {
            guard index < bytes.count else { throw ADBError.protocolError("Truncated public key.") }
            let first = Int(bytes[index]); index += 1
            guard first & 0x80 != 0 else { return first }
            let count = first & 0x7f
            guard count <= 4, index + count <= bytes.count else { throw ADBError.protocolError("Invalid public key length.") }
            var value = 0
            for _ in 0..<count { value = value << 8 | Int(bytes[index]); index += 1 }
            return value
        }
        func integer() throws -> [UInt8] {
            guard index < bytes.count, bytes[index] == 0x02 else { throw ADBError.protocolError("Invalid public key integer.") }
            index += 1
            let count = try length()
            guard index + count <= bytes.count else { throw ADBError.protocolError("Truncated public key integer.") }
            var value = Array(bytes[index..<index + count]); index += count
            while value.count > 1, value.first == 0 { value.removeFirst() }
            return value
        }
        guard bytes.first == 0x30 else { throw ADBError.protocolError("Invalid public key.") }
        index = 1
        _ = try length()
        let modulus = try integer()
        let exponentBytes = try integer()
        guard exponentBytes.count <= 4 else { throw ADBError.protocolError("Unsupported public exponent.") }
        let exponent = exponentBytes.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return (modulus, exponent)
    }

    /// Builds `{ len, n0inv, n[64], rr[64], exponent }` (little-endian 32-bit words) as defined in AOSP's adb.
    static func androidKeyStruct(modulus: [UInt8], exponent: UInt32) throws -> Data {
        let words = 64
        guard modulus.count <= words * 4 else { throw ADBError.protocolError("ADB requires a 2048-bit RSA key.") }
        // Little-endian 32-bit limbs, least significant first.
        var n = [UInt32](repeating: 0, count: words)
        for (offset, byte) in modulus.reversed().enumerated() {
            n[offset / 4] |= UInt32(byte) << (UInt32(offset % 4) * 8)
        }

        // n0inv = -1 / n[0] mod 2^32 (Newton iteration doubles the correct bits each step).
        var inverse: UInt32 = n[0]
        for _ in 0..<5 { inverse = inverse &* (2 &- n[0] &* inverse) }
        let n0inv = 0 &- inverse

        // rr = (2^2048)^2 mod n, computed by repeated doubling with conditional subtraction.
        var r = [UInt32](repeating: 0, count: words + 1)
        r[0] = 1
        let nExtended = n + [0]
        for _ in 0..<(words * 32 * 2) {
            var carry: UInt32 = 0
            for i in 0..<r.count {
                let next = r[i] >> 31
                r[i] = r[i] << 1 | carry
                carry = next
            }
            if !lessThan(r, nExtended) {
                var borrow: Int64 = 0
                for i in 0..<r.count {
                    var value = Int64(r[i]) - Int64(nExtended[i]) - borrow
                    borrow = value < 0 ? 1 : 0
                    if value < 0 { value += 1 << 32 }
                    r[i] = UInt32(value)
                }
            }
        }

        var data = Data()
        func append(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        append(UInt32(words))
        append(n0inv)
        n.forEach(append)
        r.prefix(words).forEach(append)
        append(exponent)
        return data
    }

    private static func lessThan(_ lhs: [UInt32], _ rhs: [UInt32]) -> Bool {
        for i in stride(from: lhs.count - 1, through: 0, by: -1) where lhs[i] != rhs[i] {
            return lhs[i] < rhs[i]
        }
        return false
    }
}
