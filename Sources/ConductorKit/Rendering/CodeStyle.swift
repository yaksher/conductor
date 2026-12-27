import AppKit

/// A light lexical pass. Keep large logs plain, and avoid highlighting inside
/// strings or comments. Every color below has a light and a dark variant.
enum CodeStyle {
    private static let tokens = try? NSRegularExpression(pattern:
        #"(//[^\n]*|#[^\n]*)|("(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*')|\b(\d+(?:\.\d+)?)\b|\b([a-zA-Z_]\w*)\b"#)
    private static let keywords: Set<String> = [
        "actor", "as", "async", "await", "break", "case", "catch", "class", "const", "continue", "def",
        "default", "do", "else", "end", "enum", "export", "extension", "false", "final", "fn", "for", "from",
        "func", "function", "guard", "if", "import", "in", "interface", "is", "let", "match", "new", "nil",
        "null", "private", "protocol", "pub", "public", "raise", "return", "self", "static", "struct", "switch",
        "then", "throw", "throws", "true", "try", "type", "var", "where", "while", "with", "yield"
    ]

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
        guard body.length <= 64_000, !["code", "text", "plaintext", "log"].contains(language.lowercased()),
              let tokens else { return body }
        let palette: [NSColor] = dark
            ? [.secondaryLabelColor, .init(srgbRed: 0.58, green: 0.85, blue: 0.69, alpha: 1),
               .init(srgbRed: 0.66, green: 0.78, blue: 1, alpha: 1),
               .init(srgbRed: 0.86, green: 0.68, blue: 1, alpha: 1)]
            : [.secondaryLabelColor, .init(srgbRed: 0.12, green: 0.45, blue: 0.32, alpha: 1),
               .init(srgbRed: 0.13, green: 0.34, blue: 0.72, alpha: 1),
               .init(srgbRed: 0.48, green: 0.20, blue: 0.68, alpha: 1)]
        let string = code as NSString
        tokens.enumerateMatches(in: code, range: NSRange(location: 0, length: body.length)) { match, _, _ in
            guard let match, let index = (1...4).first(where: { match.range(at: $0).location != NSNotFound }) else { return }
            if index == 4 && !keywords.contains(string.substring(with: match.range)) { return }
            body.addAttribute(.foregroundColor, value: palette[index - 1], range: match.range)
        }
        return NSAttributedString(attributedString: body)
    }
}
