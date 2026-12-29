import AppKit

/// Parses only the fragment requested by the canvas. Links are painted, never
/// activated here. The message menu validates and confirms the original URL.
enum MetalChatMarkdown {
    enum Style: Hashable {
        case plain, prose, code(String)
    }

    static func fence(_ line: Substring) -> String? {
        let start = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let first = start.first, first == "`" || first == "~" else { return nil }
        let marker = start.prefix(while: { $0 == first })
        return marker.count >= 3 ? String(marker) : nil
    }

    static func nextFence(_ open: String?, line: Substring) -> String? {
        guard let marker = fence(line) else { return open }
        guard let open else { return marker }
        guard marker.hasPrefix(open), line.trimmingCharacters(in:.whitespaces) == marker else { return open }
        return nil
    }

    @MainActor static func render(_ source: String, style: Style, size: CGFloat,
                                  paragraph: NSParagraphStyle) -> NSAttributedString {
        // Most turns have no markup. Keep the original single-run path
        // for plain text, including long logs and streaming prose.
        if style == .prose && !source.utf8.contains(where: {
            switch $0 {
            case 35, 42, 91, 92, 95, 96, 126: true
            default: false
            }
        }) {
            return NSAttributedString(string:source, attributes:[
                .font:NSFont.systemFont(ofSize:size), .foregroundColor:NSColor.white, .paragraphStyle:paragraph
            ])
        }
        let result = NSMutableAttributedString()
        var open: String?
        if case .code(let marker) = style { open = marker }
        let base = NSFont.systemFont(ofSize:size)
        let mono = NSFont.monospacedSystemFont(ofSize:size-1,weight:.regular)
        func append(_ text: String, _ font: NSFont, code: Bool = false, link: Bool = false, strike: Bool = false) {
            var attributes: [NSAttributedString.Key:Any] = [
                .font:font, .foregroundColor:NSColor.white, .paragraphStyle:paragraph
            ]
            if code {
                attributes[.backgroundColor] = NSColor.white.withAlphaComponent(0.08)
                attributes[.foregroundColor] = NSColor(red:0.82,green:0.93,blue:1,alpha:1)
            }
            if strike { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if link {
                attributes[.foregroundColor] = NSColor(red:0.53,green:0.82,blue:1,alpha:1)
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            result.append(NSAttributedString(string:text,attributes:attributes))
        }

        var first = true
        for line in source.split(omittingEmptySubsequences:false,whereSeparator:\.isNewline) {
            let next = nextFence(open,line:line)
            if open != next { open = next; continue }
            if !first { append("\n",base) }
            first = false
            if open != nil { append(String(line),mono,code:true); continue }
            let hashes = line.prefix(while:{ $0 == "#" }).count
            let heading = (1...6).contains(hashes) && line.dropFirst(hashes).first == " "
            let body = heading ? line.dropFirst(hashes+1) : line
            let pt = heading ? size+max(1,9-CGFloat(hashes)*2) : size
            let normal = heading ? NSFont.systemFont(ofSize:pt,weight:.semibold) : base
            guard body.contains(where:{ "*_`[~\\".contains($0) }),
                  let parsed = try? AttributedString(markdown:String(body),
                      options:.init(interpretedSyntax:.inlineOnlyPreservingWhitespace)),
                  !parsed.characters.isEmpty else {
                append(String(body),normal)
                continue
            }
            for run in parsed.runs {
                let intent = run.inlinePresentationIntent ?? []
                let code = intent.contains(.code)
                var font = code ? mono : (intent.contains(.stronglyEmphasized) ? NSFont.boldSystemFont(ofSize:pt) : normal)
                if !code && intent.contains(.emphasized) {
                    font = NSFontManager.shared.convert(font,toHaveTrait:.italicFontMask)
                }
                let text = String(parsed[run.range].characters)
                append(text,font,code:code,link:run.link != nil,strike:intent.contains(.strikethrough))
            }
        }
        if result.length == 0 { append(" ",base) }
        return result
    }
}
