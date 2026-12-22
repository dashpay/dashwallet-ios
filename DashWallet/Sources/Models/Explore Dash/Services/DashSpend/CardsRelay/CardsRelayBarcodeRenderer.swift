//
//  CardsRelayBarcodeRenderer.swift
//  DashWallet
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

import CoreImage.CIFilterBuiltins
import UIKit

/// The picture of a CardsRelay barcode, drawn from its value. An unknown format, or a value the format cannot hold,
/// draws nothing: never a barcode of another format. Card secrets pass through here, so nothing is logged.
enum CardsRelayBarcodeRenderer {
    /// The picture's size in points is its size in modules, the narrowest bar of the code.
    static func image(value: String, format: CardsRelayBarcodeFormat?) -> UIImage? {
        guard !value.isEmpty, let format else { return nil }
        let key = "\(format.wire)|\(value)" as NSString
        if let drawn = drawn.object(forKey: key) { return drawn }
        guard let picture = draw(value, format) else { return nil }
        drawn.setObject(picture, forKey: key)
        return picture
    }

    /// The pictures drawn last: a card screen asks for its picture on every redraw.
    private static let drawn: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 4
        return cache
    }()

    /// The points to draw a picture at, so that every module takes the same whole number of pixels: uneven bars are
    /// what a till cannot read. A code with more modules than there are pixels is fitted to the width.
    static func displayWidth(modules: CGFloat, maxWidth: CGFloat, displayScale: CGFloat) -> CGFloat {
        let pixels = (maxWidth * displayScale / modules).rounded(.down)
        return pixels >= 1 ? pixels * modules / displayScale : maxWidth
    }

    private static func draw(_ value: String, _ format: CardsRelayBarcodeFormat) -> UIImage? {
        switch format {
        case .code128: return code128(value) { $0 < 128 }
        // Set A: no lower-case letters.
        case .code128a: return code128(value) { $0 < 96 }
        case .itf: return digits(value).flatMap(itf)
        case .code39: return code39(value)
        case .pdf417: return pdf417(value)
        case .ean13: return digits(value).flatMap(ean13)
        // A UPC-A code is the EAN-13 code of the same digits after a zero.
        case .upca: return digits(value).flatMap { $0.count == 12 ? ean13([0] + $0) : nil }
        case .qr: return qr(value)
        case .unrecognised: return nil
        }
    }

    private static func digits(_ value: String) -> [Int]? {
        let digits = value.utf8.compactMap { (48...57).contains($0) ? Int($0) - 48 : nil }
        return digits.count == value.utf8.count ? digits : nil
    }

    // MARK: - Drawn by the app

    /// Bars and spaces in turn, a bar first; `true` is wide.
    private static func widths(_ pattern: String) -> [Int] { pattern.map { $0 == "w" ? 3 : 1 } }

    private static let itfPatterns = ["nnwwn", "wnnnw", "nwnnw", "wwnnn", "nnwnw",
                                      "wnwnn", "nwwnn", "nnnww", "wnnwn", "nwnwn"]

    private static func itf(_ digits: [Int]) -> UIImage? {
        guard digits.count.isMultiple(of: 2) else { return nil }
        var runs = widths("nnnn")
        for pair in stride(from: 0, to: digits.count, by: 2) {
            // The first digit of a pair is in the bars, the second in the spaces between them.
            for (bar, space) in zip(widths(itfPatterns[digits[pair]]), widths(itfPatterns[digits[pair + 1]])) {
                runs += [bar, space]
            }
        }
        return bars(modules(runs + widths("wnn")))
    }

    private static let code39Patterns: [Character: String] = [
        "0": "nnnwwnwnn", "1": "wnnwnnnnw", "2": "nnwwnnnnw", "3": "wnwwnnnnn", "4": "nnnwwnnnw",
        "5": "wnnwwnnnn", "6": "nnwwwnnnn", "7": "nnnwnnwnw", "8": "wnnwnnwnn", "9": "nnwwnnwnn",
        "A": "wnnnnwnnw", "B": "nnwnnwnnw", "C": "wnwnnwnnn", "D": "nnnnwwnnw", "E": "wnnnwwnnn",
        "F": "nnwnwwnnn", "G": "nnnnnwwnw", "H": "wnnnnwwnn", "I": "nnwnnwwnn", "J": "nnnnwwwnn",
        "K": "wnnnnnnww", "L": "nnwnnnnww", "M": "wnwnnnnwn", "N": "nnnnwnnww", "O": "wnnnwnnwn",
        "P": "nnwnwnnwn", "Q": "nnnnnnwww", "R": "wnnnnnwwn", "S": "nnwnnnwwn", "T": "nnnnwnwwn",
        "U": "wwnnnnnnw", "V": "nwwnnnnnw", "W": "wwwnnnnnn", "X": "nwnnwnnnw", "Y": "wwnnwnnnn",
        "Z": "nwwnwnnnn", "-": "nwnnnnwnw", ".": "wwnnnnwnn", " ": "nwwnnnwnn", "$": "nwnwnwnnn",
        "/": "nwnwnnnwn", "+": "nwnnnwnwn", "%": "nnnwnwnwn",
    ]
    /// Starts and ends every code; a value cannot hold it.
    private static let code39Delimiter = "nwnnwnwnn"

    private static func code39(_ value: String) -> UIImage? {
        let patterns = value.compactMap { code39Patterns[$0] }
        guard patterns.count == value.count else { return nil }
        // A narrow space stands between characters.
        let runs = ([code39Delimiter] + patterns + [code39Delimiter]).map(widths).joined(separator: [1])
        return bars(modules(Array(runs)))
    }

    private static func modules(_ runs: [Int]) -> [Bool] {
        runs.enumerated().flatMap { Array(repeating: $0.offset.isMultiple(of: 2), count: $0.element) }
    }

    private static let eanLeft = ["0001101", "0011001", "0010011", "0111101", "0100011",
                                  "0110001", "0101111", "0111011", "0110111", "0001011"]
    /// Which of the six left digits use the mirrored-complement set, by the leading digit.
    private static let eanParity = ["LLLLLL", "LLGLGG", "LLGGLG", "LLGGGL", "LGLLGG",
                                    "LGGLLG", "LGGGLL", "LGLGLG", "LGLGGL", "LGGLGL"]

    private static func ean13(_ digits: [Int]) -> UIImage? {
        guard digits.count == 13 else { return nil }
        let sum = digits.dropLast().enumerated().reduce(0) { $0 + $1.element * ($1.offset.isMultiple(of: 2) ? 1 : 3) }
        guard (10 - sum % 10) % 10 == digits[12] else { return nil }

        let right = eanLeft.map { String($0.map { $0 == "1" ? "0" : "1" }) }
        var code = "101"
        for (digit, set) in zip(digits[1...6], eanParity[digits[0]]) {
            code += set == "L" ? eanLeft[digit] : String(right[digit].reversed())
        }
        code += "01010" + digits[7...12].map { right[$0] }.joined() + "101"
        return bars(code.map { $0 == "1" })
    }

    private static let moduleWidth: CGFloat = 3
    private static let barHeight: CGFloat = 150
    private static let quietZone = 12

    private static func bars(_ modules: [Bool]) -> UIImage {
        let size = CGSize(width: CGFloat(modules.count + 2 * quietZone), height: barHeight / moduleWidth)
        let format = UIGraphicsImageRendererFormat()
        format.scale = moduleWidth
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor.black.setFill()
            for (index, isBar) in modules.enumerated() where isBar {
                context.fill(CGRect(x: CGFloat(index + quietZone), y: 0, width: 1, height: size.height))
            }
        }
    }

    // MARK: - Drawn by Core Image

    private static func code128(_ value: String, holds: (UInt8) -> Bool) -> UIImage? {
        guard value.utf8.allSatisfy(holds) else { return nil }
        let filter = CIFilter.code128BarcodeGenerator()
        filter.message = Data(value.utf8)
        filter.quietSpace = 0
        return picture(filter.outputImage, border: quietZone)
    }

    private static func pdf417(_ value: String) -> UIImage? {
        let filter = CIFilter.pdf417BarcodeGenerator()
        filter.message = Data(value.utf8)
        return picture(filter.outputImage, border: quietZone)
    }

    private static func qr(_ value: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(value.utf8)
        filter.correctionLevel = "M"
        // A QR reader needs 4 modules around the code; a wider margin only makes the code smaller.
        return picture(filter.outputImage, border: 4)
    }

    /// Core Image draws one point per module; the picture is enlarged without smoothing and given a white border.
    private static func picture(_ code: CIImage?, border modules: Int) -> UIImage? {
        guard let code else { return nil }
        let border = CGFloat(modules)
        let framed = code.composited(over: CIImage(color: .white)
            .cropped(to: code.extent.insetBy(dx: -border, dy: -border)))
        let scale = CGAffineTransform(scaleX: moduleWidth * 2, y: moduleWidth * 2)
        let large = framed.samplingNearest().transformed(by: scale)
        guard let image = CIContext().createCGImage(large, from: large.extent) else { return nil }
        return UIImage(cgImage: image, scale: moduleWidth * 2, orientation: .up)
    }
}
