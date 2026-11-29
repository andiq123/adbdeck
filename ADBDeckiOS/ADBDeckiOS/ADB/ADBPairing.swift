import CryptoKit
import Foundation
import Network

enum ADBPairingError: LocalizedError, Equatable {
    case invalidCode
    case wrongCode
    case pairedWithoutConnectPort
    case protocolError(String)

    var errorDescription: String? {
        switch self {
        case .invalidCode: "Enter the 6-digit pairing code shown on the device."
        case .wrongCode: "The device rejected the pairing code. Check the code and try again while the pairing dialog is still open."
        case .pairedWithoutConnectPort: "Paired. Now enter the port shown under Wireless debugging › IP address & Port to connect."
        case .protocolError(let message): message
        }
    }
}

/// Information exchanged at the end of pairing (AOSP `PeerInfo`, 8192 bytes).
struct ADBPeerInfo: Equatable {
    enum Kind: UInt8 { case rsaPublicKey = 0, deviceGUID = 1 }
    static let size = 8192

    var kind: Kind
    var value: Data

    var encoded: Data {
        var data = Data([kind.rawValue])
        data.append(value.prefix(Self.size - 2))
        data.append(Data(count: Self.size - data.count))
        return data
    }

    init(kind: Kind, value: Data) {
        self.kind = kind
        self.value = value
    }

    init(decoding data: Data) throws {
        guard data.count == Self.size, let kind = Kind(rawValue: data[data.startIndex]) else {
            throw ADBPairingError.protocolError("The device sent unexpected pairing information.")
        }
        self.kind = kind
        let body = data.dropFirst()
        value = Data(body.prefix { $0 != 0 })
    }

    var text: String { String(decoding: value, as: UTF8.self) }
}

/// AES-128-GCM channel keyed from the SPAKE2 secret (AOSP `pairing_auth/aes_128_gcm.cpp`).
struct ADBPairingCipher {
    static let info = Data("adb pairing_auth aes-128-gcm key".utf8)
    let key: SymmetricKey
    private var encryptSequence: UInt64 = 0
    private var decryptSequence: UInt64 = 0

    init(keyMaterial: Data) {
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: keyMaterial), salt: Data(), info: Self.info, outputByteCount: 16)
    }

    static func nonce(_ sequence: UInt64) -> AES.GCM.Nonce {
        var bytes = withUnsafeBytes(of: sequence.littleEndian) { Data($0) }
        bytes.append(Data(count: 4))
        return try! AES.GCM.Nonce(data: bytes)
    }

    mutating func encrypt(_ plaintext: Data) throws -> Data {
        let box = try AES.GCM.seal(plaintext, using: key, nonce: Self.nonce(encryptSequence))
        encryptSequence += 1
        return Data(box.ciphertext) + box.tag
    }

    mutating func decrypt(_ sealed: Data) throws -> Data {
        guard sealed.count >= 16 else { throw ADBPairingError.wrongCode }
        do {
            let box = try AES.GCM.SealedBox(nonce: Self.nonce(decryptSequence), ciphertext: sealed.dropLast(16), tag: sealed.suffix(16))
            let plaintext = try AES.GCM.open(box, using: key)
            decryptSequence += 1
            return plaintext
        } catch {
            throw ADBPairingError.wrongCode
        }
    }
}

/// Transport-independent pairing state machine (AOSP `pairing_auth` + `pairing_connection`).
struct ADBPairingSession {
    static let clientName = Data("adb pair client\0".utf8)
    static let serverName = Data("adb pair server\0".utf8)
    static let exporterLabel = Data("adb-label\0".utf8)
    static let exportedKeySize = 64

    enum PacketType: UInt8 { case spake2 = 0, peerInfo = 1 }
    static let headerSize = 6
    static let maxPayload = ADBPeerInfo.size * 2

    private let spake: SPAKE2
    private var cipher: ADBPairingCipher?

    init(role: SPAKE2.Role, code: String, exportedKeyMaterial: Data, random: [UInt8]? = nil) throws {
        let digits = code.filter { !$0.isWhitespace }
        guard digits.count == 6, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber) else { throw ADBPairingError.invalidCode }
        let password = Data(digits.utf8) + exportedKeyMaterial
        spake = role == .alice
            ? SPAKE2(role: .alice, myName: Self.clientName, theirName: Self.serverName, password: password, random: random)
            : SPAKE2(role: .bob, myName: Self.serverName, theirName: Self.clientName, password: password, random: random)
    }

    var spakeMessage: Data { spake.message }

    mutating func receiveSPAKEMessage(_ message: Data) throws {
        cipher = ADBPairingCipher(keyMaterial: try spake.sharedKey(theirMessage: message))
    }

    mutating func seal(_ info: ADBPeerInfo) throws -> Data {
        guard var cipher else { throw ADBPairingError.protocolError("Pairing keys are not ready.") }
        defer { self.cipher = cipher }
        return try cipher.encrypt(info.encoded)
    }

    mutating func open(_ sealed: Data) throws -> ADBPeerInfo {
        guard var cipher else { throw ADBPairingError.protocolError("Pairing keys are not ready.") }
        defer { self.cipher = cipher }
        return try ADBPeerInfo(decoding: try cipher.decrypt(sealed))
    }

    static func packet(_ type: PacketType, _ payload: Data) -> Data {
        var data = Data([1, type.rawValue])
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { data.append(contentsOf: $0) }
        return data + payload
    }

    /// Validates a 6-byte header and returns the payload length.
    static func payloadLength(header: Data, expecting type: PacketType) throws -> Int {
        let bytes = [UInt8](header)
        guard bytes.count == headerSize, bytes[0] == 1 else {
            throw ADBPairingError.protocolError("The device uses an unsupported pairing protocol version.")
        }
        guard bytes[1] == type.rawValue else { throw ADBPairingError.protocolError("The device sent an unexpected pairing packet.") }
        let length = bytes[2...5].reduce(0) { $0 << 8 | Int($1) }
        guard length > 0, length <= maxPayload else { throw ADBPairingError.protocolError("The device sent an oversized pairing packet.") }
        return length
    }
}

/// `adb pair host:port code` over Network.framework.
enum ADBPairing {
    struct Result: Sendable, Equatable {
        /// The device's `_adb-tls-connect._tcp` service name.
        var guid: String
        /// The device's IP address as seen on the pairing connection.
        var host: String?
    }

    /// Pairs with the device's "Pair device with pairing code" service.
    static func pair(endpoint: NWEndpoint, code: String) async throws -> Result {
        _ = try ADBPairingSession(role: .alice, code: code, exportedKeyMaterial: Data())
        let queue = DispatchQueue(label: "ADBDeck.pairing")
        let parameters = NWParameters(tls: try ADBTLS.options(identity: try ADBKey.shared.tlsIdentity(), queue: queue), tcp: ADBTLS.tcpOptions())
        let connection = NWConnection(to: endpoint, using: parameters)
        defer { connection.cancel() }
        return try await withTimeout(30, action: "Pairing", onTimeout: { connection.cancel() }) {
            try await connection.open(on: queue, timeout: 10)
            let material = try ADBTLS.exportKeyingMaterial(from: connection, label: ADBPairingSession.exporterLabel, length: ADBPairingSession.exportedKeySize)
            var session = try ADBPairingSession(role: .alice, code: code, exportedKeyMaterial: material)

            try await connection.sendData(ADBPairingSession.packet(.spake2, session.spakeMessage))
            try session.receiveSPAKEMessage(try await read(.spake2, from: connection))

            let publicKey = try ADBKey.shared.androidPublicKey().prefix { $0 != 0 }
            try await connection.sendData(ADBPairingSession.packet(.peerInfo, try session.seal(ADBPeerInfo(kind: .rsaPublicKey, value: Data(publicKey)))))
            let sealed: Data
            do {
                sealed = try await read(.peerInfo, from: connection)
            } catch ADBError.connectionClosed {
                throw ADBPairingError.wrongCode
            }
            let info = try session.open(sealed)
            return Result(guid: info.kind == .deviceGUID ? info.text : "", host: connection.currentPath?.remoteEndpoint.flatMap(ADBServiceResolver.host))
        }
    }

    static func pair(host: String, port: UInt16, code: String) async throws -> Result {
        guard let port = NWEndpoint.Port(rawValue: port) else { throw ADBPairingError.protocolError("Invalid pairing port.") }
        return try await pair(endpoint: .hostPort(host: NWEndpoint.Host(host), port: port), code: code)
    }

    private static func read(_ type: ADBPairingSession.PacketType, from connection: NWConnection) async throws -> Data {
        let header = try await connection.receiveData(exactly: ADBPairingSession.headerSize)
        let length = try ADBPairingSession.payloadLength(header: header, expecting: type)
        return try await connection.receiveData(exactly: length)
    }
}
