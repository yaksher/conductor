import AppKit

/// A lexical pass over original UTF-16 ranges. Never rewrite code or change its layout.
enum CodeStyle {
    private struct Grammar {
        let tokens: NSRegularExpression
        let keywords: Set<String>

        init(_ keywords: String, comment: String, quotes: String, number: String = #"\b\d+(?:\.\d+)?(?:[eE][+-]?\d+)?\b"#) {
            self.keywords = Set(keywords.split(separator: " ").map(String.init))
            // Each alternative consumes the whole token, including unfinished strings/comments.
            tokens = try! NSRegularExpression(pattern:
                "(\(comment))|(\(quotes))|(\(number))|" + #"\b([a-zA-Z_]\w*)\b"#)
        }
    }

    private static let grammars: [String: Grammar] = {
        let slash = #"//[^\r\n]*|/\*[\s\S]*?(?:\*/|\z)"#
        let hash = #"#[^\r\n]*"#
        let double = #""(?:\\.|[^"\\\r\n])*"?"#
        let both = double + #"|'(?:\\.|[^'\\\r\n])*'?"#
        let script = both + #"|`(?:\\[\s\S]|[^`\\])*`?"#
        let js = "async await break case catch class const continue debugger default delete do else export extends false finally for from function get if import in instanceof let new null of return set static super switch this throw true try typeof undefined var void while with yield"
        let groups: [([String], Grammar)] = [
            (["swift"], Grammar("actor as associatedtype async await break case catch class continue default defer do else enum extension false fileprivate final for func guard if import in init inout internal is lazy let mutating nil nonisolated open override private protocol public repeat return self Self some static struct subscript super switch throw throws true try typealias var where while", comment: slash, quotes: double)),
            (["py", "python", "python3", "py3"], Grammar("and as assert async await break class continue def del elif else except False finally for from global if import in is lambda match case None nonlocal not or pass raise return True try while with yield", comment: hash, quotes: #""""[\s\S]*?(?:"""|\z)|'''[\s\S]*?(?:'''|\z)|"# + both)),
            (["js", "javascript", "jsx", "mjs", "cjs", "node"], Grammar(js, comment: slash, quotes: script)),
            (["ts", "typescript", "tsx"], Grammar(js + " abstract any as boolean declare enum implements infer interface keyof namespace never number private protected public readonly satisfies string type unknown", comment: slash, quotes: script)),
            (["json"], Grammar("false null true", comment: #"(?!)"#, quotes: double,
                               number: #"-?\b\d+(?:\.\d+)?(?:[eE][+-]?\d+)?\b"#)),
            (["sh", "shell", "bash", "zsh", "fish"], Grammar("break case cd continue do done echo elif else end esac exit export fi for function if in local printf read return set source then unset until while", comment: #"(?<!\S)#[^\r\n]*"#, quotes: both))
        ]
        return Dictionary(uniqueKeysWithValues: groups.flatMap { aliases, grammar in
            aliases.map { ($0, grammar) }
        })
    }()

    private static let light: [NSColor] = [
        .secondaryLabelColor, .init(srgbRed: 0.12, green: 0.45, blue: 0.32, alpha: 1),
        .init(srgbRed: 0.13, green: 0.34, blue: 0.72, alpha: 1),
        .init(srgbRed: 0.48, green: 0.20, blue: 0.68, alpha: 1)
    ]
    private static let darkColors: [NSColor] = [
        .secondaryLabelColor, .init(srgbRed: 0.58, green: 0.85, blue: 0.69, alpha: 1),
        .init(srgbRed: 0.66, green: 0.78, blue: 1, alpha: 1),
        .init(srgbRed: 0.86, green: 0.68, blue: 1, alpha: 1)
    ]
    private static let adaptive = light.indices.map { index -> NSColor in
        if index == 0 { return .secondaryLabelColor }
        return NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? darkColors[index] : light[index]
        }
    }

    /// The composer follows its view's appearance. Transcript rendering uses a theme snapshot.
    static func highlight(_ body: NSMutableAttributedString, range: NSRange, language: String, dark: Bool? = nil) {
        guard range.length > 0, range.length <= 64_000,
              let grammar = grammars[language.lowercased()] else { return }
        let palette = dark.map { $0 ? darkColors : light } ?? adaptive
        let source = body.string as NSString
        // Collect first so a dense paste falls back uniformly without thousands of TextKit edits.
        let limit = dark == nil ? 512 : 4096
        var colors: [(NSRange, NSColor)] = []
        grammar.tokens.enumerateMatches(in: body.string, range: range) { match, _, stop in
            guard let match, let index = (1...4).first(where: { match.range(at: $0).location != NSNotFound }) else { return }
            if index == 4 && !grammar.keywords.contains(source.substring(with: match.range)) { return }
            colors.append((match.range, palette[index - 1]))
            if colors.count > limit { stop.pointee = true }
        }
        guard colors.count <= limit else { return }
        for (span, color) in colors {
            body.addAttribute(.foregroundColor, value: color, range: span)
        }
    }

    static func format(_ code: String, language: String, dark: Bool) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        paragraph.tabStops = []
        paragraph.defaultTabInterval = 30
        let body = NSMutableAttributedString(string: code, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph
        ])
        highlight(body, range: NSRange(location: 0, length: body.length), language: language, dark: dark)
        return NSAttributedString(attributedString: body)
    }
}
