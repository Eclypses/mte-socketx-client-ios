import Foundation

/// The `mteProfile` string of section 12.
///
/// ```
/// mte/<version>;tok=<n>;drbg=<name>;cipher=<name>;hash=<name>;verifiers=<name>;kyber=<n>;probe=<hex>
/// ```
///
/// It identifies the MTE library build a peer runs, so two builds that cannot interoperate
/// are refused at discovery or at pair rather than surfacing as a decode failure on the
/// first request.
///
/// **The settings decide interoperability; the probe is advisory.** That distinction is
/// the whole reason this type exists rather than a string comparison at the call site. A
/// mobile client links the MTE *client* build and a relay links the *server* build, and
/// those two produce different encoder output by design -- so the probe is guaranteed to
/// differ exactly when the deployment is correct. A client that compares whole strings
/// never pairs with anything, and the failure says "profile mismatch", which is the one
/// message guaranteed to send someone looking in the wrong place.
///
/// The server agrees: `relayserver/pair.go` compares ``settings`` and logs a ``probe``
/// difference at debug. Measured live on Android: the settings matched byte for byte on
/// the first run while the probes differed.
///
/// This type holds no MTE dependency. ``build(...)`` takes the library's own answers as
/// arguments, because `SocketXWire` links nothing and the codec lives a target up.
public struct MteProfile: Equatable, Sendable, CustomStringConvertible {

    /// What the probe reports when the library could not run it.
    public static let probeError = "error"

    /// The fields that decide interoperability. `probe` is deliberately absent.
    public static let settingsFields = ["mte", "tok", "drbg", "cipher", "hash", "verifiers", "kyber"]

    /// The probe inputs, pinned in `vectors/probe.json`.
    public static let probeEntropy: [UInt8] = (0..<32).map { UInt8($0) }
    public static let probeNonce: UInt64 = 1
    public static let probePersonalization = "mte-relay/2/probe"
    public static let probeOperations = 2
    public static var probePlaintext: [UInt8] { Array(probePersonalization.utf8) }

    public let text: String

    public init(_ text: String) { self.text = text }

    public var description: String { text }

    /// The members in order. The leading `mte/<version>` has no `=` and is keyed `mte`.
    public var members: [String: String] {
        var out = [String: String]()
        for part in text.split(separator: ";", omittingEmptySubsequences: false) {
            if let eq = part.firstIndex(of: "=") {
                out[String(part[..<eq])] = String(part[part.index(after: eq)...])
            } else {
                out["mte"] = String(part)
            }
        }
        return out
    }

    /// The profile with its probe removed: the part two peers must agree on.
    public var settings: String {
        text.split(separator: ";", omittingEmptySubsequences: false)
            .filter { !$0.hasPrefix("probe=") }
            .joined(separator: ";")
    }

    /// The probe digest, or the empty string when the profile carries none.
    public var probe: String { members["probe"] ?? "" }

    /// True when the probe could not be computed. Such a profile matches nothing.
    public var probeFailed: Bool { probe == MteProfile.probeError }

    /// Compares this client profile against a relay's advertised one.
    ///
    /// A field the relay does not advertise is not a mismatch: older relays and future
    /// ones may carry a different set, and treating an absent field as a disagreement
    /// would make every addition a breaking change.
    public func compared(toServer server: MteProfile) -> Comparison {
        let mine = members
        let theirs = server.members
        let mismatched = MteProfile.settingsFields.filter { field in
            guard let a = theirs[field], let b = mine[field] else { return false }
            return a != b
        }
        return Comparison(mismatched: mismatched, serverProbe: server.probe, clientProbe: probe)
    }

    public struct Comparison: Equatable, Sendable {
        /// Settings that disagree. Non-empty is a fatal setup error, not a warning.
        public let mismatched: [String]
        public let serverProbe: String
        public let clientProbe: String

        /// Expected on a correct deployment. Warn once; never fail.
        public var probeDiffers: Bool { serverProbe != clientProbe }
        public var compatible: Bool { mismatched.isEmpty }
    }

    /// Assembles the profile from the library's own answers.
    ///
    /// The member order is fixed and significant: the server compares the settings as one
    /// joined string, so a reordering is a mismatch even when every value agrees.
    public static func build(
        version: String,
        tokBytes: Int,
        drbg: String,
        cipher: String,
        hash: String,
        verifiers: String,
        kyberStrength: Int,
        probe: String
    ) -> MteProfile {
        MteProfile(
            "mte/\(version);tok=\(tokBytes);drbg=\(drbg);cipher=\(cipher);hash=\(hash);"
                + "verifiers=\(verifiers);kyber=\(kyberStrength);probe=\(probe)"
        )
    }
}
