//
//  Created by Dash Core Group.
//  Copyright © 2026 Dash Core Group. All rights reserved.
//
//  Licensed under the MIT License (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//  https://opensource.org/licenses/MIT
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

import Foundation

/// The app's Swift logger. Shaped like `os.Logger` so call sites read the same,
/// but every line goes through `DWLogger`: into the rolling file log that
/// "Share application logs" exports, and to the console via its OSLog sink.
/// The category becomes the line's class name.
///
/// Privacy follows `os.Logger`: an interpolated integer, float or `Bool` is
/// written as is; any other value is written as `<private>` unless marked
/// `privacy: .public`. An interpolated `Error`, optional or not, is written as
/// its type and code only (`errorSummary(_:)`), never its description.
struct AppLogger: Sendable {
    let category: String

    /// Written only in DEBUG builds, like os.Logger debug lines, which the
    /// system never persists.
    func debug(_ message: AppLogMessage) {
        attachSinks()
        DWLogger.logDebug(message.text, className: category)
    }

    func info(_ message: AppLogMessage) {
        attachSinks()
        DWLogger.log(message.text, className: category)
    }

    func notice(_ message: AppLogMessage) { info(message) }

    /// The file format carries no level, so warnings and errors also carry a
    /// text tag.
    func warning(_ message: AppLogMessage) {
        attachSinks()
        DWLogger.logWarning("WARNING " + message.text, className: category)
    }

    /// Written synchronously: the line is in the file before a crash that
    /// follows it.
    func error(_ message: AppLogMessage) {
        attachSinks()
        DWLogger.logError("ERROR " + message.text, className: category)
    }

    func fault(_ message: AppLogMessage) {
        attachSinks()
        DWLogger.logError("FAULT " + message.text, className: category)
    }

    /// `sharedInstance()` attaches the file and console sinks; a line logged
    /// before the app delegate creates it would otherwise be dropped.
    private func attachSinks() {
        _ = DWLogger.sharedInstance()
    }
}

enum AppLogPrivacy: Sendable {
    case `public`
    case `private`
}

/// An error that carries a code its summary needs and `NSError` drops: a
/// consensus rejection's code and kind, a keychain status. The SwiftDashSDK
/// adapter conforms the SDK's errors, so this file names no SDK type.
protocol AppLogErrorDetail: Error {
    /// Codes only, never the error's text; `nil` when this case has none.
    var logDetail: String? { get }
}

struct AppLogMessage: ExpressibleByStringInterpolation {
    static let redacted = "<private>"

    /// An error's type, enum case name and code, a consensus rejection's code
    /// and kind, an integer `code` / `statusCode` in its payload, and the same
    /// for the errors it wraps. Not its description:
    /// error texts quote txids, outpoints, addresses, file paths and stored
    /// values.
    static func errorSummary(_ error: Error) -> String {
        errorSummary(error, depth: 0)
    }

    /// Text from outside the app (a merchant's memo, a provider's field) as one log line: line
    /// breaks and control characters become spaces, so it cannot start a line of its own, and it
    /// is cut to `maxLength` characters.
    static func singleLine(_ text: String, maxLength: Int) -> String {
        let breaking = CharacterSet.controlCharacters.union(.newlines)
        let scalars = text.unicodeScalars.map { breaking.contains($0) ? " " : Character($0) }
        return String(String(scalars).prefix(maxLength))
    }

    private static let maxWrappedErrors = 3

    private static func errorSummary(_ error: Error, depth: Int) -> String {
        let nsError = error as NSError
        let caseSuffix = caseName(of: error).map { ".\($0)" } ?? ""
        var summary = "\(type(of: error))\(caseSuffix) \(nsError.domain) #\(nsError.code)"
        if let detail = (error as? AppLogErrorDetail)?.logDetail {
            summary += " " + detail
        }
        summary += payloadCodes(of: error)
        if depth < maxWrappedErrors, let wrapped = wrappedError(of: error) {
            summary += " ← " + errorSummary(wrapped, depth: depth + 1)
        }
        return summary
    }

    private static let payloadCodeLabels: Set<String> = ["code", "statusCode"]

    /// The integer `code` / `statusCode` an enum case carries in its payload,
    /// directly or as a property of the payload value: a SQLite result code,
    /// an HTTP response's status. A Swift enum's `NSError` code is only its
    /// case index.
    private static func payloadCodes(of error: Error) -> String {
        let mirror = Mirror(reflecting: error)
        guard mirror.displayStyle == .enum, let payload = mirror.children.first?.value else { return "" }
        let codes = Mirror(reflecting: payload).children.compactMap { child -> String? in
            guard let label = child.label, payloadCodeLabels.contains(label),
                  let value = child.value as? any BinaryInteger else { return nil }
            return "\(label)=\(value)"
        }
        return codes.isEmpty ? "" : " " + codes.joined(separator: " ")
    }

    /// The error an enum case carries in its payload, or an `NSError`'s
    /// underlying error.
    private static func wrappedError(of error: Error) -> Error? {
        let mirror = Mirror(reflecting: error)
        if mirror.displayStyle == .enum, let payload = mirror.children.first?.value {
            if let wrapped = payload as? Error {
                return wrapped
            }
            return Mirror(reflecting: payload).children.lazy.compactMap { $0.value as? Error }.first
        }
        if type(of: error) is NSError.Type {
            return (error as NSError).userInfo[NSUnderlyingErrorKey] as? Error
        }
        return nil
    }

    /// The case name of an enum value, without its payload, or nil when the
    /// value is not an enum or its name can only be read through a custom
    /// description.
    static func caseName(of value: Any) -> String? {
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle == .enum else { return nil }
        if let label = mirror.children.first?.label {
            return label
        }
        if value is CustomStringConvertible || value is CustomDebugStringConvertible
            || value is TextOutputStreamable {
            return nil
        }
        return String(describing: value)
    }

    let text: String

    init(stringLiteral value: String) {
        text = value
    }

    init(stringInterpolation: Interpolation) {
        text = stringInterpolation.text
    }

    struct Interpolation: StringInterpolationProtocol {
        fileprivate var text = ""

        init(literalCapacity: Int, interpolationCount: Int) {
            text.reserveCapacity(literalCapacity)
        }

        mutating func appendLiteral(_ literal: String) {
            text += literal
        }

        mutating func appendInterpolation(_ value: some BinaryInteger, privacy: AppLogPrivacy = .public) {
            append(privacy) { String(value) }
        }

        mutating func appendInterpolation(_ value: some BinaryFloatingPoint, privacy: AppLogPrivacy = .public) {
            append(privacy) { String(describing: value) }
        }

        mutating func appendInterpolation(_ value: Bool, privacy: AppLogPrivacy = .public) {
            append(privacy) { String(value) }
        }

        mutating func appendInterpolation(_ error: some Error, privacy: AppLogPrivacy = .public) {
            append(privacy) { AppLogMessage.errorSummary(error) }
        }

        /// An optional error, such as a `URLSession` completion's: its summary,
        /// or "nil".
        mutating func appendInterpolation(_ error: (some Error)?, privacy: AppLogPrivacy = .public) {
            append(privacy) { error.map { AppLogMessage.errorSummary($0) } ?? "nil" }
        }

        /// An `Error` whose static type is erased (held in `Any`, an
        /// optional) still renders as its summary, never as its text.
        mutating func appendInterpolation<T>(_ value: T, privacy: AppLogPrivacy = .private) {
            append(privacy) {
                if let error = value as? Error {
                    return AppLogMessage.errorSummary(error)
                }
                return String(describing: value)
            }
        }

        private mutating func append(_ privacy: AppLogPrivacy, _ render: () -> String) {
            text += privacy == .public ? render() : AppLogMessage.redacted
        }
    }
}
