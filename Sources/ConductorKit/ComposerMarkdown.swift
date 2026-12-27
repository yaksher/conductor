import AppKit

/// Project Markdown runs onto their original UTF-16 ranges. TextKit still owns
/// the plain source, including delimiters, selection, and undo operations.
@MainActor
enum ComposerMarkdown {
    static let font = NSFont.systemFont(ofSize: 15)
    static let plain: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
    private static let trailingSpaces = try! NSRegularExpression(pattern: "(?<! ) +$", options: .anchorsMatchLines)

    static func refresh(_ editor: NSTextView) {
        guard !editor.hasMarkedText(), let storage = editor.textStorage else { return }
        defer { editor.typingAttributes = plain }
        guard storage.length > 0 else { return }
        let full = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        defer { storage.endEditing() }
        // Keep large pastes and pathological runs of punctuation out of the
        // synchronous typing path. Clear any styles inherited from prior edits.
        guard storage.length <= 16_384,
              let parsed = try? AttributedString(markdown: editor.string,
                  options: .init(appliesSourcePositionAttributes: true)),
              parsed.runs.count <= 1_024 else {
            storage.setAttributes(plain, range: full)
            return
        }
        let source = editor.string
        // Unconsumed source (list markers, delimiters, link targets, table
        // separators) stays visible at a lower contrast than the content.
        storage.setAttributes([.font: NSFont.monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular),
                               .foregroundColor: NSColor.secondaryLabelColor], range: full)
        // Markdown omits trailing prose spaces until the next word is typed.
        // Give them their normal advance, letting explicit runs (e.g. code) win.
        for match in trailingSpaces.matches(in: source, range: full) {
            storage.setAttributes(plain, range: match.range)
        }
        for run in parsed.runs {
            guard let position = run.markdownSourcePosition,
                  let span = Range<String.Index>(position, in: source), !span.isEmpty else { continue }
            // Direct NSRange(position, in: source) can truncate runs to one character.
            let range = NSRange(span, in: source)
            storage.addAttributes(attributes(for: run), range: range)
            for component in run.presentationIntent?.components ?? [] {
                guard case .codeBlock(let hint) = component.kind,
                      let language = hint?.split(whereSeparator: \.isWhitespace).first,
                      let newline = source[span].firstIndex(where: \.isNewline) else { continue }
                // Foundation includes both fences in the source span. While typing,
                // the last line may still be code, including its trailing spaces.
                var content = source[source.index(after: newline)..<span.upperBound]
                let fence = source[span].prefix { $0 == source[span.lowerBound] }
                if let last = content.lastIndex(where: \.isNewline) {
                    let line = content[content.index(after: last)...].trimmingCharacters(in: .whitespaces)
                    if line.hasPrefix(fence), line.allSatisfy({ $0 == fence.first }) {
                        content = content[..<last]
                    }
                }
                CodeStyle.highlight(storage, range: NSRange(content.startIndex..<content.endIndex, in: source),
                                    language: String(language))
            }
        }
    }

    private static func attributes(for run: AttributedString.Runs.Run) -> [NSAttributedString.Key: Any] {
        let inline = run.inlinePresentationIntent ?? []
        var bold = inline.contains(.stronglyEmphasized)
        var code = inline.contains(.code)
        var table = false
        var size = font.pointSize
        var result = plain
        for component in run.presentationIntent?.components ?? [] {
            switch component.kind {
            case .codeBlock: code = true
            case .header(let level):
                size += CGFloat(max(1, 6 - level))
                bold = true
            case .blockQuote: result[.foregroundColor] = NSColor.secondaryLabelColor
            case .table: table = true
            case .tableHeaderRow: bold = true
            default: break
            }
        }
        let weight: NSFont.Weight = bold ? .bold : .regular
        var face = code || table
            ? NSFont.monospacedSystemFont(ofSize: size - 1, weight: weight)
            : NSFont.systemFont(ofSize: size, weight: weight)
        if inline.contains(.emphasized) {
            face = NSFontManager.shared.convert(face, toHaveTrait: .italicFontMask)
        }
        result[.font] = face
        if code { result[.backgroundColor] = NSColor.labelColor.withAlphaComponent(0.08) }
        if inline.contains(.strikethrough) { result[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if run.link != nil {
            result[.foregroundColor] = NSColor.linkColor
            result[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        return result
    }
}
