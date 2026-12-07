//
//  ContextKeyFallbackTests.swift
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

/// A key that carries its context ("Block (vote)") and shows a plain English word ("Block") never
/// reaches the screen as the key itself. When a shipped language has no value for it, a lookup
/// falls back to the key, not to English, so every literal of such a key in the app's Swift passes
/// the English word as `defaultValue`. A literal without it, `String(localized:)` or a SwiftUI
/// `Text("Block (vote)")` alike, fails; a key named in a comment is no literal.
///
/// Out of scope: a key whose English is a plural variation ("%llu credits"), which has no plain
/// English value. `defaultValue` cannot carry a plural, so in a shipped language without a
/// translation such a key reads as the key itself ("1 credits") until translators deliver one.
final class ContextKeyFallbackTests: XCTestCase {
    func testEveryKeyThatDiffersFromItsEnglishFallsBackToTheEnglish() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("DashWallet/Localizable.xcstrings"))
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: [String: Any]])
        let shipped = try shippedLanguages(root)
        XCTAssertTrue(shipped.contains("uk"), "no shipped languages read from the project: \(shipped)")
        let sources = try swiftSources(root.appendingPathComponent("DashWallet/Sources"))
        let positional = try NSRegularExpression(pattern: "%[0-9]+\\$")

        for (key, entry) in strings where entry["extractionState"] as? String != "stale" {
            let localizations = entry["localizations"] as? [String: [String: Any]] ?? [:]
            guard let english = (localizations["en"]?["stringUnit"] as? [String: Any])?["value"] as? String else { continue }
            let plain = positional.stringByReplacingMatches(in: english, range: NSRange(english.startIndex..., in: english), withTemplate: "%")
            guard english != key, plain != key else { continue }
            let untranslated = shipped.filter { language in
                guard language != "en" else { return false }
                let localization = localizations[language]
                let value = (localization?["stringUnit"] as? [String: Any])?["value"] as? String
                return (value ?? "").isEmpty && localization?["variations"] == nil
            }
            guard !untranslated.isEmpty else { continue }

            let withDefault = try NSRegularExpression(
                pattern: "^\\s*,\\s*defaultValue:\\s*\"\(NSRegularExpression.escapedPattern(for: english))\"")
            var lookups = 0
            for (file, literals) in sources {
                let uses = literals.filter { $0.text == key }
                let defaulted = uses.filter { use in
                    let after = use.after
                    return withDefault.firstMatch(in: after, range: NSRange(after.startIndex..., in: after)) != nil
                }
                lookups += uses.count
                XCTAssertEqual(uses.count, defaulted.count, "\(file): \"\(key)\" has no value in \(untranslated.joined(separator: " ")), "
                    + "so a literal of it without defaultValue: \"\(english)\" shows the key itself")
            }
            XCTAssertGreaterThan(lookups, 0, "\"\(key)\": no literal of it found in DashWallet/Sources")
        }
    }

    /// `XCSTRINGS_LANGUAGES_TO_COMPILE` of the app target.
    private func shippedLanguages(_ root: URL) throws -> [String] {
        let project = try String(contentsOf: root.appendingPathComponent("DashWallet.xcodeproj/project.pbxproj"), encoding: .utf8)
        let setting = try NSRegularExpression(pattern: "XCSTRINGS_LANGUAGES_TO_COMPILE = \\(([^)]*)\\);")
        guard let match = setting.firstMatch(in: project, range: NSRange(project.startIndex..., in: project)),
              let list = Range(match.range(at: 1), in: project) else { return [] }
        return project[list]
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\"")) }
            .filter { !$0.isEmpty }
    }

    private func swiftSources(_ directory: URL) throws -> [(file: String, literals: [SwiftStringLiteral])] {
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" } ?? []
        return try files.map { ($0.lastPathComponent, SwiftStringLiterals.literals(in: try String(contentsOf: $0, encoding: .utf8))) }
    }
}
