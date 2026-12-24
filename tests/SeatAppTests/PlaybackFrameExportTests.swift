import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import SeatApp
@testable import SeatPlayback

@MainActor
final class PlaybackFrameExportTests: XCTestCase {
    func testExportSizePreserves4KAndBoundsExtremeDimensions() throws {
        for (width, height) in [(3840, 2160), (4096, 2160), (2160, 3840)] {
            let size = try LocalPlaybackEngine.exportSize(width: width, height: height, aspect: nil, rotated: false)
            XCTAssertEqual(size.width, width)
            XCTAssertEqual(size.height, height)
        }
        for ratio in [Double.nan, .infinity, .greatestFiniteMagnitude, 0, 1, 16.0 / 9, 1.0 / 4096] {
            let size = try LocalPlaybackEngine.exportSize(width: 32768, height: 32768, aspect: ratio, rotated: false)
            XCTAssertTrue((1...4096).contains(size.width))
            XCTAssertTrue((1...4096).contains(size.height))
            XCTAssertLessThanOrEqual(size.width * size.height, 4096 * 2160)
        }
        XCTAssertThrowsError(try LocalPlaybackEngine.exportSize(width: 0, height: 0, aspect: nil, rotated: false))
    }

    #if !SEATSIX_SYSTEM_PLAYER
    func testPNGContainsTheChosenDecodedFrameAndSubtitleWhilePlaybackContinues() async throws {
        _ = NSApplication.shared
        let movie = try makeVideo()
        defer { try? FileManager.default.removeItem(at: movie.deletingLastPathComponent()) }
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        try await engine.load(url: movie, startSeconds: 0.5)
        let caption = movie.deletingPathExtension().appendingPathExtension("srt")
        try "1\n00:00:00,000 --> 00:00:05,000\nFRAME\n".write(to: caption, atomically: true, encoding: .utf8)
        try await engine.addExternalSubtitle(url: caption)
        try await eventually { engine.snapshot.subtitleText?.contains("FRAME") == true }
        let output = movie.deletingLastPathComponent().appendingPathComponent("selected.png")
        engine.play()
        try await eventually { !engine.snapshot.paused && engine.snapshot.seconds > 0.6 }
        let before = engine.snapshot.seconds
        try await PlaybackFrameExport.save(from: engine) { name in
            XCTAssertNotNil(name.range(of: #"^Seat-[0-9]{8}-[0-9]{6}\.png$"#, options: .regularExpression))
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
            XCTAssertFalse(engine.snapshot.paused)
            // The simulated sheet stays open while the user changes what is playing.
            try await engine.selectSubtitleTrack(id: nil)
            try await self.eventually { engine.snapshot.subtitleText?.isEmpty != false && engine.snapshot.seconds > before + 0.2 }
            return output
        }
        XCTAssertFalse(engine.snapshot.paused)
        XCTAssertNil(engine.snapshot.failure)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.png.identifier)
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        guard image.width == 512, image.height == 288 else { return XCTFail("Incorrect export size") }
        let pixels = try grayscale(image)
        XCTAssertGreaterThan(pixels[32 * image.width + 32], 175, "The bright half must stay at the top")
        XCTAssertLessThan(pixels[240 * image.width + 32], 75)
        XCTAssertTrue(pixels.suffix(image.width * 80).contains { $0 > 190 }, "The sampled subtitle must survive dismissal")
        XCTAssertFalse(try grayscale(engine.captureFrameImage()).suffix(image.width * 80).contains { $0 > 190 })
    }

    func testRotationAndAnamorphicPixelsDoNotChangeThumbnailContract() async throws {
        _ = NSApplication.shared
        let movie = try makeVideo(pixelAspect: "3:2")
        defer { try? FileManager.default.removeItem(at: movie.deletingLastPathComponent()) }
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        try await engine.load(url: movie, startSeconds: 1)
        try await eventually { abs((engine.snapshot.displayAspectRatio ?? 0) - 8.0 / 3) < 0.001 }
        let original = try engine.captureFrameImage()
        XCTAssertEqual(original.width, 768)
        XCTAssertEqual(original.height, 288)
        try await engine.adjust(.rotation, to: 1)
        try await eventually { abs((engine.snapshot.displayAspectRatio ?? 0) - 3.0 / 8) < 0.001 }
        let rotated = try engine.captureFrameImage()
        guard rotated.width == 288, rotated.height == 768 else { return XCTFail("Incorrect rotated size") }
        let pixels = try grayscale(rotated)
        XCTAssertLessThan(pixels[384 * rotated.width + 32], 75)
        XCTAssertGreaterThan(pixels[384 * rotated.width + 240], 175)
        XCTAssertEqual(try engine.thumbnailImage().size, NSSize(width: 320, height: 180))
        let evidence = try engine.captureFrameEvidence()
        XCTAssertEqual(evidence.sampleWidth, 320)
        XCTAssertEqual(evidence.sampleHeight, 180)
        XCTAssertTrue(engine.snapshot.paused)
        XCTAssertEqual(engine.snapshot.seconds, 1, accuracy: 0.15)
    }

    func testUHDFrameExportsAtSourceResolution() async throws {
        _ = NSApplication.shared
        let movie = try makeVideo(width: 3840, height: 2160, frames: 2)
        defer { try? FileManager.default.removeItem(at: movie.deletingLastPathComponent()) }
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        try await engine.load(url: movie)
        let output = movie.deletingPathExtension().appendingPathExtension("png")
        try await PlaybackFrameExport.save(from: engine) { _ in output }
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 3840)
        XCTAssertEqual(image.height, 2160)
        XCTAssertTrue(engine.snapshot.paused)
    }

    func testNoFrameCancellationAndWrongExtensionNeverWriteAFile() async throws {
        _ = NSApplication.shared
        let engine = try LocalPlaybackEngine()
        defer { engine.shutdown() }
        do {
            try await PlaybackFrameExport.save(from: engine) { _ in XCTFail("No frame to save"); return nil }
            XCTFail("An unloaded engine cannot export an image")
        } catch LocalPlaybackError.noVideoFrame {}
        let movie = try makeVideo()
        let directory = movie.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await engine.load(url: movie)
        try await PlaybackFrameExport.save(from: engine) { _ in nil }
        do {
            try await PlaybackFrameExport.save(from: engine) { _ in directory.appendingPathComponent("other.jpg") }
            XCTFail("Only PNG may be written")
        } catch let error as CocoaError { XCTAssertEqual(error.code, .fileWriteInvalidFileName) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [movie.lastPathComponent])
        engine.shutdown()
        XCTAssertThrowsError(try engine.captureFrameImage())
    }

    // YUV4MPEG2 with a light top and dark bottom, no shell or screen capture.
    private func makeVideo(width: Int = 512, height: Int = 288, frames: Int = 64, pixelAspect: String = "1:1") throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let movie = directory.appendingPathComponent("PrivateServer-PrivateTitle.y4m")
        var bytes = Data("YUV4MPEG2 W\(width) H\(height) F8:1 Ip A\(pixelAspect) C420jpeg\n".utf8)
        var frame = Data("FRAME\n".utf8)
        for level: UInt8 in [210, 36, 128] { frame.append(Data(repeating: level, count: width * height / 2)) }
        for _ in 0..<frames { bytes.append(frame) }
        try bytes.write(to: movie)
        return movie
    }

    private func grayscale(_ image: CGImage) throws -> [UInt8] {
        let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let pixels = try XCTUnwrap(context.makeImage()?.dataProvider?.data)
        return Array(pixels as Data)
    }

    private func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw LocalPlaybackError.timeout }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    #endif
}
