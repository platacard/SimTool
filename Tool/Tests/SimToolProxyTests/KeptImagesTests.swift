import Foundation
import XCTest
@testable import SimToolProxy

final class ImageKindTests: XCTestCase {
    func testPicturesAreToldByTheirFirstBytes() {
        XCTAssertEqual(ImageKind.mimeType(of: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0]), "image/png")
        XCTAssertEqual(ImageKind.mimeType(of: [0xFF, 0xD8, 0xFF, 0xE0]), "image/jpeg")
        XCTAssertEqual(ImageKind.mimeType(of: Array("GIF89a..".utf8)), "image/gif")
        XCTAssertEqual(ImageKind.mimeType(of: Array("RIFF".utf8) + [1, 2, 3, 4] + Array("WEBPVP8 ".utf8)), "image/webp")
        XCTAssertEqual(ImageKind.mimeType(of: [0, 0, 0, 0x1C] + Array("ftypavif".utf8)), "image/avif")
        XCTAssertEqual(ImageKind.mimeType(of: [0, 0, 0, 0x18] + Array("ftypheic".utf8)), "image/heic")
        XCTAssertEqual(ImageKind.mimeType(of: Array("BM".utf8) + [0x36, 0, 0, 0, 0, 0, 0, 0, 0x36, 0, 0, 0]), "image/bmp")
        XCTAssertEqual(ImageKind.mimeType(of: [0, 0, 1, 0, 1, 0, 16, 16]), "image/x-icon")
    }

    func testAnSVGIsToldPastItsPrologue() {
        XCTAssertEqual(ImageKind.mimeType(of: Array("\u{FEFF}<?xml version=\"1.0\"?>\n<!-- icon -->\n<!DOCTYPE svg>\n<svg xmlns=\"http://www.w3.org/2000/svg\"/>".utf8)), "image/svg+xml")
        XCTAssertNil(ImageKind.mimeType(of: Array("<svgfoo>".utf8)))
        XCTAssertNil(ImageKind.mimeType(of: Array("<html><svg></svg></html>".utf8)))
    }

    func testOtherBytesAreNoPicture() {
        XCTAssertNil(ImageKind.mimeType(of: Array("{\"name\": \"BMW\"}".utf8)))
        XCTAssertNil(ImageKind.mimeType(of: Array("BM and more text".utf8)), "BM alone is not a bitmap")
        XCTAssertNil(ImageKind.mimeType(of: [0, 0, 1, 0, 0, 0]), "an icon names at least one image")
        XCTAssertNil(ImageKind.mimeType(of: [UInt8]()))
        XCTAssertNil(ImageKind.mimeType(of: [0, 0, 0, 0x18] + Array("ftypmp42".utf8)), "a video is not a picture")
    }
}

final class KeptImagesTests: XCTestCase {
    private func image(_ size: Int) -> KeptImages.Image {
        KeptImages.Image(mimeType: "image/png", data: Data(repeating: 1, count: size))
    }

    func testAPictureIsFoundByItsCallAndSide() {
        let kept = KeptImages(budget: 100)
        kept.keep(image(10), id: "a", side: "response")
        XCTAssertEqual(kept.image(id: "a", side: "response")?.data.count, 10)
        XCTAssertNil(kept.image(id: "a", side: "request"))
        XCTAssertNil(kept.image(id: "b", side: "response"))
    }

    func testTheOldestGoFirstPastTheBudget() {
        let kept = KeptImages(budget: 100)
        kept.keep(image(40), id: "a", side: "response")
        kept.keep(image(40), id: "b", side: "response")
        kept.keep(image(40), id: "c", side: "response")
        XCTAssertNil(kept.image(id: "a", side: "response"))
        XCTAssertNotNil(kept.image(id: "b", side: "response"))
        XCTAssertNotNil(kept.image(id: "c", side: "response"))
    }

    func testAPictureLargerThanTheBudgetIsNotKeptAndTakesNothing() {
        let kept = KeptImages(budget: 100)
        kept.keep(image(40), id: "a", side: "response")
        kept.keep(image(101), id: "b", side: "response")
        XCTAssertNil(kept.image(id: "b", side: "response"))
        XCTAssertNotNil(kept.image(id: "a", side: "response"))
    }

    func testKeepingTheSameSideAgainReplacesIt() {
        let kept = KeptImages(budget: 100)
        kept.keep(image(60), id: "a", side: "response")
        kept.keep(image(30), id: "a", side: "response")
        kept.keep(image(60), id: "b", side: "response")
        XCTAssertEqual(kept.image(id: "a", side: "response")?.data.count, 30, "the replaced 60 bytes no longer count")
        XCTAssertNotNil(kept.image(id: "b", side: "response"))
    }
}
