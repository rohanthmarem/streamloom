import AppKit
import Metal
import QuartzCore
import StreamLoomCore

final class OverlayRenderer: NSObject, CAMetalDisplayLinkDelegate, @unchecked Sendable {
    let layer = CAMetalLayer()
    let presenter: FramePresenter
    private let queue: MTLCommandQueue
    private var link: CAMetalDisplayLink?

    init(device: MTLDevice, presenter: FramePresenter) throws {
        guard let queue = device.makeCommandQueue() else { throw StreamLoomError.metalUnavailable }
        self.queue = queue
        self.presenter = presenter
        super.init()
        queue.label = "StreamLoom.present"
        layer.device = device
        layer.pixelFormat = .rgba16Float
        layer.wantsExtendedDynamicRangeContent = true
        layer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        layer.framebufferOnly = false
        layer.maximumDrawableCount = 3
        layer.isOpaque = true
        layer.backgroundColor = CGColor(gray: 0, alpha: 0)
    }

    func start() {
        guard link == nil else { return }
        let link = CAMetalDisplayLink(metalLayer: layer)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 48, maximum: 120, preferred: 120)
        link.delegate = self
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        guard let texture = presenter.textureForNextVsync() else { return }
        let drawable = update.drawable
        guard texture.width == drawable.texture.width, texture.height == drawable.texture.height,
              let commandBuffer = queue.makeCommandBuffer(), let blit = commandBuffer.makeBlitCommandEncoder() else { return }
        blit.copy(from: texture, to: drawable.texture)
        blit.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}

@MainActor
final class OverlayWindowController {
    let panel: NSPanel
    let renderer: OverlayRenderer

    init(renderer: OverlayRenderer) {
        self.renderer = renderer
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.hasShadow = false
        panel.backgroundColor = .clear
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        let view = NSView(frame: panel.contentLayoutRect)
        view.wantsLayer = true
        view.layer = renderer.layer
        view.autoresizingMask = [.width, .height]
        panel.contentView = view
    }

    func show(onScreenRect topLeftRect: CGRect) -> (width: Int, height: Int) {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? topLeftRect.maxY
        let cocoaFrame = BridgeGeometry.cocoaFrame(fromTopLeftRect: topLeftRect, primaryScreenHeight: primaryHeight)
        let screen = NSScreen.screens.first { $0.frame.intersects(cocoaFrame) } ?? NSScreen.main
        let scale = screen?.backingScaleFactor ?? 2
        if panel.frame != cocoaFrame { panel.setFrame(cocoaFrame, display: false) }
        renderer.layer.contentsScale = scale
        let pixels = (width: max(Int((cocoaFrame.width * scale).rounded()), 2), height: max(Int((cocoaFrame.height * scale).rounded()), 2))
        let size = CGSize(width: pixels.width, height: pixels.height)
        if renderer.layer.drawableSize != size { renderer.layer.drawableSize = size }
        if !panel.isVisible { panel.orderFrontRegardless() }
        renderer.start()
        return pixels
    }

    func hide() {
        renderer.stop()
        renderer.presenter.reset()
        panel.orderOut(nil)
    }

    var windowNumber: Int { panel.windowNumber }
}
