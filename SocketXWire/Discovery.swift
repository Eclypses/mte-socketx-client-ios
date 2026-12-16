import Foundation

/// The discovery document from `GET /api/mte-relay?frameVersions=2`.
///
/// `vectors/discovery.json`: this "is the one protocol surface that had no vector, no
/// shared type, and an independent spelling in every implementation". Hence the registered
/// member list and a parser measured against it.
///
/// Two rules shape the whole type:
///
///  - **Unknown members are ignored, and no member is required beyond the minimal set.**
///    A document from a later relay must still parse, or every future addition breaks
///    every shipped client.
///  - **`features` is the only thing behaviour keys on.** Never `buildVersion`.
public struct Discovery: Equatable, Sendable {

    public static let endpoint = "/api/mte-relay"
    public static let keepaliveEndpoint = "/api/mte-keepalive"
    public static let pairEndpoint = "/api/mte-pair"
    public static let routeHeader = "X-MTE-Relay-Route"

    /// The schema this build understands. A different value is refused, not guessed at.
    public static let schema = 1

    /// Section 11: "An implementer that does not set `timeWindow` gets 1000."
    ///
    /// `sequenceWindow` and `timeWindow` are pairing inputs, not hints. Both ends
    /// construct the decoder with them, so a disagreement is not a degraded pair but no
    /// pair at all: every decode fails from the first frame and nothing in the error says
    /// why.
    public static let timeWindowDefault = 1000

    /// The fallback when discovery carries no `sequenceWindow` at all, which is distinct
    /// from carrying a zero.
    ///
    /// Minus 63, because that is what the relay ships (`config.DefaultSequenceWindow`) and
    /// what the browser client falls back to. A fallback of 0 here would read a silent
    /// omission as a window the server does not use, and the result is the failure this
    /// whole member exists to prevent: no pair at all, from the first frame, with nothing
    /// in the error saying why. No conforming server omits it -- every vector document
    /// carries it, "minimal" included -- so this path should never run; it exists so that
    /// if it does, it lands on the value both peers mean.
    public static let sequenceWindowDefault = -63

    /// The range the MTE library accepts. Outside it, the decoder cannot be built.
    public static let sequenceWindowMin = -63
    public static let sequenceWindowMax = 65535

    public let discoverySchema: Int
    public let buildVersion: String
    public let frameVersions: [Int]
    public let features: Set<String>
    public let mteProfile: String
    public let kyberStrength: Int
    /// Pairing input. See ``sequenceWindowDefault``; zero is adopted.
    public let sequenceWindow: Int
    /// Pairing input. See ``timeWindowDefault``; zero is NOT adopted.
    public let timeWindow: Int
    public let maxFrameBytes: Int
    public let maxMessageBytes: Int
    public let maxMetadataBytes: [MteType: Int]
    public let transports: [String]
    public let deprecatedFrameVersions: [Int]
    public let wsPath: String?
    public let tokenMaxAgeSeconds: Int?
    public let maxPairsPerClient: Int?
    public let maxPairsPerBatch: Int?
    public let maxPairBytes: Int?
    public let maxPairSeconds: Int?
    public let pingIntervalSeconds: Int?
    public let idleTimeoutSeconds: Int?
    public let maxRequestBodyBytes: Int?
    public let ownerSeconds: Int?
    /// Everything registered that this type does not surface individually.
    public let raw: JsonObject

    public func hasFeature(_ name: String) -> Bool { features.contains(name) }

    /// The frame version to speak, or nil when the sets do not intersect.
    ///
    /// Section 14: the client picks the highest version in both lists and writes it in
    /// every frame for the life of the session. The choice is the client's alone -- auth
    /// answers with the whole set and never names one. `deprecatedFrameVersions` does not
    /// narrow the choice: the announcement opens a migration window, it does not close one.
    public func selectFrameVersion(weSpeak: Set<Int> = [Metadata.frameVersion]) -> Int? {
        frameVersions.filter { weSpeak.contains($0) }.max()
    }

    /// The query parameter is mandatory, and a parameter rather than a header so a cross
    /// origin fetch adds no preflight. Absent means a pre-version-2 SDK and gets 478.
    public static func authUrl(base: String, versions: Set<Int> = [Metadata.frameVersion]) -> String {
        var origin = base
        while origin.hasSuffix("/") { origin.removeLast() }
        let list = versions.sorted().map(String.init).joined(separator: ",")
        return "\(origin)\(endpoint)?frameVersions=\(list)"
    }

    public static func parse(_ text: String) throws -> Discovery {
        try parse(Json.parseObject(text))
    }

    public static func parse(_ obj: JsonObject) throws -> Discovery {
        guard let schemaValue = int(obj, "discoverySchema") else {
            throw WireError(.discovery, "discoverySchema is required")
        }
        guard schemaValue == schema else {
            // "A client that does not know the value refuses rather than guessing which
            // members mean what."
            throw WireError(.discovery, "discoverySchema \(schemaValue) is not \(schema)")
        }

        guard let buildVersion = obj["buildVersion"]?.stringValue else {
            throw WireError(.discovery, "buildVersion is required")
        }
        guard let frameVersions = intList(obj, "frameVersions") else {
            throw WireError(.discovery, "frameVersions is required")
        }
        guard let mteProfile = obj["mteProfile"]?.stringValue else {
            throw WireError(.discovery, "mteProfile is required")
        }
        guard let kyberStrength = int(obj, "kyberStrength") else {
            throw WireError(.discovery, "kyberStrength is required")
        }
        guard let maxFrameBytes = int(obj, "maxFrameBytes") else {
            throw WireError(.discovery, "maxFrameBytes is required")
        }
        guard let maxMessageBytes = int(obj, "maxMessageBytes") else {
            throw WireError(.discovery, "maxMessageBytes is required")
        }
        guard let transports = stringList(obj, "transports") else {
            throw WireError(.discovery, "transports is required")
        }

        // The two pairing inputs, and the one place the rules differ.
        //
        // A zero sequenceWindow is adopted: every client already adopts any integer there
        // and a zero is meaningful. An *absent* one is a different case and falls back to
        // minus 63; see the constant.
        //
        // A zero timeWindow is NOT adopted. Zero is both a legal window and the Go zero
        // value a server sends when the block that fills it did not run; the wire cannot
        // tell those apart, and only one reading is safe. Falling back to 1000 pairs with
        // a server that meant 1000. Adopting a spurious zero pairs with nothing and says
        // nothing about why -- every decode fails from the first frame.
        let sequenceWindow = int(obj, "sequenceWindow") ?? sequenceWindowDefault
        guard (sequenceWindowMin...sequenceWindowMax).contains(sequenceWindow) else {
            throw WireError(
                .discovery,
                "sequenceWindow \(sequenceWindow) is outside the range the MTE library "
                    + "accepts (\(sequenceWindowMin) to \(sequenceWindowMax))"
            )
        }
        let rawTimeWindow = int(obj, "timeWindow")
        let timeWindow = (rawTimeWindow == nil || rawTimeWindow == 0) ? timeWindowDefault : rawTimeWindow!

        return Discovery(
            discoverySchema: schemaValue,
            buildVersion: buildVersion,
            frameVersions: frameVersions,
            features: Set(stringList(obj, "features") ?? []),
            mteProfile: mteProfile,
            kyberStrength: kyberStrength,
            sequenceWindow: sequenceWindow,
            timeWindow: timeWindow,
            maxFrameBytes: maxFrameBytes,
            maxMessageBytes: maxMessageBytes,
            maxMetadataBytes: try metadataBytes(obj),
            transports: transports,
            deprecatedFrameVersions: intList(obj, "deprecatedFrameVersions") ?? [],
            wsPath: obj["wsPath"]?.stringValue,
            tokenMaxAgeSeconds: int(obj, "tokenMaxAgeSeconds"),
            maxPairsPerClient: int(obj, "maxPairsPerClient"),
            maxPairsPerBatch: int(obj, "maxPairsPerBatch"),
            maxPairBytes: int(obj, "maxPairBytes"),
            maxPairSeconds: int(obj, "maxPairSeconds"),
            pingIntervalSeconds: int(obj, "pingIntervalSeconds"),
            idleTimeoutSeconds: int(obj, "idleTimeoutSeconds"),
            maxRequestBodyBytes: int(obj, "maxRequestBodyBytes"),
            ownerSeconds: int(obj, "ownerSeconds"),
            raw: obj
        )
    }

    private static func metadataBytes(_ obj: JsonObject) throws -> [MteType: Int] {
        guard let m = obj["maxMetadataBytes"]?.objectValue else {
            throw WireError(.discovery, "maxMetadataBytes is required")
        }
        var out = [MteType: Int]()
        if let v = int(m, "MKE") { out[.mke] = v }
        if let v = int(m, "MTE") { out[.mte] = v }
        guard !out.isEmpty else { throw WireError(.discovery, "maxMetadataBytes is empty") }
        return out
    }

    private static func int(_ o: JsonObject, _ k: String) -> Int? {
        o[k]?.numberText.flatMap(Int.init)
    }

    private static func intList(_ o: JsonObject, _ k: String) -> [Int]? {
        o[k]?.arrayValue?.compactMap { $0.numberText.flatMap(Int.init) }
    }

    private static func stringList(_ o: JsonObject, _ k: String) -> [String]? {
        o[k]?.arrayValue?.compactMap { $0.stringValue }
    }
}
