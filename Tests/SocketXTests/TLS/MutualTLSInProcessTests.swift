import XCTest
import Network
import Security
import SocketXWire
@testable import SocketX

/// The mutual TLS rows that run on CI against an in process server (design rows N0, N1, rotation, identity presented,
/// refusals under TLS 1.3 and 1.2, T1, U1, P1, M1, M1r and the 484 mapping; A3 needs a keychain and skips). Every
/// row starts its own server on a new port, so a TLS session one row leaves behind cannot resume in another. Each
/// result is printed as a `SOCKETX_MTLS_ROW` line and attached to the test.
final class MutualTLSInProcessTests: XCTestCase {

    private var servers: [MutualTLSServer] = []
    private var ca: SecCertificate!
    private var serverIdentity: SecIdentity!
    private var client: (identity: SecIdentity, leaf: Data)!
    private var second: (identity: SecIdentity, leaf: Data)!
    private var clientIdentity: SocketXClientIdentity!
    private var secondIdentity: SocketXClientIdentity!

    override func setUpWithError() throws {
        ca = try MtlsFixtures.ca()
        serverIdentity = try MtlsFixtures.identity("server.p12").identity
        client = try MtlsFixtures.identity("client.p12")
        second = try MtlsFixtures.identity("second.p12")
        clientIdentity = try SocketXClientIdentity.pkcs12(MtlsFixtures.data("client.p12"), password: MtlsFixtures.password)
        secondIdentity = try SocketXClientIdentity.pkcs12(MtlsFixtures.data("second.p12"), password: MtlsFixtures.password)
    }

    override func tearDown() {
        servers.forEach { $0.stop() }
        servers.removeAll()
        super.tearDown()
    }

    func testTheFixtureServerCertificateIsNotAboutToExpire() throws {
        let notAfter = try MtlsFixtures.serverNotAfter()
        XCTAssertGreaterThan(notAfter.timeIntervalSinceNow, 30 * 86_400,
                             "The test server certificate expires \(notAfter); run scripts/make_mtls_fixtures.sh and commit the output")
    }

    // MARK: N0, N1 and rotation

    /// One method, so N0 always runs first and decides how N1 and rotation count; each on its own server and port.
    func testN0ThenN1ThenRotation() async throws {
        // N0, the control: the test's own session and delegate, two requests, a new connection for each.
        let (s1, url1) = try await startServer()
        let session = URLSession(configuration: .default, delegate: ControlDelegate(identity: client.identity, ca: ca),
                                 delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        for i in 0..<2 { _ = try await session.data(from: url1.appendingPathComponent("n0-\(i)")) }
        XCTAssertEqual(s1.connectionCount, 2, "N0 proves nothing unless each request had its own connection")
        let n0 = s1.handshakes.count

        // N1: two library connects with an identity set; each builds its own session.
        let (s2, url2) = try await startServer()
        let library = tlsClient(clientIdentity, anchors: [ca])
        for _ in 0..<2 { _ = await connect(library, url2) }
        XCTAssertEqual(s2.connectionCount, 2)
        let n1 = s2.handshakes.count

        // Rotation: the connect after setClientIdentity presents the new identity.
        let (s3, url3) = try await startServer()
        let rotating = tlsClient(clientIdentity, anchors: [ca])
        _ = await connect(rotating, url3)
        try rotating.setClientIdentity(secondIdentity)
        _ = await connect(rotating, url3)
        let leaves = s3.handshakes.compactMap(\.leaf)
        let named = leaves.map { $0 == client.leaf ? "client" : $0 == second.leaf ? "second" : "other" }
        let summary = "N0 \(n0) full handshakes for 2 connections on one session; N1 \(n1) for 2 library connects; "
            + "rotation presented \(named)"

        switch (n0, n1) {
        case (1, 2):
            await record("N0, N1, rotation", "decisive: the server resumes within a session and the library's connects "
                         + "do not resume across sessions. \(summary)")
            XCTAssertEqual(leaves, [client.leaf, second.leaf])
        case (2, _):
            await record("N0, N1, rotation", "inconclusive on CI: no resumption observed within one session (the "
                         + "client may offer no ticket), so N1 and rotation say nothing about a shared cache. \(summary)")
            XCTAssertEqual(n1, 2)
            XCTAssertEqual(leaves, [client.leaf, second.leaf])
        case (1, 1):
            await record("N0, N1, rotation", "URLSessions share the TLS session cache: the library's second connect "
                         + "resumed. \(summary)")
            XCTAssertTrue(leaves == [client.leaf] || leaves == [client.leaf, second.leaf], summary)
        default:
            XCTFail("unexpected handshake counts. \(summary)")
        }
    }

    // MARK: Identity, refusals, trust

    func testTheIdentityIsPresentedOnDiscovery() async throws {
        let (server, url) = try await startServer()
        let error = await connect(tlsClient(clientIdentity, anchors: [ca]), url)
        guard case .protocolError(let message)? = error as? SocketXError else { return XCTFail("\(String(describing: error))") }
        XCTAssertTrue(message.contains("is not an MTE relay"), message)
        XCTAssertEqual(server.handshakes.compactMap(\.leaf), [client.leaf])
        XCTAssertEqual(server.requestLines.first, "GET \(Discovery.endpoint)?frameVersions=2 HTTP/1.1")
    }

    func testRefusalsAreHandshakeRefusedUnderTls13AndTls12() async throws {
        let other = try SocketXClientIdentity.pkcs12(MtlsFixtures.data("other-ca-client.p12"), password: MtlsFixtures.password)
        let rows: [(name: String, identity: SocketXClientIdentity?, refuse: Set<Data>)] = [
            ("R1 shape, no identity", nil, []),
            ("refused identity", clientIdentity, [client.leaf]),
            ("other-ca-client", other, []),
        ]
        let versions: [(tls_protocol_version_t, String)] = [(.TLSv13, "TLS 1.3"), (.TLSv12, "TLS 1.2")]
        for (version, label) in versions {
            for row in rows {
                let (server, url) = try await startServer(refuse: row.refuse, maxTLSVersion: version)
                let error = await connect(tlsClient(row.identity, anchors: [ca]), url)
                let (rawServer, rawURL) = try await startServer(refuse: row.refuse, maxTLSVersion: version)
                let raw = try await rawGet(rawURL, identity: row.identity)
                await record("\(row.name), \(label)", "library: \(Self.chain(error)); raw: \(Self.chain(raw.error)); "
                             + "handler: \(Self.chain(raw.classified)); challenge recorded: \(raw.challenged)")
                XCTAssertEqual((error as? SocketXError).flatMap(Self.refusalToken), "handshake_refused",
                               "\(row.name), \(label): \(String(describing: error))")
                XCTAssertEqual((raw.classified as? SocketXError).flatMap(Self.refusalToken), "handshake_refused",
                               "\(row.name), \(label), raw: \(String(describing: raw.error))")
                XCTAssertTrue(server.requestLines.isEmpty, "\(row.name), \(label): no request may reach the server")
                XCTAssertTrue(rawServer.requestLines.isEmpty)
            }
        }
    }

    func testTrustedCertificatesConnectAndOtherTrustDoesNot() async throws {
        let (anchored, url) = try await startServer()
        let reached = await connect(tlsClient(clientIdentity, anchors: [ca]), url)
        guard case .protocolError? = reached as? SocketXError else { return XCTFail("\(String(describing: reached))") }
        XCTAssertEqual(anchored.requestLines.count, 1)

        // No anchors: the system's trust, which does not hold the test CA.
        let (system, systemURL) = try await startServer()
        let untrusted = await connect(tlsClient(clientIdentity, anchors: nil), systemURL)
        guard case .serverCertificateUntrusted? = untrusted as? SocketXError else {
            return XCTFail("\(String(describing: untrusted))")
        }
        XCTAssertTrue(system.requestLines.isEmpty)

        // Anchors that did not issue the relay's certificate: the library's own evaluation refuses it.
        let (wrong, wrongURL) = try await startServer()
        let notIssuer = try MtlsFixtures.certificate(of: second.identity)
        let refused = await connect(tlsClient(clientIdentity, anchors: [notIssuer]), wrongURL)
        guard case .serverCertificateUntrusted(let message)? = refused as? SocketXError else {
            return XCTFail("\(String(describing: refused))")
        }
        XCTAssertTrue(message.hasPrefix("the relay's certificate is not trusted: "), message)
        XCTAssertTrue(wrong.requestLines.isEmpty)
        await record("T1 shape", "system trust: \(Self.chain(untrusted)); other anchors: \(message)")
    }

    func testAnUnreadableKeychainIdentitySendsNothing() async throws {
        let (server, url) = try await startServer()
        let label = "socketx-absent-\(UUID().uuidString)"
        let error = await connect(tlsClient(.keychain(label: label), anchors: [ca]), url)
        guard case .clientIdentityUnavailable(let message)? = error as? SocketXError else {
            return XCTFail("\(String(describing: error))")
        }
        XCTAssertTrue(message.hasPrefix("The client identity \(label) could not be loaded: "), message)
        XCTAssertEqual(server.connectionCount, 0)
        await record("U1", message)
    }

    func testAKeychainIdentityIsPresented() async throws {
        let label = "socketx-test-client"
        SecItemDelete([kSecValueRef as String: client.identity] as CFDictionary)
        let status = SecItemAdd([kSecValueRef as String: client.identity, kSecAttrLabel as String: label] as CFDictionary, nil)
        if status == errSecMissingEntitlement {
            throw XCTSkip("an unsigned test bundle cannot use the keychain (\(status)); A3 needs a signed host app, which SocketX does not have, so it stays unproven")
        }
        XCTAssertEqual(status, errSecSuccess)
        defer { SecItemDelete([kSecValueRef as String: client.identity] as CFDictionary) }
        let (server, url) = try await startServer()
        _ = await connect(tlsClient(.keychain(label: label), anchors: [ca]), url)
        XCTAssertEqual(server.handshakes.compactMap(\.leaf), [client.leaf])
    }

    func testPkcs12FormsAndTheirErrors() throws {
        XCTAssertNoThrow(try SocketXClientIdentity.pkcs12(MtlsFixtures.data("client.p12"), password: MtlsFixtures.password))

        let modern = Result { try SocketXClientIdentity.pkcs12(MtlsFixtures.data("client-modern.p12"), password: MtlsFixtures.password) }
        switch modern {
        case .success:
            recordNow("P1", "the OpenSSL 3 default PKCS#12 (PBES2, AES-256-CBC, SHA256 MAC) loads")
        case .failure(let error):
            recordNow("P1", "the OpenSSL 3 default PKCS#12 fails: \(error.localizedDescription)")
        }
        if #available(iOS 18, macOS 15, *) {
            XCTAssertNoThrow(try modern.get())
        } else if case .failure(let error) = modern {
            XCTAssertTrue(error.localizedDescription.hasPrefix("Could not read the PKCS#12 data ("), error.localizedDescription)
        }

        XCTAssertThrowsError(try SocketXClientIdentity.pkcs12(MtlsFixtures.data("client.p12"), password: "wrong")) { error in
            XCTAssertEqual(error as? SocketXError, .invalidConfiguration(PKCS12.wrongPassword))
        }
        XCTAssertThrowsError(try SocketXClientIdentity.pkcs12(MtlsFixtures.data("nokey.p12"), password: MtlsFixtures.password)) { error in
            XCTAssertEqual(error as? SocketXError, .invalidConfiguration(PKCS12.noKey))
        }
        XCTAssertThrowsError(try SocketXClientIdentity.pkcs12(Data([1, 2, 3]), password: "x")) { error in
            guard case .invalidConfiguration(let message)? = error as? SocketXError else { return XCTFail("\(error)") }
            self.recordNow("P1 unreadable", message)
            XCTAssertTrue(message.hasPrefix("Could not read the PKCS#12 data (OSStatus ") || message == PKCS12.wrongPassword, message)
        }
    }

    // MARK: 484

    func testThe484ReasonsAtDiscoveryAndOnTheUpgrade() async throws {
        for reason in ClientCertificateRefusal.relayReasons.sorted() {
            let payload = ErrorFrame(code: 484, reason: reason, message: "the relay says \(reason)").bytes
            let body = Data(Envelope(kind: .error, length: UInt32(payload.count)).bytes + payload)
            let (_, url) = try await startServer { _, path in
                path.hasPrefix(Discovery.endpoint) ? (484, [RelayError.header: "484 \(reason)"], body) : (404, [:], Data())
            }
            let error = await connect(tlsClient(clientIdentity, anchors: [ca]), url)
            XCTAssertEqual(error as? SocketXError, .clientCertificateRefused(token: reason, message: "the relay says \(reason)"))
        }

        // The JSON body the relay's TLS gate writes; this server requires a certificate, so the client presents one.
        let json = Data(#"{"message":"this host requires a client certificate"}"#.utf8)
        let (_, jsonURL) = try await startServer { _, path in
            path.hasPrefix(Discovery.endpoint)
                ? (484, [RelayError.header: "484 client_cert_required", "Content-Type": "application/json"], json)
                : (404, [:], Data())
        }
        let required = await connect(tlsClient(clientIdentity, anchors: [ca]), jsonURL)
        XCTAssertEqual(required as? SocketXError,
                       .clientCertificateRefused(token: "client_cert_required", message: "this host requires a client certificate"))

        // Discovery answers and the WebSocket upgrade gets the 484.
        let document = Self.discoveryDocument()
        let (upgrade, upgradeURL) = try await startServer { _, path in
            path.hasPrefix(Discovery.endpoint)
                ? (200, ["Content-Type": "application/json"], document)
                : (484, [RelayError.header: "484 client_cert_forbidden", "Content-Type": "application/json"], json)
        }
        let forbidden = await connect(tlsClient(clientIdentity, anchors: [ca]), upgradeURL)
        XCTAssertEqual(forbidden as? SocketXError, .clientCertificateRefused(token: "client_cert_forbidden", message: ""))
        XCTAssertEqual(upgrade.requestLines.count, 2)
        XCTAssertTrue(upgrade.requestLines.last?.hasPrefix("GET /ws?route=") == true, "\(upgrade.requestLines)")
    }

    // MARK: M1 and M1r

    /// M1: the server accepts the certificate, reads for 15 s, then closes. Past the window, so a network error.
    func testM1ADropPastTheWindowIsANetworkError() async throws {
        let (_, url) = try await startServer(mode: .rawRead(seconds: 15))
        let upload = StreamingUpload(handler: try makeHandler(clientIdentity))
        let result = await upload.run(uploadRequest(url), chunks: 30)
        await record("M1", "raw: \(Self.chain(result.error)); classified: \(Self.chain(result.classified)); "
                     + "from the certificate request: \(String(describing: result.sinceRequest))")
        XCTAssertNotNil(result.error)
        XCTAssertFalse(result.classified is SocketXError, "\(String(describing: result.classified))")
        guard let since = result.sinceRequest else { return XCTFail("the server asked for no certificate") }
        XCTAssertGreaterThan(since, SocketXTLSChallengeHandler.refusalWindow)
    }

    /// M1r: the server refuses the leaf while the client streams at 1 KiB per second.
    func testM1rARefusalWhileStreamingIsHandshakeRefused() async throws {
        let (_, url) = try await startServer(refuse: [client.leaf], mode: .rawRead(seconds: 15))
        let upload = StreamingUpload(handler: try makeHandler(clientIdentity))
        let result = await upload.run(uploadRequest(url), chunks: 30)
        await record("M1r", "raw: \(Self.chain(result.error)); classified: \(Self.chain(result.classified)); "
                     + "from the certificate request: \(String(describing: result.sinceRequest))")
        XCTAssertEqual((result.classified as? SocketXError).flatMap(Self.refusalToken), "handshake_refused",
                       "\(String(describing: result.error))")
    }

    // MARK: Helpers

    private func startServer(refuse: Set<Data> = [], maxTLSVersion: tls_protocol_version_t? = nil,
                             mode: MutualTLSServer.Mode = .http,
                             respond: @escaping MutualTLSServer.Responder = { _, _ in (404, [:], Data()) }) async throws
        -> (MutualTLSServer, URL) {
        let server = MutualTLSServer(identity: serverIdentity, clientCA: ca, refuse: refuse, maxTLSVersion: maxTLSVersion,
                                     mode: mode, respond: respond)
        servers.append(server)
        return (server, try await server.start())
    }

    private func tlsClient(_ identity: SocketXClientIdentity?, anchors: [SecCertificate]?) -> SocketXClient {
        SocketXClient(configuration: .default, tls: SocketXTLSOptions(clientIdentity: identity, trustedCertificates: anchors))
    }

    private func makeHandler(_ identity: SocketXClientIdentity?) throws -> SocketXTLSChallengeHandler {
        SocketXTLSChallengeHandler(identity: try identity?.resolve(), anchors: [ca])
    }

    /// Connects through the public API and returns what ended the task, or nil once it opened.
    private func connect(_ client: SocketXClient, _ url: URL) async -> Error? {
        let task = client.webSocketTask(with: url.appendingPathComponent("chat"))
        task.resume()
        let watchdog = Task {
            do {
                try await Task.sleep(nanoseconds: 30_000_000_000)
                task.cancel()
            } catch {}
        }
        defer { watchdog.cancel() }
        do {
            _ = try await task.opened()
            task.cancel()
            return nil
        } catch {
            return error
        }
    }

    /// One GET on a session whose delegate is the library's handler: the raw error and the handler's verdict.
    private func rawGet(_ url: URL, identity: SocketXClientIdentity?) async throws
        -> (error: Error?, classified: Error?, challenged: Bool) {
        let handler = try makeHandler(identity)
        let probe = ChallengeProbe(handler: handler)
        let session = URLSession(configuration: .default, delegate: probe, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let holder = TaskHolder()
        return await withCheckedContinuation { c in
            let task = session.dataTask(with: url.appendingPathComponent("raw")) { _, _, error in
                let classified = holder.task.flatMap { task in error.map { handler.classify($0, task: task) } }
                c.resume(returning: (error, classified, probe.challenged))
            }
            holder.task = task
            task.resume()
        }
    }

    private func uploadRequest(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url.appendingPathComponent("upload"))
        request.httpMethod = "POST"
        return request
    }

    static func refusalToken(_ error: SocketXError) -> String? {
        if case .clientCertificateRefused(let token, _) = error { return token }
        return nil
    }

    /// The error and its underlying chain, with the CFNetwork stream domain and code where present.
    static func chain(_ error: Error?) -> String {
        guard let error else { return "no error" }
        var parts: [String] = []
        var current: NSError? = error as NSError
        while let e = current {
            let domain = e.userInfo["_kCFStreamErrorDomainKey"].map { "\($0)" } ?? "-"
            let code = e.userInfo["_kCFStreamErrorCodeKey"].map { "\($0)" } ?? "-"
            parts.append("\(e.domain) \(e.code) (stream \(domain)/\(code)): \(e.localizedDescription)")
            current = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return parts.joined(separator: " <- ")
    }

    static func discoveryDocument() -> Data {
        let token = (try? Token([UInt8](repeating: 7, count: Token.size)).text) ?? ""
        let relay = #"{"discoverySchema":1,"buildVersion":"test","frameVersions":[2],"mteProfile":"","kyberStrength":1024,"#
            + #""maxFrameBytes":65536,"maxMessageBytes":1048576,"maxMetadataBytes":{"MKE":61439},"transports":["ws"],"#
            + #""wsPath":"/ws"}"#
        return Data(#"{"clientId":"\#(token)","relay":\#(relay)}"#.utf8)
    }

    private func record(_ row: String, _ text: String) async {
        print("SOCKETX_MTLS_ROW \(row) [\(ProcessInfo.processInfo.operatingSystemVersionString)]: \(text)")
        await MainActor.run { self.attach(row, text) }
    }

    private func recordNow(_ row: String, _ text: String) {
        print("SOCKETX_MTLS_ROW \(row) [\(ProcessInfo.processInfo.operatingSystemVersionString)]: \(text)")
        attach(row, text)
    }

    private func attach(_ row: String, _ text: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = row
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// N0's own delegate: answers the certificate request with `identity` and trusts only `ca`.
private final class ControlDelegate: NSObject, URLSessionTaskDelegate {
    let identity: SecIdentity
    let ca: SecCertificate

    init(identity: SecIdentity, ca: SecCertificate) {
        self.identity = identity
        self.ca = ca
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodClientCertificate:
            completionHandler(.useCredential, URLCredential(identity: identity, certificates: nil, persistence: .forSession))
        case NSURLAuthenticationMethodServerTrust:
            guard let trust = challenge.protectionSpace.serverTrust else { return completionHandler(.cancelAuthenticationChallenge, nil) }
            SecTrustSetAnchorCertificates(trust, [ca] as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            if SecTrustEvaluateWithError(trust, nil) {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        default:
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

/// Forwards to the library's handler and notes whether the server asked for a certificate.
private final class ChallengeProbe: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let handler: SocketXTLSChallengeHandler
    private let lock = NSLock()
    private var _challenged = false

    init(handler: SocketXTLSChallengeHandler) { self.handler = handler }

    var challenged: Bool { lock.lock(); defer { lock.unlock() }; return _challenged }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodClientCertificate {
            lock.lock(); _challenged = true; lock.unlock()
        }
        handler.urlSession(session, task: task, didReceive: challenge, completionHandler: completionHandler)
    }
}

private final class TaskHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var _task: URLSessionTask?

    var task: URLSessionTask? {
        get { lock.lock(); defer { lock.unlock() }; return _task }
        set { lock.lock(); _task = newValue; lock.unlock() }
    }
}

/// Shaped like a streamed upload: a bound stream pair fed 1 KiB per second, challenges forwarded to the library's
/// handler, and the failure classified in didCompleteWithError.
private final class StreamingUpload: NSObject, URLSessionDataDelegate, @unchecked Sendable {

    struct Result {
        let error: Error?
        let classified: Error?
        let sinceRequest: Duration?
    }

    let handler: SocketXTLSChallengeHandler
    private let lock = NSLock()
    private var input: InputStream?
    private let output: OutputStream
    private var requestedAt: ContinuousClock.Instant?
    private var finish: ((Result) -> Void)?

    init(handler: SocketXTLSChallengeHandler) {
        self.handler = handler
        var input: InputStream?
        var output: OutputStream?
        Stream.getBoundStreams(withBufferSize: 65536, inputStream: &input, outputStream: &output)
        self.input = input
        self.output = output!
    }

    func run(_ request: URLRequest, chunks: Int) async -> Result {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }
        let output = self.output
        Thread.detachNewThread {
            output.open()
            let chunk = [UInt8](repeating: 0x61, count: 1024)
            for _ in 0..<chunks {
                if output.streamStatus == .error || output.streamStatus == .closed { break }
                _ = chunk.withUnsafeBufferPointer { output.write($0.baseAddress!, maxLength: $0.count) }
                Thread.sleep(forTimeInterval: 1)
            }
            output.close()
        }
        return await withCheckedContinuation { c in
            lock.lock(); finish = { c.resume(returning: $0) }; lock.unlock()
            session.uploadTask(withStreamedRequest: request).resume()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodClientCertificate {
            lock.lock(); requestedAt = ContinuousClock.now; lock.unlock()
        }
        handler.urlSession(session, task: task, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, needNewBodyStream completionHandler: @escaping (InputStream?) -> Void) {
        lock.lock(); let stream = input; input = nil; lock.unlock()
        completionHandler(stream)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let since = requestedAt.map { ContinuousClock.now - $0 }
        let done = finish
        finish = nil
        lock.unlock()
        done?(Result(error: error, classified: error.map { handler.classify($0, task: task) }, sinceRequest: since))
    }
}
