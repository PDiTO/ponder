import AppKit
import SwiftUI

enum MenuBarVisualState: Equatable {
    case idle
    case recording
    case transcribing
    case warning
}

enum MenuBarIcon {
    /// Renders the neon-3 "Tactile Keycap" icon as a crisp vector macOS template NSImage.
    static func image(for state: MenuBarVisualState) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: true) { rect in
            let scale = rect.width / 24.0
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.saveGState()
            ctx.scaleBy(x: scale, y: scale)
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)

            let color = NSColor.labelColor.cgColor
            let frameRect = CGRect(x: 3, y: 3, width: 18, height: 18)
            let framePath = CGPath(roundedRect: frameRect, cornerWidth: 4.5, cornerHeight: 4.5, transform: nil)

            let bars: [CGRect] = [
                CGRect(x: 7.4, y: 9.2, width: 2.1, height: 5.6),
                CGRect(x: 10.95, y: 6.8, width: 2.1, height: 10.4),
                CGRect(x: 14.5, y: 8.4, width: 2.1, height: 7.2),
            ]

            switch state {
            case .idle:
                ctx.setStrokeColor(color)
                ctx.setLineWidth(1.9)
                ctx.addPath(framePath)
                ctx.strokePath()

                ctx.setFillColor(color)
                for b in bars {
                    ctx.addPath(CGPath(roundedRect: b, cornerWidth: 1.05, cornerHeight: 1.05, transform: nil))
                }
                ctx.fillPath()

            case .recording:
                // Inverted filled keycap with cut-out soundbars while actively listening.
                ctx.beginTransparencyLayer(auxiliaryInfo: nil)
                ctx.setFillColor(color)
                ctx.addPath(framePath)
                ctx.fillPath()

                ctx.setBlendMode(.clear)
                for b in bars {
                    ctx.addPath(CGPath(roundedRect: b, cornerWidth: 1.05, cornerHeight: 1.05, transform: nil))
                }
                ctx.fillPath()
                ctx.endTransparencyLayer()

            case .transcribing:
                ctx.setStrokeColor(color)
                ctx.setLineWidth(1.9)
                ctx.addPath(framePath)
                ctx.strokePath()

                ctx.setFillColor(color)
                for cx in [7.8, 12.0, 16.2] as [CGFloat] {
                    ctx.fillEllipse(in: CGRect(x: cx - 1.35, y: 12.0 - 1.35, width: 2.7, height: 2.7))
                }

            case .warning:
                ctx.setStrokeColor(color)
                ctx.setLineWidth(1.9)
                ctx.addPath(framePath)
                ctx.strokePath()

                // Exclamation mark inside the keycap.
                ctx.setFillColor(color)
                ctx.addPath(CGPath(roundedRect: CGRect(x: 10.95, y: 6.8, width: 2.1, height: 6.4), cornerWidth: 1.05, cornerHeight: 1.05, transform: nil))
                ctx.fillPath()
                ctx.fillEllipse(in: CGRect(x: 10.85, y: 14.7, width: 2.3, height: 2.3))
            }

            ctx.restoreGState()
            return true
        }
        img.isTemplate = true
        return img
    }
}
