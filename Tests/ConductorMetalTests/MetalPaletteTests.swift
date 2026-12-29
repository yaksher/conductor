import XCTest
@testable import ConductorMetal

final class MetalPaletteTests: XCTestCase {
    func testOriginalMetalColors() {
        let roles: [(MetalColor, Int)] = [
            (.background, 0x121418), (.panel, 0x171a21), (.raised, 0x242933),
            (.selection, 0x2b343f), (.segment, 0x354052), (.message, 0x2b303a),
            (.controlHover, 0x323b49), (.hover, 0x98f2d3), (backplate, 0x1b2029),
            (line, 0x303641), (ink, 0xedf0f6), (muted, 0x969fac), (faint, 0x798596),
            (accent, 0x73e5c2), (dark, 0x102420)
        ]
        for (color, expected) in roles {
            XCTAssertEqual(color.rgb(dark: true), expected)
        }
    }

    func testTextContrast() {
        for night in [false, true] {
            func luminance(_ color: MetalColor) -> Double {
                let rgb = color.clearColor(dark: night)
                func linear(_ value: Double) -> Double {
                    value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
                }
                return 0.2126 * linear(rgb.red) + 0.7152 * linear(rgb.green) + 0.0722 * linear(rgb.blue)
            }
            func check(_ text: MetalColor, _ fill: MetalColor) {
                let a = luminance(text), b = luminance(fill)
                let ratio = (max(a, b) + 0.05) / (min(a, b) + 0.05)
                XCTAssertGreaterThanOrEqual(ratio, 4.5, "text \(text), fill \(fill), night \(night)")
            }
            for fill in [MetalColor.background, .panel, .message, .raised, backplate] {
                check(ink, fill)
                check(muted, fill)
                check(accent, fill)
            }
            check(dark, accent)
            check(dark, .hover)
            check(.warn, .warningSurface)
        }
    }
}
