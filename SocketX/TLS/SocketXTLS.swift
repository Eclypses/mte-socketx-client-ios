import Foundation
import Security

/// The TLS options of a client built with `init(configuration:tls:)`. Trust is fixed; the identity changes with
/// `setClientIdentity`, and each connect takes a snapshot.
final class SocketXTLSState: @unchecked Sendable {

    let configuration: URLSessionConfiguration
    private let lock = NSLock()
    private var options: SocketXTLSOptions

    init(configuration: URLSessionConfiguration, options: SocketXTLSOptions) {
        self.configuration = configuration.copy() as? URLSessionConfiguration ?? configuration
        self.options = options
    }

    var current: SocketXTLSOptions {
        lock.lock(); defer { lock.unlock() }
        return options
    }

    func setIdentity(_ identity: SocketXClientIdentity?) {
        lock.lock(); defer { lock.unlock() }
        options.clientIdentity = identity
    }

    /// Resolves the identity before any connection exists, so a connect that cannot present it sends nothing.
    func makeHandler() throws -> SocketXTLSChallengeHandler {
        let snapshot = current
        return SocketXTLSChallengeHandler(identity: try snapshot.clientIdentity?.resolve(), anchors: snapshot.anchors)
    }

    /// One session per connect, so no connection or TLS session of an earlier identity is offered by this client.
    func makeSession(delegate: SocketXTLSChallengeHandler) -> URLSession {
        URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }
}

//// Answers one connect's TLS challenges and decides, from what each task saw, which failures are TLS kinds.
///
/// It implements only the task level challenge method: a delegate without the session level one receives the
/// connection level challenges (client certificate, server trust) there. Copied from Relay's
/// `RelayTLSChallengeHandler`; only the error type and its texts differ.
final class SocketXTLSChallengeHandler: NSObject, URLSessionTaskDelegate, @unchecked Sendable {

    /// A refusal arrives one round trip after the certificate request; a later failure is the network's.
    static let refusalWindow: Duration = .seconds(10)

    let hasIdentity: Bool
    private let credential: URLCredential?
    private let anchors: [SecCertificate]?
    private let now: @Sendable () -> ContinuousClock.Instant
    private let lock = NSLock()
    private var challengedAt: [Int: ContinuousClock.Instant] = [:]
    private var trustFailures: [Int: String] = [:]
    private var trustPassed: Set<Int> = []

    init(identity: ResolvedClientIdentity?,
         anchors: [SecCertificate]?,
         now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        hasIdentity = identity != nil
        // URLCredential traps on an empty certificates array, so no intermediates is nil.
        credential = identity.map {
            URLCredential(identity: $0.identity,
                          certificates: $0.certificates.isEmpty ? nil : $0.certificates,
                          persistence: .forSession)
        }
        self.anchors = anchors
        self.now = now
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        handle(challenge, taskIdentifier: task.taskIdentifier, completionHandler: completionHandler)
    }

    /// The challenge answer, for a delegate that forwards to this handler.
    func handle(_ challenge: URLAuthenticationChallenge,
                taskIdentifier: Int,
                completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodClientCertificate:
            recordCertificateRequest(taskIdentifier: taskIdentifier)
            if let credential {
                completionHandler(.useCredential, credential)
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
        case NSURLAuthenticationMethodServerTrust:
            guard let trust = challenge.protectionSpace.serverTrust else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            if let anchors {
                evaluate(trust, host: challenge.protectionSpace.host, anchors: anchors,
                         taskIdentifier: taskIdentifier, completionHandler: completionHandler)
            } else {
                noteSystemTrust(trust, host: challenge.protectionSpace.host,
                                taskIdentifier: taskIdentifier, completionHandler: completionHandler)
            }
        default:
            completionHandler(.performDefaultHandling, nil)
        }
    }

    /// Evaluation can fetch revocation data, so it runs on a global queue rather than the delegate queue.
    /// SecTrustEvaluateAsyncWithError must be called on the queue it calls back on.
    private static let trustQueue = DispatchQueue.global(qos: .userInitiated)

    private func evaluate(_ trust: SecTrust,
                          host: String,
                          anchors: [SecCertificate],
                          taskIdentifier: Int,
                          completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        Self.trustQueue.async {
            SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString))
            SecTrustSetAnchorCertificates(trust, anchors as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            let status = SecTrustEvaluateAsyncWithError(trust, Self.trustQueue) { trust, trusted, error in
                if trusted {
                    self.recordTrustPassed(taskIdentifier: taskIdentifier)
                    completionHandler(.useCredential, URLCredential(trust: trust))
                } else {
                    self.recordTrustFailure(taskIdentifier: taskIdentifier,
                                            error.map { CFErrorCopyDescription($0) as String } ?? "the trust evaluation failed")
                    completionHandler(.cancelAuthenticationChallenge, nil)
                }
            }
            if status != errSecSuccess {
                self.recordTrustFailure(taskIdentifier: taskIdentifier,
                                        "the trust evaluation did not start (\(PKCS12.statusText(status)))")
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }
    }

    /// System trust: evaluates the chain only to learn whether it passes, then leaves the decision to URLSession's
    /// default handling as before. A pass lets `classify` read a later `-1202` as the relay refusing this client's
    /// certificate (TLS alert 42, which URLSession reports with the server trust code) rather than the server's
    /// certificate failing. A failure records nothing, so URLSession reports it exactly as it always has.
    private func noteSystemTrust(_ trust: SecTrust,
                                 host: String,
                                 taskIdentifier: Int,
                                 completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        Self.trustQueue.async {
            SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString))
            let status = SecTrustEvaluateAsyncWithError(trust, Self.trustQueue) { _, trusted, _ in
                if trusted { self.recordTrustPassed(taskIdentifier: taskIdentifier) }
                completionHandler(.performDefaultHandling, nil)
            }
            if status != errSecSuccess { completionHandler(.performDefaultHandling, nil) }
        }
    }

    /// Recorded before the challenge is cancelled, so the task's failure always finds it.
    private func recordTrustFailure(taskIdentifier: Int, _ detail: String) {
        lock.lock()
        trustFailures[taskIdentifier] = detail
        lock.unlock()
    }

    /// Recorded before the challenge is answered, so a later failure on the task always finds it. Internal for tests.
    func recordTrustPassed(taskIdentifier: Int) {
        lock.lock()
        trustPassed.insert(taskIdentifier)
        lock.unlock()
    }

    /// Records the latest certificate request for a task, so a task that opens a second connection is timed from
    /// its own handshake.
    func recordCertificateRequest(taskIdentifier: Int) {
        let instant = now()
        lock.lock()
        challengedAt[taskIdentifier] = instant
        lock.unlock()
    }

    /// The TLS kind `error` is on `task`, or `error` unchanged. Read when the task fails, before anything else
    /// runs on its connection.
    func classify(_ error: Error, task: URLSessionTask) -> Error {
        classify(error, taskIdentifier: task.taskIdentifier, responded: task.response != nil)
    }

    /// A failure is `handshake_refused` when the relay asked this task for a certificate, the failure came within
    /// ``refusalWindow`` of the latest request, no HTTP response arrived, and it is not a timeout, a cancel, a
    /// missing network path or another TLS kind. `-1205` and `-1206` skip the first two conditions only.
    ///
    /// A server trust code (`-1202` and the like) is `handshake_refused` too when this task's own evaluation already
    /// passed the relay's certificate: a relay refusing the client's certificate sends TLS alert 42, which URLSession
    /// reports with the same code as an untrusted server.
    func classify(_ error: Error, taskIdentifier: Int, responded: Bool) -> Error {
        if error is SocketXError { return error }
        lock.lock()
        let requestedAt = challengedAt[taskIdentifier]
        let trustFailure = trustFailures[taskIdentifier]
        let passed = trustPassed.contains(taskIdentifier)
        lock.unlock()
        if let trustFailure { return SocketXError.serverCertificateUntrusted("the relay's certificate is not trusted: \(trustFailure)") }
        let code = (error as? URLError)?.code
        if let code, Self.untrustedCodes.contains(code) {
            if passed, !responded, let requestedAt, now() - requestedAt <= Self.refusalWindow { return refused(error) }
            return SocketXError.serverCertificateUntrusted("the relay's certificate is not trusted: \(Self.describe(error))")
        }
        if responded { return error }
        if let code, code == .timedOut || code == .cancelled || Self.pathCodes.contains(code) { return error }
        if let code, code == .clientCertificateRejected || code == .clientCertificateRequired { return refused(error) }
        guard let requestedAt, now() - requestedAt <= Self.refusalWindow else { return error }
        return refused(error)
    }

    private func refused(_ error: Error) -> SocketXError {
        let why = hasIdentity
            ? "the relay refused the identity presented: it may be expired, revoked, from a CA the relay does not "
                + "trust, or not allowed on this host"
            : "no client identity is set; set one in SocketXTLSOptions or with setClientIdentity"
        return .clientCertificateRefused(
            token: ClientCertificateRefusal.handshakeRefused,
            message: "the TLS handshake failed right after the relay asked for a client certificate; \(why) "
                + "(\(Self.describe(error)))")
    }

    /// The trust failures URLSession reports under its default handling.
    static let untrustedCodes: [URLError.Code] = [
        .serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
        .serverCertificateNotYetValid,
    ]

    /// No network path: these fail before any handshake, whatever the timing says.
    static let pathCodes: [URLError.Code] = [.notConnectedToInternet, .internationalRoamingOff, .dataNotAllowed]

    static func describe(_ error: Error) -> String {
        let e = error as NSError
        return "\(e.domain) \(e.code): \(e.localizedDescription)"
    }
}

// The reason tokens of `SocketXError.clientCertificateRefused`.
enum ClientCertificateRefusal {
    /// Local: the handshake failed right after the relay asked for a certificate. Never in a registry.
    static let handshakeRefused = "handshake_refused"
    /// The relay's 484 reasons for a client certificate, from discovery, the upgrade, ERROR or close 4084.
    static let relayReasons: Set<String> = ["client_cert_required", "client_cert_forbidden", "authz_revoked"]
}

/// An identity read and ready to present, with the intermediates sent after its leaf.
struct ResolvedClientIdentity {
    let identity: SecIdentity
    let certificates: [SecCertificate]
}

/// PKCS#12 reading, with the error text every platform uses.
enum PKCS12 {
    static let wrongPassword = "The PKCS#12 password is wrong."
    static let noKey = "The PKCS#12 data holds no private key with its certificate."

    static func unreadable(_ detail: String) -> String {
        "Could not read the PKCS#12 data (\(detail)). The password may be wrong, or the file may use PBES2 or AES "
            + "encryption or a SHA256 MAC, which older iOS and Android versions cannot read. Export it with: openssl "
            + "pkcs12 -export -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg sha1 -in client.crt -inkey "
            + "client.key -certfile ca.crt -out client.p12"
    }

    /// The first identity in `data`, its leaf's DER, and the intermediates (leaf and self signed root left out).
    static func read(_ data: Data, password: String) throws -> (identity: SecIdentity, intermediates: [SecCertificate], leaf: Data) {
        var items: CFArray?
        let status = SecPKCS12Import(data as CFData, [kSecImportExportPassphrase as String: password] as CFDictionary, &items)
        switch status {
        case errSecSuccess: break
        case errSecAuthFailed: throw SocketXError.invalidConfiguration(wrongPassword)
        default: throw SocketXError.invalidConfiguration(unreadable(statusText(status)))
        }
        let entries = (items as? [[String: Any]]) ?? []
        guard let entry = entries.first(where: { $0[kSecImportItemIdentity as String] != nil }),
              let found = entry[kSecImportItemIdentity as String] else {
            throw SocketXError.invalidConfiguration(noKey)
        }
        guard CFGetTypeID(found as CFTypeRef) == SecIdentityGetTypeID() else { throw SocketXError.invalidConfiguration(noKey) }
        let identity = found as! SecIdentity
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate else {
            throw SocketXError.invalidConfiguration(noKey)
        }
        let leaf = SecCertificateCopyData(certificate) as Data
        let chain = (entry[kSecImportItemCertChain as String] as? [SecCertificate]) ?? []
        let intermediates = chain.filter { (SecCertificateCopyData($0) as Data) != leaf && !isSelfSigned($0) }
        return (identity, intermediates, leaf)
    }

    static func isSelfSigned(_ certificate: SecCertificate) -> Bool {
        guard let subject = SecCertificateCopyNormalizedSubjectSequence(certificate),
              let issuer = SecCertificateCopyNormalizedIssuerSequence(certificate) else { return false }
        return (subject as Data) == (issuer as Data)
    }

    static func statusText(_ status: OSStatus) -> String {
        let message = SecCopyErrorMessageString(status, nil) as String?
        return "OSStatus \(status)" + (message.map { ", \($0)" } ?? "")
    }
}
