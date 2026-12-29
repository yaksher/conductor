import SwiftUI

enum ChatBlock: Equatable {
    case prose(String)
    case code(String, language: String)

    // A streaming fence may have no closing delimiter yet.
    static func parse(_ text: String) -> [ChatBlock] {
        var result = [ChatBlock]()
        var buffer = [String]()
        var fence: String?
        var language = ""
        func flush() {
            let value = buffer.joined(separator: "\n")
            if fence != nil {
                result.append(.code(value, language: language))
            } else if !value.isEmpty {
                result.append(.prose(value.trimmingCharacters(in: .newlines)))
            }
            buffer.removeAll()
        }
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if let marker = fence {
                if trimmed.hasPrefix(marker), trimmed.allSatisfy({ $0 == marker.first }) {
                    flush()
                    fence = nil
                } else {
                    buffer.append(line)
                }
            } else if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flush()
                let marker = trimmed.prefix { $0 == trimmed.first }
                fence = String(marker)
                language = trimmed.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
            } else {
                buffer.append(line)
            }
        }
        flush()
        return result
    }

    static func markdown(_ text: String) -> AttributedString {
        guard var value = try? AttributedString(markdown: text, options: .init(
            interpretedSyntax: .inlineOnlyPreservingWhitespace)) else { return AttributedString(text) }
        for run in value.runs {
            if let url = run.link, !["https", "http"].contains(url.scheme?.lowercased() ?? "") {
                value[run.range].link = nil
            }
        }
        return value
    }
}

private struct ChatBody: View {
    let block: ChatBlock
    var body: some View {
        switch block {
        case .prose(let text):
            Text(ChatBlock.markdown(text)).textSelection(.enabled)
        case .code(let text, let language):
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(verbatim: language.isEmpty ? "Code" : language).lineLimit(1)
                    Spacer()
                    Button {
                        UIPasteboard.general.string = text
                    } label: {
                        Label("Copy code", systemImage: "doc.on.doc")
                    }
                }.font(.caption)
                Divider()
                ScrollView(.horizontal) {
                    Text(verbatim: text).font(.system(.callout, design: .monospaced))
                        .fixedSize().textSelection(.enabled)
                }
            }
            .padding(12)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

struct ChatMessage: View {
    let message: MobileMessage
    let author: String
    var jump: ((MobileReply) -> Void)?
    var reply: (() -> Void)?

    private var user: Bool { message.kind == "user" }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(verbatim: user ? "You" : author).fontWeight(.semibold)
                if !user && message.kind != "assistant" {
                    Text(verbatim: message.kind.capitalized).foregroundStyle(.secondary)
                }
                Spacer()
                if message.streaming {
                    ProgressView().controlSize(.small).accessibilityLabel("Streaming")
                }
                Text(Date(timeIntervalSince1970: message.timestamp), style: .time)
                    .foregroundStyle(.secondary)
                if let reply, message.itemID != nil {
                    Button(action: reply) {
                        Image(systemName: "arrowshape.turn.up.left")
                            .frame(width: 36, height: 36)
                    }.accessibilityLabel("Reply")
                }
            }.font(.subheadline)
            if let quote = message.reply, let jump {
                Button { jump(quote) } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(verbatim: quote.authorName).bold()
                            Text(verbatim: quote.excerpt).foregroundStyle(.secondary).lineLimit(3)
                        }
                        Spacer()
                        Image(systemName: "arrow.up.left")
                    }
                    .font(.subheadline)
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) { Capsule().frame(width: 3) }
                }
                .multilineTextAlignment(.leading)
                .accessibilityHint("Go to quoted message")
            }
            ForEach(Array(ChatBlock.parse(message.text).enumerated()), id: \.offset) { _, block in
                ChatBody(block: block)
            }
            if message.truncated {
                Label("Shortened. Open on Mac for the full message.", systemImage: "ellipsis")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(user ? Color.accentColor.opacity(0.09) : .clear,
                    in: RoundedRectangle(cornerRadius: 16))
        .padding(.leading, user ? 20 : 0)
        .contextMenu {
            Button("Copy message", systemImage: "doc.on.doc") { UIPasteboard.general.string = message.text }
            if let reply, message.itemID != nil {
                Button("Reply", systemImage: "arrowshape.turn.up.left", action: reply)
            }
        }
    }
}
