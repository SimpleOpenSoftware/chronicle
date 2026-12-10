import SwiftUI
import UIKit

/// Chronicle "Espresso" adaptive Light/Dark color tokens matching `chronicle-espresso-preset.js`.
enum ChronicleTheme {
    /// Warm parchment (Light `#F2ECE2`) / Deep espresso (Dark `#120D0A`)
    static let canvas = Color(adaptiveLight: 0xF2ECE2, dark: 0x120D0A)

    /// Elevated card surface: Warm ivory (Light `#FFFDF8`) / Espresso 800 (Dark `#211B15`)
    static let card = Color(adaptiveLight: 0xFFFDF8, dark: 0x211B15)

    /// Secondary elevated card/chip surface: Espresso 50 (Light `#F7F3EA`) / Espresso 700 (Dark `#2C251D`)
    static let cardElevated = Color(adaptiveLight: 0xF7F3EA, dark: 0x2C251D)

    /// Brand terracotta accent: Light `#C2551F` / Dark `#E07856`
    static let accent = Color(adaptiveLight: 0xC2551F, dark: 0xE07856)

    /// Forest green success: Light `#3F6B47` / Dark `#6F9A5F`
    static let success = Color(adaptiveLight: 0x3F6B47, dark: 0x6F9A5F)

    /// Warm amber warning: Light `#D99521` / Dark `#E6AD3F`
    static let warning = Color(adaptiveLight: 0xD99521, dark: 0xE6AD3F)

    /// Brick red danger: Light `#C53A2B` / Dark `#E8735F`
    static let danger = Color(adaptiveLight: 0xC53A2B, dark: 0xE8735F)

    /// Muted warm neutral text/icon: Light `#6B5F4F` / Dark `#B5A791`
    static let muted = Color(adaptiveLight: 0x6B5F4F, dark: 0xB5A791)
}

private extension Color {
    init(adaptiveLight lightHex: UInt32, dark darkHex: UInt32) {
        self.init(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? darkHex : lightHex
            let r = CGFloat((hex >> 16) & 0xFF) / 255.0
            let g = CGFloat((hex >> 8) & 0xFF) / 255.0
            let b = CGFloat(hex & 0xFF) / 255.0
            return UIColor(red: r, green: g, blue: b, alpha: 1.0)
        })
    }
}
