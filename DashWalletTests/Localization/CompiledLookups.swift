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

import XCTest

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
    case stale(file: String)
    case noLiteral(file: String, line: Int, column: Int, key: String)
    case ambiguous(file: String, line: Int, column: Int, key: String, lookups: Int, literals: Int)

    var description: String {
        switch self {
        case let .noBuild(reason):
            return "no .stringsdata of the dashpay build: \(reason)"
        case let .stale(file):
            return "\(file) changed after the build recorded its lookups; rebuild the app"
        case let .noLiteral(file, line, column, key):
            return "\(file):\(line):\(column): no string literal where the compiler recorded \"\(key)\"; rebuild the app"
        case let .ambiguous(file, line, column, key, lookups, literals):
            return "\(file):\(line):\(column): the compiler recorded \(lookups) lookup(s) of \"\(key)\" in the construct "
                + "here and \(literals) literal(s) in it extract as that key, so which ones are lookups is unknown"
        }
    }
}

enum CompiledLookups {
    /// Every lookup of one of `keys` in the `dashpay` build the tests run against, read from the
    /// `.stringsdata` the compiler writes next to each object file (`SWIFT_EMIT_LOC_STRINGS`). Like
    /// `scripts/localization/sync_catalog.py`, only the folder of the running architecture counts,
    /// and in it only the files whose object is in the target's link list: Xcode leaves the
    /// `.stringsdata` of a deleted source behind. Entries of other keys are not resolved.
    static func all(keys: Set<String>) throws -> [CompiledLookup] {
        var lookups: [CompiledLookup] = []
        for path in try stringsdataFiles() {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            guard let document = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let source = document["source"] as? String,
                  let tables = document["tables"] as? [String: [[String: Any]]] else { continue }
            let entries: [Entry] = tables.values.joined().compactMap { entry in
                guard let key = entry["key"] as? String, keys.contains(key),
                      let location = entry["location"] as? [String: Int],
                      let line = location["startingLine"], let column = location["startingColumn"] else { return nil }
                return Entry(key: key, line: line, column: column)
            }
            guard !entries.isEmpty else { continue }
            let file = (source as NSString).lastPathComponent
            let built = try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
            let edited = try FileManager.default.attributesOfItem(atPath: source)[.modificationDate] as? Date
            if let built, let edited, edited > built { throw CompiledLookupsError.stale(file: file) }
            lookups += try resolve(entries, in: String(contentsOf: URL(fileURLWithPath: source), encoding: .utf8), file: file)
        }
        return lookups
    }

    /// A lookup the compiler recorded: its key and the line and UTF-8 column it gave.
    struct Entry {
        let key: String
        let line: Int
        let column: Int
    }

    /// The literal of each entry in `source`. The compiler records the line and column of the
    /// literal's opening delimiter, or, for a literal inside a macro (`#Preview`) or a `case`
    /// pattern, of the macro or the `switch` subject. For such an anchor, the lookups are the
    /// literals that extract as the key inside the braces that follow it and are no other entry's
    /// own, one per entry; when their counts differ, a literal there is no lookup, and which one
    /// is unknown.
    static func resolve(_ entries: [Entry], in source: String, file: String) throws -> [CompiledLookup] {
        let bytes = Array(source.utf8)
        let (literals, braces) = SwiftStringLiterals.scan(source)
        let lineStarts = [0] + bytes.enumerated().filter { $0.element == UInt8(ascii: "\n") }.map { $0.offset + 1 }

        var lookups: [CompiledLookup] = []
        var anchored: [String: [Entry]] = [:]
        var anchorOrder: [String] = []
        for entry in entries {
            // A place outside the source belongs to an older version of it.
            guard entry.line >= 1, entry.line <= lineStarts.count, entry.column >= 1 else { throw CompiledLookupsError.stale(file: file) }
            let offset = lineStarts[entry.line - 1] + entry.column - 1
            let lineEnd = entry.line < lineStarts.count ? lineStarts[entry.line] - 1 : bytes.count
            guard offset < lineEnd else { throw CompiledLookupsError.stale(file: file) }
            if let literal = literals.first(where: { literal in
                literal.start <= offset && offset < literal.end
                    && bytes[literal.start ..< offset].allSatisfy { $0 == UInt8(ascii: "#") }
            }) {
                lookups.append(CompiledLookup(file: file, key: entry.key, literal: literal))
            } else {
                let anchor = "\(offset)\u{0}\(entry.key)"
                if anchored[anchor] == nil { anchorOrder.append(anchor) }
                anchored[anchor, default: []].append(entry)
            }
        }

        for anchor in anchorOrder {
            let group = anchored[anchor] ?? [], first = group[0]
            let offset = lineStarts[first.line - 1] + first.column - 1
            guard let construct = construct(after: offset, braces: braces, bytes: bytes) else {
                throw CompiledLookupsError.noLiteral(file: file, line: first.line, column: first.column, key: first.key)
            }
            let own = Set(lookups.map(\.literal.start))
            let inside = literals.filter { construct.contains($0.start) && !own.contains($0.start) && extracts($0, as: first.key) }
            guard inside.count == group.count else {
                guard !inside.isEmpty else {
                    throw CompiledLookupsError.noLiteral(file: file, line: first.line, column: first.column, key: first.key)
                }
                throw CompiledLookupsError.ambiguous(file: file, line: first.line, column: first.column, key: first.key,
                                                     lookups: group.count, literals: inside.count)
            }
            lookups += inside.map { CompiledLookup(file: file, key: first.key, literal: $0) }
        }
        return lookups
    }

    /// From `offset` to the `}` that closes the first `{` after it.
    private static func construct(after offset: Int, braces: [Int], bytes: [UInt8]) -> Range<Int>? {
        var depth = 0
        for brace in braces where brace >= offset {
            depth += bytes[brace] == UInt8(ascii: "{") ? 1 : -1
            if depth == 0 { return offset ..< brace }
            if depth < 0 { return nil }
        }
        return nil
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

    #if arch(arm64)
    private static let architecture = "arm64"
    #elseif arch(x86_64)
    private static let architecture = "x86_64"
    #endif

    /// The `.stringsdata` of the running architecture in the app's `Objects-normal` folder of the
    /// build this test bundle belongs to; the bundle's Info.plist records the folder at build time
    /// (`DWAppObjectFilesDir`), since a hosted test runs from the simulator's copy of the app.
    private static func stringsdataFiles() throws -> [String] {
        let fileManager = FileManager.default
        guard let path = Bundle(for: BundleToken.self).object(forInfoDictionaryKey: "DWAppObjectFilesDir") as? String,
              !path.contains("$(") else {
            throw CompiledLookupsError.noBuild("DashWalletTests/Info.plist has no expanded DWAppObjectFilesDir")
        }
        let archDir = URL(fileURLWithPath: path).appendingPathComponent(architecture)
        let linkList = archDir.appendingPathComponent("dashpay.LinkFileList")
        guard let list = try? String(contentsOf: linkList, encoding: .utf8) else {
            throw CompiledLookupsError.noBuild("no link list at \(linkList.path)")
        }
        let objects = Set(list.split(separator: "\n").map(String.init))
        var files: [String] = []
        for name in try fileManager.contentsOfDirectory(atPath: archDir.path) where name.hasSuffix(".stringsdata") {
            let object = archDir.appendingPathComponent((name as NSString).deletingPathExtension + ".o").path
            if objects.contains(object) { files.append(archDir.appendingPathComponent(name).path) }
        }
        guard !files.isEmpty else {
            throw CompiledLookupsError.noBuild("no linked .stringsdata under \(archDir.path)")
        }
        return files
    }

    private final class BundleToken {}
}

final class CompiledLookupsTests: XCTestCase {
    private typealias Entry = CompiledLookups.Entry

    private func texts(_ entries: [Entry], _ source: String) throws -> [String] {
        try CompiledLookups.resolve(entries, in: source, file: "F.swift").map(\.literal.text)
    }

    private func assertThrows(_ entries: [Entry], _ source: String, _ expected: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try texts(entries, source), file: file, line: line) { error in
            XCTAssertTrue("\(error)".contains(expected), "\(error)", file: file, line: line)
        }
    }

    func testAnEntryAtALiteralIsThatLiteral() throws {
        let source = ##"Text(verbatim: "Height \(h)"); Text(#"Height \#(h)"#)"##
        let lookups = try CompiledLookups.resolve([Entry(key: "Height %@", line: 1, column: 37)], in: source, file: "F.swift")
        XCTAssertEqual(lookups.map(\.literal.start), [36])
    }

    func testAnEntryAtAMacroIsTheOnlyLiteralOfItsKeyInTheMacro() throws {
        let source = #"""
        let a = "Close"
        #Preview {
            Button("Close") {}
            Text("Height \(h)")
        }
        let b = "Close"
        """#
        XCTAssertEqual(try texts([Entry(key: "Close", line: 2, column: 1)], source), ["Close"])
        let twice = source.replacingOccurrences(of: #"Text("Height \(h)")"#, with: #"Text("Close")"#)
        XCTAssertEqual(try texts([Entry(key: "Close", line: 2, column: 1), Entry(key: "Close", line: 2, column: 1)], twice),
                       ["Close", "Close"])
    }

    func testAPlainLiteralBesideALookupInTheMacroIsAmbiguous() {
        let source = #"""
        #Preview {
            Text(verbatim: "Height \(height)")
            Text(String(format: String(localized: "Height %u"), height))
        }
        """#
        assertThrows([Entry(key: "Height %u", line: 1, column: 1)], source, "1 lookup(s) of \"Height %u\" in the construct here and 2")
    }

    func testAnEntryAtASwitchSubjectIsJudgedInsideTheSwitch() throws {
        let source = #"""
        switch label {
        case "Height %u": break
        case String(localized: "Height \(h)"): break
        }
        """#
        assertThrows([Entry(key: "Height %u", line: 1, column: 8)], source, "1 lookup(s) of \"Height %u\" in the construct here and 2")
        let single = source.replacingOccurrences(of: #"case "Height %u": break"#, with: "")
        XCTAssertEqual(try texts([Entry(key: "Height %u", line: 1, column: 8)], single), [#"Height \(h)"#])
    }

    func testAPlaceOutsideTheSourceIsAStaleBuild() {
        let source = "Text(\"Close\")\n"
        assertThrows([Entry(key: "Close", line: 3, column: 1)], source, "rebuild the app")
        assertThrows([Entry(key: "Close", line: 1, column: 40)], source, "rebuild the app")
        assertThrows([Entry(key: "Close", line: 0, column: 1)], source, "rebuild the app")
    }
}
