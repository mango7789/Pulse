import AppKit
import Foundation

@MainActor
enum PulseECGIcon {
    struct WavePalette {
        let baseTrack: NSColor
        let midGlow: NSColor
        let crestPeak: NSColor
    }

    static func wavePalette(for providers: [AIProvider], isDark: Bool) -> WavePalette {
        let hasGPT = providers.contains(.gpt)
        let hasGemini = providers.contains(.gemini) || providers.isEmpty

        if hasGPT && hasGemini {
            // Blended GPT Emerald -> Gemini Violet slider (no white bleach)
            if isDark {
                return WavePalette(
                    baseTrack: NSColor(calibratedRed: 0.30, green: 0.56, blue: 0.78, alpha: 0.72),
                    midGlow: NSColor(calibratedRed: 0.16, green: 0.88, blue: 0.62, alpha: 1.0),
                    crestPeak: NSColor(calibratedRed: 0.76, green: 0.58, blue: 1.00, alpha: 1.0)
                )
            } else {
                return WavePalette(
                    baseTrack: NSColor(calibratedRed: 0.16, green: 0.36, blue: 0.62, alpha: 0.52),
                    midGlow: NSColor(calibratedRed: 0.02, green: 0.62, blue: 0.43, alpha: 1.0),
                    crestPeak: NSColor(calibratedRed: 0.54, green: 0.34, blue: 0.96, alpha: 1.0)
                )
            }
        } else if hasGPT {
            // Pure Emerald Green monochrome wave: calm jade base -> vivid neon mint-emerald crest (no white, no blue)
            if isDark {
                return WavePalette(
                    baseTrack: NSColor(calibratedRed: 0.08, green: 0.66, blue: 0.45, alpha: 0.68),
                    midGlow: NSColor(calibratedRed: 0.14, green: 0.86, blue: 0.58, alpha: 0.96),
                    crestPeak: NSColor(calibratedRed: 0.38, green: 0.99, blue: 0.72, alpha: 1.0)
                )
            } else {
                return WavePalette(
                    baseTrack: NSColor(calibratedRed: 0.03, green: 0.48, blue: 0.33, alpha: 0.46),
                    midGlow: NSColor(calibratedRed: 0.02, green: 0.62, blue: 0.42, alpha: 0.88),
                    crestPeak: NSColor(calibratedRed: 0.02, green: 0.74, blue: 0.49, alpha: 1.0)
                )
            }
        } else {
            // Pure Violet Purple monochrome wave: calm royal-violet base -> luminous neon-lavender crest (no blue, no white)
            if isDark {
                return WavePalette(
                    baseTrack: NSColor(calibratedRed: 0.54, green: 0.40, blue: 0.94, alpha: 0.70),
                    midGlow: NSColor(calibratedRed: 0.68, green: 0.52, blue: 0.99, alpha: 0.96),
                    crestPeak: NSColor(calibratedRed: 0.85, green: 0.70, blue: 1.00, alpha: 1.0)
                )
            } else {
                return WavePalette(
                    baseTrack: NSColor(calibratedRed: 0.44, green: 0.26, blue: 0.86, alpha: 0.46),
                    midGlow: NSColor(calibratedRed: 0.52, green: 0.32, blue: 0.94, alpha: 0.88),
                    crestPeak: NSColor(calibratedRed: 0.60, green: 0.36, blue: 0.98, alpha: 1.0)
                )
            }
        }
    }

    /// Pre-renders lightweight 2x Retina CGImage frames (zero NSImage/NSControl overhead) for CALayer.contents.
    static func renderRunningBadgeFrames(
        text: String,
        width: CGFloat,
        height: CGFloat = 20.0,
        providers: [AIProvider],
        isDark: Bool,
        frameCount: Int = 14
    ) -> [CGImage] {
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

        let waveW = max(16.0, width * 0.50)
        let travel = width + waveW + 4.0

        let textGradColors: [CGColor] = [
            palette.baseTrack.cgColor,
            palette.midGlow.cgColor,
            palette.crestPeak.cgColor,
            palette.midGlow.cgColor,
            palette.baseTrack.cgColor
        ]
        let textGradLocs: [CGFloat] = [0.00, 0.38, 0.74, 0.91, 1.00]
        let textGrad = CGGradient(colorsSpace: cs, colors: textGradColors as CFArray, locations: textGradLocs)

        var frames: [CGImage] = []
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
            }
            NSGraphicsContext.restoreGraphicsState()

            if let cgImg = rep.cgImage {
                frames.append(cgImg)
            }
        }

        return frames
    }
}
