//
//  CompiledLookups.swift
//  DashWalletTests
//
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

/// A String Catalog lookup the compiler extracted from the app's Swift, with the literal at the
/// location it recorded. A plain `String` is never extracted, so it is never a lookup here.
struct CompiledLookup {
    /// The source file's name.
    let file: String
    let key: String
    let literal: SwiftStringLiteral
}

enum CompiledLookupsError: Error, CustomStringConvertible {
    case noBuild(String)
    case noLiteral(file: String, line: Int, column: Int, key: String)

    var description: String {
        switch self {
        case let .noBuild(reason):
            return "no .stringsdata of the dashpay build: \(reason)"
        case let .noLiteral(file, line, column, key):
            return "\(file):\(line):\(column): no string literal where the compiler recorded \"\(key)\"; rebuild the app"
        }
    }
}

enum CompiledLookups {
    /// Every lookup of the `dashpay` build the tests run against, read from the `.stringsdata` the
    /// compiler writes next to each object file (`SWIFT_EMIT_LOC_STRINGS`). Like
    /// `scripts/localization/sync_catalog.py`, only the files whose object is in the target's link
    /// list count; Xcode leaves the `.stringsdata` of a deleted source behind.
    static func all() throws -> [CompiledLookup] {
        var lookups: [CompiledLookup] = []
        var seen = Set<String>()
        var literalsBySource: [String: [SwiftStringLiteral]] = [:]
        var lineStartsBySource: [String: [Int]] = [:]
        var bytesBySource: [String: [UInt8]] = [:]
        for path in try stringsdataFiles() {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            guard let document = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let source = document["source"] as? String,
                  let tables = document["tables"] as? [String: [[String: Any]]] else { continue }
            if literalsBySource[source] == nil {
                let text = try String(contentsOf: URL(fileURLWithPath: source), encoding: .utf8)
                literalsBySource[source] = SwiftStringLiterals.literals(in: text)
                lineStartsBySource[source] = [0] + text.utf8.enumerated().filter { $0.element == UInt8(ascii: "\n") }.map { $0.offset + 1 }
                bytesBySource[source] = Array(text.utf8)
            }
            let literals = literalsBySource[source] ?? [], lineStarts = lineStartsBySource[source] ?? []
            let bytes = bytesBySource[source] ?? []
            let file = (source as NSString).lastPathComponent
            for entry in tables.values.joined() {
                guard let key = entry["key"] as? String,
                      let location = entry["location"] as? [String: Int],
                      let line = location["startingLine"], let column = location["startingColumn"] else { continue }
                // One entry per place, whichever architecture folder recorded it.
                guard seen.insert("\(source):\(line):\(column):\(key)").inserted else { continue }
                // The compiler records the line and UTF-8 column of the literal's opening delimiter, or,
                // for a literal inside a macro (`#Preview`) or a `case` pattern, of the macro or the
                // `switch` subject. Then the lookup is the first literal after it that extracts as `key`.
                let offset = line - 1 < lineStarts.count ? lineStarts[line - 1] + column - 1 : -1
                let opening = literals.first { literal in
                    literal.start <= offset && offset < literal.end
                        && bytes[literal.start ..< offset].allSatisfy { $0 == UInt8(ascii: "#") }
                }
                guard let literal = opening ?? literals.first(where: { $0.start >= offset && extracts($0, as: key) }) else {
                    throw CompiledLookupsError.noLiteral(file: file, line: line, column: column, key: key)
                }
                lookups.append(CompiledLookup(file: file, key: key, literal: literal))
            }
        }
        return lookups
    }

    /// Whether the compiler extracts `literal` as `key`: the same text, or the same text around
    /// interpolations, each in place of one placeholder of the key ("%%" is a "%" of the text).
    static func extracts(_ literal: SwiftStringLiteral, as key: String) -> Bool {
        guard literal.segments.contains(.interpolation) else { return literal.text == key }
        return literal.segments == interpolatedSegments(key)
    }

    private static let placeholder = try! NSRegularExpression( // swiftlint:disable:this force_try
        pattern: "%%|%(?:[0-9]+\\$)?(?:hh|h|ll|l|q|z|t|j|L)?[diuoxXeEfgGaAcCsSp@]")

    private static func interpolatedSegments(_ key: String) -> [SwiftStringLiteral.Segment] {
        var segments: [SwiftStringLiteral.Segment] = []
        var chunk = ""
        var rest = key.startIndex
        for match in placeholder.matches(in: key, range: NSRange(key.startIndex..., in: key)) {
            guard let range = Range(match.range, in: key) else { continue }
            chunk += key[rest ..< range.lowerBound]
            rest = range.upperBound
            if key[range] == "%%" {
                chunk += "%"
            } else {
                if !chunk.isEmpty { segments.append(.text(chunk)) }
                chunk = ""
                segments.append(.interpolation)
            }
        }
        chunk += key[rest...]
        if !chunk.isEmpty { segments.append(.text(chunk)) }
        return segments
    }

    /// The app's `Objects-normal` folder of the build this test bundle belongs to; the bundle's
    /// Info.plist records it at build time (`DWAppObjectFilesDir`), since a hosted test runs from
    /// the simulator's copy of the app.
    private static func stringsdataFiles() throws -> [String] {
        let fileManager = FileManager.default
        guard let path = Bundle(for: BundleToken.self).object(forInfoDictionaryKey: "DWAppObjectFilesDir") as? String,
              !path.contains("$(") else {
            throw CompiledLookupsError.noBuild("DashWalletTests/Info.plist has no expanded DWAppObjectFilesDir")
        }
        let objectDir = URL(fileURLWithPath: path)

        var files: [String] = []
        for arch in try fileManager.contentsOfDirectory(atPath: objectDir.path).sorted() {
            let archDir = objectDir.appendingPathComponent(arch)
            let linkList = archDir.appendingPathComponent("dashpay.LinkFileList")
            guard let list = try? String(contentsOf: linkList, encoding: .utf8) else { continue }
            let objects = Set(list.split(separator: "\n").map(String.init))
            for name in try fileManager.contentsOfDirectory(atPath: archDir.path) where name.hasSuffix(".stringsdata") {
                let object = archDir.appendingPathComponent((name as NSString).deletingPathExtension + ".o").path
                if objects.contains(object) { files.append(archDir.appendingPathComponent(name).path) }
            }
        }
        guard !files.isEmpty else {
            throw CompiledLookupsError.noBuild("no linked .stringsdata under \(objectDir.path)")
        }
        return files
    }

    private final class BundleToken {}
}
