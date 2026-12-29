import AppKit
import Metal

extension NSAppearance {
    var isDark: Bool { bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
}

/// Carry both sRGB values through cached scene data. Resolve only when painting,
/// matching the roles in ConductorKit/Design.swift without linking SwiftUI.
struct MetalColor: Equatable, Sendable {
    let day, night: Int
    init(_ day: Int, _ night: Int) { self.day = day; self.night = night }

    func rgb(dark: Bool) -> Int { dark ? night : day }

    func clearColor(dark: Bool) -> MTLClearColor {
        let value = rgb(dark: dark)
        return MTLClearColorMake(Double(value >> 16)/255, Double(value >> 8 & 255)/255, Double(value & 255)/255, 1)
    }

    var native: NSColor {
        NSColor(name: nil) { appearance in
            let color = clearColor(dark: appearance.isDark)
            return NSColor(srgbRed: color.red, green: color.green, blue: color.blue, alpha: 1)
        }
    }

    static let background = MetalColor(0xffffff, 0x232325)
    static let panel = MetalColor(0xf5f5f6, 0x1c1c1e)
    static let message = MetalColor(0xeaf3ff, 0x26364a)
    static let border = MetalColor(0xd6d6dc, 0x47474d)
    static let segment = MetalColor(0xffffff, 0x58585c)
    static let selection = MetalColor(0xe5e6e9, 0x343438)
    static let brandSurface = MetalColor(0xeef0ff, 0x33374c)
    static let success = MetalColor(0x178657, 0x6ad3a1)
    static let warn = MetalColor(0xb86a08, 0xeeb767)
    static let trouble = MetalColor(0xc13a34, 0xff9489)
    static let raised = MetalColor(0xffffff, 0x2b2b2e)
    static let hover = MetalColor(0x394fc8, 0xc4cbff)
    static let warningSurface = MetalColor(0xfff5e6, 0x352f27)
    static let highlight = MetalColor(0xbad7ff, 0x355677)
    static let dim = MetalColor(0x8997e0, 0x717bad)
    static let disabled = MetalColor(0x81838a, 0x555961)
    static let white = MetalColor(0xffffff, 0xffffff)
}

let ink = MetalColor(0x202124, 0xeeeef0)
let muted = MetalColor(0x6b6d74, 0xbabac1)
let faint = MetalColor(0x81838a, 0x9d9da5)
let accent = MetalColor(0x455de5, 0xacb5fa)
let dark = MetalColor(0xffffff, 0x202124)
let backplate = MetalColor(0xf8f8fa, 0x2a2a2d)
let line = MetalColor(0xe4e4e7, 0x38383c)
