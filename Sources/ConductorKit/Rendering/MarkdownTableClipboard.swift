import AppKit

enum MarkdownTableClipboard {
    /// The renderer emits one paragraph per cell, including a single space
    /// for empty cells. Preserve the rectangular shape and formula sources.
    static func tabularText(_ body: NSAttributedString, columns: Int) -> String {
        let cells = body.plainTranscript.components(separatedBy: "\n")
        return stride(from: 0, to: cells.count, by: columns).map { start in
            cells[start..<min(start + columns, cells.count)].map { value in
                if value == " " { return "" }
                if value.contains("\t") || value.contains("\"") {
                    return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                }
                return value
            }.joined(separator: "\t")
        }.joined(separator: "\n")
    }

    /// Require a rectangular grid for ordinary text so a tab in prose or
    /// indented source stays plain. Explicit spreadsheet data can be one row.
    static func markdown(_ source: String, explicit: Bool) -> String? {
        guard source.utf8.count <= 256_000, source.contains("\t") else { return nil }
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var quoted = false
        var closed = false
        var iterator = source.makeIterator()
        while let character = iterator.next() {
            if quoted {
                if character == "\"" {
                    quoted = false
                    closed = true
                } else {
                    field.append(character.isNewline || character == "\t" ? " " : character)
                }
            } else if character.isNewline || character == "\t" {
                row.append(field)
                guard row.count <= 128 else { return nil }
                field = ""
                closed = false
                if character.isNewline {
                    rows.append(row)
                    row = []
                }
            } else if character == "\"", field.isEmpty || closed {
                if closed { field.append("\"") }
                quoted = true
                closed = false
            } else {
                guard !closed else { return nil }
                field.append(character)
            }
        }
        guard !quoted else { return nil }
        if !row.isEmpty || !field.isEmpty || closed { rows.append(row + [field]) }
        guard let width = rows.first?.count, (2...128).contains(width),
              rows.allSatisfy({ $0.count == width }),
              explicit || (rows.count >= 2 && rows.contains { !$0[0].isEmpty }) else { return nil }

        func line(_ cells: [String]) -> String {
            "| " + cells.joined(separator: " | ") + " |"
        }
        var lines = rows.map { row in
            line(row.map { cell in
                var escaped = ""
                for character in cell {
                    if #"\|*_~`[]<>$"#.contains(character) { escaped.append("\\") }
                    escaped.append(character)
                }
                return escaped
            })
        }
        lines.insert(line(Array(repeating: "---", count: width)), at: 1)
        return lines.joined(separator: "\n")
    }

    @MainActor static func read(_ board: NSPasteboard) -> String? {
        guard board.types?.contains(.fileURL) != true else { return nil }
        let type = board.availableType(from: [.tabularText, .string])
        guard let type, let source = board.string(forType: type) else { return nil }
        return markdown(source, explicit: type == .tabularText)
    }
}
