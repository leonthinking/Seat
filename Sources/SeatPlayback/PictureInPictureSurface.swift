import AppKit
import CoreVideo
import OpenGL.GL3
import OpenGL.IOSurface

/// Attach AVKit's destination to the existing renderer only for this draw.
/// Core Video retains the surface until the display layer releases the sample.
enum PictureInPictureSurface {
    static let maxEdge = 1_280
    static let maxPixels = 1_280 * 720

    @MainActor
    static func draw(_ buffer: CVPixelBuffer, context: NSOpenGLContext,
                     render: (Int32, Int32, Int32) throws -> Void) throws {
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard (1...maxEdge).contains(width), (1...maxEdge).contains(height), width * height <= maxPixels,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue(),
              let cgl = context.cglContextObj else { throw LocalPlaybackError.noVideoFrame }
        guard CGLLockContext(cgl) == kCGLNoError else { throw LocalPlaybackError.noVideoFrame }
        defer { CGLUnlockContext(cgl) }
        context.makeCurrentContext()
        defer { NSOpenGLContext.clearCurrentContext() }
        let target = GLenum(GL_TEXTURE_RECTANGLE)
        var framebuffer: GLuint = 0, texture: GLuint = 0
        glGenFramebuffers(1, &framebuffer)
        glGenTextures(1, &texture)
        defer {
            glBindFramebuffer(GLenum(GL_FRAMEBUFFER), 0)
            glBindTexture(target, 0)
            glDeleteFramebuffers(1, &framebuffer)
            glDeleteTextures(1, &texture)
        }
        glBindTexture(target, texture)
        let status = CGLTexImageIOSurface2D(cgl, target, GLenum(GL_RGBA8), GLsizei(width), GLsizei(height),
                                             GLenum(GL_BGRA), GLenum(GL_UNSIGNED_INT_8_8_8_8_REV), surface, 0)
        guard status == kCGLNoError else { throw LocalPlaybackError.noVideoFrame }
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), framebuffer)
        glFramebufferTexture2D(GLenum(GL_FRAMEBUFFER), GLenum(GL_COLOR_ATTACHMENT0), target, texture, 0)
        guard glCheckFramebufferStatus(GLenum(GL_FRAMEBUFFER)) == GLenum(GL_FRAMEBUFFER_COMPLETE) else {
            throw LocalPlaybackError.noVideoFrame
        }
        glClearColor(0, 0, 0, 1)
        glClear(GLbitfield(GL_COLOR_BUFFER_BIT))
        try render(Int32(bitPattern: framebuffer), Int32(width), Int32(height))
        // The next consumer may lock the buffer to composite a translated subtitle.
        glFlush()
    }
}
