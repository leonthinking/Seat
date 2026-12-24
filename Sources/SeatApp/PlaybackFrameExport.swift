import AppKit
import ImageIO
import SeatPlayback
import UniformTypeIdentifiers

@MainActor
enum PlaybackFrameExport {
    static func save(from engine: LocalPlaybackEngine, in window: NSWindow) async throws {
        guard window.attachedSheet == nil else { return }
        try await save(from: engine) { name in
            let panel = NSSavePanel()
            panel.title = "存储当前画面"
            panel.allowedContentTypes = [.png]
            panel.allowsOtherFileTypes = false
            panel.nameFieldStringValue = name
            panel.isExtensionHidden = false
            guard await panel.beginSheetModal(for: window) == .OK else { return nil }
            return panel.url
        }
    }

    // Keep the chosen frame stable while playback continues behind the sheet.
    static func save(from engine: LocalPlaybackEngine,
                     chooseDestination: (String) async throws -> URL?) async throws {
        try Task.checkCancellation()
        let frame = try engine.captureFrameImage()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "'Seat-'yyyyMMdd-HHmmss'.png'"
        guard let url = try await chooseDestination(formatter.string(from: Date())) else { return }
        try Task.checkCancellation()
        guard url.isFileURL, !url.hasDirectoryPath, url.pathExtension.lowercased() == "png" else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        try await Task.detached(priority: .userInitiated) {
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
            else { throw CocoaError(.fileWriteUnknown) }
            CGImageDestinationAddImage(destination, frame, nil)
            guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
            try (data as Data).write(to: url, options: .atomic)
        }.value
    }
}
