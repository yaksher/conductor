import AppKit
import Metal

extension NSAppearance {
    var isDark: Bool { bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
}

/// Carry both sRGB values through cached scene data. Resolve only when painting,
/// so native editors and Metal chrome follow the same appearance.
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

    static let background = MetalColor(0xffffff, 0x121418)
    static let panel = MetalColor(0xf1f4f8, 0x171a21)
    static let message = MetalColor(0xe9eef5, 0x2b303a)
    static let border = MetalColor(0xb3bfcd, 0x414b58)
    static let segment = MetalColor(0xffffff, 0x354052)
    static let selection = MetalColor(0xdce5ee, 0x2b343f)
    static let controlHover = MetalColor(0xe4ebf2, 0x323b49)
    static let brandSurface = MetalColor(0xddf5ed, 0x1c3935)
    static let success = MetalColor(0x116f48, 0x4cba84)
    static let warn = MetalColor(0x915000, 0xe7a33d)
    static let trouble = MetalColor(0xad352d, 0xff9587)
    static let raised = MetalColor(0xffffff, 0x242933)
    static let hover = MetalColor(0x005e46, 0x98f2d3)
    static let warningSurface = MetalColor(0xfff5e6, 0x352f27)
    static let highlight = MetalColor(0xbad7ff, 0x355677)
    static let dim = MetalColor(0x66a99b, 0x448277)
    static let waveDetail = MetalColor(0x5376b5, 0x9ab6ff)
    static let disabled = MetalColor(0x818b98, 0x555961)
    static let white = MetalColor(0xffffff, 0xffffff)
}

let ink = MetalColor(0x19212d, 0xedf0f6)
let muted = MetalColor(0x526071, 0x969fac)
let faint = MetalColor(0x617080, 0x798596)
let accent = MetalColor(0x007253, 0x73e5c2)
let dark = MetalColor(0xffffff, 0x102420)
let backplate = MetalColor(0xf4f6f9, 0x1b2029)
let line = MetalColor(0xcbd2dc, 0x303641)
