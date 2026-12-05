import AppKit
import Foundation

@MainActor
enum PulseECGIcon {
    struct WavePalette {
        let baseTrack: NSColor
        let trailAccent: NSColor
        let leadAccent: NSColor
        let crestPeak: NSColor
        let railTint: NSColor
    }

    static func wavePalette(for providers: [AIProvider], isDark: Bool) -> WavePalette {
        let hasGPT = providers.contains(.gpt)
        let hasGemini = providers.contains(.gemini) || providers.isEmpty

        if hasGPT && hasGemini {
            if isDark {
                return WavePalette(
                    baseTrack: NSColor(calibratedRed: 0.24, green: 0.78, blue: 0.92, alpha: 0.96),
                    trailAccent: NSColor(calibratedRed: 0.12, green: 0.88, blue: 0.60, alpha: 1.0),
                    leadAccent: NSColor(calibratedRed: 0.58, green: 0.46, blue: 1.00, alpha: 1.0),
                    crestPeak: NSColor.white,
                    railTint: NSColor(calibratedRed: 0.34, green: 0.74, blue: 0.96, alpha: 0.36)
                )
            } else {
                return WavePalette(
                    baseTrack: NSColor(calibratedRed: 0.06, green: 0.44, blue: 0.78, alpha: 0.92),
                    trailAccent: NSColor(calibratedRed: 0.02, green: 0.66, blue: 0.46, alpha: 1.0),
                    leadAccent: NSColor(calibratedRed: 0.42, green: 0.32, blue: 0.96, alpha: 1.0),
                    crestPeak: NSColor(calibratedRed: 0.82, green: 0.96, blue: 1.00, alpha: 1.0),
                    railTint: NSColor(calibratedRed: 0.06, green: 0.44, blue: 0.78, alpha: 0.26)
                )
            }
        } else if hasGPT {
            // D: Saturated vivid emerald-jade base digits + mint glow & pure white slider
            if isDark {
                return WavePalette(
                    baseTrack: NSColor(calibratedRed: 0.08, green: 0.84, blue: 0.56, alpha: 0.96),
                    trailAccent: NSColor(calibratedRed: 0.16, green: 0.93, blue: 0.64, alpha: 1.0),
                    leadAccent: NSColor(calibratedRed: 0.46, green: 0.98, blue: 0.78, alpha: 1.0),
                    crestPeak: NSColor.white,
                    railTint: NSColor(calibratedRed: 0.10, green: 0.84, blue: 0.56, alpha: 0.36)
                )
            } else {
                return WavePalette(
                    baseTrack: NSColor(calibratedRed: 0.02, green: 0.56, blue: 0.37, alpha: 0.92),
                    trailAccent: NSColor(calibratedRed: 0.04, green: 0.72, blue: 0.48, alpha: 1.0),
                    leadAccent: NSColor(calibratedRed: 0.14, green: 0.86, blue: 0.60, alpha: 1.0),
                    crestPeak: NSColor(calibratedRed: 0.82, green: 1.00, blue: 0.92, alpha: 1.0),
                    railTint: NSColor(calibratedRed: 0.02, green: 0.56, blue: 0.37, alpha: 0.26)
                )
            }
        } else {
            // B: Saturated Gemini indigo-violet base digits (distinct from teal wallpaper & white slider) + aurora & white slider
            if isDark {
                return WavePalette(
                    baseTrack: NSColor(calibratedRed: 0.52, green: 0.45, blue: 1.00, alpha: 0.96),
                    trailAccent: NSColor(calibratedRed: 0.68, green: 0.48, blue: 1.00, alpha: 1.0),
                    leadAccent: NSColor(calibratedRed: 0.32, green: 0.78, blue: 1.00, alpha: 1.0),
                    crestPeak: NSColor.white,
                    railTint: NSColor(calibratedRed: 0.54, green: 0.48, blue: 1.00, alpha: 0.38)
                )
            } else {
                return WavePalette(
                    baseTrack: NSColor(calibratedRed: 0.28, green: 0.24, blue: 0.88, alpha: 0.92),
                    trailAccent: NSColor(calibratedRed: 0.48, green: 0.30, blue: 0.96, alpha: 1.0),
                    leadAccent: NSColor(calibratedRed: 0.10, green: 0.58, blue: 1.00, alpha: 1.0),
                    crestPeak: NSColor(calibratedRed: 0.86, green: 0.94, blue: 1.00, alpha: 1.0),
                    railTint: NSColor(calibratedRed: 0.28, green: 0.24, blue: 0.88, alpha: 0.26)
                )
            }
        }
    }

    /// Pre-renders 2x Retina frames with saturated brand base digits + aurora & pure white slider + synchronized bar.
    static func renderRunningBadgeFrames(
        text: String,
        width: CGFloat,
        height: CGFloat = 20.0,
        providers: [AIProvider],
        isDark: Bool,
        frameCount: Int = 24
    ) -> [NSImage] {
        let palette = wavePalette(for: providers, isDark: isDark)
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
        let textSize = (text as NSString).size(withAttributes: [.font: font])
        let textOrigin = NSPoint(
            x: (width - textSize.width) * 0.5,
            y: (height - textSize.height) * 0.5
        )
        let size = NSSize(width: width, height: height)
        let scale: CGFloat = 2.0
        let pxW = max(1, Int(ceil(width * scale)))
        let pxH = max(1, Int(ceil(height * scale)))
        let cs = CGColorSpaceCreateDeviceRGB()

        let waveW = max(15.0, width * 0.46)
        let travel = width + waveW + 4.0

        let textGradColors: [CGColor] = [
            palette.baseTrack.cgColor,
            palette.trailAccent.cgColor,
            palette.leadAccent.cgColor,
            palette.crestPeak.cgColor,
            palette.baseTrack.cgColor
        ]
        let textGradLocs: [CGFloat] = [0.00, 0.34, 0.64, 0.84, 1.00]
        let textGrad = CGGradient(colorsSpace: cs, colors: textGradColors as CFArray, locations: textGradLocs)

        let barGradColors: [CGColor] = [
            palette.trailAccent.withAlphaComponent(0.0).cgColor,
            palette.trailAccent.withAlphaComponent(0.92).cgColor,
            palette.leadAccent.withAlphaComponent(0.98).cgColor,
            palette.crestPeak.withAlphaComponent(1.0).cgColor,
            palette.crestPeak.withAlphaComponent(0.0).cgColor
        ]
        let barGradLocs: [CGFloat] = [0.00, 0.40, 0.72, 0.88, 1.00]
        let barGrad = CGGradient(colorsSpace: cs, colors: barGradColors as CFArray, locations: barGradLocs)

        let barH: CGFloat = 1.9
        let barY: CGFloat = 0.85
        let barRect = CGRect(x: 0.5, y: barY, width: max(2.0, width - 1.0), height: barH)
        let barRadius = barH * 0.5
        let barClip = CGPath(roundedRect: barRect, cornerWidth: barRadius, cornerHeight: barRadius, transform: nil)
        let railColor = palette.railTint.cgColor

        var frames: [NSImage] = []
        frames.reserveCapacity(frameCount)

        for i in 0..<frameCount {
            let phase = Double(i) / Double(frameCount)
            let headX = -2.0 + CGFloat(phase) * travel
            let tailX = headX - waveW

            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pxW,
                pixelsHigh: pxH,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ) else {
                frames.append(NSImage(size: size))
                continue
            }
            rep.size = size

            NSGraphicsContext.saveGraphicsState()
            if let nsCtx = NSGraphicsContext(bitmapImageRep: rep) {
                NSGraphicsContext.current = nsCtx
                nsCtx.shouldAntialias = true
                let cg = nsCtx.cgContext

                cg.saveGState()
                cg.beginTransparencyLayer(auxiliaryInfo: nil)
                (text as NSString).draw(
                    at: textOrigin,
                    withAttributes: [
                        .font: font,
                        .foregroundColor: NSColor.white
                    ]
                )
                if let textGrad {
                    cg.setBlendMode(.sourceIn)
                    cg.drawLinearGradient(
                        textGrad,
                        start: CGPoint(x: tailX, y: 0),
                        end: CGPoint(x: headX, y: 0),
                        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
                    )
                }
                cg.endTransparencyLayer()
                cg.restoreGState()

                cg.saveGState()
                cg.addPath(barClip)
                cg.clip()
                cg.setFillColor(railColor)
                cg.fill(barRect)
                if let barGrad {
                    cg.drawLinearGradient(
                        barGrad,
                        start: CGPoint(x: tailX, y: 0),
                        end: CGPoint(x: headX, y: 0),
                        options: []
                    )
                }
                cg.restoreGState()
            }
            NSGraphicsContext.restoreGraphicsState()

            let img = NSImage(size: size)
            img.addRepresentation(rep)
            img.isTemplate = false
            frames.append(img)
        }

        return frames
    }
}
