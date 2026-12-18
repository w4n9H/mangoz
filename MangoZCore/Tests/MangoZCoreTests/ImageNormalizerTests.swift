import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import MangoZCore

final class ImageNormalizerTests: XCTestCase {
    private func makeImageData(width: Int, height: Int, type: UTType) -> Data {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(CGColor(red: 0.8, green: 0.1, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = context.makeImage()!
        let buffer = NSMutableData()
        let dest = CGImageDestinationCreateWithData(buffer, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return buffer as Data
    }

    func testInspectAndValidatePNG() throws {
        let data = makeImageData(width: 64, height: 48, type: .png)
        let info = try XCTUnwrap(ImageNormalizer.inspect(data))
        XCTAssertEqual(info.mime, "image/png")
        XCTAssertEqual(info.width, 64)
        XCTAssertEqual(info.height, 48)

        let pending = try ImageNormalizer.validate(data)
        XCTAssertEqual(pending.mime, "image/png")
        XCTAssertEqual(pending.width, 64)
        XCTAssertEqual(pending.height, 48)
        XCTAssertEqual(pending.data, data)
    }

    func testValidateRejectsNonImageAndTooLarge() {
        XCTAssertThrowsError(try ImageNormalizer.validate(Data("not an image".utf8))) { error in
            XCTAssertEqual(error as? ImageIntakeError, .notImage)
        }
        let huge = Data(count: ImageNormalizer.maxBytes + 1)
        XCTAssertThrowsError(try ImageNormalizer.validate(huge)) { error in
            XCTAssertEqual(error as? ImageIntakeError, .tooLarge(limit: ImageNormalizer.maxBytes))
        }
        XCTAssertEqual(ImageIntakeError.notImage.description, "只支持图片（PNG / JPEG / GIF / WebP / HEIC / TIFF）")
        XCTAssertEqual(ImageIntakeError.tooLarge(limit: ImageNormalizer.maxBytes).description, "图片太大（上限 10 MB）")
        XCTAssertEqual(ImageIntakeError.unreadable.description, "打不开这张图")
    }

    func testSmallPNGPassthroughKeepsBytesAndMime() {
        let data = makeImageData(width: 32, height: 32, type: .png)
        let out = ImageNormalizer.outgoingPayload(data: data, mime: "image/png")
        XCTAssertEqual(out?.data, data)
        XCTAssertEqual(out?.mime, "image/png")
    }

    func testLargePNGDownscalesToJPEGWithin1536() throws {
        let data = makeImageData(width: 1600, height: 8, type: .png)
        let out = try XCTUnwrap(ImageNormalizer.outgoingPayload(data: data, mime: "image/png"))
        XCTAssertEqual(out.mime, "image/jpeg")
        let info = try XCTUnwrap(ImageNormalizer.inspect(out.data))
        XCTAssertEqual(info.mime, "image/jpeg")
        XCTAssertEqual(info.width, 1536)
        XCTAssertEqual(info.height, 8)
    }

    func testJPEGAlwaysReencodedToJPEG() throws {
        let data = makeImageData(width: 40, height: 40, type: .jpeg)
        let out = try XCTUnwrap(ImageNormalizer.outgoingPayload(data: data, mime: "image/jpeg"))
        XCTAssertEqual(out.mime, "image/jpeg")
        XCTAssertNotEqual(out.data, data)
    }

    func testCompressReturnsNilForGarbage() {
        XCTAssertNil(ImageNormalizer.compressForSend(Data("nope".utf8)))
        XCTAssertNil(ImageNormalizer.inspect(Data("nope".utf8)))
    }
}
