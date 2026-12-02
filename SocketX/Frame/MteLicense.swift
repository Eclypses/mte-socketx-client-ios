import Foundation
import Mte
import SocketXWire

/// The MTE licence, settled once for the process.
///
/// Every path that touches MTE goes through `require()`, so a working codec is a property of
/// the library rather than of one entry point.
///
/// **Why it probes first.** MTE's licence is process-wide, and a refused
/// `MteBase.initLicense` call un-licenses a library that an earlier call had licensed (verified
/// on the simulator: good-then-bad leaves MTE unusable; bad-then-good works). An app on its own
/// MTE build may license it itself, and Relay licenses the same library. So if MTE is already
/// usable this does not call `initLicense` at all, and whoever licensed it first wins.
///
/// **Where the licence comes from**, in order:
/// 1. Already licensed by the app or another library: left alone.
/// 2. The app's `Info.plist`: `MteLicenseCompany` and `MteLicenseKey`. For an app that uses its
///    own MTE build, whose licence differs from the public one. Relay reads the same keys.
/// 3. The public licence built into this library, which the public MTE build accepts.
enum MteLicense {

    static let companyInfoKey = "MteLicenseCompany"
    static let keyInfoKey = "MteLicenseKey"

    /// Where the licence used for this process came from.
    enum Source: Equatable {
        case alreadyLicensed
        case appConfiguration(company: String, key: String)
        case builtIn
        /// One of the two Info.plist keys without the other.
        case incomplete(missing: String)
    }

    /// The licence the app's configuration asks for. Pure, so it is unit-testable.
    static func source(from info: [String: Any]?) -> Source {
        let company = (info?[companyInfoKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let key = (info?[keyInfoKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch (company.isEmpty, key.isEmpty) {
        case (true, true): return .builtIn
        case (false, false): return .appConfiguration(company: company, key: key)
        case (false, true): return .incomplete(missing: keyInfoKey)
        case (true, false): return .incomplete(missing: companyInfoKey)
        }
    }

    /// Why the licence failed, phrased for the developer; nil when it succeeded.
    static func failureMessage(for source: Source) -> String {
        switch source {
        case .alreadyLicensed:
            return "MTE license check failed."
        case .appConfiguration(let company, _):
            return "MTE license check failed: this MTE build refused the license for \"\(company)\" " +
                "from Info.plist (\(companyInfoKey), \(keyInfoKey)). Check both values against the " +
                "license that came with your MTE build."
        case .builtIn:
            return "MTE license check failed: this MTE build refused the public license built into " +
                "SocketX. If the app uses its own MTE build, put that build's license in Info.plist as " +
                "\(companyInfoKey) and \(keyInfoKey), or call MteBase.initLicense before using SocketX."
        case .incomplete(let missing):
            return "MTE license check failed: Info.plist sets one of \(companyInfoKey) and \(keyInfoKey) " +
                "but not \(missing). Set both, or neither to use the public license."
        }
    }

    private static let outcome: (licensed: Bool, source: Source) = {
        if isUsable() {
            return (true, .alreadyLicensed)
        }
        let configured = source(from: Bundle.main.infoDictionary)
        let licensed: Bool
        switch configured {
        case .appConfiguration(let company, let key):
            licensed = MteBase.initLicense(company, key)
            if licensed { SocketXLog.write(.info, category: "SocketX", message: "MTE \(MteBase.getVersion()) licensed to \"\(company)\" from Info.plist") }
        case .builtIn:
            licensed = MteBase.initLicense(Settings.licCompanyName, Settings.licCompanyKey)
        case .incomplete, .alreadyLicensed:
            licensed = false
        }
        if !licensed { SocketXLog.write(.error, category: "SocketX", message: failureMessage(for: configured)) }
        return (licensed, configured)
    }()

    /// - Throws: a codec failure, naming the cause, when the licence is refused. It reaches the
    ///   app as `SocketXError.codecError`.
    static func require() throws {
        guard outcome.licensed else {
            throw FrameFailure.codec(failureMessage(for: outcome.source))
        }
    }

    /// Whether MTE already works in this process: an encoder can be created and instantiated.
    /// An unlicensed library refuses at one of the two steps.
    static func isUsable() -> Bool {
        guard let encoder = try? MteMkeEnc() else { return false }
        var entropy = MteProfile.probeEntropy
        encoder.setEntropy(&entropy)
        encoder.setNonce(MteProfile.probeNonce)
        return encoder.instantiate(MteProfile.probePersonalization) == mte_status_success
    }
}
