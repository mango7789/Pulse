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

/// Pure CoreGraphics/AppKit single-line-per-row tooltip canvas.
/// Uses direct `NSAttributedString.draw(at:)` instead of `NSTextFieldCell` so lines can NEVER soft-wrap or clip.
private final class TooltipCanvasView: NSView {
    override var isFlipped: Bool { true }

    var fillColor: NSColor = .white
    var strokeColor: NSColor = .separatorColor
    var preparedLines: [(attr: NSAttributedString, origin: NSPoint)] = []

    override func draw(_ dirtyRect: NSRect) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        let outer = bounds
        guard outer.width > 2, outer.height > 2 else { return }

        let fillPath = CGPath(roundedRect: outer, cornerWidth: 7.5, cornerHeight: 7.5, transform: nil)
        cg.setFillColor(fillColor.cgColor)
        cg.addPath(fillPath)
        cg.fillPath()

        let strokeRect = outer.insetBy(dx: 0.5, dy: 0.5)
        let strokePath = CGPath(roundedRect: strokeRect, cornerWidth: 7.0, cornerHeight: 7.0, transform: nil)
        cg.setStrokeColor(strokeColor.cgColor)
        cg.setLineWidth(1.0)
        cg.addPath(strokePath)
        cg.strokePath()

        for item in preparedLines {
            item.attr.draw(at: item.origin)
        }
    }
}

/// Lightweight pure-AppKit borderless tooltip panel, unclipped by `NSPopover` bounds and guaranteed zero line-wrap.
@MainActor
final class FloatingTooltip {
    static let shared = FloatingTooltip()

    private var panel: NSPanel?
    private var canvasView: TooltipCanvasView?
    private var currentOwnerID: String?
    private var lastSignature: String = ""

    private init() {}

    private func ensurePanel() -> (NSPanel, TooltipCanvasView) {
        if let p = panel, let cv = canvasView {
            return (p, cv)
        }
        let cv = TooltipCanvasView(frame: .zero)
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
        p.contentView = cv

        self.panel = p
        self.canvasView = cv
        return (p, cv)
    }

    func show(
        _ text: String,
        ownerID: String,
        isDark: Bool,
        placement: TooltipPlacement = .cursorTopRight
    ) {
        let parts = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .newlines) }
            .filter { !$0.isEmpty }

        let lines = parts.enumerated().map { idx, str in
            TooltipDetailLine(str, bold: parts.count > 1 && idx == 0)
        }
        showLines(lines, ownerID: ownerID, isDark: isDark, placement: placement)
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

        let sanitizedLines: [TooltipDetailLine] = lines.map { line in
            let singleLine = line.text
                .replacingOccurrences(of: "\r\n", with: " · ")
                .replacingOccurrences(of: "\n", with: " · ")
                .replacingOccurrences(of: "\r", with: " · ")
            return TooltipDetailLine(singleLine, color: line.color, bold: line.bold)
        }

        let (activePanel, activeCanvas) = ensurePanel()
        let sig = "v2|\(isDark)|" + sanitizedLines.map { "\($0.bold ? 1 : 0):\($0.text)" }.joined(separator: "\n")
        let winW: CGFloat
        let winH: CGFloat

        if activePanel.isVisible && currentOwnerID == ownerID && lastSignature == sig {
            winW = activePanel.frame.width
            winH = activePanel.frame.height
        } else {
            currentOwnerID = ownerID
            lastSignature = sig
            applyPanelChrome(canvasView: activeCanvas, isDark: isDark)

            let defaultColor = primaryTextColor(isDark: isDark)
            let padX: CGFloat = 10.0
            let padY: CGFloat = 6.5
            let lineGap: CGFloat = 3.0

            var maxLineW: CGFloat = 0
            var curY: CGFloat = padY
            var prepared: [(attr: NSAttributedString, origin: NSPoint)] = []
            prepared.reserveCapacity(sanitizedLines.count)

            for (idx, line) in sanitizedLines.enumerated() {
                if idx > 0 {
                    curY += lineGap
                }
                let fontSize: CGFloat = (sanitizedLines.count > 1 && idx == 0) ? 10.6 : 10.3
                let font = NSFont.monospacedDigitSystemFont(
                    ofSize: fontSize,
                    weight: line.bold ? .semibold : .medium
                )
                let attr = NSAttributedString(
                    string: line.text,
                    attributes: [
                        .font: font,
                        .foregroundColor: line.color ?? defaultColor
                    ]
                )
                let sz = attr.size()
                maxLineW = max(maxLineW, ceil(sz.width))
                prepared.append((attr, NSPoint(x: padX, y: round(curY))))
                curY += ceil(sz.height)
            }

            winW = maxLineW + padX * 2
            winH = curY + padY

            activeCanvas.preparedLines = prepared
            activeCanvas.frame = NSRect(x: 0, y: 0, width: winW, height: winH)
            activePanel.setContentSize(NSSize(width: winW, height: winH))
            activeCanvas.needsDisplay = true
        }

        positionAndOrderFront(panel: activePanel, winW: winW, winH: winH, placement: placement)
    }

    private func applyPanelChrome(canvasView: TooltipCanvasView, isDark: Bool) {
        if isDark {
            canvasView.fillColor = NSColor(calibratedRed: 0.08, green: 0.12, blue: 0.20, alpha: 0.97)
            canvasView.strokeColor = NSColor.white.withAlphaComponent(0.18)
        } else {
            canvasView.fillColor = NSColor(calibratedWhite: 1.0, alpha: 0.98)
            canvasView.strokeColor = NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.16, alpha: 0.15)
        }
    }

    private func primaryTextColor(isDark: Bool) -> NSColor {
        isDark
            ? NSColor(calibratedRed: 0.95, green: 0.96, blue: 0.98, alpha: 1.0)
            : NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.16, alpha: 1.0)
    }

    private func positionAndOrderFront(panel: NSPanel, winW: CGFloat, winH: CGFloat, placement: TooltipPlacement) {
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
        if let p = panel, p.isVisible {
            p.orderOut(nil)
        }
    }

    func releaseIdleResources() {
        hide()
        canvasView?.preparedLines.removeAll(keepingCapacity: false)
        panel?.contentView = nil
        panel?.close()
        panel = nil
        canvasView = nil
    }
}
