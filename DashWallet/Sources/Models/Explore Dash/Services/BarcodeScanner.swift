//
//  Created by Claude Code
//  Copyright © 2025 Dash Core Group. All rights reserved.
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
import UIKit
import Vision

/// Barcode format enumeration matching common barcode types
enum BarcodeFormat: String {
    case code128 = "CODE_128"
    case qrCode = "QR_CODE"
    case code39 = "CODE_39"
    case code93 = "CODE_93"
    case ean13 = "EAN_13"
    case ean8 = "EAN_8"
    case upca = "UPC_A"
    case upce = "UPC_E"
    case pdf417 = "PDF_417"
    case aztec = "AZTEC"
    case dataMatrix = "DATA_MATRIX"
    case itf = "ITF"
    case unknown = "UNKNOWN"

    /// Convert Vision framework symbology to BarcodeFormat
    static func from(symbology: VNBarcodeSymbology) -> BarcodeFormat {
        switch symbology {
        case .code128:
            return .code128
        case .qr:
            return .qrCode
        case .code39:
            return .code39
        case .code93:
            return .code93
        case .ean13:
            return .ean13
        case .ean8:
            return .ean8
        case .upce:
            return .upce
        case .pdf417:
            return .pdf417
        case .aztec:
            return .aztec
        case .dataMatrix:
            return .dataMatrix
        case .itf14:
            return .itf
        default:
            return .unknown
        }
    }

    /// The format a CTX `barcodeType` or a stored format string names. CTX sends
    /// `code39`, `code93`, `code128`, `pdf417`, `aztec` and `qr`; raw values, the spellings
    /// listed below and the Code 128 subsets A, B and C are accepted too, with a space or a
    /// dash for an underscore. nil or blank means the Code 128 default that older cards were
    /// stored with; anything else unrecognised is `.unknown`, and no barcode is drawn for it.
    static func normalized(_ rawFormat: String?) -> BarcodeFormat {
        guard let trimmed = rawFormat?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return .code128 }
        let normalized = trimmed
            .uppercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")

        if let format = BarcodeFormat(rawValue: normalized) {
            return format
        }
        switch normalized {
        case "CODE128", "CODE128A", "CODE128B", "CODE128C",
             "CODE_128A", "CODE_128B", "CODE_128C", "CODE_128_A", "CODE_128_B", "CODE_128_C",
             "C128", "C128A", "C128B", "C128C":
            return .code128
        case "CODE39", "C39": return .code39
        case "CODE93", "C93": return .code93
        case "EAN13": return .ean13
        case "EAN8": return .ean8
        case "UPCA": return .upca
        case "UPCE": return .upce
        case "ITF14", "ITF_14": return .itf
        case "QR", "QRCODE": return .qrCode
        case "PDF417": return .pdf417
        case "AZTEC_CODE": return .aztec
        case "DATAMATRIX": return .dataMatrix
        default: return .unknown
        }
    }

    /// The format a barcode image link's query names, keyed by lowercased parameter name.
    /// `format` and `type` may hold the image's file type or a placeholder, which are skipped.
    /// The first other value decides, recognised or not; Code 128 when there is none.
    static func named(inLinkParameters parameters: [String: String]) -> BarcodeFormat {
        let notSymbologies: Set<String> = [
            "png", "apng", "jpg", "jpeg", "jfif", "jp2", "gif", "svg", "svgz", "webp", "bmp", "tif", "tiff",
            "heic", "heif", "avif", "ico", "pdf", "eps", "ps", "emf", "wmf", "image", "auto", "unknown",
        ]
        // URLComponents leaves a form-encoded space as a plus.
        let name = ["format", "type", "symbology"]
            .compactMap {
                parameters[$0]?
                    .replacingOccurrences(of: "+", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .first {
                let value = $0.lowercased()
                return !value.isEmpty && !notSymbologies.contains(value) && !value.hasPrefix("image/")
            }
        return normalized(name)
    }

    /// Core Image's generator for this format. The formats it cannot draw (Code 39, Code 93,
    /// Data Matrix) and `.unknown` get no image rather than one in another symbology.
    var ciFilterName: String? {
        switch self {
        case .code128:
            return "CICode128BarcodeGenerator"
        case .qrCode:
            return "CIQRCodeGenerator"
        case .pdf417:
            return "CIPDF417BarcodeGenerator"
        case .aztec:
            return "CIAztecCodeGenerator"
        default:
            return nil
        }
    }
}

/// Result from barcode scanning
struct BarcodeResult {
    let value: String
    let format: BarcodeFormat
}

/// Utility for downloading and scanning barcodes from URLs
class BarcodeScanner {

    /// Download barcode image from URL and scan it to extract value and format
    /// - Parameter url: The URL of the barcode image
    /// - Returns: BarcodeResult containing the value and format, or nil if scanning failed
    static func downloadAndScan(from url: String) async -> BarcodeResult? {
        // First try to extract barcode value from URL query parameters (faster and more reliable)
        if let extractedValue = extractBarcodeFromURL(url) {
            return BarcodeResult(value: extractedValue, format: .code128)
        }

        // Fallback: Download and scan the image
        guard let imageUrl = URL(string: url) else {
            return nil
        }

        do {
            let (data, response) = try await URLSession.shared.data(from: imageUrl)

            guard let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode) else {
                return nil
            }

            return await scanBarcode(from: data)
        } catch {
            return nil
        }
    }

    /// Extract barcode value from URL query parameters
    /// - Parameter url: The URL that may contain barcode data
    /// - Returns: Barcode value if found in URL parameters
    private static func extractBarcodeFromURL(_ url: String) -> String? {
        guard let urlComponents = URLComponents(string: url) else {
            return nil
        }

        // Check common parameter names for barcode data
        let parameterNames = ["text", "data", "code", "barcode"]
        for paramName in parameterNames {
            if let value = urlComponents.queryItems?.first(where: { $0.name == paramName })?.value {
                return value
            }
        }

        return nil
    }

    /// Scan barcode from image data
    /// - Parameter imageData: The image data to scan
    /// - Returns: BarcodeResult containing the value and format, or nil if scanning failed
    private static func scanBarcode(from imageData: Data) async -> BarcodeResult? {
        guard let image = UIImage(data: imageData),
              let cgImage = image.cgImage else {
            return nil
        }

        return await scanBarcode(from: cgImage)
    }

    /// Scan barcode from CGImage using Vision framework
    /// - Parameter cgImage: The CGImage to scan
    /// - Returns: BarcodeResult containing the value and format, or nil if scanning failed
    private static func scanBarcode(from cgImage: CGImage) async -> BarcodeResult? {
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var resumed = false  // Prevent double-resumption

                let request = VNDetectBarcodesRequest { request, error in
                    guard !resumed else { return }
                    resumed = true

                    if let error = error {
                        continuation.resume(returning: nil)
                        return
                    }

                    guard let observations = request.results as? [VNBarcodeObservation],
                          let firstBarcode = observations.first,
                          let payloadString = firstBarcode.payloadStringValue else {
                        continuation.resume(returning: nil)
                        return
                    }

                    let format = BarcodeFormat.from(symbology: firstBarcode.symbology)
                    let result = BarcodeResult(value: payloadString, format: format)

                    continuation.resume(returning: result)
                }

                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])

                do {
                    try handler.perform([request])
                } catch {
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}
