import CoreVideo
import SeatPlayback
import XCTest
@testable import SeatApp

@MainActor
final class PictureInPictureCaptionsTests: XCTestCase {
    private let width = 510
    private let height = 300
    private let background: UInt32 = 0xff888888

    func testOriginalTrackKeepsItsAreaAndTranslationStaysAboveTranscript() throws {
        let captions = PictureInPictureCaptions()
        let top = try frame(captions, translation: "MMMMMMMMMM", transcript: "i", original: true)
        let bottom = try frame(captions, translation: "MMMMMMMMMM", transcript: "i", original: false)
        XCTAssertEqual(top.bounds.minY, 24, accuracy: 1)
        XCTAssertLessThan(top.bounds.maxY, CGFloat(height) / 2)
        XCTAssertEqual(bottom.bounds.maxY, CGFloat(height - 24), accuracy: 1)
        XCTAssertEqual(bottom.bounds.size, top.bounds.size)
        XCTAssertEqual(top.bounds.midX, CGFloat(width) / 2, accuracy: 1)
        XCTAssertTrue(top.hasDarkBackground)
        XCTAssertTrue(top.hasWhite)
        let first = top.inkRows.filter { $0 < Int(top.bounds.midY) }.count
        let second = top.inkRows.count - first
        XCTAssertGreaterThan(second, 0)
        XCTAssertGreaterThan(first, second * 2, "The wider translation must occupy the upper line")
    }

    func testCachedCaptionChangesColorAndLongCuesRemainInsideThePicture() throws {
        let captions = PictureInPictureCaptions()
        let white = try frame(captions, transcript: "Speech")
        let yellow = try frame(captions, transcript: "Speech", style: .yellow)
        XCTAssertTrue(white.hasWhite)
        XCTAssertFalse(white.hasYellow)
        XCTAssertTrue(yellow.hasYellow)
        XCTAssertFalse(yellow.hasWhite)
        let long = String(repeating: "一段很长的字幕\n", count: 20_000)
        let limited = try frame(captions, translation: long, transcript: long)
        XCTAssertTrue(limited.hasWhite)
        XCTAssertGreaterThan(limited.bounds.minX, 0)
        XCTAssertLessThan(limited.bounds.maxX, CGFloat(width))
        XCTAssertGreaterThanOrEqual(limited.bounds.minY, CGFloat(height) / 2)
    }

    func testBlankCuesAndUnsupportedBuffersLeaveVideoUntouched() throws {
        let captions = PictureInPictureCaptions()
        XCTAssertTrue(try frame(captions, translation: "Prior cue").hasWhite)
        XCTAssertTrue(try frame(captions).bounds.isNull)
        XCTAssertTrue(try frame(captions, translation: "\n ", transcript: " \t ").bounds.isNull)
        XCTAssertTrue(try frame(captions, translation: "New", format: kCVPixelFormatType_32ARGB).bounds.isNull)
    }

    private struct Result {
        var bounds = CGRect.null
        var hasWhite = false
        var hasYellow = false
        var hasDarkBackground = false
        var inkRows = [Int]()
    }

    private func frame(_ captions: PictureInPictureCaptions, translation: String? = nil, transcript: String? = nil,
                       original: Bool = false, style: SubtitlePresentation.Style = .original,
                       format: OSType = kCVPixelFormatType_32BGRA) throws -> Result {
        var output: CVPixelBuffer?
        let settings: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
                                         kCVPixelBufferBytesPerRowAlignmentKey: 128]
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, format, settings as CFDictionary, &output),
                       kCVReturnSuccess)
        let buffer = try XCTUnwrap(output)
        let stride = CVPixelBufferGetBytesPerRow(buffer) / 4
        XCTAssertGreaterThan(stride, width)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
        do {
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            let data = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
            data.initializeMemory(as: UInt32.self, repeating: background, count: stride * height)
        }
        captions.draw(on: buffer, translation: translation, transcript: transcript, hasOriginal: original,
                      presentation: .init(style: style))
        XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, .readOnly), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt32.self)
        var result = Result()
        for y in 0..<height {
            for x in 0..<stride {
                let pixel = bytes[y * stride + x]
                guard pixel != background else { continue }
                XCTAssertLessThan(x, width, "Compositing must leave padded bytes unchanged")
                let red = (pixel >> 16) & 0xff
                let green = (pixel >> 8) & 0xff
                let blue = pixel & 0xff
                result.bounds = result.bounds.union(CGRect(x: x, y: y, width: 1, height: 1))
                if red > 200 && green > 165 {
                    result.inkRows.append(y)
                    if blue > 200 { result.hasWhite = true }
                    if blue < 100 { result.hasYellow = true }
                }
                if max(red, green, blue) < 90 { result.hasDarkBackground = true }
            }
        }
        return result
    }
}
