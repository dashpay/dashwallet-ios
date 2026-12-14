import XCTest
@testable import dashpay

final class BarcodeFormatTests: XCTestCase {
    func testCtxBarcodeTypesMapToTheirFormats() {
        XCTAssertEqual(BarcodeFormat.normalized("code39"), .code39)
        XCTAssertEqual(BarcodeFormat.normalized("code93"), .code93)
        XCTAssertEqual(BarcodeFormat.normalized("code128"), .code128)
        XCTAssertEqual(BarcodeFormat.normalized("pdf417"), .pdf417)
        XCTAssertEqual(BarcodeFormat.normalized("aztec"), .aztec)
        XCTAssertEqual(BarcodeFormat.normalized("qr"), .qrCode)
    }

    func testCaseAndSeparatorsAreNormalised() {
        XCTAssertEqual(BarcodeFormat.normalized(" Code-128 "), .code128)
        XCTAssertEqual(BarcodeFormat.normalized("qr_code"), .qrCode)
        XCTAssertEqual(BarcodeFormat.normalized("QrCode"), .qrCode)
        XCTAssertEqual(BarcodeFormat.normalized("data-matrix"), .dataMatrix)
        XCTAssertEqual(BarcodeFormat.normalized("DATAMATRIX"), .dataMatrix)
        XCTAssertEqual(BarcodeFormat.normalized("aztec_code"), .aztec)
    }

    func testRawValuesRoundTrip() {
        let formats: [BarcodeFormat] = [
            .code128, .qrCode, .code39, .code93, .ean13, .ean8,
            .upca, .upce, .pdf417, .aztec, .dataMatrix, .itf,
        ]
        for format in formats {
            XCTAssertEqual(BarcodeFormat.normalized(format.rawValue), format)
        }
    }

    func testMissingFormatKeepsTheCode128Default() {
        XCTAssertEqual(BarcodeFormat.normalized(nil), .code128)
        XCTAssertEqual(BarcodeFormat.normalized(""), .code128)
    }

    func testUnrecognisedFormatStaysUnknownAndDrawsNothing() {
        XCTAssertEqual(BarcodeFormat.normalized("maxicode"), .unknown)
        XCTAssertEqual(BarcodeFormat.normalized("UNKNOWN"), .unknown)
        XCTAssertNil(BarcodeFormat.unknown.ciFilterName)
    }

    func testFormatsCoreImageCannotDrawGetNoStandIn() {
        XCTAssertEqual(BarcodeFormat.code128.ciFilterName, "CICode128BarcodeGenerator")
        XCTAssertEqual(BarcodeFormat.qrCode.ciFilterName, "CIQRCodeGenerator")
        XCTAssertEqual(BarcodeFormat.pdf417.ciFilterName, "CIPDF417BarcodeGenerator")
        XCTAssertEqual(BarcodeFormat.aztec.ciFilterName, "CIAztecCodeGenerator")
        XCTAssertNil(BarcodeFormat.code39.ciFilterName)
        XCTAssertNil(BarcodeFormat.code93.ciFilterName)
        XCTAssertNil(BarcodeFormat.dataMatrix.ciFilterName)
    }

    func testSpacesAndOtherSpellingsAreNormalised() {
        let spellings: [String: BarcodeFormat] = [
            "Code 128": .code128, "C128": .code128, "CODE128A": .code128, "code128b": .code128,
            "Code 128 C": .code128, "CODE_128B": .code128, "  ": .code128,
            "QR Code": .qrCode, "PDF 417": .pdf417, "C39": .code39, "C93": .code93,
            "EAN13": .ean13, "EAN8": .ean8, "UPCA": .upca, "UPCE": .upce, "ITF14": .itf, "ITF-14": .itf,
        ]
        for (name, format) in spellings {
            XCTAssertEqual(BarcodeFormat.normalized(name), format, name)
        }
    }

    // MARK: - Barcode links

    private func linkFormat(_ query: String) -> String? {
        GiftCardDetailsViewModel.parseBarcodePayload(from: "https://example.com/barcode?data=123&" + query)?.format
    }

    func testLinkImageTypeIsNotASymbology() {
        for type in ["png", "PNG", "jpg", "svg", "webp", "pdf", "eps", "ico", "image%2Fpng", "auto", "unknown"] {
            XCTAssertEqual(linkFormat("format=\(type)"), "CODE_128", type)
            XCTAssertEqual(linkFormat("format=\(type)&type=qr"), "QR_CODE", type)
            XCTAssertEqual(linkFormat("type=\(type)&symbology=aztec"), "AZTEC", type)
        }
    }

    func testTheFirstSymbologyNameDecidesEvenWhenUnrecognised() {
        XCTAssertEqual(linkFormat("format=qr&symbology=aztec"), "QR_CODE")
        XCTAssertEqual(linkFormat("format=EAN13&type=code128"), "EAN_13")
        for name in ["codabar", "maxicode", "gs1-128"] {
            XCTAssertEqual(linkFormat("format=\(name)&type=code128"), "UNKNOWN", name)
        }
    }

    func testPlusInALinkFormatIsASpace() {
        XCTAssertEqual(linkFormat("format=Code+128"), "CODE_128")
        XCTAssertEqual(linkFormat("type=QR+Code"), "QR_CODE")
        XCTAssertEqual(linkFormat("type=PDF%20417"), "PDF_417")
    }

    func testLinkWithoutASymbologyKeepsTheCode128Default() {
        XCTAssertEqual(linkFormat(""), "CODE_128")
    }

    func testAnExplicitSymbologyIsNeverSkipped() {
        XCTAssertEqual(linkFormat("format=png&symbology=unknown"), "UNKNOWN")
        XCTAssertEqual(linkFormat("format=png&symbology=png"), "UNKNOWN")
    }

    func testLinkPayloadIsKeptAsDelivered() {
        let qr = GiftCardDetailsViewModel.parseBarcodePayload(
            from: "https://example.com/barcode?type=QR+Code&data=GIFT%2D123%2045"
        )
        XCTAssertEqual(qr?.value, "GIFT-123 45")
        XCTAssertEqual(qr?.format, "QR_CODE")
        XCTAssertEqual(
            GiftCardDetailsViewModel.parseBarcodePayload(from: "https://example.com/b?format=code128&text=AB-12")?.value,
            "AB-12"
        )
    }

    func testAnEmptyLinkPayloadLeavesTheImageToBeScanned() {
        XCTAssertNil(GiftCardDetailsViewModel.parseBarcodePayload(from: "https://example.com/barcode.png?data="))
    }

    // MARK: - PiggyCards order cards

    private func orderCard(_ json: String) throws -> PiggyCardsOrderGiftCard {
        try JSONDecoder().decode(PiggyCardsOrderGiftCard.self, from: Data(json.utf8))
    }

    func testThePiggyCardsBarcodeLinkIsReadUnderTheKeyTheApiSends() throws {
        let card = try orderCard("""
            {"name": "Test", "claimCode": "6006-1234", "claimPin": "1", "cardStatus": "complete",
             "barcodelink": "https://example.com/barcode?type=QR+Code&data=GIFT-1"}
            """)
        XCTAssertEqual(card.barcodeLink, "https://example.com/barcode?type=QR+Code&data=GIFT-1")
        XCTAssertEqual(card.claimCode, "6006-1234")
    }

    func testTheCamelCaseBarcodeLinkIsStillRead() throws {
        let card = try orderCard("""
            {"name": "Test", "cardStatus": "complete", "barcodeLink": "https://example.com/b?data=1"}
            """)
        XCTAssertEqual(card.barcodeLink, "https://example.com/b?data=1")
    }

    func testAnOrderCardSurvivesAnEncodeAndDecode() throws {
        let card = try orderCard("""
            {"name": "Test", "cardStatus": "complete", "barcodelink": "https://example.com/b?data=1"}
            """)
        let decoded = try JSONDecoder().decode(PiggyCardsOrderGiftCard.self, from: JSONEncoder().encode(card))
        XCTAssertEqual(decoded.barcodeLink, card.barcodeLink)
    }

    // MARK: - Cashier hint

    func testOnlyACardWithANumberAndNoBarcodeNeedsItsNumberAtTheCashier() {
        func card(_ number: String?, _ image: UIImage?, isClaimLink: Bool = false) -> GiftCardDetailsCardItem {
            GiftCardDetailsCardItem(
                id: "1", formattedPrice: "$5.00", cardNumber: number, cardPin: nil,
                redeemUrlChallenge: nil, barcodeImage: image, isClaimLink: isClaimLink
            )
        }
        XCTAssertTrue(card("6006", nil).needsNumberAtCashier)
        XCTAssertFalse(card("6006", UIImage()).needsNumberAtCashier)
        XCTAssertFalse(card(nil, nil).needsNumberAtCashier)
        XCTAssertFalse(card("", nil).needsNumberAtCashier)
        XCTAssertFalse(card(" \n", nil).needsNumberAtCashier)
        XCTAssertFalse(card("https://example.com", nil, isClaimLink: true).needsNumberAtCashier)
    }
}
