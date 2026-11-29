import Network
import Security
import XCTest
@testable import ADB_Deck

/// Runs the Wireless Debugging client code against in-process servers that mimic adbd:
/// a TLS port that answers CNXN with STLS, and a pairing port running the server side of SPAKE2.
final class LoopbackTLSTests: XCTestCase {
    private let queue = DispatchQueue(label: "ADBDeckTests.loopback")
    private var listener: NWListener?

    override func tearDown() {
        listener?.cancel()
        ADBCertificate.deleteIdentity(label: "ADBDeckTests.server")
        super.tearDown()
    }

    func testConnectUpgradesToTLSAndRunsStreams() async throws {
        let port = try await startServer(framer: true, acceptClient: true) { connection in
            try await connection.sendData(ADBMessage(.cnxn, 0x0100_0001, 256 * 1024, Data("device::ro.product.model=LoopbackTLS;\0".utf8)).encoded)
            let open = try await Self.readMessage(connection)
            XCTAssertEqual(open.command, .open)
            XCTAssertEqual(String(decoding: open.payload, as: UTF8.self), "shell:echo hi\0")
            try await connection.sendData(ADBMessage(.okay, 7, open.arg0).encoded)
            try await connection.sendData(ADBMessage(.wrte, 7, open.arg0, Data("hi\n".utf8)).encoded)
            let ack = try await Self.readMessage(connection)
            XCTAssertEqual(ack.command, .okay)
            try await connection.sendData(ADBMessage(.clse, 7, open.arg0).encoded)
        }
        let adb = ADBConnection(host: "127.0.0.1", port: port)
        try await adb.connect()
        let model = await adb.banner.model
        XCTAssertEqual(model, "LoopbackTLS")
        let stream = try await adb.open("shell:echo hi")
        let output = try await stream.readToEnd()
        XCTAssertEqual(output, Data("hi\n".utf8))
        await adb.disconnect()
    }

    func testRejectedClientCertificateMeansNotPaired() async throws {
        let port = try await startServer(framer: true, acceptClient: false) { _ in }
        let adb = ADBConnection(host: "127.0.0.1", port: port)
        do {
            try await adb.connect()
            XCTFail("Expected the handshake to fail")
        } catch {
            XCTAssertEqual(error as? ADBError, .requiresPairing)
        }
        await adb.disconnect()
    }

    func testPairingExchangesKeysWithTheServer() async throws {
        let received = LockedBox<ADBPeerInfo?>(nil)
        let port = try await startPairingServer(code: "302158", received: received)
        let result = try await ADBPairing.pair(host: "127.0.0.1", port: port, code: "302158")
        XCTAssertEqual(result, ADBPairing.Result(guid: "adb-LOOPBACK-guid", host: "127.0.0.1"))
        for _ in 0..<40 where received.value == nil { try await Task.sleep(for: .milliseconds(50)) }
        let info = try XCTUnwrap(received.value)
        XCTAssertEqual(info.kind, .rsaPublicKey)
        XCTAssertEqual(info.value + Data([0]), try ADBKey.shared.androidPublicKey())
    }

    func testPairingWithTheWrongCodeFails() async throws {
        let port = try await startPairingServer(code: "302158", received: LockedBox(nil))
        do {
            _ = try await ADBPairing.pair(host: "127.0.0.1", port: port, code: "302159")
            XCTFail("Expected pairing to fail")
        } catch {
            XCTAssertEqual(error as? ADBPairingError, .wrongCode)
        }
    }

    @MainActor
    func testDiscoversAndResolvesConnectServices() async throws {
        let name = "adb-TEST\(UInt32.random(in: 0...UInt32.max))-loop"
        let listener = try NWListener(using: .tcp, on: .any)
        listener.service = NWListener.Service(name: name, type: WirelessDiscovery.connectType)
        listener.newConnectionHandler = { $0.cancel() }
        self.listener = listener
        listener.start(queue: queue)

        let discovery = WirelessDiscovery()
        discovery.start()
        defer { discovery.stop() }
        var service: WirelessDiscovery.Service?
        for _ in 0..<40 where service == nil {
            try await Task.sleep(for: .milliseconds(250))
            service = discovery.connectService(named: name)
        }
        let found = try XCTUnwrap(service, "Bonjour service was not discovered")
        let resolved = await ADBServiceResolver.resolve(found.endpoint)
        XCTAssertEqual(resolved?.port, listener.port?.rawValue)
        XCTAssertNotNil(resolved.flatMap { IPv4Address($0.host) })
    }

    // MARK: Servers

    private func startPairingServer(code: String, received: LockedBox<ADBPeerInfo?>) async throws -> UInt16 {
        try await startServer(framer: false, acceptClient: true) { connection in
            let material = try ADBTLS.exportKeyingMaterial(from: connection, label: ADBPairingSession.exporterLabel, length: 64)
            var session = try ADBPairingSession(role: .bob, code: code, exportedKeyMaterial: material)
            try await connection.sendData(ADBPairingSession.packet(.spake2, session.spakeMessage))
            try session.receiveSPAKEMessage(try await Self.readPairingPacket(.spake2, connection))
            let guid = ADBPeerInfo(kind: .deviceGUID, value: Data("adb-LOOPBACK-guid".utf8))
            try await connection.sendData(ADBPairingSession.packet(.peerInfo, try session.seal(guid)))
            received.value = try? session.open(try await Self.readPairingPacket(.peerInfo, connection))
        }
    }

    private func startServer(framer: Bool, acceptClient: Bool, handler: @escaping @Sendable (NWConnection) async throws -> Void) async throws -> UInt16 {
        let identity = try ADBCertificate.identity(for: try Self.randomKey(), label: "ADBDeckTests.server")
        let tls = NWProtocolTLS.Options()
        let security = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(security, .TLSv13)
        sec_protocol_options_set_local_identity(security, sec_identity_create(identity)!)
        sec_protocol_options_set_peer_authentication_required(security, true)
        sec_protocol_options_set_verify_block(security, { _, _, complete in complete(acceptClient) }, queue)
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        if framer {
            parameters.defaultProtocolStack.applicationProtocols.append(NWProtocolFramer.Options(definition: ServerStartTLSFramer.definition))
        }
        let listener = try NWListener(using: parameters, on: .any)
        self.listener = listener
        let queue = queue
        listener.newConnectionHandler = { connection in
            connection.stateUpdateHandler = { state in
                if case .ready = state { Task { try? await handler(connection) } }
            }
            connection.start(queue: queue)
        }
        let gate = OneShotGate()
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: if gate.claim() { continuation.resume(returning: listener.port!.rawValue) }
                case .failed(let error): if gate.claim() { continuation.resume(throwing: error) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    private static func readMessage(_ connection: NWConnection) async throws -> ADBMessage {
        let header = try ADBMessage.decodeHeader(try await connection.receiveData(exactly: ADBMessage.headerSize))
        return ADBMessage(header.command, header.arg0, header.arg1, try await connection.receiveData(exactly: header.length))
    }

    private static func readPairingPacket(_ type: ADBPairingSession.PacketType, _ connection: NWConnection) async throws -> Data {
        let length = try ADBPairingSession.payloadLength(header: try await connection.receiveData(exactly: 6), expecting: type)
        return try await connection.receiveData(exactly: length)
    }

    private static func randomKey() throws -> SecKey {
        var error: Unmanaged<CFError>?
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits as String: 2048]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else { throw error!.takeRetainedValue() as Error }
        return key
    }
}

final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

/// adbd's side of the upgrade: read CNXN, answer STLS, wait for the client's STLS, then start TLS.
final class ServerStartTLSFramer: NWProtocolFramerImplementation {
    static let label = "ADB STLS server"
    static let definition = NWProtocolFramer.Definition(implementation: ServerStartTLSFramer.self)

    private enum Stage { case connectHeader, connectPayload(Int), stlsHeader, done }
    private var stage = Stage.connectHeader

    init(framer: NWProtocolFramer.Instance) {}
    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult { .willMarkReady }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        while true {
            switch stage {
            case .connectHeader, .stlsHeader:
                var header: (command: ADBMessage.Command, arg0: UInt32, arg1: UInt32, length: Int)?
                let parsed = framer.parseInput(minimumIncompleteLength: 24, maximumLength: 24) { buffer, _ in
                    guard let buffer, buffer.count >= 24 else { return 0 }
                    header = try? ADBMessage.decodeHeader(Data(buffer.prefix(24)))
                    return 24
                }
                guard parsed else { return 24 }
                guard let header else { framer.markFailed(error: .posix(.EPROTO)); return 0 }
                if case .connectHeader = stage, header.command == .cnxn {
                    stage = .connectPayload(header.length)
                } else if case .stlsHeader = stage, header.command == .stls {
                    stage = .done
                    framer.passThroughOutput()
                    framer.markReady()
                    // The client's ClientHello may already be buffered behind its STLS; hand it to TLS.
                    var leftover = Data()
                    _ = framer.parseInput(minimumIncompleteLength: 0, maximumLength: 1 << 16) { buffer, _ in
                        leftover = Data(buffer ?? UnsafeMutableRawBufferPointer(start: nil, count: 0))
                        return leftover.count
                    }
                    if !leftover.isEmpty {
                        framer.deliverInput(data: leftover, message: NWProtocolFramer.Message(definition: Self.definition), isComplete: false)
                    }
                    framer.passThroughInput()
                    return 0
                } else {
                    framer.markFailed(error: .posix(.EPROTO))
                    return 0
                }
            case .connectPayload(let length):
                if length > 0 {
                    let parsed = framer.parseInput(minimumIncompleteLength: length, maximumLength: length) { buffer, _ in
                        guard let buffer, buffer.count >= length else { return 0 }
                        return length
                    }
                    guard parsed else { return length }
                }
                framer.writeOutput(data: ADBMessage(.stls, ADBTLS.stlsVersion, 0).encoded)
                stage = .stlsHeader
            case .done:
                return 0
            }
        }
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {
        try? framer.writeOutputNoCopy(length: messageLength)
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}
