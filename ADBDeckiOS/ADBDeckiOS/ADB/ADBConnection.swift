import Foundation
import Network

enum ADBError: LocalizedError, Equatable {
    case protocolError(String)
    case commandFailed(String)
    case unauthorized
    case connectionClosed
    case timedOut(String)
    case requiresPairing

    var errorDescription: String? {
        switch self {
        case .protocolError(let message), .commandFailed(let message): message.isEmpty ? "ADB command failed." : message
        case .unauthorized: "The device did not authorize this iPhone. Choose “Allow” on the device's debugging prompt, then try again."
        case .connectionClosed: "The device closed the ADB connection."
        case .timedOut(let action): "\(action) timed out. Make sure the device is awake and on the same network."
        case .requiresPairing: "This device uses Wireless Debugging and hasn't been paired with this iPhone yet. On the device, open Developer options › Wireless debugging › Pair device with pairing code, then choose Add Device › Pair with Code."
        }
    }
}

/// One ADB packet: a 24-byte little-endian header and an optional payload.
struct ADBMessage: Equatable {
    enum Command: UInt32 {
        case cnxn = 0x4e58_4e43
        case auth = 0x4854_5541
        case open = 0x4e45_504f
        case okay = 0x5941_4b4f
        case clse = 0x4553_4c43
        case wrte = 0x4554_5257
        case stls = 0x534c_5453
    }

    static let headerSize = 24
    let command: Command
    let arg0: UInt32
    let arg1: UInt32
    let payload: Data

    init(_ command: Command, _ arg0: UInt32, _ arg1: UInt32, _ payload: Data = Data()) {
        self.command = command
        self.arg0 = arg0
        self.arg1 = arg1
        self.payload = payload
    }

    var encoded: Data {
        var data = Data(capacity: Self.headerSize + payload.count)
        func append(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        append(command.rawValue)
        append(arg0)
        append(arg1)
        append(UInt32(payload.count))
        append(payload.reduce(UInt32(0)) { $0 &+ UInt32($1) })
        append(command.rawValue ^ 0xffff_ffff)
        data.append(payload)
        return data
    }

    /// Returns the command and payload length, or throws on a corrupt header.
    static func decodeHeader(_ data: Data) throws -> (command: Command, arg0: UInt32, arg1: UInt32, length: Int) {
        guard data.count == headerSize else { throw ADBError.protocolError("Truncated ADB header.") }
        let words = (0..<6).map { data.u32LE(at: $0 * 4) }
        guard let command = Command(rawValue: words[0]), words[5] == words[0] ^ 0xffff_ffff else {
            throw ADBError.protocolError("The device sent an unrecognized ADB packet.")
        }
        guard words[3] <= 16 * 1024 * 1024 else { throw ADBError.protocolError("The device sent an oversized ADB packet.") }
        return (command, words[1], words[2], Int(words[3]))
    }
}

extension Data {
    func u32LE(at offset: Int) -> UInt32 {
        let start = startIndex + offset
        return UInt32(self[start]) | UInt32(self[start + 1]) << 8 | UInt32(self[start + 2]) << 16 | UInt32(self[start + 3]) << 24
    }

    mutating func appendLE(_ value: UInt32) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}

/// What the device reports about itself in its CNXN banner.
struct DeviceBanner: Sendable, Equatable {
    var properties: [String: String] = [:]
    var model: String? { properties["ro.product.model"] }
    var device: String? { properties["ro.product.device"] }
    var product: String? { properties["ro.product.name"] }

    init(_ payload: Data) {
        let text = String(decoding: payload, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
        guard let separator = text.range(of: "::") else { return }
        for pair in text[separator.upperBound...].split(separator: ";") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            if parts.count == 2 { properties[String(parts[0])] = String(parts[1]) }
        }
    }
}

/// A logical ADB stream (shell, sync, exec…) multiplexed over one TCP connection.
final class ADBStream: @unchecked Sendable {
    let localID: UInt32
    private weak var connection: ADBConnection?
    private let lock = NSLock()
    private var remote: UInt32 = 0
    private var buffer = Data()
    private var closed = false          // no more data will arrive; waiters are released
    private var closeSent = false       // our CLSE went out (or must never be sent)
    private var failure: Error?
    private var readWaiter: CheckedContinuation<Void, Never>?
    private var openWaiter: CheckedContinuation<Void, Error>?
    private var pendingAcks = 0
    private var ackWaiter: CheckedContinuation<Void, Error>?

    /// How long a push/pull may go without any progress before the stream is abandoned.
    static let stallTimeout: Double = 30

    init(localID: UInt32, connection: ADBConnection) {
        self.localID = localID
        self.connection = connection
    }

    var remoteID: UInt32 { lock.lock(); defer { lock.unlock() }; return remote }

    // MARK: Events from the connection

    func didOpen(remoteID: UInt32) {
        lock.lock()
        remote = remoteID
        let waiter = openWaiter; openWaiter = nil
        lock.unlock()
        waiter?.resume()
    }

    func didReceive(_ data: Data) {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        buffer.append(data)
        let waiter = readWaiter; readWaiter = nil
        lock.unlock()
        waiter?.resume()
    }

    func didAcknowledge() {
        lock.lock()
        if let waiter = ackWaiter {
            ackWaiter = nil
            lock.unlock()
            waiter.resume()
        } else {
            pendingAcks += 1
            lock.unlock()
        }
    }

    /// Ends the stream locally and wakes every waiter. Does not send CLSE — call `close()` for that.
    func didClose(error: Error? = nil) {
        lock.lock()
        closed = true
        if failure == nil { failure = error }
        let read = readWaiter; readWaiter = nil
        let open = openWaiter; openWaiter = nil
        let ack = ackWaiter; ackWaiter = nil
        lock.unlock()
        read?.resume()
        open?.resume(throwing: error ?? ADBError.commandFailed("The device refused this service."))
        ack?.resume(throwing: error ?? ADBError.connectionClosed)
    }

    /// Returns true exactly once: whoever wins sends the CLSE.
    func claimCloseSend() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !closeSent, remote != 0 else { closeSent = true; return false }
        closeSent = true
        return true
    }

    // MARK: Waiting

    func waitUntilOpen() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            if remote != 0 { lock.unlock(); continuation.resume(); return }
            if closed { lock.unlock(); continuation.resume(throwing: failure ?? ADBError.commandFailed("The device refused this service.")); return }
            openWaiter = continuation
            lock.unlock()
        }
    }

    private func waitForAck() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.lock()
            if pendingAcks > 0 { pendingAcks -= 1; lock.unlock(); continuation.resume(); return }
            if closed { lock.unlock(); continuation.resume(throwing: failure ?? ADBError.connectionClosed); return }
            ackWaiter = continuation
            lock.unlock()
        }
    }

    private func waitForData() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if !buffer.isEmpty || closed { lock.unlock(); continuation.resume(); return }
            readWaiter = continuation
            lock.unlock()
        }
    }

    /// Waits for `body`, abandoning the stream if the device makes no progress for `stallTimeout`.
    private func guarded<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withTimeout(Self.stallTimeout, action: "Device transfer", onTimeout: { [weak self] in
            self?.didClose(error: ADBError.timedOut("Device transfer"))
        }, body)
    }

    // MARK: Public I/O

    /// Writes bytes, honoring ADB flow control (one unacknowledged WRTE at a time).
    func write(_ data: Data) async throws {
        guard let connection else { throw ADBError.connectionClosed }
        let chunkSize = await connection.maxPayload
        var offset = data.startIndex
        while offset < data.endIndex {
            try Task.checkCancellation()
            let end = min(offset + chunkSize, data.endIndex)
            try await connection.send(ADBMessage(.wrte, localID, remoteID, data.subdata(in: offset..<end)))
            try await guarded { try await self.waitForAck() }
            offset = end
        }
    }

    private enum ReadState { case data(Data), finished(Error?), wait }

    /// Returns the next available bytes, or nil once the stream is closed and drained.
    func readAvailable() async throws -> Data? {
        while true {
            let state: ReadState = lock.withLock {
                if !buffer.isEmpty { defer { buffer = Data() }; return .data(buffer) }
                return closed ? .finished(failure) : .wait
            }
            switch state {
            case .data(let data): return data
            case .finished(let error): if let error { throw error } else { return nil }
            case .wait:
                try Task.checkCancellation()
                await waitForData()
            }
        }
    }

    /// Reads exactly `count` bytes (sync protocol framing), failing if the device stalls.
    func read(exactly count: Int) async throws -> Data {
        while true {
            let state: ReadState = lock.withLock {
                if buffer.count >= count {
                    let data = Data(buffer.prefix(count))
                    buffer.removeFirst(count)
                    return .data(data)
                }
                return closed ? .finished(failure ?? ADBError.connectionClosed) : .wait
            }
            switch state {
            case .data(let data): return data
            case .finished(let error): throw error ?? ADBError.connectionClosed
            case .wait:
                try Task.checkCancellation()
                try await guarded { await self.waitForData() }
            }
        }
    }

    func readToEnd(limit: Int = 64 * 1024 * 1024) async throws -> Data {
        var result = Data()
        while let chunk = try await readAvailable() {
            result.append(chunk)
            guard result.count <= limit else { throw ADBError.commandFailed("The device returned more data than expected.") }
        }
        return result
    }

    /// Closes our side: sends CLSE once (so the device stops the command) and forgets the stream.
    func close() async {
        didClose()
        guard let connection else { return }
        if claimCloseSend() { try? await connection.send(ADBMessage(.clse, localID, remoteID)) }
        await connection.forget(localID)
    }
}

/// A full ADB session with one device over TCP (classic `adb connect host:5555`).
actor ADBConnection {
    let host: String
    let port: UInt16
    private(set) var banner = DeviceBanner(Data())
    private(set) var maxPayload = 4096
    private(set) var isConnected = false

    private var connection: NWConnection
    private var usesTLS = false
    private let queue: DispatchQueue
    private var streams: [UInt32: ADBStream] = [:]
    private var nextLocalID: UInt32 = 1
    private var readerTask: Task<Void, Never>?

    static let protocolVersion: UInt32 = 0x0100_0001
    static let hostMaxData: UInt32 = 256 * 1024
    static let connectMessage = ADBMessage(.cnxn, protocolVersion, hostMaxData,
                                           Data("host::features=shell_v2,cmd,stat_v2,ls_v2,fixed_push_mkdir\0".utf8))

    init(host: String, port: UInt16) {
        self.host = host
        self.port = port
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: NWParameters(tls: nil, tcp: ADBTLS.tcpOptions()))
        queue = DispatchQueue(label: "ADBDeck.adb.\(host).\(port)")
    }

    /// Connects and authenticates. `onAuthorizationPrompt` fires when the user must tap "Allow" on the device.
    func connect(onAuthorizationPrompt: @Sendable () -> Void = {}) async throws {
        try await openSocket()
        try await send(Self.connectMessage)

        var sentSignature = false
        var sentPublicKey = false
        while true {
            let socket = connection
            let message: ADBMessage
            do {
                message = try await withTimeout(sentPublicKey ? 60 : 8,
                                                action: sentPublicKey ? "Waiting for approval on the device" : "ADB handshake",
                                                onTimeout: { socket.cancel() }) {
                    try await self.readMessage()
                }
            } catch let error as NWError where usesTLS {
                // TLS 1.3 reports a rejected client certificate as an alert on the first read.
                if case .tls = error { throw ADBError.requiresPairing }
                throw error
            }
            switch message.command {
            case .cnxn:
                banner = DeviceBanner(message.payload)
                maxPayload = Int(min(max(message.arg1, 1024), Self.hostMaxData))
                isConnected = true
                startReader()
                return
            case .auth where message.arg0 == 1:
                if !sentSignature {
                    sentSignature = true
                    let signature = try ADBKey.shared.sign(token: message.payload)
                    try await send(ADBMessage(.auth, 2, 0, signature))
                } else if !sentPublicKey {
                    sentPublicKey = true
                    onAuthorizationPrompt()
                    try await send(ADBMessage(.auth, 3, 0, try ADBKey.shared.androidPublicKey()))
                } else {
                    throw ADBError.unauthorized
                }
            case .stls:
                guard !usesTLS else { throw ADBError.protocolError("The device requested TLS twice.") }
                try await reconnectWithTLS()
            default:
                continue
            }
        }
    }

    func disconnect() {
        readerTask?.cancel()
        connection.cancel()
        fail(ADBError.connectionClosed)
    }

    // MARK: Streams

    func open(_ service: String) async throws -> ADBStream {
        guard isConnected else { throw ADBError.connectionClosed }
        let id = nextLocalID
        nextLocalID &+= 1
        if nextLocalID == 0 { nextLocalID = 1 }
        let stream = ADBStream(localID: id, connection: self)
        streams[id] = stream
        var payload = Data(service.utf8)
        payload.append(0)
        guard payload.count <= maxPayload else {
            streams[id] = nil
            throw ADBError.commandFailed("The command is too long for this device (\(payload.count) of \(maxPayload) bytes).")
        }
        try await send(ADBMessage(.open, id, 0, payload))
        do {
            try await withTimeout(10, action: "Opening \(service.split(separator: ":").first ?? "service")",
                                  onTimeout: { stream.didClose(error: ADBError.timedOut("Opening service")) }) {
                try await stream.waitUntilOpen()
            }
        } catch {
            streams[id] = nil
            throw error
        }
        return stream
    }

    func forget(_ id: UInt32) { streams[id] = nil }

    /// Wireless Debugging: reconnect with the CNXN/STLS exchange done in a framer below TLS,
    /// then continue the handshake (the device sends CNXN once it accepts our certificate).
    private func reconnectWithTLS() async throws {
        usesTLS = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!,
                                  using: try ADBTLS.startTLSParameters(identity: try ADBKey.shared.tlsIdentity(), queue: queue))
        do {
            try await openSocket()
        } catch let error as NWError {
            if case .tls = error { throw ADBError.requiresPairing }
            throw error
        }
    }

    // MARK: Socket I/O

    func send(_ message: ADBMessage) async throws {
        let data = message.encoded
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private func openSocket() async throws {
        let gate = OneShotGate()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if gate.claim() { continuation.resume() }
                case .failed(let error):
                    if gate.claim() { continuation.resume(throwing: error) }
                case .waiting(let error):
                    if gate.claim() { continuation.resume(throwing: error) }
                case .cancelled:
                    if gate.claim() { continuation.resume(throwing: ADBError.connectionClosed) }
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 6) { [connection] in
                if gate.claim() {
                    connection.cancel()
                    continuation.resume(throwing: ADBError.timedOut("Connecting"))
                }
            }
        }
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                Task { await self?.fail(ADBError.connectionClosed) }
            default: break
            }
        }
    }

    private func receive(exactly count: Int) async throws -> Data {
        guard count > 0 else { return Data() }
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, isComplete, error in
                if let error { continuation.resume(throwing: error); return }
                guard let data, data.count == count else {
                    continuation.resume(throwing: isComplete ? ADBError.connectionClosed : ADBError.protocolError("Short read from device."))
                    return
                }
                continuation.resume(returning: data)
            }
        }
    }

    private func readMessage() async throws -> ADBMessage {
        let header = try ADBMessage.decodeHeader(try await receive(exactly: ADBMessage.headerSize))
        let payload = try await receive(exactly: header.length)
        return ADBMessage(header.command, header.arg0, header.arg1, payload)
    }

    private func startReader() {
        readerTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    guard let message = try await self?.readMessage() else { return }
                    try await self?.dispatch(message)
                } catch {
                    await self?.fail(error)
                    return
                }
            }
        }
    }

    private func dispatch(_ message: ADBMessage) async throws {
        // Device → host packets carry (remoteID = device stream, localID = ours).
        let localID = message.arg1
        switch message.command {
        case .okay:
            guard let stream = streams[localID] else {
                try await send(ADBMessage(.clse, localID, message.arg0))
                return
            }
            if stream.remoteID == 0 { stream.didOpen(remoteID: message.arg0) } else { stream.didAcknowledge() }
        case .wrte:
            guard let stream = streams[localID] else {
                try await send(ADBMessage(.clse, 0, message.arg0))
                return
            }
            stream.didReceive(message.payload)
            try await send(ADBMessage(.okay, localID, message.arg0))
        case .clse:
            guard let stream = streams.removeValue(forKey: localID) else { return }
            stream.didClose()
            if stream.claimCloseSend() { try? await send(ADBMessage(.clse, localID, message.arg0)) }
        case .cnxn, .auth, .open, .stls:
            break
        }
    }

    private func fail(_ error: Error) {
        isConnected = false
        connection.cancel()
        let pending = streams.values
        streams.removeAll()
        pending.forEach { $0.didClose(error: error) }
    }
}

final class OneShotGate: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if used { return false }
        used = true
        return true
    }
}

/// Races `operation` against a timer. Unlike a task group, this returns as soon as the timer fires;
/// `onTimeout` must unblock the abandoned work (for example by closing its socket or stream).
/// Cancelling the caller cancels the work and runs `onTimeout` so blocked waits end promptly.
func withTimeout<T: Sendable>(_ seconds: Double, action: String, onTimeout: (@Sendable () -> Void)? = nil,
                              _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let gate = OneShotGate()
    let work = WorkHandle()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            let timer = Task {
                try? await Task.sleep(for: .seconds(seconds))
                guard !Task.isCancelled, gate.claim() else { return }
                onTimeout?()
                continuation.resume(throwing: ADBError.timedOut(action))
            }
            work.set(Task {
                do {
                    let value = try await operation()
                    timer.cancel()
                    if gate.claim() { continuation.resume(returning: value) }
                } catch {
                    timer.cancel()
                    if gate.claim() { continuation.resume(throwing: error) }
                }
            })
        }
    } onCancel: {
        work.cancel()
        onTimeout?()
    }
}

private final class WorkHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var cancelled = false

    func set(_ task: Task<Void, Never>) {
        lock.lock()
        self.task = task
        let cancelNow = cancelled
        lock.unlock()
        if cancelNow { task.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }
}
