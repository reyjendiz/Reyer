import AppKit
import Cmpv
import IOSurface
import OpenGL
import OpenGL.GL
import OpenGL.GL3

/// Startup diagnostics on stderr when REYER_DEBUG is set.
let debugEnabled = ProcessInfo.processInfo.environment["REYER_DEBUG"] != nil
func debug(_ text: @autoclosure () -> String) {
    if debugEnabled { FileHandle.standardError.write(Data(("[reyer] " + text() + "\n").utf8)) }
}

enum MPVEvent {
    case property(String)
    case endFile(error: Bool)
    case shutdown
}

/// The libmpv client. Commands and properties are used from the main thread; video is drawn by `renderer`.
final class MPV {
    let handle: OpaquePointer
    let renderer: VideoRenderer
    var onEvent: ((MPVEvent) -> Void)?
    private var destroyed = false

    init(options: [(String, String)], observe: [String]) {
        handle = mpv_create()
        let extra = debugEnabled ? [("terminal", "yes"), ("msg-level", "all=v")] : []
        for (name, value) in options + extra {
            mpv_set_option_string(handle, name, value)
        }
        let initResult = mpv_initialize(handle)
        debug("mpv_initialize -> \(initResult)")
        // the render context exists before any file is opened, so video output never misses it
        renderer = VideoRenderer(mpv: handle)
        for name in observe {
            mpv_observe_property(handle, 0, name, MPV_FORMAT_NONE)
        }
        mpv_set_wakeup_callback(handle, { ctx in
            guard let ctx else { return }
            let mpv = Unmanaged<MPV>.fromOpaque(ctx).takeUnretainedValue()
            DispatchQueue.main.async { mpv.drain() }
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    private func drain() {
        while !destroyed {
            guard let ev = mpv_wait_event(handle, 0) else { return }
            let id = ev.pointee.event_id
            if id == MPV_EVENT_NONE { return }
            if id == MPV_EVENT_PROPERTY_CHANGE, let data = ev.pointee.data {
                let prop = data.assumingMemoryBound(to: mpv_event_property.self).pointee
                onEvent?(.property(String(cString: prop.name)))
            } else if id == MPV_EVENT_END_FILE, let data = ev.pointee.data {
                let end = data.assumingMemoryBound(to: mpv_event_end_file.self).pointee
                onEvent?(.endFile(error: end.error < 0))
            } else if id == MPV_EVENT_SHUTDOWN {
                onEvent?(.shutdown)
                return
            }
        }
    }

    // MARK: commands and properties

    func command(_ args: [String]) {
        guard !destroyed else { return }
        var cargs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
        cargs.append(nil)
        defer { cargs.forEach { free($0) } }
        cargs.withUnsafeMutableBufferPointer { buf in
            buf.baseAddress!.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: buf.count) { argv in
                _ = mpv_command(handle, argv)
            }
        }
    }

    func string(_ name: String) -> String? {
        guard !destroyed, let c = mpv_get_property_string(handle, name) else { return nil }
        defer { mpv_free(c) }
        return String(cString: c)
    }

    func double(_ name: String) -> Double {
        var v = 0.0
        if !destroyed { mpv_get_property(handle, name, MPV_FORMAT_DOUBLE, &v) }
        return v
    }

    func int(_ name: String) -> Int {
        var v: Int64 = 0
        if !destroyed { mpv_get_property(handle, name, MPV_FORMAT_INT64, &v) }
        return Int(v)
    }

    func flag(_ name: String) -> Bool {
        var v: Int32 = 0
        if !destroyed { mpv_get_property(handle, name, MPV_FORMAT_FLAG, &v) }
        return v != 0
    }

    func set(_ name: String, _ value: String) {
        if !destroyed { mpv_set_property_string(handle, name, value) }
    }

    func set(_ name: String, _ value: Double) {
        var v = value
        if !destroyed { mpv_set_property(handle, name, MPV_FORMAT_DOUBLE, &v) }
    }

    func destroy() {
        guard !destroyed else { return }
        destroyed = true
        renderer.stop()
        mpv_terminate_destroy(handle)
    }
}

/// mpv draws on its own thread into IOSurfaces, and the view shows them as plain layer contents:
/// the main thread stays free for the interface, and the system glass can sample the picture
/// (it cannot see into an OpenGL layer).
final class VideoRenderer {
    /// Called on the main thread with each finished frame.
    var onFrame: ((IOSurface) -> Void)?
    private(set) var ready = false

    private let mpv: OpaquePointer
    private let queue = DispatchQueue(label: "reyer.video", qos: .userInteractive)
    // render thread only
    private var gl: CGLContextObj?
    private var rc: OpaquePointer?
    private var surfaces: [IOSurface] = []
    private var textures: [GLuint] = []
    private var fbos: [GLuint] = []
    private var current = 0
    private var size = (w: 0, h: 0)
    // shared with other threads, under `lock`
    private let lock = NSLock()
    private var wanted = (w: 0, h: 0)
    private var scheduled = false
    private var forced = false
    private var stopped = false

    /// MPV_RENDER_API_TYPE_OPENGL as a C string that lives as long as the app.
    private static let apiType = strdup("opengl")

    init(mpv: OpaquePointer) {
        self.mpv = mpv
        queue.sync { setUp() }
    }

    private func setUp() {
        let choices: [[CGLPixelFormatAttribute]] = [
            [kCGLPFAOpenGLProfile, CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue), kCGLPFAAccelerated, kCGLPFAAllowOfflineRenderers, _CGLPixelFormatAttribute(rawValue: 0)],
            // no hardware renderer (virtual machines): any 3.2 core renderer will do
            [kCGLPFAOpenGLProfile, CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue), _CGLPixelFormatAttribute(rawValue: 0)],
        ]
        var pix: CGLPixelFormatObj?
        var count: GLint = 0
        for attrs in choices where pix == nil {
            CGLChoosePixelFormat(attrs, &pix, &count)
        }
        guard let pix else {
            debug("no OpenGL pixel format")
            return
        }
        defer { CGLDestroyPixelFormat(pix) }
        var ctx: CGLContextObj?
        guard CGLCreateContext(pix, nil, &ctx) == kCGLNoError, let ctx else {
            debug("no OpenGL context")
            return
        }
        gl = ctx
        CGLSetCurrentContext(ctx)

        var initParams = mpv_opengl_init_params()
        initParams.get_proc_address = { _, name in
            guard let name else { return nil }
            let symbol = CFStringCreateWithCString(kCFAllocatorDefault, name, CFStringBuiltInEncodings.ASCII.rawValue)
            return CFBundleGetFunctionPointerForName(CFBundleGetBundleWithIdentifier("com.apple.opengl" as CFString), symbol)
        }
        withUnsafeMutablePointer(to: &initParams) { ip in
            var params = [
                mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: UnsafeMutableRawPointer(VideoRenderer.apiType)),
                mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, data: UnsafeMutableRawPointer(ip)),
                mpv_render_param(),
            ]
            var created: OpaquePointer?
            let result = mpv_render_context_create(&created, mpv, &params)
            debug("mpv_render_context_create -> \(result)")
            if result >= 0 { rc = created }
        }
        guard let rc else { return }
        mpv_render_context_set_update_callback(rc, { ctx in
            guard let ctx else { return }
            Unmanaged<VideoRenderer>.fromOpaque(ctx).takeUnretainedValue().requestFrame(force: false)
        }, Unmanaged.passUnretained(self).toOpaque())
        ready = true
    }

    /// Size of the picture in pixels; from the main thread.
    func resize(width: Int, height: Int) {
        lock.lock()
        wanted = (width, height)
        lock.unlock()
        requestFrame(force: true)
    }

    /// Any thread. Requests coalesce: at most one frame is waiting at a time.
    func requestFrame(force: Bool) {
        lock.lock()
        if force { forced = true }
        let go = !scheduled && !stopped
        if go { scheduled = true }
        lock.unlock()
        if go { queue.async { self.renderFrame() } }
    }

    private func renderFrame() {
        lock.lock()
        scheduled = false
        let target = wanted
        var force = forced
        forced = false
        let isStopped = stopped
        lock.unlock()
        guard !isStopped, let rc, let gl, target.w > 0, target.h > 0 else { return }
        CGLSetCurrentContext(gl)
        let flags = mpv_render_context_update(rc)
        if target.w != size.w || target.h != size.h {
            makeTargets(target.w, target.h)
            force = true
        }
        guard !surfaces.isEmpty, force || flags & UInt64(MPV_RENDER_UPDATE_FRAME.rawValue) != 0 else { return }

        current = (current + 1) % surfaces.count
        var fbo = mpv_opengl_fbo()
        fbo.fbo = Int32(fbos[current])
        fbo.w = Int32(size.w)
        fbo.h = Int32(size.h)
        // IOSurface rows run top-down as Core Animation shows them, so no flip here
        var flip: Int32 = 0
        withUnsafeMutablePointer(to: &fbo) { fp in
            withUnsafeMutablePointer(to: &flip) { flp in
                var params = [
                    mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_FBO, data: UnsafeMutableRawPointer(fp)),
                    mpv_render_param(type: MPV_RENDER_PARAM_FLIP_Y, data: UnsafeMutableRawPointer(flp)),
                    mpv_render_param(),
                ]
                _ = mpv_render_context_render(rc, &params)
            }
        }
        glFlush()
        mpv_render_context_report_swap(rc)
        let surface = surfaces[current]
        DispatchQueue.main.async { [weak self] in self?.onFrame?(surface) }
    }

    /// Three IOSurfaces with a framebuffer each, so mpv never draws into the one on screen.
    private func makeTargets(_ w: Int, _ h: Int) {
        if !fbos.isEmpty { glDeleteFramebuffers(GLsizei(fbos.count), fbos) }
        if !textures.isEmpty { glDeleteTextures(GLsizei(textures.count), textures) }
        fbos = []
        textures = []
        surfaces = []
        size = (w, h)
        guard let gl else { return }
        let props: [IOSurfacePropertyKey: Any] = [.width: w, .height: h, .bytesPerElement: 4, .pixelFormat: UInt32(0x4247_5241)] // 'BGRA'
        for _ in 0..<3 {
            guard let surface = IOSurface(properties: props) else { continue }
            var tex: GLuint = 0
            glGenTextures(1, &tex)
            glBindTexture(GLenum(GL_TEXTURE_RECTANGLE), tex)
            CGLTexImageIOSurface2D(gl, GLenum(GL_TEXTURE_RECTANGLE), GLenum(GL_RGBA), GLsizei(w), GLsizei(h), GLenum(GL_BGRA), GLenum(GL_UNSIGNED_INT_8_8_8_8_REV), surface, 0)
            var fbo: GLuint = 0
            glGenFramebuffers(1, &fbo)
            glBindFramebuffer(GLenum(GL_FRAMEBUFFER), fbo)
            glFramebufferTexture2D(GLenum(GL_FRAMEBUFFER), GLenum(GL_COLOR_ATTACHMENT0), GLenum(GL_TEXTURE_RECTANGLE), tex, 0)
            if glCheckFramebufferStatus(GLenum(GL_FRAMEBUFFER)) != GLenum(GL_FRAMEBUFFER_COMPLETE) {
                debug("video framebuffer incomplete")
            }
            surfaces.append(surface)
            textures.append(tex)
            fbos.append(fbo)
        }
        glBindTexture(GLenum(GL_TEXTURE_RECTANGLE), 0)
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), 0)
        debug("video targets \(w)x\(h), \(surfaces.count) surfaces")
    }

    /// Frees the render context; mpv itself must still exist.
    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
        queue.sync {
            if let gl { CGLSetCurrentContext(gl) }
            if let rc { mpv_render_context_free(rc) }
            rc = nil
        }
    }
}

/// Shows the frames the renderer finishes. Layer-hosting, so AppKit leaves the layer's contents alone.
final class VideoView: NSView {
    private let renderer: VideoRenderer
    private let videoLayer = CALayer()

    init(renderer: VideoRenderer) {
        self.renderer = renderer
        super.init(frame: .zero)
        let host = CALayer()
        host.backgroundColor = NSColor.black.cgColor
        layer = host
        wantsLayer = true
        videoLayer.contentsGravity = .resize
        videoLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        host.addSublayer(videoLayer)
        renderer.onFrame = { [weak self] surface in
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self?.videoLayer.contents = surface
            CATransaction.commit()
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.frame = bounds
        CATransaction.commit()
        updateSize()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateSize()
    }

    private func updateSize() {
        guard let window else { return }
        let scale = window.backingScaleFactor
        videoLayer.contentsScale = scale
        renderer.resize(width: Int((bounds.width * scale).rounded()), height: Int((bounds.height * scale).rounded()))
    }
}
