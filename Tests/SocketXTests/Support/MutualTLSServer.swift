import Foundation
import Network
import Security

/// An HTTPS server on the loopback interface that requires a client certificate, for the in process mutual TLS rows.
///
/// Each connection answers one request from `respond` with `Connection: close` and then closes, or, in `rawRead`
/// mode, reads raw bytes without parsing them until the time is up and then closes. The verify block runs only on a
/// full handshake, so `handshakes` counts full handshakes and records the leaf each presented.
final class MutualTLSServer: @unchecked Sendable {

    struct Handshake {
        let leaf: Data?
        let accepted: Bool
    }

    enum Mode {
        case http
        case rawRead(seconds: TimeInterval)
    }

    typealias Responder = (_ method: String, _ path: String) -> (Int, [String: String], Data)

    private let identity: SecIdentity
    private let clientCA: SecCertificate
    private let refuse: Set<Data>
    private let maxTLSVersion: tls_protocol_version_t?
    private let mode: Mode
    private let respond: Responder
    private let queue = DispatchQueue(label: "MutualTLSServer")
    private let lock = NSLock()
    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private var _handshakes: [Handshake] = []
    private var _requestLines: [String] = []
    private var _connectionCount = 0

    init(identity: SecIdentity, clientCA: SecCertificate, refuse: Set<Data> = [],
         maxTLSVersion: tls_protocol_version_t? = nil, mode: Mode = .http,
         respond: @escaping Responder = { _, _ in (404, [:], Data()) }) {
        self.identity = identity
        self.clientCA = clientCA
        self.refuse = refuse
        self.maxTLSVersion = maxTLSVersion
        self.mode = mode
        self.respond = respond
    }

    var handshakes: [Handshake] { lock.lock(); defer { lock.unlock() }; return _handshakes }
    var requestLines: [String] { lock.lock(); defer { lock.unlock() }; return _requestLines }
    /// TCP connections accepted, whether or not their handshake succeeded.
    var connectionCount: Int { lock.lock(); defer { lock.unlock() }; return _connectionCount }

    /// Starts listening on a new port and returns `https://localhost:<port>`.
    func start() async throws -> URL {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        guard let local = sec_identity_create(identity) else { throw URLError(.cannotLoadFromNetwork) }
        sec_protocol_options_set_local_identity(options, local)
        sec_protocol_options_set_peer_authentication_required(options, true)
        sec_protocol_options_add_tls_application_protocol(options, "http/1.1")
        sec_protocol_options_set_tls_tickets_enabled(options, true)
        sec_protocol_options_set_tls_resumption_enabled(options, true)
        if let maxTLSVersion { sec_protocol_options_set_max_tls_protocol_version(options, maxTLSVersion) }
        sec_protocol_options_set_verify_block(options, { [weak self] _, trust, complete in
            complete(self?.verify(trust) ?? false)
        }, queue)

        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters, on: .any)
        keep(listener)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<URL, Error>) in
            let once = Once()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard let port = listener.port?.rawValue else { return }
                    once.run { c.resume(returning: URL(string: "https://localhost:\(port)")!) }
                case .failed(let error):
                    once.run { c.resume(throwing: error) }
                case .cancelled:
                    once.run { c.resume(throwing: URLError(.cancelled)) }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    /// Runs its first block only.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false

        func run(_ block: () -> Void) {
            lock.lock()
            let first = !done
            done = true
            lock.unlock()
            if first { block() }
        }
    }

    private func keep(_ listener: NWListener) {
        lock.lock(); self.listener = listener; lock.unlock()
    }

    func stop() {
        lock.lock()
        let listener = self.listener
        let open = connections
        self.listener = nil
        connections.removeAll()
        lock.unlock()
        listener?.cancel()
        open.forEach { $0.cancel() }
    }

    private func verify(_ trust: sec_trust_t) -> Bool {
        let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
        SecTrustSetPolicies(secTrust, SecPolicyCreateSSL(false, nil))
        SecTrustSetAnchorCertificates(secTrust, [clientCA] as CFArray)
        SecTrustSetAnchorCertificatesOnly(secTrust, true)
        var accepted = SecTrustEvaluateWithError(secTrust, nil)
        let chain = (SecTrustCopyCertificateChain(secTrust) as? [SecCertificate]) ?? []
        let leaf = chain.first.map { SecCertificateCopyData($0) as Data }
        if let leaf, refuse.contains(leaf) { accepted = false }
        lock.lock(); _handshakes.append(Handshake(leaf: leaf, accepted: accepted)); lock.unlock()
        return accepted
    }

    private func accept(_ connection: NWConnection) {
        lock.lock(); _connectionCount += 1; connections.append(connection); lock.unlock()
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .ready:
                switch self.mode {
                case .http:
                    self.read(connection, Data())
                case .rawRead(let seconds):
                    self.queue.asyncAfter(deadline: .now() + seconds) { connection.cancel() }
                    self.drain(connection)
                }
            case .failed, .waiting:
                connection.cancel()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func drain(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] _, _, isComplete, error in
            guard error == nil, !isComplete else { return }
            self?.drain(connection)
        }
    }

    private func read(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
                let lines = head.components(separatedBy: "\r\n")
                var length = 0
                for line in lines.dropFirst() where line.lowercased().hasPrefix("content-length:") {
                    length = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
                }
                if buffer.distance(from: end.upperBound, to: buffer.endIndex) < length, !isComplete, error == nil {
                    return self.read(connection, buffer)
                }
                return self.answer(connection, requestLine: lines.first ?? "")
            }
            if isComplete || error != nil { return connection.cancel() }
            self.read(connection, buffer)
        }
    }

    private func answer(_ connection: NWConnection, requestLine: String) {
        lock.lock(); _requestLines.append(requestLine); lock.unlock()
        let parts = requestLine.split(separator: " ")
        let method = parts.first.map(String.init) ?? ""
        let path = parts.count > 1 ? String(parts[1]) : ""
        let (status, headers, body) = respond(method, path)
        var head = "HTTP/1.1 \(status) Status\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [weak self] _ in
            self?.queue.asyncAfter(deadline: .now() + 0.5) { connection.cancel() }
        })
    }
}
