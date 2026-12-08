import CryptoKit
import Foundation
import Mte
import SocketXWire

// The MTE half of a connection: the Kyber pairing OPEN carries and the MKE codec it yields.
// The same as the Android library's MteConnectionPairing.kt; the licence and profile probe are
// ported from Relay iOS's MteProfileSource.swift.

struct MtePairDraftFactory: PairDraftFactory {
    let sequenceWindow: Int
    let timeWindow: UInt64

    func create(host: String) throws -> PairDraft {
        try MteLicense.require()
        let profile = MteProfileSource.profile
        if profile.probeFailed {
            // Such a profile matches no relay, and the relay would answer 490
            // profile_mismatch, which points at its configuration rather than at the library
            // that is actually missing here.
            throw FrameFailure.codec(
                "This client's MTE probe did not run, so it cannot pair with any relay. The usual cause is a "
                    + "library that was never licensed. Profile: \"\(profile.text)\".")
        }
        return try MteConnectionPairDraft(host: host, profile: profile,
                                          sequenceWindow: sequenceWindow, timeWindow: timeWindow)
    }
}

final class MteConnectionPairDraft: PairDraft {

    static let kyberStrength = 1024

    private let pairId: PairId
    private let encoderPersonalization: String
    private let decoderPersonalization: String
    private var encoderKyber: MteKyber?
    private var decoderKyber: MteKyber?
    private let sequenceWindow: Int
    private let timeWindow: UInt64
    let pairJson: JsonObject

    init(host: String, profile: MteProfile, sequenceWindow: Int, timeWindow: UInt64) throws {
        self.sequenceWindow = sequenceWindow
        self.timeWindow = timeWindow
        let enc = try MteKyber(strength: .K1024)
        let encKey = enc.createKeyPair()
        try Self.checkKyber(encKey.status, "encoder Kyber createKeyPair")
        let dec = try MteKyber(strength: .K1024)
        let decKey = dec.createKeyPair()
        try Self.checkKyber(decKey.status, "decoder Kyber createKeyPair")
        encoderKyber = enc
        decoderKyber = dec

        pairId = PairId.random()
        encoderPersonalization = try Personalization.mint(transport: .ws, host: host)
        decoderPersonalization = try Personalization.mint(transport: .ws, host: host)

        // Kyber keys are standard base64 with padding; the pair id is base64url without.
        pairJson = JsonObject([
            "pairId": .string(pairId.text),
            "encoderPublicKey": .string(Data(encKey.publicKey).base64EncodedString()),
            "encoderPersonalizationStr": .string(encoderPersonalization),
            "decoderPublicKey": .string(Data(decKey.publicKey).base64EncodedString()),
            "decoderPersonalizationStr": .string(decoderPersonalization),
            "mteProfile": .string(profile.text),
            "kyberStrength": .number(String(Self.kyberStrength)),
            "frameVersion": .number(String(Metadata.frameVersion)),
        ])
    }

    /// The crossing is the one easy thing to get wrong: the relay names the fields from its own
    /// side, so this encoder takes the relay's **decoder** secret and nonce, and this decoder
    /// the relay's encoder ones. Straight through, both instantiate and the first decode fails
    /// with nothing to say why.
    func complete(_ r: JsonObject) throws -> FrameCodec {
        let echoed = try Self.string(r, "pairId")
        guard echoed == pairId.text else {
            throw FrameFailure.protocolViolation("OPEN_ACK answers pair \(echoed), not \(pairId.text)")
        }
        guard let encoderKyber, let decoderKyber else { throw FrameFailure.codec("the pair draft was destroyed") }

        let encoder = try MteMkeEnc()
        var encSecretIn = try Self.base64(r, "decoderSecret")
        let encSecret = encoderKyber.decryptSecret(encryptedSecret: &encSecretIn)
        try Self.checkKyber(encSecret.status, "encoder Kyber decryptSecret")
        var encEntropy = encSecret.secret
        encoder.setEntropy(&encEntropy)
        encoder.setNonce(try Self.nonce(r, "decoderNonce"))
        try Self.checkMte(encoder.instantiate(encoderPersonalization), "encoder instantiate")

        // Both windows come from discovery and there is no default here (section 11).
        let decoder = try MteMkeDec(timeWindow, sequenceWindow)
        var decSecretIn = try Self.base64(r, "encoderSecret")
        let decSecret = decoderKyber.decryptSecret(encryptedSecret: &decSecretIn)
        try Self.checkKyber(decSecret.status, "decoder Kyber decryptSecret")
        var decEntropy = decSecret.secret
        decoder.setEntropy(&decEntropy)
        decoder.setNonce(try Self.nonce(r, "encoderNonce"))
        try Self.checkMte(decoder.instantiate(decoderPersonalization), "decoder instantiate")

        return MkeFrameCodec(encoder: encoder, decoder: decoder)
    }

    func destroy() {
        encoderKyber = nil
        decoderKyber = nil
    }

    private static func string(_ obj: JsonObject, _ name: String) throws -> String {
        guard let s = obj[name]?.stringValue else { throw FrameFailure.protocolViolation("OPEN_ACK pair has no \"\(name)\"") }
        return s
    }

    private static func base64(_ obj: JsonObject, _ name: String) throws -> [UInt8] {
        guard let d = Data(base64Encoded: try string(obj, name)) else {
            throw FrameFailure.protocolViolation("OPEN_ACK pair \"\(name)\" is not base64")
        }
        return [UInt8](d)
    }

    /// Nonces are unsigned 64 bit decimal strings; the top bit is a legal value.
    private static func nonce(_ obj: JsonObject, _ name: String) throws -> UInt64 {
        guard let n = UInt64(try string(obj, name)) else {
            throw FrameFailure.protocolViolation("OPEN_ACK pair \"\(name)\" is not an unsigned decimal")
        }
        return n
    }

    private static func checkKyber(_ status: Int32, _ what: String) throws {
        guard KyberResultCode(status).intValue == KyberResultCode.success.intValue else {
            throw FrameFailure.codec("\(what) failed (\(KyberResultCode(status).stringValue))")
        }
    }

    fileprivate static func checkMte(_ status: mte_status, _ what: String) throws {
        guard status == mte_status_success else {
            throw FrameFailure.codec("\(what) failed (\(MteBase.getStatusName(status)))")
        }
    }
}

/// MKE over one connection. No save and restore around each operation, unlike Relay's pair: a
/// connection's pair is never shared and never survives a failed operation, because any codec
/// failure closes the socket and the pair with it.
///
/// One lock per direction, so encode and decode stay independent (section 6) while `close`,
/// which runs on whichever thread ends the connection, never releases or zeroes a state the
/// reader is decoding with.
final class MkeFrameCodec: FrameCodec {
    private let encodeLock = NSLock()
    private let decodeLock = NSLock()
    private var encoder: MteMkeEnc?
    private var decoder: MteMkeDec?

    init(encoder: MteMkeEnc, decoder: MteMkeDec) {
        self.encoder = encoder
        self.decoder = decoder
    }

    func encode(_ plaintext: [UInt8]) throws -> [UInt8] {
        encodeLock.lock(); defer { encodeLock.unlock() }
        guard let encoder else { throw FrameFailure.codec("encode after close") }
        let r = encoder.encode(plaintext)
        try MteConnectionPairDraft.checkMte(r.status, "encode")
        return Array(r.encoded)
    }

    func decode(_ ciphertext: [UInt8]) throws -> [UInt8] {
        decodeLock.lock(); defer { decodeLock.unlock() }
        guard let decoder else { throw FrameFailure.codec("decode after close") }
        let r = decoder.decode(ciphertext)
        // Success only, as in Relay: under strict counting any other status, warnings
        // included, means the two ends no longer agree.
        try MteConnectionPairDraft.checkMte(r.status, "decode")
        return Array(r.decoded)
    }

    func close() {
        encodeLock.lock()
        _ = encoder?.uninstantiate()
        encoder = nil
        encodeLock.unlock()
        decodeLock.lock()
        _ = decoder?.uninstantiate()
        decoder = nil
        decodeLock.unlock()
    }
}

/// This client's MTE profile, probed once. `error` matches no relay.
enum MteProfileSource {
    static let profile: MteProfile = {
        do {
            try MteLicense.require()
            return MteProfile.build(
                version: MteBase.getVersion(),
                tokBytes: MteBase.getDefaultTokBytes(),
                drbg: MteBase.getDrbgsName(MteBase.getDefaultDrbg()),
                cipher: MteBase.getCiphersName(MteBase.getDefaultCipher()),
                hash: MteBase.getHashesName(MteBase.getDefaultHash()),
                verifiers: MteBase.getVerifiersName(MteBase.getDefaultVerifiers()),
                kyberStrength: MteConnectionPairDraft.kyberStrength,
                probe: probeDigest()
            )
        } catch {
            return MteProfile("mte/unavailable;probe=\(MteProfile.probeError)")
        }
    }()

    private static func probeDigest() -> String {
        do {
            let encoder = try MteMkeEnc()
            var entropy = MteProfile.probeEntropy
            encoder.setEntropy(&entropy)
            encoder.setNonce(MteProfile.probeNonce)
            guard encoder.instantiate(MteProfile.probePersonalization) == mte_status_success else {
                return MteProfile.probeError
            }
            var combined = [UInt8]()
            for _ in 0..<MteProfile.probeOperations {
                let result = encoder.encode(MteProfile.probePlaintext)
                guard result.status == mte_status_success else { return MteProfile.probeError }
                combined.append(contentsOf: result.encoded)
            }
            let digest = SHA256.hash(data: Data(combined))
            return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        } catch {
            return MteProfile.probeError
        }
    }
}
