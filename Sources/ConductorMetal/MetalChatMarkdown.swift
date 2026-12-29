import AppKit
import ConductorCore

enum MetalChatMarkdown {
    enum Style: Hashable {
        case plain, prose, code(String), table(String), literal, inline(String,String)
    }

    static func fence(_ line: Substring) -> String? {
        let start = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let first = start.first, first == "`" || first == "~" else { return nil }
        let marker = start.prefix(while: { $0 == first })
        return marker.count >= 3 ? String(marker) : nil
    }

    static func nextFence(_ open: String?, line: Substring) -> String? {
        guard let marker = fence(line) else { return open }
        guard let open else { return String(line.drop(while: { $0.isWhitespace })) }
        guard let prefix = fence(open[...]), marker.hasPrefix(prefix),
              line.trimmingCharacters(in:.whitespaces) == marker else { return open }
        return nil
    }

    static func canReview(_ language: String, _ source: String) -> Bool {
        ["bash","sh","zsh","shell"].contains(language.lowercased()) && LocalCommand.reviewable(source)
    }

    /// A bounded slice of the same paragraph on either side lets the
    /// Markdown parser resolve emphasis, inline code and link labels across
    /// hard fragment cuts. Keep context out of glyph layout and selection.
    static func inlineBlocks(_ text:String, before:String, after:String, dark:Bool) -> [MarkdownDocument.Block]? {
        let marker = "\u{F8FE}"
        guard !text.contains(marker), !before.contains(marker), !after.contains(marker) else { return nil }
        var source = before.isEmpty ? text : before + marker + text
        if !after.isEmpty { source += marker + after }
        var blocks = MarkdownDocument(source,dark:dark).blocks
        func trim(_ index:Int,leading:Bool) -> Bool {
            let body:NSAttributedString
            let quoted:Bool
            switch blocks[index] {
            case .prose(let value): body = value; quoted = false
            case .quote(let value): body = value; quoted = true
            default: return false
            }
            let found = (body.string as NSString).range(of:marker,options:leading ? [] : .backwards)
            guard found.location != NSNotFound else { return false }
            let start = leading ? NSMaxRange(found) : 0
            let end = leading ? body.length : found.location
            let clipped = body.attributedSubstring(from:NSRange(location:start,length:end-start))
            blocks[index] = quoted ? .quote(clipped) : .prose(clipped)
            return true
        }
        guard !blocks.isEmpty, before.isEmpty || trim(0,leading:true),
              after.isEmpty || trim(blocks.count-1,leading:false) else { return nil }
        return blocks
    }

    static func blocks(_ text: String, style: Style, size: CGFloat, dark:Bool = NSAppearance.currentDrawing().isDark) -> [MarkdownDocument.Block] {
        var source = text
        switch style {
        case .code(let opening), .table(let opening): source = opening + "\n" + source
        case .inline(let before,let after):
            if let result = inlineBlocks(text,before:before,after:after,dark:dark) { return result }
        case .literal: return [.prose(CodeStyle.format(source, language:"", dark:dark))]
        default: break
        }
        // Keep ordinary text and multiline logs literal. Foundation folds soft
        // breaks, and invoking its parser for each log segment adds no value.
        if source.contains(where: { "#>*_~\u{60}[]<$\\|-+".contains($0) }) ||
            source.range(of: #"(?m)^\s*\d+[.)]\s"#,options:.regularExpression) != nil {
            let blocks = MarkdownDocument(source, dark:dark).blocks
            if !blocks.isEmpty { return blocks }
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        return [.prose(NSAttributedString(string:source, attributes:[
            .font:NSFont.systemFont(ofSize:size), .foregroundColor:ink.native, .paragraphStyle:paragraph
        ]))]
    }
}

@MainActor final class MetalRichLayout {
    enum Target {
        case link(URL), copy(String, table:Bool), code(String,String,Int)
    }
    private let storage = NSTextStorage()
    private let manager = NSLayoutManager()
    private let container: NSTextContainer
    private var controls = [NSRange]()
    private var pending = [(NSRange,Target)]()
    private(set) var targets = [(Rect,Target)]()
    struct Overflow {
        let top, bottom, width:CGFloat
        let ordinal:Int
        func contains(_ y:CGFloat) -> Bool { y >= top && y < bottom }
    }
    private(set) var overflow = [Overflow]()
    private(set) var size = CGSize.zero
    private(set) var rasterWidth:CGFloat = 0

    init(text:String, style:MetalChatMarkdown.Style, width:CGFloat, pt:CGFloat, dark:Bool = NSAppearance.currentDrawing().isDark) {
        container = NSTextContainer(size:CGSize(width:max(1,width),height:.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(manager)
        manager.addTextContainer(container)
        let body = NSMutableAttributedString()
        var fullWidth = false
        var spans = [(NSRange,CGFloat)]()
        var codeOrdinal = 0
        func heading(_ title:String, target: Target) {
            let start = body.length
            body.append(NSAttributedString(string:title,attributes:[
                .font:NSFont.systemFont(ofSize:12,weight:.medium),
                .foregroundColor:accent.native
            ]))
            pending.append((NSRange(location:start,length:body.length-start),target))
            body.append(NSAttributedString(string:"\n"))
            controls.append(NSRange(location:start,length:body.length-start))
        }
        for block in MetalChatMarkdown.blocks(text,style:style,size:pt,dark:dark) {
            if body.length > 0 { body.append(NSAttributedString(string:"\n\n")) }
            switch block {
            case .divider:
                body.append(NSAttributedString(string:"━━━━━━━━━━━━",attributes:[.foregroundColor:NSColor.gray]))
            case .prose(let value): body.append(value)
            case .quote(let value):
                body.append(NSAttributedString(string:"▏ ",attributes:[.foregroundColor:muted.native]))
                body.append(value)
            case .code(let language,let value):
                heading(language + "   ·   Copy code",target:.code(language,value.string,codeOrdinal))
                codeOrdinal += 1
                let start = body.length
                body.append(value)
                let natural = ceil(value.size().width)+6
                if natural > width { spans.append((NSRange(location:start,length:value.length),natural)) }
                body.addAttribute(.backgroundColor,value:NSColor(white:dark ? 1 : 0,alpha:0.07),
                                  range:NSRange(location:start,length:value.length))
            case .equation(let formula,let source):
                heading("Copy LaTeX",target:.copy(source,table:false))
                body.append(formula.inline(source:source,attributes:[:]))
            case .table(let value,let columns):
                fullWidth = true
                heading("Copy table",target:.copy(MarkdownTableClipboard.tabularText(value,columns:columns),table:true))
                let natural = min(CGFloat(columns)*106,4096)
                if natural > width { spans.append((NSRange(location:body.length,length:value.length),natural)) }
                body.append(value)
            }
        }
        rasterWidth = max(width,spans.map(\.1).max() ?? 0)
        if rasterWidth > width {
            container.size = CGSize(width:rasterWidth,height:.greatestFiniteMagnitude)
            // Constrain ordinary paragraphs to the viewport while the wide
            // table/code paragraphs share a horizontally tiled text container.
            var updates = [(NSRange,NSMutableParagraphStyle)]()
            body.enumerateAttribute(.paragraphStyle,in:NSRange(location:0,length:body.length)) { value,range,_ in
                let style = (value as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
                if let span = spans.first(where:{ NSLocationInRange(range.location,$0.0) }) {
                    if let cell = style.textBlocks.first as? NSTextTableBlock {
                        cell.table.setContentWidth(span.1,type:.absolute)
                    }
                } else {
                    style.tailIndent = max(1,width)
                    updates.append((range,style))
                }
            }
            for (range,style) in updates { body.addAttribute(.paragraphStyle,value:style,range:range) }
        }
        storage.setAttributedString(body)
        manager.ensureLayout(for:container)
        let bounds = manager.usedRect(for:container)
        for (ordinal,span) in spans.enumerated() {
            let glyphs = manager.glyphRange(forCharacterRange:span.0,actualCharacterRange:nil)
            let rect = manager.boundingRect(forGlyphRange:glyphs,in:container)
            let style = body.attribute(.paragraphStyle,at:span.0.location,effectiveRange:nil) as? NSParagraphStyle
            let padding:CGFloat = style?.textBlocks.first is NSTextTableBlock ? 7 : 0
            overflow.append(Overflow(top:floor(rect.minY)-padding,bottom:ceil(rect.maxY)+padding,
                                     width:span.1,ordinal:ordinal))
        }
        size = CGSize(width:fullWidth || !overflow.isEmpty ? width : min(width,ceil(bounds.maxX)+2),height:ceil(bounds.maxY)+2)
        if overflow.isEmpty { rasterWidth = size.width }
        body.enumerateAttribute(.link,in:NSRange(location:0,length:body.length)) { value,range,_ in
            if let link = value as? URL { self.pending.append((range,.link(link))) }
        }
        for (range,target) in pending {
            let glyphs = manager.glyphRange(forCharacterRange:range,actualCharacterRange:nil)
            manager.enumerateEnclosingRects(forGlyphRange:glyphs,withinSelectedGlyphRange:NSRange(location:NSNotFound,length:0),
                                            in:container) { rect,_ in self.targets.append((rect,target)) }
        }
        pending.removeAll()
    }

    var length: Int { storage.length }
    func position(_ point:CGPoint) -> Int {
        if point.y < 0 { return 0 }
        if point.y > size.height { return length }
        let index = manager.characterIndex(for:point,in:container,fractionOfDistanceBetweenInsertionPoints:nil)
        return min(length,index)
    }

    func selectedText(_ range:NSRange) -> String {
        let selection = NSMutableAttributedString(attributedString:storage.attributedSubstring(from:range))
        for control in controls.reversed() {
            let overlap = NSIntersectionRange(control,range)
            guard overlap.length > 0 else { continue }
            selection.deleteCharacters(in:NSRange(location:overlap.location-range.location,length:overlap.length))
        }
        return selection.plainTranscript
    }

    func selectionRects(_ range:NSRange) -> [Rect] {
        var result = [Rect]()
        let glyphs = manager.glyphRange(forCharacterRange:range,actualCharacterRange:nil)
        manager.enumerateEnclosingRects(forGlyphRange:glyphs,withinSelectedGlyphRange:glyphs,in:container) {
            rect,_ in result.append(rect)
        }
        return result
    }

    func draw(in region:Rect) {
        let glyphs = manager.glyphRange(forBoundingRect:region,in:container)
        manager.drawBackground(forGlyphRange:glyphs,at:.zero)
        manager.drawGlyphs(forGlyphRange:glyphs,at:.zero)
    }
}
extension NSAttributedString {
    /// Preserve LaTeX delimiters on copy instead of returning object markers.
    var plainTranscript: String {
        var result = ""
        enumerateAttribute(.formulaSource, in: NSRange(location: 0, length: length)) { source, range, _ in
            if let source = source as? String {
                result += String(repeating: source, count: range.length)
            } else {
                result += (string as NSString).substring(with: range)
            }
        }
        return result
    }
}
