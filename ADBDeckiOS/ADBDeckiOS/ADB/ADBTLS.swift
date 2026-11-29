import Foundation
import Network
import Security

/// TLS 1.3 settings shared by Wireless Debugging pairing and `adb-tls-connect` sessions.
enum ADBTLS {
    static let stlsVersion: UInt32 = 0x0100_0000

    /// Presents `identity` as the client certificate and, like `adb`, accepts any server certificate.
    static func options(identity: SecIdentity, queue: DispatchQueue) throws -> NWProtocolTLS.Options {
        guard let secIdentity = sec_identity_create(identity) else {
            throw ADBError.protocolError("Could not load the TLS identity.")
        }
        let tls = NWProtocolTLS.Options()
        let security = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(security, .TLSv13)
        sec_protocol_options_set_local_identity(security, secIdentity)
        sec_protocol_options_set_verify_block(security, { _, _, complete in complete(true) }, queue)
        return tls
    }

    static func tcpOptions() -> NWProtocolTCP.Options {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 5
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        return tcp
    }

    /// TCP → CNXN/STLS exchange → TLS: the plaintext handshake runs in a framer below TLS,
    /// so the TLS session starts on the same socket right after the device's STLS.
    static func startTLSParameters(identity: SecIdentity, queue: DispatchQueue) throws -> NWParameters {
        let parameters = NWParameters(tls: try options(identity: identity, queue: queue), tcp: tcpOptions())
        parameters.defaultProtocolStack.applicationProtocols.append(NWProtocolFramer.Options(definition: ADBStartTLSFramer.definition))
        return parameters
    }

    /// RFC 8446 exporter (`SSL_export_keying_material` with no context).
    static func exportKeyingMaterial(from connection: NWConnection, label: Data, length: Int) throws -> Data {
        guard let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
            throw ADBError.protocolError("The TLS session is not available.")
        }
        let secret = label.withUnsafeBytes { raw in
            sec_protocol_metadata_create_secret(metadata.securityProtocolMetadata, raw.count,
                                                raw.baseAddress!.assumingMemoryBound(to: CChar.self), length)
        }
        guard let secret = secret as DispatchData?, secret.count == length else {
            throw ADBError.protocolError("Could not export TLS keying material.")
        }
        return Data(secret)
    }
}

/// Sends CNXN, waits for the device's STLS, answers STLS, then hands the socket to TLS.
final class ADBStartTLSFramer: NWProtocolFramerImplementation {
    static let label = "ADB STLS"
    static let definition = NWProtocolFramer.Definition(implementation: ADBStartTLSFramer.self)

    private var upgraded = false

    init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        framer.writeOutput(data: ADBConnection.connectMessage.encoded)
        return .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        guard !upgraded else { return 0 }
        var command: ADBMessage.Command?
        let parsed = framer.parseInput(minimumIncompleteLength: ADBMessage.headerSize, maximumLength: ADBMessage.headerSize) { buffer, _ in
            guard let buffer, buffer.count >= ADBMessage.headerSize else { return 0 }
            command = try? ADBMessage.decodeHeader(Data(buffer.prefix(ADBMessage.headerSize))).command
            return ADBMessage.headerSize
        }
        guard parsed else { return ADBMessage.headerSize }
        upgraded = true
        guard command == .stls else {
            framer.markFailed(error: .posix(.EPROTO))
            return 0
        }
        framer.writeOutput(data: ADBMessage(.stls, ADBTLS.stlsVersion, 0).encoded)
        framer.passThroughOutput()
        framer.passThroughInput()
        framer.markReady()
        return 0
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {
        try? framer.writeOutputNoCopy(length: messageLength)
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}

extension NWConnection {
    /// Starts the connection and waits until it is ready (including any TLS handshake).
    func open(on queue: DispatchQueue, timeout: Double) async throws {
        let gate = OneShotGate()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if gate.claim() { continuation.resume() }
                case .failed(let error), .waiting(let error):
                    if gate.claim() { self?.cancel(); continuation.resume(throwing: error) }
                case .cancelled:
                    if gate.claim() { continuation.resume(throwing: ADBError.connectionClosed) }
                default: break
                }
            }
            start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                if gate.claim() {
                    self?.cancel()
                    continuation.resume(throwing: ADBError.timedOut("Connecting"))
                }
            }
        }
    }

    func sendData(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    func receiveData(exactly count: Int) async throws -> Data {
        guard count > 0 else { return Data() }
        return try await withCheckedThrowingContinuation { continuation in
            receive(minimumIncompleteLength: count, maximumLength: count) { data, _, isComplete, error in
                if let error { continuation.resume(throwing: error); return }
                guard let data, data.count == count else {
                    continuation.resume(throwing: isComplete ? ADBError.connectionClosed : ADBError.protocolError("Short read from device."))
                    return
                }
                continuation.resume(returning: data)
            }
        }
    }
}
