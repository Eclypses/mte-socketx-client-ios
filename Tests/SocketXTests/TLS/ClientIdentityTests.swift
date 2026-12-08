import XCTest
import Security
@testable import SocketX

/// The TLS API without a network: identity and options equality, the init(session:) guard, the delegate shape, and
/// the `handshake_refused` rule with a controlled clock.
final class ClientIdentityTests: XCTestCase {

    private final class Clock: @unchecked Sendable {
        var now = ContinuousClock.now
    }

    private final class NoSender: NSObject, URLAuthenticationChallengeSender {
        func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
        func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
        func cancel(_ challenge: URLAuthenticationChallenge) {}
    }

    private func pkcs12(_ name: String) throws -> SocketXClientIdentity {
        try SocketXClientIdentity.pkcs12(MtlsFixtures.data(name), password: MtlsFixtures.password)
    }

    func testIdentitiesCompareByWhatTheyPresent() throws {
        XCTAssertEqual(try pkcs12("client.p12"), try pkcs12("client.p12"))
        XCTAssertNotEqual(try pkcs12("client.p12"), try pkcs12("second.p12"))
        XCTAssertEqual(SocketXClientIdentity.keychain(label: "a"), .keychain(label: "a"))
        XCTAssertNotEqual(SocketXClientIdentity.keychain(label: "a"), .keychain(label: "a", accessGroup: "g"))
        let identity = try MtlsFixtures.identity("client.p12").identity
        XCTAssertEqual(SocketXClientIdentity.identity(identity), .identity(identity))
        XCTAssertNotEqual(SocketXClientIdentity.identity(identity), .keychain(label: "a"))
    }

    func testAPkcs12IdentitySendsNoRoot() throws {
        guard case .pkcs12(_, let intermediates, let leaf) = try pkcs12("client.p12").source else { return XCTFail() }
        // client.p12 holds the leaf and the self signed test CA, so nothing goes after the leaf.
        XCTAssertTrue(intermediates.isEmpty)
        XCTAssertEqual(leaf, try MtlsFixtures.identity("client.p12").leaf)
    }

    func testOptionsCompareTrustAsSets() throws {
        let ca = try MtlsFixtures.ca()
        let other = try MtlsFixtures.certificate(of: MtlsFixtures.identity("second.p12").identity)
        XCTAssertEqual(SocketXTLSOptions(trustedCertificates: [ca, other]), SocketXTLSOptions(trustedCertificates: [other, ca]))
        XCTAssertEqual(SocketXTLSOptions(trustedCertificates: []), SocketXTLSOptions())
        XCTAssertNotEqual(SocketXTLSOptions(trustedCertificates: [ca]), SocketXTLSOptions())
        XCTAssertNil(SocketXTLSOptions(trustedCertificates: []).anchors)
        XCTAssertNotEqual(SocketXTLSOptions(clientIdentity: .keychain(label: "a")), SocketXTLSOptions())
    }

    func testSetClientIdentityNeedsTlsOptions() throws {
        XCTAssertThrowsError(try SocketXClient(session: .shared).setClientIdentity(nil)) { error in
            guard case .invalidConfiguration(let message)? = error as? SocketXError else { return XCTFail("\(error)") }
            XCTAssertTrue(message.contains("init(configuration:tls:)"), message)
        }
        XCTAssertNoThrow(try SocketXClient(tls: SocketXTLSOptions()).setClientIdentity(.keychain(label: "a")))
    }

    func testAnAbsentKeychainIdentityNamesItsLabel() {
        XCTAssertThrowsError(try SocketXClientIdentity.keychain(label: "socketx-absent").resolve()) { error in
            guard case .clientIdentityUnavailable(let message)? = error as? SocketXError else { return XCTFail("\(error)") }
            XCTAssertTrue(message.hasPrefix("The client identity socketx-absent could not be loaded: "), message)
        }
    }

    func testNoLibraryDelegateAnswersSessionLevelChallenges() {
        // Connection level challenges then reach the task level method, which is the one that records them.
        XCTAssertFalse(SocketXTLSChallengeHandler.instancesRespond(to: NSSelectorFromString("URLSession:didReceiveChallenge:completionHandler:")))
        XCTAssertTrue(SocketXTLSChallengeHandler.instancesRespond(
            to: NSSelectorFromString("URLSession:task:didReceiveChallenge:completionHandler:")))
    }

    func testTheHandlerPresentsTheIdentityOnlyWhenOneIsSet() throws {
        let identity = try MtlsFixtures.identity("client.p12").identity
        let task = URLSession.shared.dataTask(with: URL(string: "https://relay.example/")!)
        var answer: (URLSession.AuthChallengeDisposition, URLCredential?)?
        SocketXTLSChallengeHandler(identity: ResolvedClientIdentity(identity: identity, certificates: []), anchors: nil)
            .urlSession(.shared, task: task, didReceive: challenge(NSURLAuthenticationMethodClientCertificate)) { answer = ($0, $1) }
        XCTAssertEqual(answer?.0, .useCredential)
        XCTAssertNotNil(answer?.1?.identity)
        SocketXTLSChallengeHandler(identity: nil, anchors: nil)
            .urlSession(.shared, task: task, didReceive: challenge(NSURLAuthenticationMethodClientCertificate)) { answer = ($0, $1) }
        XCTAssertEqual(answer?.0, .performDefaultHandling)
    }

    /// The shared answer a forwarding delegate calls, as Relay's streaming classes do.
    func testAForwardedChallengeIsAnsweredAndRecordedForItsTask() throws {
        let identity = try MtlsFixtures.identity("client.p12").identity
        let handler = SocketXTLSChallengeHandler(identity: ResolvedClientIdentity(identity: identity, certificates: []),
                                                 anchors: nil)
        var answer: URLSession.AuthChallengeDisposition?
        handler.handle(challenge(NSURLAuthenticationMethodClientCertificate), taskIdentifier: 5) { disposition, _ in
            answer = disposition
        }
        XCTAssertEqual(answer, .useCredential)
        let drop = URLError(.networkConnectionLost)
        XCTAssertEqual(token(handler.classify(drop, taskIdentifier: 5, responded: false)), "handshake_refused")
        XCTAssertNil(token(handler.classify(drop, taskIdentifier: 5, responded: true)), "a response arrived")
        XCTAssertNil(token(handler.classify(drop, taskIdentifier: 6, responded: false)), "another task saw no request")
    }

    func testASecIdentityIsResolvedWithItsLeaf() throws {
        let identity = try MtlsFixtures.identity("client.p12").identity
        let resolved = try SocketXClientIdentity.identity(identity).resolve()
        XCTAssertNotNil(SocketXClientIdentity.leafCertificate(of: resolved.identity))
    }

    // MARK: handshake_refused

    func testTheRefusalWindowIsTimedFromTheLatestRequest() {
        let clock = Clock()
        let handler = SocketXTLSChallengeHandler(identity: nil, anchors: nil, now: { clock.now })
        let task = newTask()
        let drop = URLError(.networkConnectionLost)
        XCTAssertNil(token(handler.classify(drop, task: task)), "no certificate request on this task")

        requested(handler, task)
        clock.now = clock.now.advanced(by: .seconds(9))
        XCTAssertEqual(token(handler.classify(drop, task: task)), "handshake_refused")
        clock.now = clock.now.advanced(by: .seconds(2))
        XCTAssertNil(token(handler.classify(drop, task: task)), "11 s after the request")
        XCTAssertEqual((handler.classify(drop, task: task) as? URLError)?.code, .networkConnectionLost)

        requested(handler, task)
        clock.now = clock.now.advanced(by: .seconds(5))
        XCTAssertEqual(token(handler.classify(drop, task: task)), "handshake_refused", "timed from the latest request")
        XCTAssertNil(token(handler.classify(drop, task: newTask())), "another task saw no request")
        XCTAssertEqual(token(handler.classify(POSIXError(.ECONNRESET), task: task)), "handshake_refused")
    }

    func testTimeoutsCancelsAndMissingPathsAreNeverRefusals() {
        let handler = SocketXTLSChallengeHandler(identity: nil, anchors: nil)
        let task = newTask()
        requested(handler, task)
        let codes: [URLError.Code] = [.timedOut, .cancelled, .notConnectedToInternet, .internationalRoamingOff, .dataNotAllowed]
        for code in codes {
            XCTAssertEqual((handler.classify(URLError(code), task: task) as? URLError)?.code, code)
        }
    }

    func testApplesRefusalCodesNeedNoRecordedRequest() {
        let handler = SocketXTLSChallengeHandler(identity: nil, anchors: nil)
        for code: URLError.Code in [.clientCertificateRejected, .clientCertificateRequired] {
            XCTAssertEqual(token(handler.classify(URLError(code), task: newTask())), "handshake_refused")
        }
    }

    func testTrustFailuresAreUntrustedNotRefused() {
        let handler = SocketXTLSChallengeHandler(identity: nil, anchors: nil)
        let task = newTask()
        requested(handler, task)
        let codes: [URLError.Code] = [.serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                                      .serverCertificateNotYetValid]
        for code in codes {
            guard case .serverCertificateUntrusted? = handler.classify(URLError(code), task: task) as? SocketXError else {
                return XCTFail("\(code)")
            }
        }
    }

    /// A relay refusing the client's certificate sends TLS alert 42, which URLSession reports as `-1202`, the server
    /// trust code. Once this task's own evaluation passed the relay's certificate, that code is the refusal.
    func testAServerTrustCodeAfterTrustPassedIsARefusal() {
        let clock = Clock()
        let handler = SocketXTLSChallengeHandler(identity: nil, anchors: nil, now: { clock.now })
        let task = newTask()
        handler.recordTrustPassed(taskIdentifier: task.taskIdentifier)
        requested(handler, task)
        for code in SocketXTLSChallengeHandler.untrustedCodes {
            XCTAssertEqual(token(handler.classify(URLError(code), task: task)), "handshake_refused", "\(code)")
        }
        clock.now = clock.now.advanced(by: .seconds(11))
        guard case .serverCertificateUntrusted? = handler.classify(URLError(.serverCertificateUntrusted), task: task) as? SocketXError else {
            return XCTFail("11 s after the request the code is the server's again")
        }
    }

    func testAServerTrustCodeNeedsBothAPassAndARequest() {
        let handler = SocketXTLSChallengeHandler(identity: nil, anchors: nil)
        let passedOnly = newTask()
        handler.recordTrustPassed(taskIdentifier: passedOnly.taskIdentifier)
        guard case .serverCertificateUntrusted? = handler.classify(URLError(.serverCertificateUntrusted), task: passedOnly) as? SocketXError else {
            return XCTFail("trust passed but no certificate request")
        }
        let requestedOnly = newTask()
        requested(handler, requestedOnly)
        guard case .serverCertificateUntrusted? = handler.classify(URLError(.serverCertificateUntrusted), task: requestedOnly) as? SocketXError else {
            return XCTFail("a certificate request but no trust pass")
        }
        let otherTask = newTask()
        requested(handler, otherTask)
        guard case .serverCertificateUntrusted? = handler.classify(URLError(.serverCertificateUntrusted), task: otherTask) as? SocketXError else {
            return XCTFail("another task's pass does not count")
        }
    }

    func testAServerTrustCodeAfterAnHTTPResponseIsNeverARefusal() {
        let handler = SocketXTLSChallengeHandler(identity: nil, anchors: nil)
        let task = newTask()
        handler.recordTrustPassed(taskIdentifier: task.taskIdentifier)
        requested(handler, task)
        let error = handler.classify(URLError(.serverCertificateUntrusted), taskIdentifier: task.taskIdentifier, responded: true)
        guard case .serverCertificateUntrusted? = error as? SocketXError else { return XCTFail("\(error)") }
    }

    // MARK: Helpers

    private func newTask() -> URLSessionTask {
        URLSession.shared.dataTask(with: URL(string: "https://relay.example/")!)
    }

    private func challenge(_ method: String) -> URLAuthenticationChallenge {
        URLAuthenticationChallenge(
            protectionSpace: URLProtectionSpace(host: "relay.example", port: 443, protocol: NSURLProtectionSpaceHTTPS,
                                                realm: nil, authenticationMethod: method),
            proposedCredential: nil, previousFailureCount: 0, failureResponse: nil, error: nil, sender: NoSender())
    }

    private func requested(_ handler: SocketXTLSChallengeHandler, _ task: URLSessionTask) {
        handler.urlSession(.shared, task: task, didReceive: challenge(NSURLAuthenticationMethodClientCertificate)) { _, _ in }
    }

    private func token(_ error: Error) -> String? {
        guard case .clientCertificateRefused(let token, _)? = error as? SocketXError else { return nil }
        return token
    }
}
