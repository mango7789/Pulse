import AppKit

enum TooltipPlacement {
    /// Floats at top-right of the mouse cursor (ideal for charts & mid-panel badges).
    case cursorTopRight
    /// Centers cleanly right below the cursor/button when near the top menu bar so it never covers sibling icons.
    case belowCursorCentered
}

/// Lightweight pure-AppKit borderless tooltip panel, unclipped by `NSPopover` bounds and costing ~0% SwiftUI layout overhead.
@MainActor
final class FloatingTooltip {
    static let shared = FloatingTooltip()

    private let panel: NSPanel
    private let bgView: NSView
    private let label: NSTextField
    private var currentOwnerID: String?

    private init() {
        let lbl = NSTextField(labelWithString: "")
        lbl.font = NSFont.monospacedDigitSystemFont(ofSize: 10.8, weight: .medium)
        lbl.lineBreakMode = .byClipping
        lbl.alignment = .center

        let bg = NSView(frame: .zero)
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 6.5
        bg.layer?.borderWidth = 1.0
        bg.addSubview(lbl)

        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 24),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.level = .popUpMenu + 2
        p.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
        p.contentView = bg

        self.panel = p
        self.bgView = bg
        self.label = lbl
    }

    func show(
        _ text: String,
        ownerID: String,
        isDark: Bool,
        placement: TooltipPlacement = .cursorTopRight
    ) {
        let winW: CGFloat
        let winH: CGFloat

        if panel.isVisible && currentOwnerID == ownerID && label.stringValue == text {
            winW = panel.frame.width
            winH = panel.frame.height
        } else {
            currentOwnerID = ownerID
            label.stringValue = text
            label.sizeToFit()

            if isDark {
                bgView.layer?.backgroundColor = NSColor(calibratedRed: 0.09, green: 0.13, blue: 0.21, alpha: 0.96).cgColor
                bgView.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
                label.textColor = NSColor(calibratedRed: 0.95, green: 0.96, blue: 0.98, alpha: 1.0)
            } else {
                bgView.layer?.backgroundColor = NSColor(calibratedWhite: 1.0, alpha: 0.97).cgColor
                bgView.layer?.borderColor = NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.16, alpha: 0.16).cgColor
                label.textColor = NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.16, alpha: 1.0)
            }

            let padX: CGFloat = 8.5
            let padY: CGFloat = 4.0
            let textSize = label.frame.size
            winW = ceil(textSize.width + padX * 2)
            winH = ceil(textSize.height + padY * 2)

            bgView.frame = NSRect(x: 0, y: 0, width: winW, height: winH)
            label.frame = NSRect(
                x: round((winW - textSize.width) / 2),
                y: round((winH - textSize.height) / 2),
                width: ceil(textSize.width),
                height: ceil(textSize.height)
            )
            panel.setContentSize(NSSize(width: winW, height: winH))
        }

        let mouse = NSEvent.mouseLocation
        var originX: CGFloat
        var originY: CGFloat

        switch placement {
        case .cursorTopRight:
            originX = round(mouse.x + 12)
            originY = round(mouse.y + 10)
        case .belowCursorCentered:
            originX = round(mouse.x - winW / 2)
            originY = round(mouse.y - winH - 18)
        }

        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main {
            let vf = screen.visibleFrame
            if originX + winW > vf.maxX - 6 {
                originX = vf.maxX - winW - 6
            }
            if originX < vf.minX + 6 {
                originX = vf.minX + 6
            }
            // If top-right placement hits the macOS menu bar, flip cleanly below cursor instead of covering icons
            if originY + winH > vf.maxY - 4 {
                originY = round(mouse.y - winH - 18)
            }
            if originY < vf.minY + 4 {
                originY = vf.minY + 4
            }
        }

        panel.setFrameOrigin(NSPoint(x: originX, y: originY))
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    func hide(ownerID: String? = nil) {
        if let ownerID, currentOwnerID != ownerID {
            return
        }
        currentOwnerID = nil
        if panel.isVisible {
            panel.orderOut(nil)
        }
    }
}
