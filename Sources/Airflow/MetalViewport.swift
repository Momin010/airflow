import SwiftUI
import MetalKit
import simd

/// MTKView wrapper with trackpad/mouse orbit, pan and zoom.
struct MetalViewport: NSViewRepresentable {
    let model: AppModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> InteractiveMTKView {
        let v = InteractiveMTKView()
        v.device = context.coordinator.device
        v.colorPixelFormat = .bgra8Unorm
        v.framebufferOnly = false
        v.preferredFramesPerSecond = 60
        v.isPaused = false
        v.enableSetNeedsDisplay = false
        v.autoResizeDrawable = true

        // SwiftUI may call makeNSView more than once during layout. The Renderer
        // lives on the Coordinator so every view shares the one the model
        // configures — otherwise we'd draw with an unconfigured instance.
        if let r = context.coordinator.renderer {
            v.delegate = r
            v.renderer = r
            let m = model
            DispatchQueue.main.async { if m.renderer !== r { m.renderer = r } }
        }
        return v
    }

    func updateNSView(_ nsView: InteractiveMTKView, context: Context) {}

    final class Coordinator {
        let model: AppModel
        let device: MTLDevice?
        let renderer: Renderer?
        init(model: AppModel) {
            self.model = model
            let dev = MTLCreateSystemDefaultDevice()
            self.device = dev
            self.renderer = dev.flatMap { Renderer(device: $0) }
        }
    }
}

/// MTKView subclass that owns camera interaction.
final class InteractiveMTKView: MTKView {
    weak var renderer: Renderer?

    override var acceptsFirstResponder: Bool { true }

    override func scrollWheel(with e: NSEvent) {
        guard let r = renderer else { return }
        // pinch-zoom and two-finger scroll both land here
        let f = Float(1 - e.scrollingDeltaY * 0.006)
        r.camera.distance = max(1e-4, min(r.camera.distance * f, 1e5))
    }

    override func magnify(with e: NSEvent) {
        guard let r = renderer else { return }
        r.camera.distance = max(1e-4, r.camera.distance * Float(1 - e.magnification))
    }

    override func mouseDragged(with e: NSEvent) {
        guard let r = renderer else { return }
        if e.modifierFlags.contains(.command) || e.modifierFlags.contains(.shift) {
            pan(dx: Float(e.deltaX), dy: Float(e.deltaY))
        } else {
            r.camera.azimuth -= Float(e.deltaX) * 0.008
            r.camera.elevation = max(-1.5, min(1.5, r.camera.elevation + Float(e.deltaY) * 0.008))
        }
    }

    override func rightMouseDragged(with e: NSEvent) {
        pan(dx: Float(e.deltaX), dy: Float(e.deltaY))
    }

    override func otherMouseDragged(with e: NSEvent) {
        pan(dx: Float(e.deltaX), dy: Float(e.deltaY))
    }

    private func pan(dx: Float, dy: Float) {
        guard let r = renderer else { return }
        let scale = r.camera.distance * 0.0016
        let e = r.camera.elevation, a = r.camera.azimuth
        let right = SIMD3<Float>(cos(a), 0, -sin(a))
        let up = SIMD3<Float>(-sin(a) * sin(e), cos(e), -cos(a) * sin(e))
        r.camera.target -= right * (dx * scale)
        r.camera.target += up * (dy * scale)
    }
}
