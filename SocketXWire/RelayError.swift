import Foundation

/// What a client does about a relay error.
///
/// Section 5: the protocol "defines behavior by reason, not code". Five codes carry several
/// reasons with different actions -- `477 invalid_frame` means surface with the pair intact
/// while `477 eof_before_end` means the server poisoned the pair and the client must replace it.
/// Same status, opposite action. Keying on the code alone is the bug this enum exists to
/// make impossible.
public enum RelayAction: String, Sendable, CaseIterable {
    /// Hand it to the caller. The pair is intact.
    case surface

    /// Surface, pair intact, and log it as a security event.
    case surfaceSecurity = "surface_security"

    /// This one pair is unusable. Replace it; the session survives.
    case replacePair = "replace_pair"

    /// Re-authenticate over TLS and rebuild. At most one per 30 s.
    case fullRepair = "full_repair"

    /// Back off with jitter and honour `Retry-After`. Never replace the pair.
    case backOff = "back_off"

    /// Retry once after a short delay, then replace the pair.
    case retryOnceThenReplace = "retry_once_then_replace"

    /// Back off with jitter up to `ownerSeconds`, then re-auth for a new client id.
    case backOffNotOwner = "back_off_not_owner"

    /// Close and open again with a new OPEN.
    case reconnect

    /// Nothing executed: retry the same request after `Retry-After`, pair intact.
    case retrySame = "retry_same"

    /// Do not retry. Surface to the operator; a human has to act.
    case stop

    public var token: String { rawValue }
}

/// One relay error: the code, the registry reason, and the action they imply.
///
/// Errors arrive two ways and both carry the same pair, so a proxy that strips one does
/// not hide the other: an ERROR frame (kind 3) as the body, and the
/// `X-MTE-Relay-Error: <code> <reason>` response header.
public struct RelayError: Equatable, Sendable {

    public static let header = "X-MTE-Relay-Error"

    public let code: Int
    public let reason: String
    public let message: String

    public init(code: Int, reason: String, message: String = "") {
        self.code = code
        self.reason = reason
        self.message = message
    }

    /// The action for this code and reason.
    ///
    /// An unregistered reason under a registered code takes the code's default, which is
    /// what stops a relay adding a reason from turning a shipped client into a
    /// pair-replacement storm. An unregistered *code* has no default and is surfaced.
    public var action: RelayAction { RelayRegistry.action(code: code, reason: reason) }

    /// Parses `X-MTE-Relay-Error: <code> <reason>`.
    public static func parseHeader(_ value: String) -> RelayError? {
        guard let sp = value.firstIndex(of: " "), sp != value.startIndex else { return nil }
        guard let code = Int(value[..<sp]) else { return nil }
        let reason = value[value.index(after: sp)...].trimmingCharacters(in: .whitespaces)
        guard isReasonToken(reason) else { return nil }
        return RelayError(code: code, reason: reason)
    }

    /// The registry reason shape: lowercase letters, digits and underscores, starting
    /// with a letter, at most 64 bytes.
    ///
    /// A receiver accepts a reason of this shape even when it is newer than its own
    /// registry copy -- that is what forward compatibility means here, and why the shape
    /// is checked rather than the membership.
    public static func isReasonToken(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 64 else { return false }
        guard let first = s.first, first.isLowercase, first.isLetter, first.isASCII else { return false }
        return s.allSatisfy { c in
            c.isASCII && (c.isLowercase && c.isLetter || c.isNumber || c == "_")
        }
    }
}

/// The code and reason tables of `spec/registry.md`.
///
/// These are written out here rather than parsed at runtime so the library carries no data
/// file, but they are **measured against `vectors/registry.json` by the test suite in both
/// directions** -- exactly as `wire/registryvectors_test.go`,
/// `mte-relay-browser/src/protocol/registryVectors.test.ts` and the Android
/// `RegistryVectorTest` do. A row added on one side and not here fails our build rather
/// than waiting for someone to compare two documents.
public enum RelayRegistry {

    /// Reason to action, per code.
    private static let reasons: [Int: [String: RelayAction]] = [
        470: ["pair_not_found": .replacePair],
        471: ["decoder_restore_failed": .replacePair],
        472: ["encoder_restore_failed": .replacePair],
        473: ["decode_failed": .replacePair],
        474: ["encode_failed": .replacePair],
        475: [
            "invalid_client_id": .fullRepair,
            "invalid_token": .fullRepair,
            // The pre-shared key was never issued or was revoked. Retrying auth cannot fix
            // it and only burns rate limit; a human has to act.
            "unknown_key": .stop,
        ],
        476: ["pool_exhausted": .backOff],
        477: [
            "invalid_frame": .surface,
            // The server saw the body end before END and poisoned the pair.
            "eof_before_end": .replacePair,
        ],
        478: ["frame_version_unsupported": .surface],
        479: ["replay_rejected": .surfaceSecurity],
        480: ["no_domain_for_host": .surface],
        481: [
            "frame_too_large": .surface,
            "body_too_large": .surface,
            // The reassembled WebSocket message bound: on a connection, close and reopen
            // rather than surface.
            "message_too_large": .replacePair,
        ],
        482: ["metadata_invalid": .surface],
        483: ["header_mismatch": .surfaceSecurity],
        484: [
            "target_forbidden": .stop,
            "port_out_of_range": .surface,
            "authz_revoked": .stop,
            // A mutual TLS listener refused the request for its client certificate: none
            // presented on a host that requires one, or one outside the host's allow list.
            "client_cert_required": .stop,
            "client_cert_forbidden": .stop,
        ],
        485: ["upstream_capacity": .backOff],
        486: [
            "pair_busy": .retryOnceThenReplace,
            "not_owner": .backOffNotOwner,
        ],
        487: ["rekey_overdue": .reconnect],
        488: [
            "connection_limit": .backOff,
            "rate_limited": .backOff,
        ],
        489: ["target_reset": .surface],
        490: [
            "invalid_request": .surface,
            "pair_exists": .surface,
            // All four are "surface" in the registry. Section 5's prose describes what an
            // operator should then do -- flush dropped pairs, fix the profile -- but the
            // action token is what the client executes. Reading the prose into a token is
            // how the Android table was wrong until the registry test caught it.
            "pair_limit": .surface,
            "profile_mismatch": .surface,
        ],
        500: [
            "internal": .surface,
            "configuration": .surface,
        ],
        502: [
            "upstream_connect_failed": .surface,
            "upstream_response_failed": .surface,
        ],
        503: [
            // Nothing executed: the same request is safe to retry.
            "state_store_unavailable": .retrySame,
            // Executed, and the pair may be desynchronized. Replace, do not retry.
            "state_store_write_failed": .replacePair,
        ],
    ]

    /// The action an unregistered reason takes under a registered code.
    private static let defaults: [Int: RelayAction] = [
        470: .replacePair,
        471: .replacePair,
        472: .replacePair,
        473: .replacePair,
        474: .replacePair,
        475: .fullRepair,
        476: .backOff,
        477: .surface,
        478: .surface,
        479: .surfaceSecurity,
        480: .surface,
        481: .surface,
        482: .surface,
        483: .surfaceSecurity,
        484: .stop,
        485: .backOff,
        486: .retryOnceThenReplace,
        487: .reconnect,
        488: .backOff,
        489: .surface,
        490: .surface,
        500: .surface,
        502: .surface,
        // Nothing executed is the safe assumption for an unknown 503 reason: the
        // registered split is state_store_unavailable (retry the same request) versus
        // state_store_write_failed (executed, pair may be desynchronized). Defaulting to
        // surface would drop a request that was never run.
        503: .retrySame,
    ]

    public static var codes: Set<Int> { Set(reasons.keys) }

    public static func reasons(for code: Int) -> Set<String> {
        Set(reasons[code]?.keys ?? [:].keys)
    }

    public static func action(code: Int, reason: String) -> RelayAction {
        if let a = reasons[code]?[reason] { return a }
        if let d = defaults[code] { return d }
        // An unregistered code. Nothing is known about it, so the pair is left alone and
        // the caller decides -- never a pair replacement on a guess.
        return .surface
    }

    public static func defaultAction(for code: Int) -> RelayAction? { defaults[code] }
}
