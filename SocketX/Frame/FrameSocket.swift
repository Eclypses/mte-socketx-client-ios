import Foundation
import SocketXWire

/// Discovery, the dial, and the bridge from `URLSessionWebSocketTask` to a `FrameConnection`.
///
/// The sequence is the Go reference client's `Setup`: `GET /api/mte-relay?frameVersions=2`
/// answers the token and every bound both ends share; the socket is dialled at the document's
/// `wsPath` with subprotocol `mte-relay.v2`; then OPEN, OPEN_ACK, REQUEST and RESPONSE run over
/// it. The upstream `path` is not the dialled path: it travels encrypted in the REQUEST metadata,
/// and the relay appends it to its configured upstream. The same as the Android FrameSocket.
final class FrameSocket: MessageSink, FrameHandle {

    static let subprotocol = "mte-relay.v2"
    private static let defaultWsPath = "/ws"
    private static let maxDiscoveryBytes = 1 << 20

    let discovery: Discovery
    let token: Token
    private(set) var connection: FrameConnection!
    private let task: URLSessionWebSocketTask
    private let tls: SocketXTLSChallengeHandler?
    private let queueLock = NSLock()
    private var queued = 0
    private var closed = false
    private var watchdog: DispatchSourceTimer?

    private init(discovery: Discovery, token: Token, task: URLSessionWebSocketTask, tls: SocketXTLSChallengeHandler?) {
        self.discovery = discovery
        self.token = token
        self.task = task
        self.tls = tls
    }

    /// Fetches discovery and dials. The open itself completes on the receive loop and is
    /// reported to `listener`.
    ///
    /// - Parameters:
    ///   - relay: the relay origin, `https://` or `wss://`; its path is ignored.
    ///   - path: the upstream path and query, with or without a leading slash.
    ///   - headers: caller headers, carried encrypted to the upstream.
    ///   - tls: the delegate of `session` when the client was built with TLS options; it classifies failures.
    static func connect(
        session: URLSession,
        relay: URL,
        path: String,
        headers: [String: [String]],
        listener: FrameConnectionListener,
        pairs: ((Discovery) -> PairDraftFactory)? = nil,
        rekeyAfterBytes: Int? = nil,
        tls: SocketXTLSChallengeHandler? = nil
    ) async throws -> FrameSocket {
        guard var origin = URLComponents(url: relay, resolvingAgainstBaseURL: false), let hostName = origin.host else {
            throw FrameFailure.protocolViolation("\(relay) has no host")
        }
        let secure = origin.scheme == "wss" || origin.scheme == "https"
        origin.scheme = secure ? "https" : "http"
        origin.path = ""
        origin.query = nil
        origin.fragment = nil
        let host = hostName + (origin.port.map { ":\($0)" } ?? "")

        // Section 8.1. A path the relay would refuse fails here, before discovery and a Kyber
        // pairing, rather than after them.
        let upstreamPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        do {
            try Path.write(upstreamPath)
        } catch {
            throw FrameFailure.protocolViolation("the URL's path cannot be sent to the relay: \(error)")
        }

        let (token, discovery) = try await fetchDiscovery(session: session, origin: origin, tls: tls)
        guard discovery.selectFrameVersion() != nil else {
            throw FrameFailure.protocolViolation("the relay speaks frame versions \(discovery.frameVersions); this client speaks 2")
        }
        guard discovery.kyberStrength == MteConnectionPairDraft.kyberStrength else {
            throw FrameFailure.protocolViolation("the relay pairs at Kyber \(discovery.kyberStrength); this client at \(MteConnectionPairDraft.kyberStrength)")
        }
        // A test that supplies its own pairing has no MTE library to profile.
        if pairs == nil { try checkProfile(host: hostName, discovery: discovery) }

        var ws = origin
        ws.scheme = secure ? "wss" : "ws"
        ws.path = discovery.wsPath.flatMap { $0.isEmpty ? nil : $0 } ?? defaultWsPath
        // The relay ignores it; a load balancer in front of it may route on it.
        ws.queryItems = [URLQueryItem(name: "route", value: token.clientIdHex)]
        var request = URLRequest(url: ws.url!)
        request.setValue(subprotocol, forHTTPHeaderField: "Sec-WebSocket-Protocol")

        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = discovery.maxFrameBytes + Envelope.size
        let socket = FrameSocket(discovery: discovery, token: token, task: task, tls: tls)
        let maxRequestSeconds = discovery.raw["maxRequestSeconds"]?.numberText.flatMap(Double.init) ?? 0
        socket.connection = FrameConnection(
            sink: socket,
            pairs: pairs?(discovery) ?? MtePairDraftFactory(
                sequenceWindow: discovery.sequenceWindow, timeWindow: UInt64(max(discovery.timeWindow, 0))),
            listener: listener,
            params: .init(
                token: token, host: host, path: upstreamPath,
                headers: headers, maxFrameBytes: discovery.maxFrameBytes, maxMessageBytes: discovery.maxMessageBytes,
                maxMetadataBytes: discovery.maxMetadataBytes[.mke] ?? discovery.maxFrameBytes,
                runTimeout: maxRequestSeconds, maxPairBytes: discovery.maxPairBytes,
                maxPairSeconds: discovery.maxPairSeconds, rekeyAfterBytes: rekeyAfterBytes,
                pingInterval: TimeInterval(discovery.pingIntervalSeconds ?? 0)))

        task.resume()
        // URLSessionWebSocketTask queues sends until the upgrade completes, so OPEN can go now;
        // the subprotocol is checked on the first message, when the response exists.
        try socket.connection.start()
        socket.receiveLoop()
        socket.watch(pingInterval: TimeInterval(discovery.pingIntervalSeconds ?? 0))
        return socket
    }

    /// Ticks the connection five times per PING interval until it closes: a PING when due,
    /// and the silence check. None if the relay announces no interval.
    private func watch(pingInterval: TimeInterval) {
        guard pingInterval > 0 else { return }
        let period = max(pingInterval / 5, 1)
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + period, repeating: period)
        timer.setEventHandler { [weak self, weak timer] in
            guard let self, let connection = self.connection, connection.isOpenOrOpening else {
                timer?.cancel()
                return
            }
            connection.tick()
        }
        watchdog = timer
        timer.resume()
    }

    /// Section 12: the client compares the relay's MTE profile with its own and refuses to pair
    /// on a mismatch. Settings only, as Relay does: the probe differs between the client build of
    /// the MTE library and the server build by design, so comparing the whole string would
    /// refuse every correct deployment.
    private static func checkProfile(host: String, discovery: Discovery) throws {
        let mine = MteProfileSource.profile
        // Reported by the pairing, which names the cause; a settings comparison would not.
        guard !mine.probeFailed, !discovery.mteProfile.isEmpty else { return }
        let comparison = mine.compared(toServer: MteProfile(discovery.mteProfile))
        guard comparison.compatible else {
            throw FrameFailure.protocolViolation(
                "MTE profile mismatch with \(host) on \(comparison.mismatched.joined(separator: ", ")). "
                    + "The relay reports \"\(discovery.mteProfile)\" and this client is \"\(mine.text)\"; "
                    + "the two library builds cannot interoperate.")
        }
    }

    private static func fetchDiscovery(session: URLSession, origin: URLComponents,
                                       tls: SocketXTLSChallengeHandler?) async throws -> (Token, Discovery) {
        var c = origin
        c.path = Discovery.endpoint
        c.queryItems = [URLQueryItem(name: "frameVersions", value: "2")]
        let (data, response) = try await get(c.url!, session: session, tls: tls)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            if let header = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: RelayError.header),
               let error = RelayError.parseHeader(header) {
                throw FrameFailure.relay(withMessage(error, body: data))
            }
            // A 404 here is nearly always a URL that is not a relay at all -- the upstream
            // itself, or a plain WebSocket server -- so say that.
            throw FrameFailure.protocolViolation(status == 404
                ? "\(origin.host ?? "") is not an MTE relay: \(Discovery.endpoint) answered 404. Point the request at the relay, not at the upstream WebSocket server."
                : "the relay's \(Discovery.endpoint) answered http \(status)")
        }
        guard data.count <= maxDiscoveryBytes else { throw FrameFailure.protocolViolation("discovery over \(maxDiscoveryBytes) bytes") }
        let obj = try Json.parseObject(String(decoding: data, as: UTF8.self))
        guard let tokenText = obj["clientId"]?.stringValue else { throw FrameFailure.protocolViolation("discovery carried no clientId") }
        guard let relayDoc = obj["relay"]?.objectValue else { throw FrameFailure.protocolViolation("discovery carried no relay document") }
        return (try Token.parse(tokenText), try Discovery.parse(relayDoc))
    }

    /// A GET through a data task, so a failure can be read against what that task's connection saw.
    private static func get(_ url: URL, session: URLSession, tls: SocketXTLSChallengeHandler?) async throws -> (Data, URLResponse) {
        let holder = TaskHolder()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<(Data, URLResponse), Error>) in
                let task = session.dataTask(with: url) { data, response, error in
                    if let error {
                        c.resume(throwing: holder.task.map { Self.classify(error, task: $0, tls: tls) } ?? error)
                    } else if let response {
                        c.resume(returning: (data ?? Data(), response))
                    } else {
                        c.resume(throwing: URLError(.badServerResponse))
                    }
                }
                holder.start(task)
            }
        } onCancel: {
            holder.cancel()
        }
    }

    /// The TLS kind of a failed task, as a frame failure, or the error unchanged.
    static func classify(_ error: Error, task: URLSessionTask, tls: SocketXTLSChallengeHandler?) -> Error {
        guard let tls else { return error }
        let classified = tls.classify(error, task: task)
        if let kind = classified as? SocketXError { return FrameFailure.tls(kind) }
        return classified
    }

    /// The relay's message from an error body: an ERROR frame, or the JSON `{"message": ...}` its TLS gate writes.
    static func withMessage(_ error: RelayError, body: Data) -> RelayError {
        let bytes = [UInt8](body)
        if let envelope = try? Envelope.read(bytes), envelope.kind == .error,
           bytes.count >= Envelope.size + Int(envelope.length),
           let frame = try? ErrorFrame.read(Array(bytes[Envelope.size ..< Envelope.size + Int(envelope.length)])),
           frame.code == error.code, frame.reason == error.reason {
            return RelayError(code: error.code, reason: error.reason, message: frame.message)
        }
        if let message = (try? Json.parseObject(String(decoding: body, as: UTF8.self)))?["message"]?.stringValue {
            return RelayError(code: error.code, reason: error.reason, message: message)
        }
        return error
    }

    /// The discovery task, set before it starts so its own completion can read it.
    private final class TaskHolder: @unchecked Sendable {
        private let lock = NSLock()
        private var _task: URLSessionTask?
        private var cancelled = false

        var task: URLSessionTask? { lock.lock(); defer { lock.unlock() }; return _task }

        func start(_ task: URLSessionTask) {
            lock.lock(); _task = task; let cancelled = self.cancelled; lock.unlock()
            if cancelled { task.cancel() }
            task.resume()
        }

        func cancel() {
            lock.lock(); cancelled = true; let task = _task; lock.unlock()
            task?.cancel()
        }
    }

    // MARK: Receive

    private var checkedSubprotocol = false

    private func receiveLoop() {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                if !self.checkedSubprotocol {
                    self.checkedSubprotocol = true
                    let chosen = (self.task.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Sec-WebSocket-Protocol")
                    if chosen != Self.subprotocol {
                        self.connection.socketDidFail(FrameFailure.protocolViolation(
                            "the relay answered subprotocol \(chosen ?? "(none)"), not \(Self.subprotocol)"))
                        self.close(code: 1002, reason: "subprotocol")
                        return
                    }
                }
                switch message {
                case .data(let data):
                    self.connection.receive([UInt8](data))
                case .string:
                    // Section 9: every frame is one binary message. A text message is not a frame.
                    self.connection.socketDidFail(FrameFailure.protocolViolation("a text WebSocket message"))
                    self.close(code: 1002, reason: "text message")
                    return
                @unknown default:
                    return
                }
                if self.connection.isOpenOrOpening { self.receiveLoop() }
            case .failure(let error):
                let code = self.task.closeCode
                if code != .invalid {
                    let reason = self.task.closeReason.map { String(decoding: $0, as: UTF8.self) } ?? ""
                    self.connection.socketDidClose(code: code.rawValue, reason: reason)
                } else {
                    let status = (self.task.response as? HTTPURLResponse)?.statusCode
                    if let header = (self.task.response as? HTTPURLResponse)?.value(forHTTPHeaderField: RelayError.header),
                       let relayError = RelayError.parseHeader(header) {
                        self.connection.socketDidFail(FrameFailure.relay(relayError))
                    } else if let status, status != 101 {
                        self.connection.socketDidFail(FrameFailure.protocolViolation("the WebSocket upgrade answered http \(status)"))
                    } else {
                        // The upgrade may reuse discovery's connection and see no certificate request of its own.
                        self.connection.socketDidFail(Self.classify(error, task: self.task, tls: self.tls))
                    }
                }
            }
        }
    }

    // MARK: MessageSink

    func send(_ message: [UInt8]) -> Bool {
        queueLock.lock()
        if closed { queueLock.unlock(); return false }
        queued += message.count
        queueLock.unlock()
        let size = message.count
        task.send(.data(Data(message))) { [weak self] _ in
            guard let self else { return }
            self.queueLock.lock(); self.queued -= size; self.queueLock.unlock()
            // A failed send surfaces on the receive loop as the task's failure.
        }
        return true
    }

    /// `CloseCode(rawValue:)` accepts any code (it is an imported C enum), and URLSessionWebSocketTask
    /// sends 3000–4999 unchanged: measured 2026-11-25, 4001 reached a plain WebSocket server as 4001.
    func close(code: Int, reason: String) {
        queueLock.lock()
        if closed { queueLock.unlock(); return }
        closed = true
        queueLock.unlock()
        let closeCode = URLSessionWebSocketTask.CloseCode(rawValue: code) ?? .protocolError
        task.cancel(with: closeCode, reason: reason.isEmpty ? nil : Data(reason.utf8))
    }

    var queuedBytes: Int {
        queueLock.lock(); defer { queueLock.unlock() }
        return queued
    }

    /// A WebSocket ping to the relay, as URLSessionWebSocketTask.sendPing.
    func sendPing(_ handler: @escaping @Sendable (Error?) -> Void) {
        task.sendPing(pongReceiveHandler: handler)
    }

    /// Drops the connection at once.
    func cancel() {
        task.cancel()
    }
}
