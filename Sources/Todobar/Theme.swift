import AppKit
import SwiftUI

enum Theme {
    static let ink = color(0x1b1f22, 0xf1f3f2)
    static let soft = color(0x566065, 0xa9b3b4)
    static let panel = color(0xfafaf8, 0x212628)
    static let field = color(0xecedea, 0x2f3638)
    static let hover = color(0xeeefec, 0x2b3133)
    static let line = color(0xdcdeda, 0x3c4446)
    static let accent = color(0xc2361f, 0xff8a6f)
    static let warnBack = color(0xfbe3b8, 0x4d3a12)
    static let warnInk = color(0x4b3200, 0xffe2a6)
    static let toastBack = color(0x23292c, 0xeef0ee)
    static let toastInk = color(0xffffff, 0x1b1f22)
    static let toastAction = color(0xffb09c, 0xa92b16)
    static let good = color(0x2f9e5b, 0x46b873)

    private static func color(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let hex = isDark ? dark : light
            return NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
                green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255, alpha: 1)
        })
    }
}
