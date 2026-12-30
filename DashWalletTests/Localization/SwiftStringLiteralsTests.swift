//
//  SwiftStringLiteralsTests.swift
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

/// A string literal in Swift source, for the source checks of the localization tests.
struct SwiftStringLiteral {
    /// The literal's text as the compiler reads it: escapes decoded, `\`-newline continuations
    /// joined, a `"""` literal's indentation and its opening and closing line breaks removed.
    /// Interpolations stay as written: `"Height \(height)"` reads `Height \(height)`.
    let text: String
    /// The same text cut at its interpolations: `"Height \(height)"` is `[.text("Height "), .interpolation]`,
    /// while the raw `#"Height \(height)"#`, which interpolates nothing, is `[.text(#"Height \(height)"#)]`.
    let segments: [Segment]
    fileprivate let source: [UInt8]
    /// UTF-8 offsets in the source of the opening delimiter and past the closing one.
    let start: Int
    let end: Int

    enum Segment: Equatable {
        case text(String)
        case interpolation
    }

    /// The source before the opening delimiter.
    var before: String { String(decoding: source[..<start], as: UTF8.self) }
    /// The source after the closing delimiter.
    var after: String { String(decoding: source[end...], as: UTF8.self) }
}

enum SwiftStringLiterals {
    /// Every string literal of `source` outside comments, including those nested in interpolations.
    static func literals(in source: String) -> [SwiftStringLiteral] {
        scan(source).literals
    }

    /// The literals of `source`, and the UTF-8 offsets of its `{` and `}` outside comments and literals.
    static func scan(_ source: String) -> (literals: [SwiftStringLiteral], braces: [Int]) {
        var lexer = Lexer(bytes: Array(source.utf8))
        lexer.code(inInterpolation: false)
        return (lexer.found, lexer.braces)
    }

    private struct Lexer {
        let bytes: [UInt8]
        var i = 0
        var found: [SwiftStringLiteral] = []
        var braces: [Int] = []

        private static let quote = UInt8(ascii: "\""), hash = UInt8(ascii: "#"), slash = UInt8(ascii: "/")
        private static let star = UInt8(ascii: "*"), backslash = UInt8(ascii: "\\"), newline = UInt8(ascii: "\n")
        private static let open = UInt8(ascii: "("), close = UInt8(ascii: ")")
        private static let space = UInt8(ascii: " "), tab = UInt8(ascii: "\t")
        private static let openBrace = UInt8(ascii: "{"), closeBrace = UInt8(ascii: "}")

        /// A byte of the literal's text, or an interpolation as written from its `\`.
        private enum Piece: Equatable {
            case byte(UInt8)
            case interpolation([UInt8])
        }

        private func at(_ offset: Int) -> UInt8? {
            i + offset < bytes.count ? bytes[i + offset] : nil
        }

        /// Code up to the end, or past the `)` that closes an interpolation.
        mutating func code(inInterpolation: Bool) {
            var depth = 0
            while i < bytes.count {
                switch bytes[i] {
                case Self.slash where at(1) == Self.slash:
                    while i < bytes.count, bytes[i] != Self.newline { i += 1 }
                case Self.slash where at(1) == Self.star:
                    blockComment()
                case Self.open:
                    depth += 1
                    i += 1
                case Self.close:
                    i += 1
                    if inInterpolation, depth == 0 { return }
                    depth -= 1
                case Self.openBrace, Self.closeBrace:
                    braces.append(i)
                    i += 1
                case Self.hash, Self.quote:
                    if !stringLiteral(), !extendedRegexLiteral() { i += 1 }
                default:
                    i += 1
                }
            }
        }

        private mutating func blockComment() {
            var depth = 0
            while i < bytes.count {
                if bytes[i] == Self.slash, at(1) == Self.star {
                    depth += 1
                    i += 2
                } else if bytes[i] == Self.star, at(1) == Self.slash {
                    depth -= 1
                    i += 2
                    if depth == 0 { return }
                } else {
                    i += 1
                }
            }
        }

        /// Skips the extended regex literal at `i` (`#/[a-z]+/*/#`), whose `/*` or `"` opens no comment
        /// or string; false when `i` starts none.
        private mutating func extendedRegexLiteral() -> Bool {
            var hashes = 0
            while at(hashes) == Self.hash { hashes += 1 }
            guard hashes > 0, at(hashes) == Self.slash else { return false }
            i += hashes + 1
            while i < bytes.count {
                if bytes[i] == Self.backslash {
                    i += 2
                } else if bytes[i] == Self.slash, (1 ... hashes).allSatisfy({ at($0) == Self.hash }) {
                    i += 1 + hashes
                    return true
                } else {
                    i += 1
                }
            }
            return true
        }

        /// Reads the literal at `i`, `#`-delimited or not; false when `i` starts no literal.
        private mutating func stringLiteral() -> Bool {
            let start = i
            var hashes = 0
            while at(hashes) == Self.hash { hashes += 1 }
            guard at(hashes) == Self.quote else { return false }
            let multiline = at(hashes + 1) == Self.quote && at(hashes + 2) == Self.quote
            i += hashes + (multiline ? 3 : 1)

            // Source lines of the literal; `joined` marks a line that ends in a continuation.
            var lines: [(text: [Piece], joined: Bool)] = []
            var line: [Piece] = []
            while i < bytes.count {
                let byte = bytes[i]
                if byte == Self.quote, (0 ..< (multiline ? 3 : 1)).allSatisfy({ at($0) == Self.quote }),
                   (0 ..< hashes).allSatisfy({ at((multiline ? 3 : 1) + $0) == Self.hash }) {
                    i += (multiline ? 3 : 1) + hashes
                    break
                }
                if byte == Self.newline {
                    if !multiline { break }
                    lines.append((line, false))
                    line = []
                    i += 1
                } else if byte == Self.backslash, (1 ... max(hashes, 1)).allSatisfy({ hashes == 0 || at($0) == Self.hash }) {
                    i += 1 + hashes
                    escape(into: &line, lines: &lines, multiline: multiline)
                } else {
                    line.append(.byte(byte))
                    i += 1
                }
            }

            var pieces: [Piece]
            if multiline {
                // `line` is the closing delimiter's indentation; `lines[0]` the rest of the opening line.
                let indentation = line
                pieces = []
                for (index, content) in lines.enumerated().dropFirst() {
                    pieces += content.text.starts(with: indentation) ? Array(content.text.dropFirst(indentation.count)) : content.text
                    if index < lines.count - 1, !content.joined { pieces.append(.byte(Self.newline)) }
                }
            } else {
                pieces = line
            }

            var text: [UInt8] = [], chunk: [UInt8] = []
            var segments: [SwiftStringLiteral.Segment] = []
            for piece in pieces {
                switch piece {
                case let .byte(byte):
                    text.append(byte)
                    chunk.append(byte)
                case let .interpolation(written):
                    text += written
                    if !chunk.isEmpty { segments.append(.text(String(decoding: chunk, as: UTF8.self))) }
                    chunk = []
                    segments.append(.interpolation)
                }
            }
            if !chunk.isEmpty { segments.append(.text(String(decoding: chunk, as: UTF8.self))) }
            found.append(SwiftStringLiteral(
                text: String(decoding: text, as: UTF8.self), segments: segments, source: bytes, start: start, end: i))
            return true
        }

        /// Reads the escape after its `\` (and the `#`s of a raw literal).
        private mutating func escape(into line: inout [Piece], lines: inout [(text: [Piece], joined: Bool)], multiline: Bool) {
            guard let byte = at(0) else { return }
            switch byte {
            case Self.open:
                let interpolation = i
                i += 1
                code(inInterpolation: true)
                line.append(.interpolation([Self.backslash] + bytes[interpolation ..< i]))
            case Self.space, Self.tab, Self.newline:
                var end = i
                while end < bytes.count, bytes[end] == Self.space || bytes[end] == Self.tab { end += 1 }
                if multiline, end < bytes.count, bytes[end] == Self.newline {
                    lines.append((line, true))
                    line = []
                    i = end + 1
                } else {
                    line.append(.byte(byte))
                    i += 1
                }
            case UInt8(ascii: "n"): line.append(.byte(Self.newline)); i += 1
            case UInt8(ascii: "t"): line.append(.byte(Self.tab)); i += 1
            case UInt8(ascii: "r"): line.append(.byte(UInt8(ascii: "\r"))); i += 1
            case UInt8(ascii: "0"): line.append(.byte(0)); i += 1
            case UInt8(ascii: "u") where at(1) == UInt8(ascii: "{"):
                var end = i + 2
                while end < bytes.count, bytes[end] != UInt8(ascii: "}") { end += 1 }
                let hex = String(decoding: bytes[(i + 2) ..< min(end, bytes.count)], as: UTF8.self)
                if let value = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(value) {
                    line += String(Character(scalar)).utf8.map(Piece.byte)
                }
                i = end + 1
            default:
                line.append(.byte(byte))
                i += 1
            }
        }
    }
}

final class SwiftStringLiteralsTests: XCTestCase {
    private func texts(_ source: String) -> [String] {
        SwiftStringLiterals.literals(in: source).map(\.text)
    }

    func testAContinuedLiteralReadsAsItsOneLineForm() {
        let oneLine = #"Text("Height \(height)")"#
        let continued = #"""
        Text("""
            Height \
            \(height)
            """)
        """#
        XCTAssertEqual(texts(oneLine), [#"Height \(height)"#])
        XCTAssertEqual(texts(continued), texts(oneLine))
    }

    func testAMultilineLiteralLosesItsIndentationAndDelimiterLines() {
        let source = #"""
        let a = """
            Height \(height)
              of \(max)
            """
        """#
        XCTAssertEqual(texts(source), ["Height \\(height)\n  of \\(max)"])
    }

    func testCommentsHoldNoLiterals() {
        let source = #"""
        // Use "Block (vote)" for the voting verb.
        /* "Block (vote)" /* nested "Block (vote)" */ "Block (vote)" */
        let url = "https://example.org" // "Block (vote)"
        """#
        XCTAssertEqual(texts(source), ["https://example.org"])
    }

    func testRawLiteralsAndEscapesReadAsTheCompilerReadsThem() {
        let source = #"""
        let a = #"a "quoted" \d"#
        let b = "tab\tdash\u{2014}\"q\""
        """#
        XCTAssertEqual(texts(source), [#"a "quoted" \d"#, "tab\tdash\u{2014}\"q\""])
    }

    func testALiteralInsideAnInterpolationIsFoundToo() {
        let source = #"let a = "x \(f("Block (vote)", (1))) y""#
        XCTAssertEqual(texts(source), [#"Block (vote)"#, #"x \(f("Block (vote)", (1))) y"#])
    }

    func testSegmentsCutTheTextAtItsInterpolationsOnly() {
        func segments(_ source: String) -> [[SwiftStringLiteral.Segment]] {
            SwiftStringLiterals.literals(in: source).map(\.segments)
        }
        let interpolated: [SwiftStringLiteral.Segment] = [.text("Height "), .interpolation]
        XCTAssertEqual(segments(#"Text("Height \(height)")"#), [interpolated])
        XCTAssertEqual(segments(##"Text(#"Height \#(height)"#)"##), [interpolated])
        let spanning = #"""
        String(localized: """
            Height \(
                height
            )
            """)
        """#
        XCTAssertEqual(segments(spanning), [interpolated])
        // A raw literal needs `\#(` to interpolate, and `\\(` is an escaped backslash: both are text.
        XCTAssertEqual(segments(##"Text(#"Height \(height)"#)"##), [[.text(#"Height \(height)"#)]])
        XCTAssertEqual(segments(#"Text("Height \\(height)")"#), [[.text(#"Height \(height)"#)]])
        XCTAssertEqual(segments(#"Text("\(a)%\(b)")"#), [[.interpolation, .text("%"), .interpolation]])
    }

    func testAnExtendedRegexHidesNoLiteral() {
        let source = ##"""
        let r = #/[a-z]+/*"/#
        let a = "Cancel"
        """##
        XCTAssertEqual(texts(source), ["Cancel"])
    }

    func testBracesAreThoseOfTheCode() {
        let source = #"""
        f { "{" } // }
        /* { */ g(#"}"#) {}
        """#
        let offsets = Array(source.utf8.enumerated().filter { $0.element == UInt8(ascii: "{") || $0.element == UInt8(ascii: "}") }.map(\.offset))
        XCTAssertEqual(SwiftStringLiterals.scan(source).braces, [offsets[0], offsets[2], offsets[6], offsets[7]])
    }

    func testBeforeAndAfterAreTheSurroundingCode() throws {
        let literal = try XCTUnwrap(SwiftStringLiterals.literals(in: #"Text("Block (vote)", defaultValue: "Block")"#).first)
        XCTAssertEqual(literal.before, "Text(")
        XCTAssertEqual(literal.after, #", defaultValue: "Block")"#)
    }
}
