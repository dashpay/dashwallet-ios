//
//  CardsRelayBarcodeRendererTests.swift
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

@testable import dashpay
import Vision
import XCTest

/// AC-02, AC-03: every named format draws a picture that reads back as its value; anything else draws nothing.
final class CardsRelayBarcodeRendererTests: XCTestCase {
    private func read(_ image: UIImage) throws -> [String] {
        let request = VNDetectBarcodesRequest()
        // The newer revisions need a Neural Engine, which the simulator has not.
        request.revision = VNDetectBarcodesRequestRevision1
        try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
        // This revision answers once per scan line, so the distinct readings are compared.
        return Set((request.results ?? []).compactMap { result in
            result.payloadStringValue.map { "\(result.symbology.rawValue) \($0)" }
        }).sorted()
    }

    private func assertReads(_ value: String, _ format: CardsRelayBarcodeFormat, as symbology: VNBarcodeSymbology,
                             payload: String? = nil, file: StaticString = #filePath, line: UInt = #line) throws {
        let image = try XCTUnwrap(CardsRelayBarcodeRenderer.image(value: value, format: format),
                                  "no picture", file: file, line: line)
        XCTAssertEqual(try read(image), ["\(symbology.rawValue) \(payload ?? value)"], file: file, line: line)
    }

    func testEveryFormatReadsBack() throws {
        try assertReads("Gift-1234 abc", .code128, as: .code128)
        try assertReads("GIFT-1234", .code128a, as: .code128)
        try assertReads("00123456789012", .itf, as: .i2of5)
        try assertReads("0123456784", .itf, as: .i2of5)
        try assertReads("GIFT-CARD 42.$/+%", .code39, as: .code39)
        try assertReads("Gift card 1234567890", .pdf417, as: .pdf417)
        try assertReads("4006381333931", .ean13, as: .ean13)
        // Vision reports UPC-A as the EAN-13 it is, with a leading zero.
        try assertReads("036000291452", .upca, as: .ean13, payload: "0036000291452")
        try assertReads("https://mock.example/card?id=1", .qr, as: .qr)
    }

    func testEveryCode39CharacterReadsBack() throws {
        try assertReads("0123456789ABCDEFGHI", .code39, as: .code39)
        try assertReads("JKLMNOPQRSTUVWXYZ", .code39, as: .code39)
    }

    func testEveryDigitPatternReadsBack() throws {
        for first in 0...9 {
            let body = "\(first)98765432101"
            let digits = body.map { Int(String($0))! }
            let sum = digits.enumerated().reduce(0) { $0 + $1.element * ($1.offset % 2 == 0 ? 1 : 3) }
            let value = body + "\((10 - sum % 10) % 10)"
            try assertReads(value, .ean13, as: .ean13)
        }
        try assertReads("01234567899876543210", .itf, as: .i2of5)
    }

    func testTheSameValueIsNotDrawnTwice() {
        let first = CardsRelayBarcodeRenderer.image(value: "GIFT-9", format: .code128)
        XCTAssertNotNil(first)
        XCTAssertIdentical(CardsRelayBarcodeRenderer.image(value: "GIFT-9", format: .code128), first)
        XCTAssertNotIdentical(CardsRelayBarcodeRenderer.image(value: "GIFT-9", format: .code39), first)
    }

    /// The picture as the card screen puts it on a 2x display, without smoothing.
    private func drawnOnScreen(_ image: UIImage) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let width = CardsRelayBarcodeRenderer.displayWidth(modules: image.size.width, maxWidth: 290, displayScale: 2)
        let size = CGSize(width: width * 2, height: 200)
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            context.cgContext.interpolationQuality = .none
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    func testALongValueStillReadsAtTheSizeOnScreen() throws {
        let value = "ABCD1234EFGH5678IJKL9012MNOP34"
        for (format, symbology) in [(CardsRelayBarcodeFormat.code128, VNBarcodeSymbology.code128),
                                    (.code39, .code39), (.code128a, .code128)] {
            let image = try XCTUnwrap(CardsRelayBarcodeRenderer.image(value: value, format: format))
            XCTAssertEqual(try read(drawnOnScreen(image)), ["\(symbology.rawValue) \(value)"], "\(format)")
        }
    }

    func testAQRCodeKeepsOnlyTheMarginAReaderNeeds() throws {
        let image = try XCTUnwrap(CardsRelayBarcodeRenderer.image(value: "GIFT", format: .qr))
        // 21 modules of the smallest code, and at most 5 of margin on each side.
        XCTAssertLessThanOrEqual(image.size.width, 31)
    }

    func testALongPDF417ReadsAtTheSizeOnScreen() throws {
        let value = String(repeating: "GIFT-CARD 1234567890 ", count: 12)
        let image = try XCTUnwrap(CardsRelayBarcodeRenderer.image(value: value, format: .pdf417))
        XCTAssertEqual(try read(drawnOnScreen(image)), ["\(VNBarcodeSymbology.pdf417.rawValue) \(value)"])
    }

    func testAValueTheFormatCannotHoldDrawsNothing() {
        let refused: [(String, CardsRelayBarcodeFormat?)] = [
            ("1234", nil), ("1234", .unrecognised("aztec")),
            ("", .code128), ("", .code128a), ("", .itf), ("", .code39), ("", .pdf417), ("", .ean13), ("", .upca),
            ("", .qr),
            ("Gift\u{00e9}", .code128), ("gift", .code128a),
            ("123", .itf), ("12a4", .itf), ("１２", .itf),
            ("gift", .code39), ("A*B", .code39),
            ("400638133393A", .ean13), ("400638133393", .ean13), ("4006381333932", .ean13),
            ("03600029145", .upca), ("036000291453", .upca),
        ]
        for (value, format) in refused {
            XCTAssertNil(CardsRelayBarcodeRenderer.image(value: value, format: format),
                         "\(value) \(String(describing: format))")
        }
    }
}
