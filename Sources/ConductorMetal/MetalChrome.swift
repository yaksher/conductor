import Accelerate
import MetalKit

/// Rectangles are in top-left, logical point coordinates of the shared surface.
/// The compositor intersects each view's visibleRect with its ancestors.
@MainActor protocol MetalChromeDrawing: NSView {
    func paintChrome(_ canvas: Canvas, in rect: CGRect)
}

/// A single event-driven drawable behind the native input and accessibility
/// hierarchy. All panels share the pipeline, queue and glyph cache on MainActor.
@MainActor final class MetalChrome: MTKView {
    static let canvas: Canvas? = MTLCreateSystemDefaultDevice().flatMap { try? Canvas($0) }
    private static let editors = NSHashTable<NSScrollView>.weakObjects()
    private var fill = backplate
    private var tracking: NSTrackingArea?
    private weak var hovered: NSView?
    private var clips = NSHashTable<NSClipView>.weakObjects()

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    static func install(in root: NSView, background: MetalColor = backplate) {
        guard let canvas else { return }
        let view = root.subviews.compactMap { $0 as? MetalChrome }.first
            ?? MetalChrome(frame: root.bounds, device: canvas.device)
        view.fill = background
        if view.superview == nil {
            view.autoresizingMask = [.width, .height]
            view.isPaused = true
            view.enableSetNeedsDisplay = true
            view.setAccessibilityElement(false)
            root.addSubview(view, positioned: .below, relativeTo: nil)
        }
        view.needsDisplay = true
    }

    static func editor(_ scroll: NSScrollView) {
        editors.add(scroll)
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        (scroll.documentView as? NSTextView)?.drawsBackground = false
        refresh(in: scroll)
    }

    private static func surface(in view: NSView) -> MetalChrome? {
        var ancestor: NSView? = view
        while let current = ancestor {
            if let surface = current.subviews.first(where: { $0 is MetalChrome }) as? MetalChrome { return surface }
            ancestor = current.superview
        }
        return nil
    }

    static func refresh(in view: NSView) { surface(in: view)?.needsDisplay = true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
        clips.removeAllObjects()
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                     NSWindow.didChangeBackingPropertiesNotification, NSWindow.didResizeNotification] {
            center.removeObserver(self, name: name, object: nil)
            if let window { center.addObserver(self, selector: #selector(redraw), name: name, object: window) }
        }
        for name in [NSText.didBeginEditingNotification, NSText.didEndEditingNotification,
                     NSControl.textDidBeginEditingNotification, NSControl.textDidEndEditingNotification] {
            center.removeObserver(self, name: name, object: nil)
            if window != nil { center.addObserver(self, selector: #selector(editingChanged), name: name, object: nil) }
        }
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    @objc private func redraw(_ notification: Notification) { needsDisplay = true }
    @objc private func editingChanged(_ notification: Notification) {
        if let view = notification.object as? NSView, view.window === window { needsDisplay = true }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseMoved(with event: NSEvent) {
        guard let root = superview else { return }
        let hit = root.hitTest(root.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow)
        if hovered !== hit { hovered = hit; needsDisplay = true }
    }
    override func mouseExited(with event: NSEvent) { hovered = nil; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        guard let drawable = currentDrawable, bounds.width > 0 else { return }
        render(drawable.texture, scale: CGFloat(drawable.texture.width) / bounds.width, drawable: drawable)
    }

    @discardableResult
    private func render(_ texture: MTLTexture, scale: CGFloat, drawable: CAMetalDrawable? = nil) -> MTLCommandBuffer? {
        guard let root = superview, let canvas = Self.canvas else { return nil }
        return canvas.render(texture, scale: scale, drawable: drawable, appearance: effectiveAppearance) {
            canvas.box(canvas.clip, fill)
            paint(root, canvas)
        }
    }

    private func paint(_ view: NSView, _ canvas: Canvas) {
        guard !(view is MetalChrome), !view.isHidden, view.alphaValue > 0 else { return }
        let previous = canvas.clip
        let visible = convert(view.visibleRect, from: view).intersection(previous)
        guard !visible.isEmpty else { return }
        canvas.clip = visible
        defer { canvas.clip = previous }
        if let clip = view as? NSClipView, !clips.contains(clip) {
            clips.add(clip)
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(redraw),
                                                    name: NSView.boundsDidChangeNotification, object: clip)
        }
        let rect = convert(view.bounds, from: view)
        if let scroll = view as? NSScrollView, Self.editors.contains(scroll) {
            let active = window?.firstResponder === scroll.documentView
            canvas.box(rect, active ? accent : .border, 7)
            canvas.box(rect.insetBy(dx: 1, dy: 1), .background, 6)
        }
        (view as? MetalChromeDrawing)?.paintChrome(canvas, in: rect)
        for child in view.subviews { paint(child, canvas) }
    }

    /// Same scene and clipping as the drawable. Used by the renderer tests,
    /// since AppKit's bitmap display APIs omit CAMetalLayer content.
    static func snapshot(in root: NSView, scale: CGFloat = 2) -> NSBitmapImageRep? {
        root.layoutSubtreeIfNeeded()
        guard let surface = surface(in: root), let device = canvas?.device, scale > 0 else { return nil }
        let width = Int(ceil(surface.bounds.width * scale)), height = Int(ceil(surface.bounds.height * scale))
        guard width > 0, height > 0 else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width,
                                                                  height: height, mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor),
              let command = surface.render(texture, scale: scale),
              let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                    bitmapFormat: [], bytesPerRow: width * 4, bitsPerPixel: 32),
              let bytes = image.bitmapData else { return nil }
        command.waitUntilCompleted()
        guard command.status == .completed else { return nil }
        texture.getBytes(bytes, bytesPerRow: image.bytesPerRow, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        // Metal supplies BGRA. AppKit’s PNG encoder expects RGBA.
        var source = vImage_Buffer(data: bytes, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: image.bytesPerRow)
        var destination = source
        guard vImagePermuteChannels_ARGB8888(&source, &destination, [2, 1, 0, 3], 0) == kvImageNoError else { return nil }
        image.size = surface.bounds.size
        return image
    }
}
