import Foundation
import SocketXWire

/// What a task drives once its connection exists. `FrameSocket` in production; a test can
/// stand one up around a `FrameConnection` with a fake sink.
protocol FrameHandle: AnyObject {
    var connection: FrameConnection! { get }
    func cancel()
    func sendPing(_ handler: @escaping @Sendable (Error?) -> Void)
}

/// A WebSocket through an MTE Relay, shaped like `URLSessionWebSocketTask`.
///
/// Create one with `SocketXClient.webSocketTask(with:)`, then use it as you use a
/// `URLSessionWebSocketTask`: `resume()`, `send(_:)`, a `receive()` loop, and
/// `cancel(with:reason:)`. Messages you send are encrypted with MTE, and messages you receive
/// arrive decrypted, as `URLSessionWebSocketTask.Message`.
///
/// `resume()` returns at once. Discovery, the dial and the pairing run in the background;
/// messages sent before the connection opens are held and go out first, in order.
///
/// Differences from `URLSessionWebSocketTask`:
/// - `URLSessionWebSocketDelegate`'s open and close callbacks are not called. The connection's
///   end is visible where it always is too: `receive()` throws, and `closeCode` is set.
/// - A relay refusal throws `SocketXError.relayError`, or `.clientCertificateRefused` for a refused
///   client certificate. A network failure throws the error URLSession raised, except the TLS
///   kinds of a client built with TLS options.
public final class SocketXWebSocketTask: @unchecked Sendable {

    /// Where a connect's requests go: the app's session, or a session per connect built from TLS options.
    enum SessionSource {
        case app(URLSession)
        case tls(SocketXTLSState)
    }

    /// The request passed to `webSocketTask(with:)`.
    public let originalRequest: URLRequest

    private let source: SessionSource
    private let protocols: [String]
    /// Recursive: a send completion handler may send again, and it runs under the lock
    /// while held messages are flushed in order.
    private let lock = NSRecursiveLock()

    private var _state: URLSessionTask.State = .suspended
    private var socket: FrameHandle?
    private var opened = false
    private var openBeforeAttach: (Int, [String: [String]])?
    private var closeRequested: (URLSessionWebSocketTask.CloseCode, Data?)?
    private var cancelled = false
    private var early: [(URLSessionWebSocketTask.Message, (Error?) -> Void)] = []
    private var inbox: [URLSessionWebSocketTask.Message] = []
    private var waiters: [(Result<URLSessionWebSocketTask.Message, Error>) -> Void] = []
    private var openWaiters: [(Result<URLResponse, Error>) -> Void] = []
    private var terminal: Error?
    private var _closeCode: URLSessionWebSocketTask.CloseCode = .invalid
    private var _closeReason: Data?
    private var _response: HTTPURLResponse?
    /// The session this task built for its connect, invalidated once the task has ended and the
    /// connect no longer creates tasks on it.
    private var ownedSession: URLSession?
    private var connectFinished = false

    init(source: SessionSource, request: URLRequest, protocols: [String]) {
        self.source = source
        self.originalRequest = request
        self.protocols = protocols
    }

    /// As on `URLSessionTask`.
    public var state: URLSessionTask.State { lock.lock(); defer { lock.unlock() }; return _state }

    /// The close code, once the connection has closed cleanly; `.invalid` until then.
    public var closeCode: URLSessionWebSocketTask.CloseCode { lock.lock(); defer { lock.unlock() }; return _closeCode }

    /// The close reason, once the connection has closed.
    public var closeReason: Data? { lock.lock(); defer { lock.unlock() }; return _closeReason }

    /// Your backend's response to the WebSocket upgrade, once it has accepted. Its headers are
    /// the backend's, carried back through the relay, so a negotiated subprotocol is here.
    public var response: URLResponse? { lock.lock(); defer { lock.unlock() }; return _response }

    /// The largest message `send` accepts, in bytes, once your backend has accepted: the relay's
    /// `maxMessageBytes`, or less if the message would need more than the relay's fragment limit.
    /// A larger send fails with `SocketXError.messageTooLarge`. Nil before the open. SocketX's
    /// addition; `URLSessionWebSocketTask` has no equivalent.
    public var maxMessageBytes: Int? {
        lock.lock(); defer { lock.unlock() }
        guard opened, let socket else { return nil }
        return socket.connection.maxSendBytes
    }

    // MARK: Lifecycle

    /// Returns once your backend has accepted the WebSocket, with its response: the moment
    /// `URLSessionWebSocketDelegate`'s `didOpenWithProtocol` marks for a plain task. Throws
    /// whatever ended the task first. Most apps never need this, because sends before the open
    /// are held; it is for code that must know the socket is up, such as a bridge that reports
    /// "connected".
    public func opened() async throws -> URLResponse {
        try await withCheckedThrowingContinuation { c in
            lock.lock()
            if let response = _response { lock.unlock(); return c.resume(returning: response) }
            if let terminal { lock.unlock(); return c.resume(throwing: terminal) }
            openWaiters.append { c.resume(with: $0) }
            lock.unlock()
        }
    }

    /// Starts the connection. Returns at once, as `URLSessionTask.resume()` does.
    public func resume() {
        lock.lock()
        guard _state == .suspended else { lock.unlock(); return }
        _state = .running
        lock.unlock()

        guard let url = originalRequest.url else {
            return end(error: SocketXError.protocolError("the request has no URL"))
        }
        var headers: [String: [String]] = [:]
        for (name, value) in originalRequest.allHTTPHeaderFields ?? [:] { headers[name] = [value] }
        if !protocols.isEmpty { headers["Sec-WebSocket-Protocol"] = [protocols.joined(separator: ", ")] }
        let path = Path.fromUrl(url.absoluteString)

        Task {
            do {
                let (session, tls) = try connectSession()
                let socket = try await FrameSocket.connect(session: session, relay: url, path: path,
                                                           headers: headers, listener: self, tls: tls)
                attach(socket)
            } catch {
                end(error: Self.publicError(error))
            }
            finishConnect()
        }
    }

    private func finishConnect() {
        lock.lock(); connectFinished = true; lock.unlock()
        releaseSessionIfEnded()
    }

    /// The app's session, or a new one for this connect whose identity is already read.
    private func connectSession() throws -> (URLSession, SocketXTLSChallengeHandler?) {
        switch source {
        case .app(let session):
            return (session, nil)
        case .tls(let state):
            let handler = try state.makeHandler()
            let session = state.makeSession(delegate: handler)
            lock.lock(); ownedSession = session; lock.unlock()
            return (session, handler)
        }
    }

    /// Creating a task on an invalidated session raises, so this waits for the connect to finish too.
    private func releaseSessionIfEnded() {
        lock.lock()
        guard connectFinished, terminal != nil, let session = ownedSession else { lock.unlock(); return }
        ownedSession = nil
        lock.unlock()
        session.finishTasksAndInvalidate()
    }

    /// Closes the connection with `closeCode`, as `URLSessionWebSocketTask` does.
    public func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        lock.lock()
        guard terminal == nil, closeRequested == nil else { lock.unlock(); return }
        closeRequested = (closeCode, reason)
        _state = .canceling
        let socket = self.socket
        lock.unlock()
        socket?.connection.close(code: closeCode.rawValue, reason: reason.map { String(decoding: $0, as: UTF8.self) } ?? "")
    }

    /// Drops the connection at once; `receive()` then throws `URLError(.cancelled)`.
    public func cancel() {
        lock.lock()
        cancelled = true
        _state = .canceling
        let socket = self.socket
        lock.unlock()
        if let socket { socket.cancel() } else { end(error: URLError(.cancelled)) }
    }

    // MARK: Send

    /// Encrypts and sends one message. Before the connection opens it is held and sent first.
    public func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
        lock.lock()
        if let terminal { lock.unlock(); return completionHandler(terminal) }
        if closeRequested != nil || cancelled { lock.unlock(); return completionHandler(Self.notConnected) }
        guard opened, let socket else {
            early.append((message, completionHandler))
            lock.unlock()
            return
        }
        lock.unlock()
        completionHandler(Self.send(message, on: socket.connection))
    }

    public func send(_ message: URLSessionWebSocketTask.Message) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            send(message) { error in if let error { c.resume(throwing: error) } else { c.resume() } }
        }
    }

    private static func send(_ message: URLSessionWebSocketTask.Message, on connection: FrameConnection) -> Error? {
        do {
            let accepted: Bool
            switch message {
            case .string(let s): accepted = try connection.send(text: s)
            case .data(let d): accepted = try connection.send(data: [UInt8](d))
            @unknown default: return SocketXError.protocolError("an unknown message kind")
            }
            return accepted ? nil : notConnected
        } catch let e as FrameConnection.SendError {
            return SocketXError.messageTooLarge(e.description)
        } catch {
            return publicError(error)
        }
    }

    // MARK: Receive

    /// The next message, decrypted. Throws once the connection has ended and every message
    /// that arrived before that has been read.
    public func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void) {
        lock.lock()
        if !inbox.isEmpty {
            let m = inbox.removeFirst()
            lock.unlock()
            return completionHandler(.success(m))
        }
        if let terminal { lock.unlock(); return completionHandler(.failure(terminal)) }
        waiters.append(completionHandler)
        lock.unlock()
    }

    public func receive() async throws -> URLSessionWebSocketTask.Message {
        try await withCheckedThrowingContinuation { c in
            receive { c.resume(with: $0) }
        }
    }

    private func deliver(_ message: URLSessionWebSocketTask.Message) {
        lock.lock()
        if waiters.isEmpty {
            inbox.append(message)
            lock.unlock()
        } else {
            let w = waiters.removeFirst()
            lock.unlock()
            w(.success(message))
        }
    }

    /// Sends a WebSocket ping to the relay, as `URLSessionWebSocketTask.sendPing` does.
    public func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) {
        lock.lock()
        let socket = opened ? self.socket : nil
        let terminal = self.terminal
        lock.unlock()
        guard let socket else { return pongReceiveHandler(terminal ?? Self.notConnected) }
        socket.sendPing(pongReceiveHandler)
    }

    // MARK: Connection events

    func attach(_ socket: FrameHandle) {
        lock.lock()
        self.socket = socket
        let cancelNow = cancelled
        let close = closeRequested
        let open = openBeforeAttach
        openBeforeAttach = nil
        lock.unlock()
        if cancelNow {
            socket.cancel()
        } else if let (code, reason) = close {
            socket.connection.close(code: code.rawValue, reason: reason.map { String(decoding: $0, as: UTF8.self) } ?? "")
        } else if let (status, headers) = open {
            completeOpen(socket, status: status, headers: headers)
        }
    }

    /// Sends what was held before the open, in order, then lets sends through directly.
    private func completeOpen(_ socket: FrameHandle, status: Int, headers: [String: [String]]) {
        lock.lock()
        let held = early
        early.removeAll()
        _response = HTTPURLResponse(url: originalRequest.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                    headerFields: headers.mapValues { $0.joined(separator: ", ") })
        for (message, handler) in held { handler(Self.send(message, on: socket.connection)) }
        opened = true
        let response = _response!
        let ow = openWaiters
        openWaiters.removeAll()
        lock.unlock()
        for w in ow { w(.success(response)) }
        SocketXLog.write(.info, category: "SocketX",
                         message: "\(originalRequest.url?.host ?? ""): open, MTE-encrypted (frame v2, Kyber-1024 pair)")
    }

    /// Ends the task: every waiting and future `receive()` throws `error` once the inbox is empty.
    private func end(error: Error, code: URLSessionWebSocketTask.CloseCode = .invalid, reason: Data? = nil) {
        lock.lock()
        guard terminal == nil else { lock.unlock(); return }
        terminal = error
        _state = .completed
        _closeCode = code
        _closeReason = reason
        let held = early
        early.removeAll()
        let w = inbox.isEmpty ? waiters : []
        if inbox.isEmpty { waiters.removeAll() }
        let ow = openWaiters
        openWaiters.removeAll()
        lock.unlock()
        for o in ow { o(.failure(error)) }
        for (_, handler) in held { handler(error) }
        for waiter in w { waiter(.failure(error)) }
        releaseSessionIfEnded()
    }

    static func publicError(_ error: Error) -> Error {
        switch error {
        case let f as FrameFailure:
            switch f {
            case .relay(let e) where e.code == 484 && ClientCertificateRefusal.relayReasons.contains(e.reason):
                // A close carries the reason as its only text; it says nothing more.
                return SocketXError.clientCertificateRefused(token: e.reason, message: e.message == e.reason ? "" : e.message)
            case .relay(let e): return SocketXError.relayError(code: e.code, token: e.reason, message: e.message)
            case .tls(let e): return e
            case .refused(let status): return SocketXError.upstreamRefused(status: status)
            case .protocolViolation(let m): return SocketXError.protocolError(m)
            case .codec(let m): return SocketXError.codecError(m)
            // The caller sees the network failure URLSession raised, unchanged.
            case .transport(let e): return e
            }
        case let e as WireError: return SocketXError.protocolError(e.description)
        default: return error
        }
    }

    /// What URLSessionWebSocketTask reports for a socket that is no longer connected.
    static var notConnected: Error { POSIXError(.ENOTCONN) }
}

extension SocketXWebSocketTask: FrameConnectionListener {

    func frameDidOpen(status: Int, headers: [String: [String]]) {
        lock.lock()
        guard let socket else {
            // The open outran attach(); attach() finishes it.
            openBeforeAttach = (status, headers)
            lock.unlock()
            return
        }
        lock.unlock()
        completeOpen(socket, status: status, headers: headers)
    }

    func frameDidReceive(text: String) { deliver(.string(text)) }

    func frameDidReceive(data: [UInt8]) { deliver(.data(Data(data))) }

    func frameDidReceiveGoaway() {
        SocketXLog.write(.info, category: "SocketX", message: "\(originalRequest.url?.host ?? ""): the relay is shutting down (GOAWAY)")
    }

    func frameDidRekey() {
        SocketXLog.write(.info, category: "SocketX", message: "\(originalRequest.url?.host ?? ""): keys renewed (in-band rekey)")
    }

    func frameDidClose(code: Int, reason: String, failure: FrameFailure?) {
        let host = originalRequest.url?.host ?? ""
        if let failure {
            SocketXLog.write(.error, category: "SocketX", message: "\(host): \(failure)")
            end(error: Self.publicError(failure), reason: reason.isEmpty ? nil : Data(reason.utf8))
        } else {
            SocketXLog.write(.info, category: "SocketX", message: "\(host): closed \(code) \(reason.isEmpty ? "(no reason)" : reason)")
            // As URLSessionWebSocketTask: a clean close sets closeCode, and receive() then
            // throws "Socket is not connected".
            end(error: Self.notConnected, code: URLSessionWebSocketTask.CloseCode(rawValue: code) ?? .invalid,
                reason: reason.isEmpty ? nil : Data(reason.utf8))
        }
    }
}
