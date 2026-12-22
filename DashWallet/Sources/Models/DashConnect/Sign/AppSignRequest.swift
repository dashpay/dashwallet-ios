import Foundation

/// How a `dashpay://sign` request reached the wallet. It decides how long
/// the URI may be and whether its return link may be opened.
enum AppSignCarrier: Equatable {
    /// Read by one of the wallet's own scanners.
    case scanned
    /// Delivered by the system: a tapped link, or the system camera.
    case link

    var maxUriBytes: Int {
        switch self {
        case .scanned: return 8 * 1024
        case .link: return 28 * 1024
        }
    }
}

/// A `dashpay://sign` URI that keeps the format's rules. Nothing about the
/// transition is known beyond its length.
struct AppSignUri: Equatable {
    let network: DashConnectNetwork
    /// Unix seconds.
    let expiresAt: UInt64
    /// One unsigned state transition, exactly as the app sent it.
    let transition: Data
    /// The app the request claims to come from. Shown as a claim, used for
    /// nothing else.
    let appId: Data?
    /// The `cb` return URL: absolute `https`, no credentials.
    let callback: URL?

    /// The furthest ahead an expiry may be: one hour, and two minutes for
    /// clocks that differ.
    private static let longestValidity: TimeInterval = 60 * 60 + 2 * 60

    enum Validity: Equatable {
        case valid
        case expired
        case tooFarAhead
    }

    /// Judged by the device's clock alone: block time can lag it by minutes.
    func validity(at now: Date) -> Validity {
        let remaining = TimeInterval(expiresAt) - now.timeIntervalSince1970
        guard remaining > 0 else { return .expired }
        return remaining > Self.longestValidity ? .tooFarAhead : .valid
    }
}

/// Text a request supplies, made safe to show.
enum AppSignText {
    /// `text` with every character that could hide or reorder it written as
    /// `\u{…}`: controls, bidirectional and other invisible format
    /// characters, and line and paragraph separators.
    static func escaped(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned:
                result.append(contentsOf: "\\u{\(String(scalar.value, radix: 16))}".unicodeScalars)
            default:
                result.append(scalar)
            }
        }
        return String(result)
    }
}
