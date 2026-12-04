import AppKit
import Cmpv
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

/// The libmpv client and its OpenGL render context. Used from the main thread only.
final class MPV {
    let handle: OpaquePointer
    var onEvent: ((MPVEvent) -> Void)?
    var onRedraw: (() -> Void)?
    /// Once the video can be drawn; files opened before that would get no video output.
    var onRenderReady: (() -> Void)?
    var hasRenderContext: Bool { renderContext != nil }
    private var renderContext: OpaquePointer?
    private var glContext: CGLContextObj?
    private var destroyed = false
    /// MPV_RENDER_API_TYPE_OPENGL as a C string that lives as long as the app.
    private static let apiType = strdup("opengl")

    init(options: [(String, String)], observe: [String]) {
        handle = mpv_create()
        let extra = debugEnabled ? [("terminal", "yes"), ("msg-level", "all=v")] : []
        for (name, value) in options + extra {
            mpv_set_option_string(handle, name, value)
        }
        let initResult = mpv_initialize(handle)
        debug("mpv_initialize -> \(initResult)")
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

    // MARK: rendering

    /// Called with the video layer's GL context current.
    func createRenderContext(_ cgl: CGLContextObj) {
        guard renderContext == nil, !destroyed else { return }
        glContext = cgl
        CGLSetCurrentContext(cgl)
        var initParams = mpv_opengl_init_params()
        initParams.get_proc_address = { _, name in
            guard let name else { return nil }
            let symbol = CFStringCreateWithCString(kCFAllocatorDefault, name, CFStringBuiltInEncodings.ASCII.rawValue)
            return CFBundleGetFunctionPointerForName(CFBundleGetBundleWithIdentifier("com.apple.opengl" as CFString), symbol)
        }
        withUnsafeMutablePointer(to: &initParams) { ip in
            var params = [
                mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: UnsafeMutableRawPointer(MPV.apiType)),
                mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, data: UnsafeMutableRawPointer(ip)),
                mpv_render_param(),
            ]
            var rc: OpaquePointer?
            let result = mpv_render_context_create(&rc, handle, &params)
            debug("mpv_render_context_create -> \(result)")
            if result >= 0 {
                renderContext = rc
            }
        }
        guard let rc = renderContext else { return }
        mpv_render_context_set_update_callback(rc, { ctx in
            guard let ctx else { return }
            let mpv = Unmanaged<MPV>.fromOpaque(ctx).takeUnretainedValue()
            DispatchQueue.main.async { mpv.onRedraw?() }
        }, Unmanaged.passUnretained(self).toOpaque())
        DispatchQueue.main.async { self.onRenderReady?() }
    }

    /// Draws the current frame into the bound framebuffer. False when there is nothing to draw with.
    func render(fbo: GLint, width: GLint, height: GLint) -> Bool {
        guard let rc = renderContext, !destroyed else { return false }
        var target = mpv_opengl_fbo()
        target.fbo = Int32(fbo)
        target.w = Int32(width)
        target.h = Int32(height)
        var flip: Int32 = 1
        // never sleep until the frame's display time: this runs on the main thread
        var block: Int32 = 0
        withUnsafeMutablePointer(to: &target) { tp in
            withUnsafeMutablePointer(to: &flip) { fp in
                withUnsafeMutablePointer(to: &block) { bp in
                    var params = [
                        mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_FBO, data: UnsafeMutableRawPointer(tp)),
                        mpv_render_param(type: MPV_RENDER_PARAM_FLIP_Y, data: UnsafeMutableRawPointer(fp)),
                        mpv_render_param(type: MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, data: UnsafeMutableRawPointer(bp)),
                        mpv_render_param(),
                    ]
                    _ = mpv_render_context_render(rc, &params)
                }
            }
        }
        return true
    }

    func destroy() {
        guard !destroyed else { return }
        destroyed = true
        if let rc = renderContext {
            if let gl = glContext { CGLSetCurrentContext(gl) }
            mpv_render_context_free(rc)
            renderContext = nil
        }
        mpv_terminate_destroy(handle)
    }
}

/// OpenGL layer mpv draws the video into; SwiftUI's glass sits on top of it and refracts it.
final class VideoLayer: CAOpenGLLayer {
    let mpv: MPV

    init(mpv: MPV) {
        self.mpv = mpv
        super.init()
        isOpaque = true
        isAsynchronous = false
        needsDisplayOnBoundsChange = true
        backgroundColor = NSColor.black.cgColor
        // drawn on request, not left to Core Animation's schedule
        mpv.onRedraw = { [weak self] in self?.display() }
    }

    override init(layer: Any) {
        mpv = (layer as! VideoLayer).mpv
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func copyCGLPixelFormat(forDisplayMask mask: UInt32) -> CGLPixelFormatObj {
        var attrs: [CGLPixelFormatAttribute] = [
            kCGLPFAOpenGLProfile, CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue),
            kCGLPFAAccelerated, kCGLPFADoubleBuffer, kCGLPFAAllowOfflineRenderers, kCGLPFASupportsAutomaticGraphicsSwitching,
        ]
        attrs.append(_CGLPixelFormatAttribute(rawValue: 0))
        var pix: CGLPixelFormatObj?
        var count: GLint = 0
        CGLChoosePixelFormat(attrs, &pix, &count)
        if pix == nil {
            // no hardware renderer (virtual machines): any 3.2 core renderer will do
            let plain: [CGLPixelFormatAttribute] = [kCGLPFAOpenGLProfile, CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue), kCGLPFADoubleBuffer, _CGLPixelFormatAttribute(rawValue: 0)]
            CGLChoosePixelFormat(plain, &pix, &count)
        }
        debug("pixel format \(pix == nil ? "none" : "ok")")
        return pix ?? super.copyCGLPixelFormat(forDisplayMask: mask)
    }

    private var draws = 0

    override func copyCGLContext(forPixelFormat pf: CGLPixelFormatObj) -> CGLContextObj {
        debug("copyCGLContext")
        let ctx = super.copyCGLContext(forPixelFormat: pf)
        mpv.createRenderContext(ctx)
        return ctx
    }

    override func canDraw(inCGLContext ctx: CGLContextObj, pixelFormat pf: CGLPixelFormatObj, forLayerTime t: CFTimeInterval, displayTime ts: UnsafePointer<CVTimeStamp>?) -> Bool {
        true
    }

    override func draw(inCGLContext ctx: CGLContextObj, pixelFormat pf: CGLPixelFormatObj, forLayerTime t: CFTimeInterval, displayTime ts: UnsafePointer<CVTimeStamp>?) {
        var fbo: GLint = 0
        glGetIntegerv(GLenum(GL_FRAMEBUFFER_BINDING), &fbo)
        var viewport: [GLint] = [0, 0, 0, 0]
        glGetIntegerv(GLenum(GL_VIEWPORT), &viewport)
        let rendered = mpv.render(fbo: fbo, width: viewport[2], height: viewport[3])
        draws += 1
        if draws <= 3 || draws % 120 == 0 { debug("draw #\(draws) fbo \(fbo) \(viewport[2])x\(viewport[3]) rendered \(rendered)") }
        if !rendered {
            glClearColor(0, 0, 0, 1)
            glClear(GLbitfield(GL_COLOR_BUFFER_BIT))
        }
        super.draw(inCGLContext: ctx, pixelFormat: pf, forLayerTime: t, displayTime: ts)
    }
}

/// Shows the video layer. Layer-hosting on purpose: AppKit does not take over the drawing of a sublayer,
/// so the OpenGL layer draws itself whenever mpv has a frame.
final class VideoView: NSView {
    private let videoLayer: VideoLayer

    init(mpv: MPV) {
        videoLayer = VideoLayer(mpv: mpv)
        super.init(frame: .zero)
        let host = CALayer()
        host.backgroundColor = NSColor.black.cgColor
        layer = host
        wantsLayer = true
        videoLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        host.addSublayer(videoLayer)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.frame = bounds
        CATransaction.commit()
        videoLayer.setNeedsDisplay()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        videoLayer.contentsScale = window.backingScaleFactor
        videoLayer.frame = bounds
        startVideoOutput(attempt: 0)
    }

    /// The first display creates the GL context and with it mpv's render context; retried until it exists.
    private func startVideoOutput(attempt: Int) {
        guard !videoLayer.mpv.hasRenderContext, attempt < 40 else { return }
        if bounds.width > 0 && bounds.height > 0 {
            debug("video layer display, attempt \(attempt), \(bounds.size)")
            videoLayer.display()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.startVideoOutput(attempt: attempt + 1)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        videoLayer.contentsScale = window?.backingScaleFactor ?? 2
        videoLayer.setNeedsDisplay()
    }
}
