import AppKit

/// Published as an immutable snapshot. All parsing, syntax coloring and math
/// typesetting are serialized on MarkdownRenderer, away from the window thread.
final class MarkdownDocument: @unchecked Sendable {
    enum Block {
        case prose(NSAttributedString)
        case quote(NSAttributedString)
        case table(NSAttributedString, columns: Int)
        case code(language: String, body: NSAttributedString)
        case equation(TypesetFormula, source: String)
        case divider
    }

    let blocks: [Block]

    fileprivate init(blocks: [Block]) { self.blocks = blocks }

    init(_ source: String, dark: Bool) {
        let protected = MarkdownSource(source)
        if let parsed = try? AttributedString(markdown: protected.text) {
            typealias Keys = AttributeScopes.FoundationAttributes
            let builder = MarkdownBuilder(source: protected, dark: dark)
            for run in parsed.runs {
                let value = String(parsed[run.range].characters)
                builder.append(value, intent: run[Keys.PresentationIntentAttribute.self],
                               inline: run[Keys.InlinePresentationIntentAttribute.self] ?? [],
                               link: run[Keys.LinkAttribute.self], image: run[Keys.ImageURLAttribute.self])
            }
            builder.flush()
            blocks = builder.blocks
        } else {
            blocks = [.prose(NSAttributedString(string: source, attributes: [
                .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.labelColor
            ]))]
        }
    }
}

/// Keep complete messages hot as users switch between threads. A transient
/// streaming prefix isn't another permanent copy of the message in the cache.
actor MarkdownRenderer {
    static let shared = MarkdownRenderer()
    private let cache = NSCache<NSString, MarkdownDocument>()

    init() {
        cache.countLimit = 384
        cache.totalCostLimit = 24 * 1024 * 1024
    }

    func render(_ source: String, dark: Bool, streaming: Bool) -> MarkdownDocument {
        if streaming, source.utf8.count > 8192 {
            // Freeze finished paragraphs, excluding blanks in code/math. The
            // final pass always uses the full source for reference-style links.
            let parts = Self.streamParts(source)
            if parts.count > 1 {
                var blocks: [MarkdownDocument.Block] = []
                for (i, part) in parts.enumerated() {
                    blocks += snapshot(part, dark: dark, keep: i < parts.count - 1).blocks
                }
                return MarkdownDocument(blocks: blocks)
            }
        }
        return snapshot(source, dark: dark, keep: !streaming)
    }

    private func snapshot(_ source: String, dark: Bool, keep: Bool) -> MarkdownDocument {
        let key = ((dark ? "d" : "l") + source) as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let result = autoreleasepool { MarkdownDocument(source, dark: dark) }
        if keep {
            cache.setObject(result, forKey: key, cost: 1024 + source.utf8.count * 12 + result.blocks.count * 512)
        }
        return result
    }

    private static let boundaries = try? NSRegularExpression(
        pattern: #"(?m)^ {0,3}(\x60{3,}|~{3,})[^\r\n]*|(?<!\\)(\$\$|\\[\[\]])|\r?\n[ \t]*\r?\n"#
    )

    private static func streamParts(_ source: String) -> [String] {
        guard let boundaries else { return [source] }
        let value = source as NSString
        var parts: [String] = []
        var start = 0
        var fence: String?
        var mathEnd: String?
        boundaries.enumerateMatches(in: source, range: NSRange(location: 0, length: value.length)) { match, _, _ in
            guard let match else { return }
            if match.range(at: 1).location != NSNotFound, mathEnd == nil {
                let marker = value.substring(with: match.range(at: 1))
                if let open = fence {
                    if marker.hasPrefix(open) { fence = nil }
                } else { fence = marker }
            } else if match.range(at: 2).location != NSNotFound, fence == nil {
                let marker = value.substring(with: match.range(at: 2))
                if marker == mathEnd { mathEnd = nil }
                else if mathEnd == nil, marker != #"\]"# { mathEnd = marker == "$$" ? "$$" : #"\]"# }
            } else if fence == nil, mathEnd == nil, match.range.location - start >= 4096 {
                parts.append(value.substring(with: NSRange(location: start, length: match.range.location - start)))
                start = NSMaxRange(match.range)
            }
        }
        parts.append(value.substring(from: start))
        return parts
    }
}

/// Make every link opt-in. In particular, a file reference must travel through
/// the host's project-root checks, never the system's default file opener.
enum TranscriptLink: Equatable {
    case external(URL)
    case local(String)

    init?(_ url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        switch components.scheme?.lowercased() {
        case "http", "https":
            guard let host = components.host, !host.isEmpty else { return nil }
            self = .external(url)
        case "mailto":
            guard !components.path.isEmpty else { return nil }
            self = .external(url)
        case nil, "file":
            let host = components.host?.lowercased() ?? ""
            let path = components.path
            guard host.isEmpty || (url.isFileURL && host == "localhost"),
                  components.user == nil, components.password == nil, components.port == nil,
                  !path.isEmpty, !path.hasPrefix("//"), !path.contains("\\"),
                  path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            self = .local(path)
        default: return nil
        }
    }
}

private final class MarkdownBuilder {
    typealias Attributes = [NSAttributedString.Key: Any]

    let source: MarkdownSource
    let dark: Bool
    var blocks: [MarkdownDocument.Block] = []
    private var text = NSMutableAttributedString()
    private var lastParagraph: Int?
    private var itemMarkers: Set<Int> = []
    private var quoting = false
    private var lastTable: Int?
    private var table: NSTextTable?
    private var nextCell = 0
    private var paragraph: NSParagraphStyle = .default

    init(source: MarkdownSource, dark: Bool) {
        self.source = source
        self.dark = dark
    }

    func flush() {
        if let table, nextCell % table.numberOfColumns != 0 {
            fillBlankCells(table, until: nextCell + table.numberOfColumns - nextCell % table.numberOfColumns)
        }
        if text.length > 0 {
            let body = NSAttributedString(attributedString: text)
            if let table {
                blocks.append(.table(body, columns: table.numberOfColumns))
            } else if quoting {
                blocks.append(.quote(body))
            } else {
                blocks.append(.prose(body))
            }
        }
        text = NSMutableAttributedString()
        lastParagraph = nil
        quoting = false
        table = nil
        lastTable = nil
        nextCell = 0
    }

    private func cellStyle(_ table: NSTextTable, row: Int, column: Int) -> NSMutableParagraphStyle {
        let cell = NSTextTableBlock(table: table, startingRow: row, rowSpan: 1, startingColumn: column, columnSpan: 1)
        cell.setWidth(6, type: .absolute, for: .padding)
        cell.setWidth(0.5, type: .absolute, for: .border)
        cell.setBorderColor(.separatorColor)
        cell.setContentWidth(100 / CGFloat(table.numberOfColumns), type: .percentage)
        if row == 0 { cell.backgroundColor = NSColor(white: dark ? 1 : 0, alpha: 0.05) }
        let style = NSMutableParagraphStyle()
        style.textBlocks = [cell]
        style.lineSpacing = 2
        return style
    }

    private func separateParagraph() {
        if text.length > 0 {
            text.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: paragraph]))
        }
    }

    /// Foundation omits empty cells from its run list. TextKit needs a
    /// paragraph in every cell or it shifts later values to the left.
    private func fillBlankCells(_ table: NSTextTable, until target: Int) {
        let count = table.numberOfColumns
        guard target > nextCell, target - nextCell <= 512 else { return }
        for index in nextCell..<target {
            separateParagraph()
            paragraph = cellStyle(table, row: index / count, column: index % count)
            text.append(NSAttributedString(string: " ", attributes: [
                .paragraphStyle: paragraph, .font: NSFont.systemFont(ofSize: 13)
            ]))
        }
    }

    func append(_ raw: String, intent: PresentationIntent?, inline: InlinePresentationIntent, link: URL?, image: URL?) {
        let components = intent?.components ?? []
        let identity = components.first?.identity ?? -1
        var isQuote = false
        var header = 0
        var listDepth = 0
        var item: Int?
        var ordinal: Int?
        var ordered = false
        var row = 0
        var column = 0
        var tableID: Int?
        var columns: [PresentationIntent.TableColumn] = []

        for component in components {
            switch component.kind {
            case .thematicBreak:
                flush()
                blocks.append(.divider)
                return
            case .codeBlock(let hint):
                flush()
                var code = source.restored(raw)
                if code.last?.isNewline == true { code.removeLast() }
                let language = hint?.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? "Code"
                blocks.append(.code(language: language, body: CodeStyle.format(code, language: language, dark: dark)))
                return
            case .header(let level): header = level
            case .blockQuote: isQuote = true
            case .listItem(let index):
                listDepth += 1
                if item == nil {
                    item = component.identity
                    ordinal = index
                }
            case .orderedList: if listDepth == 1 { ordered = true }
            case .table(let value):
                tableID = component.identity
                columns = value
            case .tableRow(let index): row = index
            case .tableCell(let index): column = index
            default: break
            }
        }
        // Bound native layout per view for long replies. Never split a table
        // or an inline run, which would break its paragraph-level styling.
        if tableID != lastTable || quoting != isQuote ||
            (table == nil && text.length > 4096 && identity != lastParagraph) {
            flush()
            quoting = isQuote
            lastTable = tableID
            if tableID != nil {
                let table = NSTextTable()
                table.numberOfColumns = max(1, columns.count)
                table.layoutAlgorithm = .fixed
                table.collapsesBorders = true
                table.setContentWidth(100, type: .percentage)
                self.table = table
            }
        }

        var value = raw
        if image != nil {
            // Never load a transcript's image URL. Its caption can still link
            // to a generated artifact, with the same policy as any other link.
            value = "▧ " + (raw == "\u{fffc}" ? "Image" : raw)
        }

        let isNew = identity != lastParagraph
        if isNew {
            let style: NSMutableParagraphStyle
            if let table {
                let index = row * table.numberOfColumns + column
                fillBlankCells(table, until: index)
                nextCell = index + 1
                style = cellStyle(table, row: row, column: column)
                if columns.indices.contains(column) {
                    switch columns[column].alignment {
                    case .center: style.alignment = .center
                    case .right: style.alignment = .right
                    default: style.alignment = .left
                    }
                }
            } else {
                style = NSMutableParagraphStyle()
                style.lineSpacing = 3
                style.paragraphSpacingBefore = text.length == 0 ? 0 : (listDepth > 0 ? 4 : 10)
                if header != 0, text.length > 0 { style.paragraphSpacingBefore = 15 }
            }
            separateParagraph()

            if let item, let ordinal {
                let indent = CGFloat(min(listDepth, 10) - 1) * 19 + 4
                let listWidth: CGFloat = ordered && ordinal > 9 ? 31 : 21
                style.headIndent = indent + listWidth
                let showMarker = itemMarkers.insert(item).inserted
                style.firstLineHeadIndent = showMarker ? indent : style.headIndent
                style.tabStops = [NSTextTab(textAlignment: .left, location: style.headIndent)]
                if showMarker {
                    var marker = ordered ? "\(ordinal)." : (listDepth == 1 ? "•" : "◦")
                    if value.hasPrefix("[ ] ") || value.hasPrefix("[x] ") || value.hasPrefix("[X] ") {
                        marker = value.hasPrefix("[ ] ") ? "☐" : "☑"
                        value.removeFirst(4)
                    }
                    text.append(NSAttributedString(string: marker + "\t", attributes: [
                        .paragraphStyle: style, .font: NSFont.systemFont(ofSize: 14, weight: .medium),
                        .foregroundColor: NSColor.secondaryLabelColor
                    ]))
                }
            }
            lastParagraph = identity
            paragraph = style
        }

        let isCode = inline.contains(.code) || inline.contains(.inlineHTML) || inline.contains(.blockHTML)
        let isBold = inline.contains(.stronglyEmphasized) || header > 0 || (table != nil && row == 0)
        let size: CGFloat = header > 0 ? (header == 1 ? 21 : header == 2 ? 18 : 15) : table == nil ? 14 : 13
        let weight: NSFont.Weight = isBold ? .semibold : .regular
        var font = isCode ? NSFont.monospacedSystemFont(ofSize: max(12, size - 1), weight: weight)
                          : NSFont.systemFont(ofSize: size, weight: weight)
        if inline.contains(.emphasized) {
            let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(.italic))
            font = NSFont(descriptor: descriptor, size: font.pointSize) ?? font
        }
        var attributes: Attributes = [
            .font: font, .foregroundColor: isQuote ? NSColor.secondaryLabelColor : NSColor.labelColor,
            .paragraphStyle: paragraph
        ]
        if isCode { attributes[.backgroundColor] = NSColor(white: dark ? 1 : 0, alpha: 0.065) }
        if inline.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if let url = link ?? image, TranscriptLink(url) != nil {
            attributes[.link] = url
            attributes[.foregroundColor] = NSColor.linkColor
        }
        if isCode {
            text.append(NSAttributedString(string: source.restored(value), attributes: attributes))
            return
        }

        source.split(value) { part in
            let content = text.length == 0 ? String(part.drop(while: { $0 == " " })) : part
            text.append(NSAttributedString(string: content, attributes: attributes))
        } formula: { formula in
            let display = formula.display && table == nil
            if let typeset = TypesetFormula.make(formula.latex, display: display, dark: dark) {
                if display {
                    if text.length > 0, text.mutableString.character(at: text.length - 1) == 10 {
                        text.deleteCharacters(in: NSRange(location: text.length - 1, length: 1))
                    }
                    flush()
                    blocks.append(.equation(typeset, source: formula.literal))
                } else {
                    text.append(typeset.inline(source: formula.literal, attributes: attributes))
                }
            } else {
                text.append(NSAttributedString(string: formula.literal, attributes: attributes))
            }
        }
    }
}
