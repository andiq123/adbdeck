import CryptoKit
import Foundation

/// BoringSSL's Ed25519 SPAKE2 (`crypto/curve25519/spake25519.cc`), byte-for-byte compatible
/// with the implementation adbd uses for Wireless Debugging pairing.
struct SPAKE2 {
    enum Role { case alice, bob }

    static let m = Ed25519.Point(encoded: hex("5ada7e4bf6ddd9adb6626d32131c6b5c51a1e347a3478f53cfcf441b88eed12e"))!
    static let n = Ed25519.Point(encoded: hex("10e3df0ae37d8e7a99b5fe74b44672103dbddcbd06af680d71329a11693bc778"))!

    let role: Role
    let myName: Data
    let theirName: Data
    let privateKey: [UInt8]
    let passwordScalar: [UInt8]
    let passwordHash: Data
    let message: Data

    /// `random` is 64 bytes of entropy (injectable for known-answer tests).
    init(role: Role, myName: Data, theirName: Data, password: Data, random: [UInt8]? = nil) {
        self.role = role
        self.myName = myName
        self.theirName = theirName
        let entropy = random ?? (0..<64).map { _ in UInt8.random(in: .min ... .max) }
        privateKey = Ed25519.Scalar.shiftedLeft3(Ed25519.Scalar.reduce(entropy))

        passwordHash = Data(SHA512.hash(data: password))
        var scalar = Ed25519.Scalar.reduce(passwordHash)
        var order = Ed25519.Scalar.order
        for bit in [UInt8(1), 2, 4] {
            if scalar[0] & bit != 0 { scalar = Ed25519.Scalar.add(scalar, order) }
            order = Ed25519.Scalar.add(order, order)
        }
        passwordScalar = scalar

        let mask = (role == .alice ? Self.m : Self.n).multiplied(by: scalar)
        message = Data((Ed25519.Point.base.multiplied(by: privateKey) + mask).encoded)
    }

    /// Returns the 64-byte shared key, or throws if the peer's message is not a curve point.
    func sharedKey(theirMessage: Data) throws -> Data {
        guard theirMessage.count == 32, let qStar = Ed25519.Point(encoded: theirMessage) else {
            throw ADBPairingError.protocolError("The device sent an invalid pairing message.")
        }
        let peersMask = (role == .alice ? Self.n : Self.m).multiplied(by: passwordScalar)
        let shared = (qStar - peersMask).multiplied(by: privateKey).encoded

        var sha = SHA512()
        func update(_ data: Data) {
            var length = UInt64(data.count).littleEndian
            withUnsafeBytes(of: &length) { sha.update(bufferPointer: $0) }
            sha.update(data: data)
        }
        if role == .alice {
            update(myName); update(theirName); update(message); update(theirMessage)
        } else {
            update(theirName); update(myName); update(theirMessage); update(message)
        }
        update(Data(shared))
        update(passwordHash)
        return Data(sha.finalize())
    }

    static func hex(_ string: String) -> [UInt8] {
        var bytes: [UInt8] = []
        var index = string.startIndex
        while index < string.endIndex {
            let next = string.index(index, offsetBy: 2)
            bytes.append(UInt8(string[index..<next], radix: 16)!)
            index = next
        }
        return bytes
    }
}
