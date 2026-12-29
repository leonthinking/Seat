import AppKit
import CMPV
import OpenGL.GL3

/// Only the CGL context and libmpv's render API are used on the worker.
/// AppKit owns the drawable geometry. UI callbacks never hold the GL lock.
final class PlaybackRenderer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.seat.video-render", qos: .userInteractive)
    private let lock = NSLock()
    private var active = true
    private var queued = false
    private var deliveryQueued = false
    private var pictureInPicture = false
    private var picturePending = false
    private var drawable: (Int32, Int32)?
    private var swaps: UInt64 = 0
    var completedWindowSwaps: UInt64 { lock.withLock { swaps } }
    private let deliver: @MainActor (Bool) -> Void
    private let handle: OpaquePointer
    private let context: CGLContextObj
    // Serialized by the context lock. An unattached player still consumes
    // real frames, without a pixel readback and SHA-256 on every frame.
    private var framebuffer: GLuint = 0
    private var colorBuffer: GLuint = 0

    init(handle: OpaquePointer, context: CGLContextObj, deliver: @escaping @MainActor (Bool) -> Void) {
        self.handle = handle
        self.context = CGLRetainContext(context)
        self.deliver = deliver
        seat_mpv_render_set_callback(handle, { pointer in
            guard let pointer else { return }
            Unmanaged<PlaybackRenderer>.fromOpaque(pointer).takeUnretainedValue().signal()
        }, Unmanaged.passRetained(self).toOpaque(), { pointer in
            guard let pointer else { return }
            Unmanaged<PlaybackRenderer>.fromOpaque(pointer).release()
        })
    }

    deinit { CGLReleaseContext(context) }

    // Called on arbitrary mpv threads, including while mpv holds internal
    // locks. Never enter GL, call the player or wait for a queue here.
    private func signal() {
        lock.lock()
        guard active, !queued else { lock.unlock(); return }
        queued = true
        lock.unlock()
        queue.async { [weak self] in self?.consumeUpdate() }
    }

    @MainActor func setDrawable(_ size: CGSize?) {
        let detaching = lock.withLock {
            let hadWindow = drawable != nil
            drawable = size.map { (Int32(max(1, $0.width)), Int32(max(1, $0.height))) }
            return hadWindow && size == nil
        }
        // Finish any swap that already selected the old drawable before
        // AppKit detaches it. Never wait for GL while holding the state lock.
        if detaching, CGLLockContext(context) == kCGLNoError {
            CGLUnlockContext(context)
        }
    }

    @MainActor func setPictureInPicture(_ enabled: Bool) {
        let exiting = lock.withLock {
            let wasEnabled = pictureInPicture
            pictureInPicture = enabled
            if !enabled { picturePending = false }
            return wasEnabled && !enabled
        }
        // The last PiP request may not have been rendered yet. Consume it
        // even if there is no window and mpv is waiting for that very frame.
        if exiting { signal() }
    }

    private func withContext(closing: Bool = false, _ body: () -> Void) {
        guard CGLLockContext(context) == kCGLNoError else { return }
        defer { CGLUnlockContext(context) }
        guard closing || lock.withLock({ active }) else { return }
        let previous = CGLGetCurrentContext()
        guard CGLSetCurrentContext(context) == kCGLNoError else { return }
        defer { CGLSetCurrentContext(previous) }
        body()
    }

    private func consumeUpdate() {
        lock.withLock { queued = false }
        var sendPicture = false
        withContext {
            // Recheck after acquiring CGL. A pending task can outlive close().
            let (live, pip, size) = lock.withLock { (active, pictureInPicture, drawable) }
            guard live, seat_mpv_render_update(handle) != 0 else { return }
            if pip {
                sendPicture = true
            } else if let size {
                drawWindow(size)
            } else {
                drawOffscreen()
            }
        }
        lock.lock()
        picturePending = picturePending || (sendPicture && pictureInPicture)
        guard active, !deliveryQueued else { lock.unlock(); return }
        deliveryQueued = true
        lock.unlock()
        DispatchQueue.main.async { [weak self] in self?.deliverUpdate() }
    }

    @MainActor private func deliverUpdate() {
        lock.lock()
        deliveryQueued = false
        let live = active
        let picture = picturePending
        picturePending = false
        lock.unlock()
        if live { deliver(picture) }
    }

    // AppKit can request a redraw independently of mpv, including while paused.
    @MainActor func redraw() {
        withContext {
            let (live, pip, size) = lock.withLock { (active, pictureInPicture, drawable) }
            if live, !pip, let size { drawWindow(size) }
        }
    }

    private func drawWindow(_ size: (Int32, Int32)) {
        if seat_mpv_render(handle, 0, size.0, size.1, 1) >= 0, CGLFlushDrawable(context) == kCGLNoError {
            lock.withLock { swaps &+= 1 }
        }
    }

    private func drawOffscreen() {
        let width: GLsizei = 320, height: GLsizei = 180
        let target = GLenum(GL_FRAMEBUFFER)
        defer { glBindFramebuffer(target, 0) }
        if framebuffer == 0 {
            glGenFramebuffers(1, &framebuffer)
            glBindFramebuffer(target, framebuffer)
            glGenRenderbuffers(1, &colorBuffer)
            glBindRenderbuffer(GLenum(GL_RENDERBUFFER), colorBuffer)
            glRenderbufferStorage(GLenum(GL_RENDERBUFFER), GLenum(GL_RGBA8), width, height)
            glBindRenderbuffer(GLenum(GL_RENDERBUFFER), 0)
            glFramebufferRenderbuffer(target, GLenum(GL_COLOR_ATTACHMENT0), GLenum(GL_RENDERBUFFER), colorBuffer)
            guard glCheckFramebufferStatus(target) == GLenum(GL_FRAMEBUFFER_COMPLETE) else {
                deleteOffscreenTarget()
                return
            }
        }
        if seat_mpv_render(handle, Int32(bitPattern: framebuffer), width, height, 0) >= 0 { glFlush() }
    }

    private func deleteOffscreenTarget() {
        glDeleteFramebuffers(1, &framebuffer)
        glDeleteRenderbuffers(1, &colorBuffer)
        framebuffer = 0
        colorBuffer = 0
    }

    func cancel() {
        lock.withLock { active = false }
        // Wait for an in-flight draw to leave the context before mpv is
        // destroyed. Later queued draws check active inside the same lock.
        withContext(closing: true) { deleteOffscreenTarget() }
    }
}
