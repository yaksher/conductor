import AppKit
import SwiftMath

/// Protect math from Markdown's punctuation rules. In particular, Markdown consumes
/// the slashes in \( ... \) and treats pairs of underscores as emphasis.
struct MarkdownSource {
    struct Formula {
        let literal: String
        let latex: String
        let display: Bool
    }

    let text: String
    private var formulas: [Unicode.Scalar: Formula] = [:]

    init(_ original: String) {
        guard original.contains("$") || original.contains(#"\("#) || original.contains(#"\["#) else {
            text = original
            return
        }
        let bytes = Array(original.utf8)
        let occupied = Set(original.unicodeScalars.filter { (0xE000...0xF8FF).contains($0.value) })
        var marker: UInt32 = 0xE000
        var output = ""
        var copied = 0
        var i = 0
        while i < bytes.count {
            let byte = bytes[i]
            let next = i + 1 < bytes.count ? bytes[i + 1] : 0

            // Skip code spans, fences and unfinished streaming fences.
            if byte == 96 || (byte == 126 && next == 126) {
                let begin = i
                while i < bytes.count, bytes[i] == byte { i += 1 }
                let count = i - begin
                if byte == 126 && count < 3 { continue }
                var cursor = i
                while cursor < bytes.count {
                    guard bytes[cursor] == byte else { cursor += 1; continue }
                    let start = cursor
                    while cursor < bytes.count, bytes[cursor] == byte { cursor += 1 }
                    if cursor - start == count || (count >= 3 && cursor - start > count) {
                        i = cursor
                        break
                    }
                }
                if cursor == bytes.count && count >= 3 { break }
                continue
            }

            let delimiter: [UInt8]
            let display: Bool
            switch (byte, next) {
            case (92, 40): delimiter = [92, 41]; display = false  // \( ... \)
            case (92, 91): delimiter = [92, 93]; display = true   // \[ ... \]
            case (92, _): i += 2; continue                        // escaped \ or $
            case (36, 36): delimiter = [36, 36]; display = true
            case (36, _) where next > 32: delimiter = [36]; display = false
            default: i += 1; continue
            }

            let start = i + delimiter.count
            var end = start
            while end < bytes.count, end - start <= 4096 {
                if bytes[end...].starts(with: delimiter) { break }
                if bytes[end] == 96 || (!display && bytes[end] == 10) { break }
                end += bytes[end] == 92 ? 2 : 1
            }
            // Don't interpret prices like "$5 and $10" as an equation.
            let closed = end > start && end < bytes.count && bytes[end...].starts(with: delimiter)
            if !closed && byte != 92 { i = start; continue }
            if delimiter.count == 1 && (bytes[end - 1] <= 32 ||
                    (end + 1 < bytes.count && (48...57).contains(bytes[end + 1]))) {
                i = start
                continue
            }

            while let scalar = Unicode.Scalar(marker), occupied.contains(scalar) { marker += 1 }
            guard marker <= 0xF8FF, let scalar = Unicode.Scalar(marker) else { break }
            output += String(decoding: bytes[copied..<i], as: UTF8.self)
            output.unicodeScalars.append(scalar)
            // While an equation is arriving, keep the opening backslash
            // literal. Markdown would otherwise eat the unmatched \( or \[.
            let after = closed ? end + delimiter.count : start
            formulas[scalar] = Formula(
                literal: String(decoding: bytes[i..<after], as: UTF8.self),
                latex: String(decoding: bytes[start..<(closed ? end : start)], as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                display: display
            )
            marker += 1
            copied = after
            i = after
        }
        text = copied == 0 ? original : output + String(decoding: bytes[copied...], as: UTF8.self)
    }

    func split(_ string: String, text: (String) -> Void, formula: (Formula) -> Void) {
        guard !formulas.isEmpty else { text(string); return }
        let scalars = string.unicodeScalars
        var start = scalars.startIndex
        for index in scalars.indices {
            guard let expression = formulas[scalars[index]] else { continue }
            if start < index { text(String(scalars[start..<index])) }
            formula(expression)
            start = scalars.index(after: index)
        }
        if start < scalars.endIndex { text(String(scalars[start...])) }
    }

    func restored(_ string: String) -> String {
        guard !formulas.isEmpty else { return string }
        var result = ""
        split(string, text: { result += $0 }, formula: { result += $0.literal })
        return result
    }
}

extension NSAttributedString.Key {
    static let formulaSource = NSAttributedString.Key("Conductor.formulaSource")
}

/// SwiftMath produces a resolution-independent CoreText drawing, with a separate
/// descent for inline baseline placement. Failed or partial input stays selectable.
final class TypesetFormula {
    let image: NSImage
    let descent: CGFloat

    // NSCache synchronizes lookups, insertion and eviction internally.
    nonisolated(unsafe) private static let cache: NSCache<NSString, TypesetFormula> = {
        let cache = NSCache<NSString, TypesetFormula>()
        cache.countLimit = 256
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    private init(image: NSImage, descent: CGFloat) {
        self.image = image
        self.descent = descent
    }

    static func make(_ latex: String, display: Bool, dark: Bool) -> TypesetFormula? {
        guard !latex.isEmpty, latex.utf8.count <= 4096 else { return nil }
        let key = "\(display):\(dark):\(latex)" as NSString
        if let hit = cache.object(forKey: key) { return hit }

        // Bound stack use on deeply nested, potentially incomplete model output.
        var depth = 0
        var commands = 0
        for byte in latex.utf8 {
            if byte == 123 { depth += 1 }
            if byte == 125 { depth = max(0, depth - 1) }
            if byte == 92 { commands += 1 }
            if depth > 32 || commands > 128 { return nil }
        }

        var formula = MathImage(
            latex: latex, fontSize: display ? 19 : 16,
            textColor: NSColor(white: dark ? 0.94 : 0.10, alpha: 1),
            labelMode: display ? .display : .text
        )
        formula.contentInsets = NSEdgeInsets(top: 1, left: 1, bottom: 1, right: 1)
        let (error, image, layout) = formula.asImage()
        guard error == nil, let image, let layout,
              image.size.width > 2, image.size.width < 8192,
              image.size.height > 2, image.size.height < 2048 else { return nil }
        image.accessibilityDescription = latex
        let value = TypesetFormula(image: image, descent: layout.descent + 1)
        cache.setObject(value, forKey: key, cost: Int(image.size.width * image.size.height * 4))
        return value
    }

    func inline(source: String, attributes: [NSAttributedString.Key: Any]) -> NSAttributedString {
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = CGRect(origin: CGPoint(x: 0, y: -descent), size: image.size)
        var style = attributes
        style[.attachment] = attachment
        style[.formulaSource] = source
        style[.toolTip] = source
        return NSAttributedString(string: "\u{FFFC}", attributes: style)
    }
}
