import AppKit
import ConductorCore

enum MetalChatMarkdown {
    enum Style: Hashable {
        case plain, prose, code(String), table(String), literal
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

    static func blocks(_ text: String, style: Style, size: CGFloat) -> [MarkdownDocument.Block] {
        var source = text
        switch style {
        case .code(let opening), .table(let opening): source = opening + "\n" + source
        case .literal: return [.prose(CodeStyle.format(source, language:"", dark:true))]
        default: break
        }
        // Keep ordinary text and multiline logs literal. Foundation folds soft
        // breaks, and invoking its parser for each log segment adds no value.
        if source.contains(where: { "#>*_~\u{60}[]<$\\|-+".contains($0) }) ||
            source.range(of: #"(?m)^\s*\d+[.)]\s"#,options:.regularExpression) != nil {
            let blocks = MarkdownDocument(source, dark:true).blocks
            if !blocks.isEmpty { return blocks }
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        return [.prose(NSAttributedString(string:source, attributes:[
            .font:NSFont.systemFont(ofSize:size), .foregroundColor:NSColor.white, .paragraphStyle:paragraph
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
    private(set) var size = CGSize.zero

    init(text:String, style:MetalChatMarkdown.Style, width:CGFloat, pt:CGFloat) {
        container = NSTextContainer(size:CGSize(width:max(1,width),height:.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(manager)
        manager.addTextContainer(container)
        let body = NSMutableAttributedString()
        var fullWidth = false
        var codeOrdinal = 0
        func heading(_ title:String, target: Target) {
            let start = body.length
            body.append(NSAttributedString(string:title,attributes:[
                .font:NSFont.systemFont(ofSize:12,weight:.medium),
                .foregroundColor:NSColor(srgbRed:0.58,green:0.81,blue:1,alpha:1)
            ]))
            pending.append((NSRange(location:start,length:body.length-start),target))
            body.append(NSAttributedString(string:"\n"))
            controls.append(NSRange(location:start,length:body.length-start))
        }
        for block in MetalChatMarkdown.blocks(text,style:style,size:pt) {
            if body.length > 0 { body.append(NSAttributedString(string:"\n\n")) }
            switch block {
            case .divider:
                body.append(NSAttributedString(string:"━━━━━━━━━━━━",attributes:[.foregroundColor:NSColor.gray]))
            case .prose(let value): body.append(value)
            case .quote(let value):
                body.append(NSAttributedString(string:"▏ ",attributes:[.foregroundColor:NSColor.lightGray]))
                body.append(value)
            case .code(let language,let value):
                heading(language + "   ·   Copy code",target:.code(language,value.string,codeOrdinal))
                codeOrdinal += 1
                let start = body.length
                body.append(value)
                body.addAttribute(.backgroundColor,value:NSColor(white:1,alpha:0.07),
                                  range:NSRange(location:start,length:value.length))
            case .equation(let formula,let source):
                heading("Copy LaTeX",target:.copy(source,table:false))
                body.append(formula.inline(source:source,attributes:[:]))
            case .table(let value,let columns):
                fullWidth = true
                heading("Copy table",target:.copy(MarkdownTableClipboard.tabularText(value,columns:columns),table:true))
                body.append(value)
            }
        }
        storage.setAttributedString(body)
        manager.ensureLayout(for:container)
        let bounds = manager.usedRect(for:container)
        size = CGSize(width:fullWidth ? width : min(width,ceil(bounds.maxX)+2),height:ceil(bounds.maxY)+2)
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
