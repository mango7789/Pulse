import AppKit

enum TooltipPlacement {
    /// Floats at top-right of the mouse cursor (ideal for charts & mid-panel badges).
    case cursorTopRight
    /// Centers cleanly right below the cursor/button when near the top menu bar so it never covers sibling icons.
    case belowCursorCentered
}

struct TooltipDetailLine {
    let text: String
    let color: NSColor?
    let bold: Bool

    init(_ text: String, color: NSColor? = nil, bold: Bool = false) {
        self.text = text
        self.color = color
        self.bold = bold
    }
}

/// Lightweight pure-AppKit borderless tooltip panel, unclipped by `NSPopover` bounds and costing ~0% SwiftUI layout overhead.
@MainActor
final class FloatingTooltip {
    static let shared = FloatingTooltip()

    private let panel: NSPanel
    private let bgView: NSView
    private let label: NSTextField
    private var currentOwnerID: String?
    private var lastSignature: String = ""

    private init() {
        let lbl = NSTextField(labelWithString: "")
        lbl.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        lbl.maximumNumberOfLines = 0
        lbl.lineBreakMode = .byWordWrapping
        lbl.alignment = .left
        lbl.allowsEditingTextAttributes = true
        lbl.isSelectable = false

        let bg = NSView(frame: .zero)
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 7.5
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
        let sig = "plain|\(isDark)|\(text)"
        let winW: CGFloat
        let winH: CGFloat

        if panel.isVisible && currentOwnerID == ownerID && lastSignature == sig {
            winW = panel.frame.width
            winH = panel.frame.height
        } else {
            currentOwnerID = ownerID
            lastSignature = sig
            applyPanelChrome(isDark: isDark)

            let primaryColor = primaryTextColor(isDark: isDark)
            let font = NSFont.monospacedDigitSystemFont(ofSize: 10.6, weight: .medium)
            let attr = NSAttributedString(
                string: text,
                attributes: [
                    .font: font,
                    .foregroundColor: primaryColor
                ]
            )
            label.attributedStringValue = attr
            let measured = attr.boundingRect(
                with: NSSize(width: 360, height: 400),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            ).size

            let padX: CGFloat = 9.0
            let padY: CGFloat = 5.0
            let textW = ceil(measured.width)
            let textH = ceil(measured.height)
            winW = textW + padX * 2
            winH = textH + padY * 2

            bgView.frame = NSRect(x: 0, y: 0, width: winW, height: winH)
            label.frame = NSRect(x: padX, y: padY, width: textW, height: textH)
            panel.setContentSize(NSSize(width: winW, height: winH))
        }

        positionAndOrderFront(winW: winW, winH: winH, placement: placement)
    }

    func showLines(
        _ lines: [TooltipDetailLine],
        ownerID: String,
        isDark: Bool,
        placement: TooltipPlacement = .cursorTopRight
    ) {
        guard !lines.isEmpty else {
            hide(ownerID: ownerID)
            return
        }
        let sig = "rich|\(isDark)|" + lines.map { "\($0.bold ? 1 : 0):\($0.text)" }.joined(separator: "\n")
        let winW: CGFloat
        let winH: CGFloat

        if panel.isVisible && currentOwnerID == ownerID && lastSignature == sig {
            winW = panel.frame.width
            winH = panel.frame.height
        } else {
            currentOwnerID = ownerID
            lastSignature = sig
            applyPanelChrome(isDark: isDark)

            let defaultColor = primaryTextColor(isDark: isDark)
            let para = NSMutableParagraphStyle()
            para.lineSpacing = 2.5
            para.alignment = .left

            let full = NSMutableAttributedString()
            for (idx, line) in lines.enumerated() {
                if idx > 0 {
                    full.append(NSAttributedString(string: "\n"))
                }
                let font = NSFont.monospacedDigitSystemFont(
                    ofSize: idx == 0 ? 10.6 : 10.2,
                    weight: line.bold ? .semibold : .medium
                )
                full.append(
                    NSAttributedString(
                        string: line.text,
                        attributes: [
                            .font: font,
                            .foregroundColor: line.color ?? defaultColor,
                            .paragraphStyle: para
                        ]
                    )
                )
            }

            label.attributedStringValue = full
            let measured = full.boundingRect(
                with: NSSize(width: 360, height: 500),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            ).size

            let padX: CGFloat = 9.5
            let padY: CGFloat = 6.0
            let textW = ceil(measured.width) + 2
            let textH = ceil(measured.height) + 1
            winW = textW + padX * 2
            winH = textH + padY * 2

            bgView.frame = NSRect(x: 0, y: 0, width: winW, height: winH)
            label.frame = NSRect(x: padX, y: padY, width: textW, height: textH)
            panel.setContentSize(NSSize(width: winW, height: winH))
        }

        positionAndOrderFront(winW: winW, winH: winH, placement: placement)
    }

    private func applyPanelChrome(isDark: Bool) {
        if isDark {
            bgView.layer?.backgroundColor = NSColor(calibratedRed: 0.08, green: 0.12, blue: 0.20, alpha: 0.97).cgColor
            bgView.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        } else {
            bgView.layer?.backgroundColor = NSColor(calibratedWhite: 1.0, alpha: 0.98).cgColor
            bgView.layer?.borderColor = NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.16, alpha: 0.15).cgColor
        }
    }

    private func primaryTextColor(isDark: Bool) -> NSColor {
        isDark
            ? NSColor(calibratedRed: 0.95, green: 0.96, blue: 0.98, alpha: 1.0)
            : NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.16, alpha: 1.0)
    }

    private func positionAndOrderFront(winW: CGFloat, winH: CGFloat, placement: TooltipPlacement) {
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
                originX = round(mouse.x - winW - 10)
            }
            if originX < vf.minX + 6 {
                originX = vf.minX + 6
            }
            if originY + winH > vf.maxY - 4 {
                originY = round(mouse.y - winH - 14)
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
        lastSignature = ""
        if panel.isVisible {
            panel.orderOut(nil)
        }
    }
}
