import AppKit
import SwiftUI

/// Keeps the image centered when it's smaller than the viewport.
final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let doc = documentView else { return rect }
        let frame = doc.frame
        if rect.width >= frame.width { rect.origin.x = frame.midX - rect.width / 2 }
        if rect.height >= frame.height { rect.origin.y = frame.midY - rect.height / 2 }
        return rect
    }
}

/// Document view: handles double-click zoom and click-drag panning.
final class CanvasImageView: NSImageView {
    weak var owner: ZoomableImageView?
    private var isDragging = false

    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let owner else { return }
        if event.clickCount == 2 {
            owner.toggleZoom(at: convert(event.locationInWindow, from: nil))
            return
        }
        if owner.canPan {
            isDragging = true
            NSCursor.closedHand.push()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        owner?.pan(dx: event.deltaX, dy: event.deltaY)
    }

    override func mouseUp(with event: NSEvent) {
        if isDragging {
            isDragging = false
            NSCursor.pop()
        }
    }

    override func resetCursorRects() {
        if owner?.canPan == true { addCursorRect(visibleRect, cursor: .openHand) }
    }

    override func menu(for event: NSEvent) -> NSMenu? { owner?.menu(for: event) }
}

/// The photo canvas. Magnification is expressed in points-per-image-pixel, so
/// "100%" (one image pixel per screen pixel) is `1 / backingScaleFactor`.
final class ZoomableImageView: NSScrollView {
    let imageView = CanvasImageView()
    private(set) var currentURL: URL?
    private(set) var pixelSize: CGSize = .zero
    private(set) var isFit = true

    var onZoomChange: ((_ percent: Int, _ isFit: Bool, _ userInitiated: Bool) -> Void)?
    var onSwipe: ((_ direction: Int) -> Void)?
    var onHover: ((_ inside: Bool) -> Void)?
    var menuProvider: ((URL) -> NSMenu)?

    private var swipeX: CGFloat = 0
    private var swipeY: CGFloat = 0
    private var swipeFired = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let clip = CenteringClipView()
        clip.drawsBackground = false
        contentView = clip
        wantsLayer = true
        drawsBackground = false
        hasVerticalScroller = false
        hasHorizontalScroller = false
        usesPredominantAxisScrolling = false
        horizontalScrollElasticity = .allowed
        verticalScrollElasticity = .allowed
        allowsMagnification = true
        maxMagnification = 32
        minMagnification = 0.001

        imageView.imageScaling = .scaleAxesIndependently
        imageView.imageFrameStyle = .none
        imageView.animates = true
        imageView.isEditable = false
        imageView.owner = self
        documentView = imageView

        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self))

        NotificationCenter.default.addObserver(
            self, selector: #selector(liveMagnifyEnded),
            name: NSScrollView.didEndLiveMagnifyNotification, object: self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: Geometry

    private var screenScale: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }
    private var actualMagnification: CGFloat { 1 / screenScale }

    var fitMagnification: CGFloat {
        let s = contentSize
        guard pixelSize.width > 0, pixelSize.height > 0, s.width > 0, s.height > 0 else { return 1 }
        // Never blow small images up past 1pt-per-pixel when fitting.
        return min(s.width / pixelSize.width, s.height / pixelSize.height, 1)
    }

    var canPan: Bool {
        guard pixelSize.width > 0 else { return false }
        let m = magnification
        return pixelSize.width * m > contentSize.width + 0.5 || pixelSize.height * m > contentSize.height + 0.5
    }

    private func percent(for magnification: CGFloat) -> Int {
        Int((magnification * screenScale * 100).rounded())
    }

    // MARK: Content

    func show(_ displayed: DisplayedImage?, resetZoom: Bool, crossfade: Bool = false) {
        if crossfade, resetZoom, imageView.image != nil {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.5
            fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer?.add(fade, forKey: "crossfade")
        }
        currentURL = displayed?.url
        guard let displayed else {
            imageView.image = nil
            pixelSize = .zero
            return
        }
        let sizeChanged = displayed.pixelSize != pixelSize
        pixelSize = displayed.pixelSize
        imageView.image = displayed.image
        if resetZoom || sizeChanged {
            imageView.frame = NSRect(origin: .zero, size: pixelSize)
            isFit = true
            applyFit()
        }
        report(userInitiated: false)
    }

    private func applyFit() {
        let fit = fitMagnification
        minMagnification = min(fit, actualMagnification)
        magnification = fit
        recenter()
    }

    private func recenter() {
        let bounds = contentView.constrainBoundsRect(contentView.bounds)
        contentView.scroll(to: bounds.origin)
        reflectScrolledClipView(contentView)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard pixelSize.width > 0 else { return }
        let fit = fitMagnification
        minMagnification = min(fit, actualMagnification)
        if isFit || magnification < fit {
            isFit = true
            magnification = fit
            recenter()
        }
        report(userInitiated: false)
    }

    // MARK: Zooming

    func zoom(to target: CGFloat, centeredAt point: NSPoint? = nil, animated: Bool = true) {
        guard pixelSize.width > 0 else { return }
        let fit = fitMagnification
        var t = max(minMagnification, min(maxMagnification, target))
        if abs(t - fit) / fit < 0.03 { t = fit }   // snap to fit
        isFit = abs(t - fit) < 0.0001
        let center = point ?? NSPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)

        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
                ctx.allowsImplicitAnimation = true
                self.animator().setMagnification(t, centeredAt: center)
            } completionHandler: { [weak self] in
                self?.recenterIfFit()
                self?.window?.invalidateCursorRects(for: self!.imageView)
            }
        } else {
            setMagnification(t, centeredAt: center)
            recenterIfFit()
        }
        report(userInitiated: true, magnification: t)
    }

    func zoom(by factor: CGFloat) {
        zoom(to: magnification * factor)
    }

    func zoom(toPercent percent: Int) {
        zoom(to: CGFloat(percent) / 100 * actualMagnification)
    }

    func zoomToFit(animated: Bool) {
        zoom(to: fitMagnification, animated: animated)
    }

    func toggleZoom(at point: NSPoint) {
        let fit = fitMagnification
        if magnification <= fit * 1.01 {
            var target = actualMagnification
            if target < fit * 1.6 { target = fit * 2.5 }
            zoom(to: target, centeredAt: point)
        } else {
            zoom(to: fit)
        }
    }

    private func recenterIfFit() {
        if isFit { recenter() }
    }

    func pan(dx: CGFloat, dy: CGFloat) {
        let m = magnification
        var origin = contentView.bounds.origin
        origin.x -= dx / m
        origin.y += dy / m
        let rect = contentView.constrainBoundsRect(NSRect(origin: origin, size: contentView.bounds.size))
        contentView.scroll(to: rect.origin)
        reflectScrolledClipView(contentView)
    }

    // MARK: Input

    override func scrollWheel(with event: NSEvent) {
        let command = event.modifierFlags.contains(.command)

        // Mouse wheel (or ⌘ + trackpad scroll): zoom around the cursor.
        if !event.hasPreciseScrollingDeltas || command {
            guard event.momentumPhase.isEmpty else { return }
            var dy = event.scrollingDeltaY
            if event.isDirectionInvertedFromDevice { dy = -dy }
            guard dy != 0 else { return }
            let k: CGFloat = event.hasPreciseScrollingDeltas ? 0.008 : 0.16
            let point = imageView.convert(event.locationInWindow, from: nil)
            zoom(to: magnification * exp(dy * k), centeredAt: point, animated: false)
            return
        }

        // Trackpad, image fits: horizontal two-finger swipe flips photos.
        if isFit && !canPan {
            handleSwipe(event)
            return
        }
        super.scrollWheel(with: event)
    }

    private func handleSwipe(_ event: NSEvent) {
        if event.phase == .began {
            swipeX = 0
            swipeY = 0
            swipeFired = false
        }
        guard event.phase == .changed, event.momentumPhase.isEmpty, !swipeFired else { return }
        swipeX += event.scrollingDeltaX
        swipeY += event.scrollingDeltaY
        if abs(swipeX) > 40, abs(swipeX) > abs(swipeY) * 1.5 {
            swipeFired = true
            onSwipe?(swipeX < 0 ? 1 : -1)
        }
    }

    override func magnify(with event: NSEvent) {
        super.magnify(with: event)
        isFit = abs(magnification - fitMagnification) < 0.0001
        report(userInitiated: true)
    }

    override func smartMagnify(with event: NSEvent) {
        toggleZoom(at: imageView.convert(event.locationInWindow, from: nil))
    }

    @objc private func liveMagnifyEnded() {
        let fit = fitMagnification
        if abs(magnification - fit) / fit < 0.04 {
            isFit = true
            magnification = fit
            recenter()
        }
        report(userInitiated: true)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let url = currentURL else { return nil }
        return menuProvider?(url)
    }

    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseMoved(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }

    private func report(userInitiated: Bool, magnification m: CGFloat? = nil) {
        let pct = percent(for: m ?? magnification)
        let fit = isFit
        window?.invalidateCursorRects(for: imageView)
        DispatchQueue.main.async { [weak self] in
            self?.onZoomChange?(pct, fit, userInitiated)
        }
    }
}

// MARK: - SwiftUI bridge

struct ImageCanvas: NSViewRepresentable {
    let viewer: Viewer
    var onHover: (Bool) -> Void

    func makeNSView(context: Context) -> ZoomableImageView {
        let view = ZoomableImageView(frame: .zero)
        viewer.canvas.view = view
        view.onZoomChange = { [weak viewer] percent, fit, user in
            viewer?.zoomChanged(percent: percent, isFit: fit, userInitiated: user)
        }
        view.onSwipe = { [weak viewer] direction in
            direction > 0 ? viewer?.next() : viewer?.previous()
        }
        view.menuProvider = { [weak viewer] url in viewer?.contextMenu(for: url) ?? NSMenu() }
        return view
    }

    func updateNSView(_ view: ZoomableImageView, context: Context) {
        view.onHover = onHover
        let displayed = viewer.displayed
        if displayed?.url != view.currentURL || displayed?.image !== view.imageView.image {
            view.show(displayed, resetZoom: displayed?.url != view.currentURL, crossfade: viewer.isPlaying)
        }
    }
}
