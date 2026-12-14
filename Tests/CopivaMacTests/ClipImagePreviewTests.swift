import AppKit
import CopivaCore
import XCTest
@testable import CopivaMac

@MainActor
final class ClipImagePreviewTests: XCTestCase {
    private func imageData(width: Int, height: Int, format: NSBitmapImageRep.FileType) throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let pixels = try XCTUnwrap(bitmap.bitmapData)
        pixels.initialize(repeating: 0, count: bitmap.bytesPerRow * height)
        bitmap.setColor(.red, atX: 0, y: 0)
        return try XCTUnwrap(bitmap.representation(using: format, properties: [:]))
    }

    func testNativePNGAndTIFFGenerateBoundedThumbnails() throws {
        for (format, bitmapFormat) in [(ClipFormat.png, NSBitmapImageRep.FileType.png),
                                        (.tiff, .tiff)] {
            let bytes = try imageData(width: 256, height: 128, format: bitmapFormat)
            let payload = try ClipPayload(items: [[.init(format: format, data: bytes)]])
            let preview = try XCTUnwrap(ClipImagePreview.thumbnail(for: payload))
            XCTAssertGreaterThan(preview.size.width, 0)
            XCTAssertGreaterThan(preview.size.height, 0)
            XCTAssertLessThanOrEqual(preview.size.width, 128)
            XCTAssertLessThanOrEqual(preview.size.height, 128)
        }
    }

    func testMalformedAndOversizedDimensionsDoNotRender() throws {
        let signature = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
        let malformed = try ClipPayload(items: [[.init(format: .png, data: signature)]])
        XCTAssertNil(ClipImagePreview.thumbnail(for: malformed))
        let oversized = try ClipPayload(items: [[.init(format: .png,
            data: imageData(width: 8193, height: 1, format: .png))]])
        XCTAssertNil(ClipImagePreview.thumbnail(for: oversized))
        XCTAssertNil(ClipImagePreview.thumbnail(for: try ClipPayload(text: "synthetic text")))
    }
}
