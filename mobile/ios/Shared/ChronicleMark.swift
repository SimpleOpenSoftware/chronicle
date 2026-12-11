import SwiftUI

/// Chronicle A1 (Akhet Classic) brand mark rendered natively on its exact 24×24 vector grid.
/// Shared by both the main iOS app and `ChronicleShareExtension`.
struct ChronicleMark: View {
    enum Style: Equatable {
        /// Adaptive Carbon / Tally surface colors:
        /// - Dark surface:  pylons `#f4f1ea`, plinth `#86837c`, orb `#ea5418`
        /// - Light surface: pylons `#151413`, plinth `#7d7a73`, orb `#d94423`
        case adaptive
        /// Idle monochrome / tinted glyph (`orb r = 2.55`)
        case monochrome(Color = .primary)
        /// Active recording glyph: monochrome pylons/plinth + `#FF3B30` orb (`r = 2.65`)
        case recording(base: Color = .primary)
    }

    var style: Style = .adaptive

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Canvas { context, size in
            let side = min(size.width, size.height)
            let scale = side / 24.0
            let dx = (size.width - side) / 2.0
            let dy = (size.height - side) / 2.0

            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: dx + x * scale, y: dy + y * scale)
            }

            let palette = resolvedPalette

            // Orb (cx=12, cy=5.35)
            let orbRadius = palette.orbRadius * scale
            let orbCenter = pt(12, 5.35)
            let orbRect = CGRect(
                x: orbCenter.x - orbRadius,
                y: orbCenter.y - orbRadius,
                width: orbRadius * 2,
                height: orbRadius * 2
            )
            context.fill(Path(ellipseIn: orbRect), with: .color(palette.orb))

            // Left pylon
            var leftPylon = Path()
            leftPylon.move(to: pt(4.65, 6.4))
            leftPylon.addLine(to: pt(6.55, 6.4))
            leftPylon.addCurve(to: pt(7.7, 6.98), control1: pt(7.0, 6.4), control2: pt(7.42, 6.62))
            leftPylon.addLine(to: pt(10.95, 11.15))
            leftPylon.addLine(to: pt(10.95, 16.95))
            leftPylon.addLine(to: pt(3.15, 16.95))
            leftPylon.addLine(to: pt(4.12, 6.92))
            leftPylon.addCurve(to: pt(4.65, 6.4), control1: pt(4.16, 6.62), control2: pt(4.38, 6.4))
            leftPylon.closeSubpath()
            context.fill(leftPylon, with: .color(palette.pylons))

            // Right pylon
            var rightPylon = Path()
            rightPylon.move(to: pt(19.35, 6.4))
            rightPylon.addLine(to: pt(17.45, 6.4))
            rightPylon.addCurve(to: pt(16.3, 6.98), control1: pt(17.0, 6.4), control2: pt(16.58, 6.62))
            rightPylon.addLine(to: pt(13.05, 11.15))
            rightPylon.addLine(to: pt(13.05, 16.95))
            rightPylon.addLine(to: pt(20.85, 16.95))
            rightPylon.addLine(to: pt(19.88, 6.92))
            rightPylon.addCurve(to: pt(19.35, 6.4), control1: pt(19.84, 6.62), control2: pt(19.62, 6.4))
            rightPylon.closeSubpath()
            context.fill(rightPylon, with: .color(palette.pylons))

            // Plinth (x=2.7, y=18.6, w=18.6, h=2.55, rx=1.05)
            let plinthRect = CGRect(
                x: dx + 2.7 * scale,
                y: dy + 18.6 * scale,
                width: 18.6 * scale,
                height: 2.55 * scale
            )
            let plinthPath = Path(roundedRect: plinthRect, cornerRadius: 1.05 * scale)
            context.fill(plinthPath, with: .color(palette.plinth))
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }

    private struct Palette {
        let pylons: Color
        let plinth: Color
        let orb: Color
        let orbRadius: CGFloat
    }

    private var resolvedPalette: Palette {
        switch style {
        case .adaptive:
            if colorScheme == .dark {
                return Palette(
                    pylons: Color(hex: 0xF4F1EA),
                    plinth: Color(hex: 0x86837C),
                    orb: Color(hex: 0xEA5418),
                    orbRadius: 2.65
                )
            } else {
                return Palette(
                    pylons: Color(hex: 0x151413),
                    plinth: Color(hex: 0x7D7A73),
                    orb: Color(hex: 0xD94423),
                    orbRadius: 2.65
                )
            }
        case .monochrome(let tint):
            return Palette(
                pylons: tint,
                plinth: tint,
                orb: tint,
                orbRadius: 2.55
            )
        case .recording(let base):
            return Palette(
                pylons: base,
                plinth: base,
                orb: Color(hex: 0xFF3B30),
                orbRadius: 2.65
            )
        }
    }
}

private extension Color {
    init(hex: UInt32) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}
