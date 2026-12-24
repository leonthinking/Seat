import AVFoundation
import SeatPlayback

/// The renderer owns each queued IOSurface. Drop a frame under backpressure
/// instead of allocating unbounded buffers or delaying normal playback.
struct PictureInPictureFrames {
    struct Size: Equatable {
        let width: Int
        let height: Int
    }

    private(set) var size: Size?
    private var pool: CVPixelBufferPool?
    private var format: CMVideoFormatDescription?
    static let capacity = 5

    static func target(aspect: Double?, requested: CMVideoDimensions) -> Size {
        let ratio = aspect.flatMap { (1.0 / 16...16).contains($0) ? $0 : nil } ?? 16.0 / 9
        let portrait = ratio < 1
        let edge = max(Int(requested.width), Int(requested.height))
        let limit = min(1_280.0, Double(edge > 0 ? max(480, edge) : 960))
        let w = portrait ? limit * ratio : limit
        let h = portrait ? limit : limit / ratio
        let scale = min(1, sqrt(1_280 * 720 / (w * h)))
        // Round the short axis first. Independently rounding both dimensions
        // distorts wide panoramas at small system window sizes.
        let short = max(2, Int(min(w, h) * scale) & ~1)
        let long = min(Int(limit) & ~1, (1_280 * 720 / short) & ~1,
                       Int((Double(short) * max(ratio, 1 / ratio) / 2).rounded()) * 2)
        return portrait ? Size(width: short, height: long) : Size(width: long, height: short)
    }

    mutating func next(size: Size) throws -> CVPixelBuffer? {
        guard (2...1_280).contains(size.width), (2...1_280).contains(size.height),
              size.width * size.height <= 1_280 * 720 else { throw LocalPlaybackError.noVideoFrame }
        if self.size != size {
            let settings: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: size.width,
                kCVPixelBufferHeightKey: size.height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
                kCVPixelBufferOpenGLCompatibilityKey: true
            ]
            var newPool: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(nil, nil, settings as CFDictionary, &newPool) == kCVReturnSuccess else {
                throw LocalPlaybackError.noVideoFrame
            }
            self.size = size
            pool = newPool
            format = nil
        }
        guard let pool else { throw LocalPlaybackError.noVideoFrame }
        var buffer: CVPixelBuffer?
        let constraint = [kCVPixelBufferPoolAllocationThresholdKey: Self.capacity] as CFDictionary
        let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, constraint, &buffer)
        if status == kCVReturnWouldExceedAllocationThreshold { return nil }
        guard status == kCVReturnSuccess, let buffer else { throw LocalPlaybackError.noVideoFrame }
        return buffer
    }

    mutating func sample(buffer: CVPixelBuffer, time: CMTime) throws -> CMSampleBuffer {
        if format == nil { format = try CMVideoFormatDescription(imageBuffer: buffer) }
        guard let format else { throw LocalPlaybackError.noVideoFrame }
        let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        let sample = try CMSampleBuffer(imageBuffer: buffer, formatDescription: format, sampleTiming: timing)
        // mpv has already synchronized video to audio. PTS may jump on a seek.
        sample.sampleAttachments[0][.displayImmediately] = true
        return sample
    }
}
