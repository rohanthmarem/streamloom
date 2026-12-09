import AppKit

@MainActor
final class RegionPicker {
    private var window: NSWindow?
    private var completion: ((CGRect?) -> Void)?

    func pick(completion: @escaping (CGRect?) -> Void) {
        guard let screen = NSScreen.main else {
            completion(nil)
            return
        }
        self.completion = completion
        let window = NSWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.level = .screenSaver
        window.isOpaque = false
        window.backgroundColor = NSColor.black.withAlphaComponent(0.25)
        window.sharingType = .none
        window.ignoresMouseEvents = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let view = RegionSelectionView(frame: CGRect(origin: .zero, size: screen.frame.size)) { [weak self] rect in
            self?.finish(rect.map { RegionPicker.topLeftRect(fromViewRect: $0, screen: screen) })
        }
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        NSApp.activate()
        self.window = window
    }

    static func topLeftRect(fromViewRect rect: CGRect, screen: NSScreen) -> CGRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let global = CGRect(x: screen.frame.minX + rect.minX, y: screen.frame.minY + rect.minY, width: rect.width, height: rect.height)
        return CGRect(x: global.minX, y: primaryHeight - global.maxY, width: global.width, height: global.height).integral
    }

    private func finish(_ rect: CGRect?) {
        window?.orderOut(nil)
        window = nil
        completion?(rect)
        completion = nil
    }
}

final class RegionSelectionView: NSView {
    private var start: CGPoint?
    private var current: CGRect?
    private let onFinish: (CGRect?) -> Void

    init(frame: CGRect, onFinish: @escaping (CGRect?) -> Void) {
        self.onFinish = onFinish
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onFinish(nil) }
    }

    override func mouseDown(with event: NSEvent) {
        start = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        let point = convert(event.locationInWindow, from: nil)
        current = CGRect(x: min(start.x, point.x), y: min(start.y, point.y), width: abs(point.x - start.x), height: abs(point.y - start.y))
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if let current, current.width > 32, current.height > 18 { onFinish(current) } else { onFinish(nil) }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let current else {
            let hint = "Drag to select the video region · Esc to cancel" as NSString
            hint.draw(at: CGPoint(x: bounds.midX - 160, y: bounds.midY), withAttributes: [.foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 18, weight: .medium)])
            return
        }
        NSColor.clear.setFill()
        current.fill(using: .copy)
        NSColor.systemYellow.setStroke()
        let path = NSBezierPath(rect: current)
        path.lineWidth = 2
        path.stroke()
    }
}
