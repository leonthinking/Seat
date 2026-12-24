import AppKit
import CoreVideo
import SeatPlayback
import SwiftUI

/// The video already contains mpv's subtitle track. Only the translated text
/// and speech transcript need a second pass for AVKit's sample buffer.
@MainActor
final class PictureInPictureCaptions {
    private struct Caption: Equatable {
        let size: CGSize
        let translation: String?
        let transcript: String?
        let fontSize: CGFloat
        let yellow: Bool
        let opaque: Bool
    }
    private var cached: (caption: Caption, image: CGImage?)?
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)

    func draw(on buffer: CVPixelBuffer, translation: String?, transcript: String?,
              hasOriginal: Bool, presentation: SubtitlePresentation) {
        let translation = Self.bounded(translation)
        let transcript = Self.bounded(transcript)
        guard translation != nil || transcript != nil else {
            cached = nil
            return
        }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              width >= 32, height >= 32, let colorSpace else { return }
        let workspace = NSWorkspace.shared
        let size = CGSize(width: width, height: height)
        let caption = Caption(size: size, translation: translation, transcript: transcript,
                              fontSize: AISubtitleBlock.fontSize(in: size, presentation: presentation),
                              yellow: presentation.style == .yellow,
                              opaque: workspace.accessibilityDisplayShouldReduceTransparency
                                  || workspace.accessibilityDisplayShouldIncreaseContrast)

        // Typesetting and rasterisation happen only when the cue or its
        // appearance changes. Never hold a surface lock during SwiftUI work.
        if cached?.caption != caption { cached = (caption, render(caption)) }
        let margin = Int((size.height * 0.08).rounded())
        guard let image = cached?.image, image.width <= width, image.height <= height - 2 * margin,
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let format = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard stride >= width * 4, let bytes = CVPixelBufferGetBaseAddress(buffer),
              let context = CGContext(data: bytes, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: stride, space: colorSpace, bitmapInfo: format) else { return }
        // CVPixelBuffer's first row is at the top. Quartz uses a lower-left
        // origin, so a top caption starts one image height below the top edge.
        let y = hasOriginal ? height - margin - image.height : margin
        context.draw(image, in: CGRect(x: (width - image.width) / 2, y: y, width: image.width, height: image.height))
    }

    private static func bounded(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        let text = String(value.unicodeScalars.prefix(512)).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private func render(_ caption: Caption) -> CGImage? {
        let block = AISubtitleBlock(translation: caption.translation, transcript: caption.transcript,
                                    fontSize: caption.fontSize, yellow: caption.yellow, opaque: caption.opaque)
            .environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: block)
        renderer.proposedSize = ProposedViewSize(width: min(1_260, floor(caption.size.width * 0.92)),
                                                height: floor(caption.size.height * 0.42))
        return renderer.cgImage
    }
}
