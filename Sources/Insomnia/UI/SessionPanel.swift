import AppKit
import SwiftUI

/// The dropdown under the status item: a borderless, non-activating panel
/// with a translucent popover material and rounded corners, like Control
/// Center's. Non-activating, so opening it never pulls the frontmost app's
/// windows out of focus; it can still become key, so its text field takes
/// typing and Esc reaches it.
///
/// The panel is built when it opens and released when it closes
/// (`StatusItemController.closePanel`), so nothing of it runs while closed.
@MainActor
final class SessionPanel: NSPanel {
    /// Esc, or the panel losing key status (a click in another app).
    var onDismiss: (() -> Void)?

    static let cornerRadius: CGFloat = 14
    /// Gap between the menu bar and the panel's top edge.
    static let gap: CGFloat = 6

    init(content: NSView) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .statusBar
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovable = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        animationBehavior = .utilityWindow
        collectionBehavior = [.transient, .moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]

        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        // A mask image, not a layer corner radius, so the window shadow
        // follows the rounded shape.
        effect.maskImage = Self.roundedMask(radius: Self.cornerRadius)
        content.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            content.topAnchor.constraint(equalTo: effect.topAnchor),
            content.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        contentView = effect
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onDismiss?()
    }

    override func resignKey() {
        super.resignKey()
        onDismiss?()
    }

    /// Size the panel to `size` with its top edge centred under `anchor`
    /// (the status item, in screen coordinates), kept inside the screen's
    /// visible area.
    func place(size: CGSize, under anchor: NSRect, on screen: NSScreen?) {
        let visible = screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        var x = (anchor.midX - size.width / 2).rounded()
        x = min(max(x, visible.minX + 8), visible.maxX - size.width - 8)
        let top = min(anchor.minY, visible.maxY) - Self.gap
        setFrame(NSRect(x: x, y: top - size.height, width: size.width, height: size.height), display: true)
    }

    /// Keep the top edge where it is and grow or shrink downwards, so the
    /// panel stays attached to the menu bar as its content changes.
    func resize(to size: CGSize) {
        var frame = self.frame
        guard frame.size != size else { return }
        frame.origin.y += frame.height - size.height
        frame.size = size
        setFrame(frame, display: true)
    }

    private static func roundedMask(radius: CGFloat) -> NSImage {
        let edge = radius * 2 + 1
        let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }
}
