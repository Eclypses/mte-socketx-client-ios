import XCTest
import Security
import os
@testable import SocketX

/// The mutual TLS rows against the shared lab (`.reports/tls-native-lab` in the Eclypses workspace), for a Mac owner.
///
/// Skipped unless `MTE_MTLS_LAB` names the lab folder (pass `TEST_RUNNER_MTE_MTLS_LAB=<lab>` to xcodebuild). The
/// lab runs on the Mac (`LAN_IP=<mac ip> bash up.sh`), and `/etc/hosts` maps `socketx.mte.test` to 127.0.0.1. R4 logs
/// `MTLS_LAB_STEP` markers for `rows.sh`, fed by
/// `xcrun simctl spawn booted log stream --level info --predicate 'eventMessage CONTAINS "MTLS_LAB_STEP"'`.
/// R4b also needs `MTE_MTLS_LAB_SHORT=<name>` after `bash short.sh <name> 3`.
final class MtlsLabLiveTests: XCTestCase {

    private let env = ProcessInfo.processInfo.environment
    private let log = Logger(subsystem: "MtlsLab", category: "MtlsLab")
    private var tls: URL!
    private var ca: SecCertificate!
    private let socketXA = URL(string: "wss://localhost:8453/ws")!
    private let socketXB = URL(string: "wss://socketx.mte.test:8454/ws")!

    override func setUpWithError() throws {
        guard let lab = env["MTE_MTLS_LAB"], !lab.isEmpty else {
            throw XCTSkip("lab rows need MTE_MTLS_LAB=<lab folder> (TEST_RUNNER_MTE_MTLS_LAB for xcodebuild)")
        }
        tls = URL(fileURLWithPath: lab).appendingPathComponent("tls")
        let der = try Data(contentsOf: tls.appendingPathComponent("ca.der"))
        guard let ca = SecCertificateCreateWithData(nil, der as CFData) else {
            throw MtlsFixtures.Failure(description: "tls/ca.der is not a certificate")
        }
        self.ca = ca
    }

    /// A2: discovery, upgrade, OPEN, and an echo round trip on SocketX A with the 3DES PKCS#12 form.
    func testA2EchoesWithAClientCertificate() async throws {
        let task = try client(identity("client-3des.p12")).webSocketTask(with: socketXA)
        task.resume()
        try await task.send(.string("hello over mutual TLS"))
        guard case .string("hello over mutual TLS") = try await task.receive() else { return XCTFail("echo") }
        XCTAssertEqual((task.response as? HTTPURLResponse)?.statusCode, 101)
        task.cancel(with: .normalClosure, reason: nil)
    }

    /// R1: no identity on a `require` server is refused in the handshake, at discovery.
    func testR1NoIdentityIsHandshakeRefused() async throws {
        let error = await connect(client(nil), socketXA)
        XCTAssertEqual(token(error), "handshake_refused", "\(String(describing: error))")
    }

    /// R2: no identity on B's dotted name is the relay's 484 `client_cert_required`.
    func testR2NoIdentityOnTheRequiredHostIsClientCertRequired() async throws {
        let error = await connect(client(nil), socketXB)
        XCTAssertEqual(token(error), "client_cert_required", "\(String(describing: error))")
    }

    /// R3: `second` is not in B's allowed list.
    func testR3AnIdentityOutsideTheAllowedListIsClientCertForbidden() async throws {
        let error = await connect(client(try identity("second-3des.p12")), socketXB)
        XCTAssertEqual(token(error), "client_cert_forbidden", "\(String(describing: error))")
    }

    /// R4 and R4c: revocation closes the open socket with 4084, the next connect is refused in the handshake, and a
    /// rotation to an accepted identity connects again.
    func testR4RevocationThenR4cRotation() async throws {
        let revocable = client(try identity("revocable-3des.p12"))
        let task = revocable.webSocketTask(with: socketXA)
        task.resume()
        _ = try await task.opened()
        defer {
            step("RESET")
            step("END")
        }
        step("REVOKE")
        let ended = await receiveUntilEnd(task, seconds: 60)
        XCTAssertEqual(token(ended), "authz_revoked", "the open socket: \(String(describing: ended))")

        let next = await connect(revocable, socketXA)
        print("SOCKETX_MTLS_ROW R4 next connect: \(String(describing: next))")
        XCTAssertEqual(token(next), "handshake_refused", "\(String(describing: next))")

        try revocable.setClientIdentity(try identity("client-3des.p12"))
        let first = await connect(revocable, socketXA)
        var second: Error?
        if first != nil { second = await connect(revocable, socketXA) }
        print("SOCKETX_MTLS_ROW R4c after rotation: \(String(describing: first)), \(String(describing: second))")
        XCTAssertTrue(first == nil || second == nil, "R4c: one of the next two connects must open")
    }

    /// R4s: R4 with system trust, no `trustedCertificates`. A revoked identity is refused with TLS alert 42, which
    /// URLSession reports as `-1202` like an untrusted server; it must still be `handshake_refused`. Needs the lab CA
    /// in the simulator's trust store (`xcrun simctl keychain booted add-root-cert <lab>/tls/ca.crt`) and
    /// `MTE_MTLS_LAB_SYSTEM_TRUST=1`. Runs the `rows.sh` driver like R4. Remove the CA afterwards, or T1 fails:
    /// `simctl keychain reset` leaves it, so shut the simulator down and delete its row from
    /// `data/private/var/protected/trustd/private/TrustStore.sqlite3` (table `tsettings`, keyed by SHA-256).
    func testR4sRevocationUnderSystemTrust() async throws {
        guard env["MTE_MTLS_LAB_SYSTEM_TRUST"] == "1" else {
            throw XCTSkip("R4s needs the lab CA in the simulator trust store and MTE_MTLS_LAB_SYSTEM_TRUST=1")
        }
        let revocable = SocketXClient(tls: SocketXTLSOptions(clientIdentity: try identity("revocable-3des.p12")))
        let opened = await connect(revocable, socketXA)
        XCTAssertNil(opened, "system trust must accept the lab server: \(String(describing: opened))")
        defer {
            step("RESET")
            step("END")
        }
        step("REVOKE")
        try await Task.sleep(nanoseconds: 2_000_000_000)
        let next = await connect(revocable, socketXA)
        print("SOCKETX_MTLS_ROW R4s next connect: \(String(describing: next))")
        XCTAssertEqual(token(next), "handshake_refused", "\(String(describing: next))")
    }

    /// R4b: an identity that expires while connected ends the socket with 4087 `rekey_overdue`, and a reconnect with
    /// it is refused in the handshake.
    func testR4bExpiryWhileConnected() async throws {
        guard let name = env["MTE_MTLS_LAB_SHORT"], !name.isEmpty else {
            throw XCTSkip("R4b needs MTE_MTLS_LAB_SHORT=<name> after bash short.sh <name> 3")
        }
        let short = client(try identity("\(name)-3des.p12"))
        let task = short.webSocketTask(with: socketXA)
        task.resume()
        _ = try await task.opened()
        let ended = await receiveUntilEnd(task, seconds: 420)
        guard case .relayError(let code, let reason, _)? = ended as? SocketXError else {
            return XCTFail("\(String(describing: ended))")
        }
        XCTAssertEqual(code, 487)
        XCTAssertEqual(reason, "rekey_overdue")
        let next = await connect(short, socketXA)
        XCTAssertEqual(token(next), "handshake_refused", "\(String(describing: next))")
    }

    /// R5: rotation reaches the server: `client` opens on B, `second` is then forbidden there.
    func testR5RotationPresentsTheNewIdentity() async throws {
        let rotating = client(try identity("client-3des.p12"))
        let opened = await connect(rotating, socketXB)
        XCTAssertNil(opened, "\(String(describing: opened))")
        try rotating.setClientIdentity(try identity("second-3des.p12"))
        let error = await connect(rotating, socketXB)
        XCTAssertEqual(token(error), "client_cert_forbidden", "\(String(describing: error))")
    }

    /// T1: the lab CA as the only anchor connects; the system's trust does not know it.
    func testT1OnlyTheLabCaIsTrusted() async throws {
        let anchored = await connect(client(try identity("client-3des.p12")), socketXA)
        XCTAssertNil(anchored, "\(String(describing: anchored))")
        let system = SocketXClient(tls: SocketXTLSOptions(clientIdentity: try identity("client-3des.p12")))
        let error = await connect(system, socketXA)
        guard case .serverCertificateUntrusted? = error as? SocketXError else { return XCTFail("\(String(describing: error))") }
    }

    /// U1 and A3: a keychain label that is absent fails before sending; one that is present connects. A3 skips in
    /// this unsigned test bundle; it needs a signed host app, which SocketX does not have.
    func testU1AndA3KeychainIdentity() async throws {
        let absent = await connect(client(.keychain(label: "mtls-lab-absent")), socketXA)
        guard case .clientIdentityUnavailable? = absent as? SocketXError else { return XCTFail("\(String(describing: absent))") }

        var items: CFArray?
        let p12 = try Data(contentsOf: tls.appendingPathComponent("client-3des.p12"))
        XCTAssertEqual(SecPKCS12Import(p12 as CFData, [kSecImportExportPassphrase as String: "mte-lab"] as CFDictionary, &items),
                       errSecSuccess)
        guard let found = (items as? [[String: Any]])?.first?[kSecImportItemIdentity as String] else { return XCTFail("no identity") }
        let secIdentity = found as! SecIdentity
        SecItemDelete([kSecValueRef as String: secIdentity] as CFDictionary)
        let status = SecItemAdd([kSecValueRef as String: secIdentity, kSecAttrLabel as String: "mtls-lab-client"] as CFDictionary, nil)
        if status == errSecMissingEntitlement { throw XCTSkip("A3 needs a signed host app, which SocketX does not have (keychain -34018)") }
        XCTAssertEqual(status, errSecSuccess)
        defer { SecItemDelete([kSecValueRef as String: secIdentity] as CFDictionary) }
        let present = await connect(client(.keychain(label: "mtls-lab-client")), socketXA)
        XCTAssertNil(present, "\(String(describing: present))")
    }

    /// P1: every PKCS#12 form the lab writes, recorded for this iOS version.
    func testP1LabPkcs12Forms() throws {
        for name in ["client-3des.p12", "client-legacy.p12", "client.p12"] {
            let result = Result { try identity(name) }
            print("SOCKETX_MTLS_ROW P1 \(name) [\(ProcessInfo.processInfo.operatingSystemVersionString)]: "
                  + "\((try? result.get()) == nil ? "fails: \(String(describing: result))" : "loads")")
        }
        XCTAssertNoThrow(try identity("client-3des.p12"))
    }

    // MARK: Helpers

    private func identity(_ name: String) throws -> SocketXClientIdentity {
        try SocketXClientIdentity.pkcs12(Data(contentsOf: tls.appendingPathComponent(name)), password: "mte-lab")
    }

    private func client(_ identity: SocketXClientIdentity?) -> SocketXClient {
        SocketXClient(tls: SocketXTLSOptions(clientIdentity: identity, trustedCertificates: [ca]))
    }

    private func step(_ name: String) {
        log.info("MTLS_LAB_STEP \(name, privacy: .public)")
        print("MTLS_LAB_STEP \(name)")
    }

    /// Connects and returns what ended the task, or nil once it opened.
    private func connect(_ client: SocketXClient, _ url: URL) async -> Error? {
        let task = client.webSocketTask(with: url)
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
            task.cancel(with: .normalClosure, reason: nil)
            return nil
        } catch {
            return error
        }
    }

    /// Reads until the socket ends and returns why, or `URLError(.cancelled)` after `seconds`.
    private func receiveUntilEnd(_ task: SocketXWebSocketTask, seconds: UInt64) async -> Error {
        let watchdog = Task {
            do {
                try await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                task.cancel()
            } catch {}
        }
        defer { watchdog.cancel() }
        while true {
            do { _ = try await task.receive() } catch { return error }
        }
    }

    private func token(_ error: Error?) -> String? {
        guard case .clientCertificateRefused(let token, _)? = error as? SocketXError else { return nil }
        return token
    }
}
