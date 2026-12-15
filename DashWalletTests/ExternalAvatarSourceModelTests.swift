//
//  Created by Dash Core Group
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

#if DASHPAY
import XCTest
@testable import dashpay

/// The input rules of the Gravatar and public URL avatar sources, carried
/// over from the Objective-C screens they replace.
@MainActor
final class ExternalAvatarSourceModelTests: XCTestCase {
    private typealias Model = ExternalAvatarSourceModel

    func testGravatarURLUsesTheLowercaseMD5OfTheTrimmedEmail() throws {
        let url = try Model.imageURL(for: "  test@example.com \n", kind: .gravatar).get()
        // md5("test@example.com")
        XCTAssertEqual(url.absoluteString, "https://www.gravatar.com/avatar/55502f40dc8b7c769880b10874abc9d0?s=200&d=404")
    }

    func testGravatarURLIgnoresTheCaseOfTheEmail() throws {
        let lower = try Model.imageURL(for: "test@example.com", kind: .gravatar).get()
        let mixed = try Model.imageURL(for: " Test@Example.COM ", kind: .gravatar).get()
        XCTAssertEqual(mixed, lower)
    }

    func testPublicURLMustBeHTTPSWithAHost() {
        for input in ["http://example.com/me.png", "https://", "example.com/me.png", "ftp://example.com/me.png"] {
            XCTAssertThrowsError(try Model.imageURL(for: input, kind: .publicURL).get(), input)
        }
    }

    func testPublicURLLengthCountsUTF16Units() {
        // Each flag is one Character but four UTF-16 units.
        let flags = String(repeating: "🇺🇸", count: 60)
        XCTAssertThrowsError(try Model.imageURL(for: "https://example.com/" + flags, kind: .publicURL).get())
    }

    func testSavedCroppedLinkIsPrefilledWithoutItsCrop() {
        let model = Model()
        model.configure(.publicURL(current: "https://example.com/me.png?v=2&dashpay-profile-pic-zoom=0.1,0.2,0.9,0.8"))
        XCTAssertEqual(model.input, "https://example.com/me.png?v=2")

        model.configure(.publicURL(current: "https://example.com/me.png?dashpay-profile-pic-zoom=0.1,0.2,0.9,0.8"))
        XCTAssertEqual(model.input, "https://example.com/me.png")
    }

    func testAPastedCropIsNotFetchedOrKept() throws {
        let url = try Model.imageURL(
            for: "https://example.com/me.png?dashpay-profile-pic-zoom=0.1,0.2,0.9,0.8&v=2",
            kind: .publicURL).get()
        XCTAssertEqual(url.absoluteString, "https://example.com/me.png?v=2")
    }

    func testResponsesThatCannotBeAnAvatarAreRefusedFromTheirHeaders() {
        let url = URL(string: "https://example.com/me.png")!
        func response(_ status: Int, _ headers: [String: String] = [:]) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        }
        XCTAssertTrue(Model.isAcceptable(response(200, ["Content-Type": "image/png", "Content-Length": "1000"])))
        XCTAssertTrue(Model.isAcceptable(response(200, ["Content-Type": "application/octet-stream"])))
        XCTAssertFalse(Model.isAcceptable(response(404, ["Content-Type": "image/png"])))
        XCTAssertFalse(Model.isAcceptable(response(200, ["Content-Type": "text/html; charset=utf-8"])))
        XCTAssertFalse(Model.isAcceptable(response(200, ["Content-Length": String(Model.maxImageBytes + 1)])))
    }

    func testGravatarRejectsAnInvalidEmail() {
        for input in ["", "abc", "a@b", "a b@c.com"] {
            XCTAssertThrowsError(try Model.imageURL(for: input, kind: .gravatar).get(), input)
        }
    }

    func testPublicURLRejectsEmptyAndTooLongLinks() {
        XCTAssertThrowsError(try Model.imageURL(for: "   ", kind: .publicURL).get())
        let tooLong = "https://example.com/" + String(repeating: "a", count: Model.maxURLLength)
        XCTAssertThrowsError(try Model.imageURL(for: tooLong, kind: .publicURL).get())
        let longest = "https://example.com/" + String(repeating: "a", count: Model.maxURLLength - 20)
        XCTAssertNoThrow(try Model.imageURL(for: longest, kind: .publicURL).get())
    }

    func testGoogleDriveShareLinkBecomesADirectLink() throws {
        let url = try Model.imageURL(
            for: "https://drive.google.com/file/d/12rhWM7_wIXwDcFfsANkVGa0ArrbnhrMN/view?usp=sharing",
            kind: .publicURL).get()
        XCTAssertEqual(url.absoluteString, "https://drive.google.com/uc?export=view&id=12rhWM7_wIXwDcFfsANkVGa0ArrbnhrMN")
    }

    func testDropboxShareLinkBecomesADirectLink() throws {
        let url = try Model.imageURL(
            for: "https://www.dropbox.com/s/2ldd9fjk02yvyv1/IMG_20201103_220114.jpg?dl=0",
            kind: .publicURL).get()
        XCTAssertEqual(url.absoluteString, "https://dl.dropboxusercontent.com/s/2ldd9fjk02yvyv1/IMG_20201103_220114.jpg?dl=0")
    }

    func testOtherLinksAreUsedAsTyped() throws {
        let url = try Model.imageURL(for: "https://example.com/me.png", kind: .publicURL).get()
        XCTAssertEqual(url.absoluteString, "https://example.com/me.png")
    }

    func testOnlyAPublicURLImageIsCropped() {
        XCTAssertFalse(Model.Kind.gravatar.shouldCrop)
        XCTAssertTrue(Model.Kind.publicURL.shouldCrop)
    }
}
#endif
