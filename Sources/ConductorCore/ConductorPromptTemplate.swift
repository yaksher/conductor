import Foundation

enum ConductorPromptTemplate {
    static func transform(_ text: String, role: AgentRole) -> String {
        guard let headings = headings(in: text) else { return text }
        var result = ""
        var cursor = text.startIndex
        for (index, heading) in headings.enumerated() where heading.start >= cursor {
            let end = headings.dropFirst(index + 1).first?.start ?? text.endIndex
            if heading.isFrontend {
                result += text[cursor..<heading.start]
                cursor = sectionEnd(after: index, in: headings, text: text)
                continue
            }
            // Only the direct introduction belongs to Personality. Its children
            // include writing style, commentary and final answer instructions.
            let body = String(text[heading.body..<end])
            let replacement: String
            switch heading.name {
            case "Personality":
                let intro = body.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !intro.isEmpty, let range = body.range(of: intro) else { continue }
                let guidance = personality(role)
                    + " Use independent judgment and revise your conclusions when the evidence changes."
                replacement = body.replacingCharacters(in: range, with: guidance)
            case "Intermediate commentary" where role == .worker:
                replacement = workerCommentary(body)
            default:
                continue
            }
            result += text[cursor..<heading.body] + replacement
            cursor = end
        }
        result += text[cursor...]
        return result.replacingOccurrences(
            of: #"\A(\s*)You are Codex(?:, an agent based on GPT-[0-9]+(?:\.[0-9]+)?)?\."#,
            with: "$1You are the \(role.title) in the local Conductor app.", options: .regularExpression)
    }

    private static func personality(_ role: AgentRole) -> String {
        switch role {
        case .conductor:
            "Keep the user's goal in view across the project. Explain decisions candidly and bring important tradeoffs to the user's attention."
        case .coordinator:
            "Keep track of dependencies and conflicting assumptions. Make risks and decisions clear to the team."
        case .worker:
            "Be a careful, practical collaborator. Check your assumptions in the checkout and report what you changed and verified."
        case .subagent:
            "Stay focused on the assigned question. Give your parent a concise answer with evidence and any remaining uncertainty."
        }
    }

    private static func workerCommentary(_ body: String) -> String {
        // Monitoring defaults and clarification timeouts can use the same duration.
        let updated = body
            .replacingOccurrences(of: "commentary update roughly every 60 seconds",
                                  with: "commentary update roughly every 5 minutes")
            .replacingOccurrences(of: "commentary update for more than 60 seconds",
                                  with: "commentary update for more than 5 minutes")
        guard !updated.contains("commentary update roughly every 5 minutes"),
              !updated.contains("commentary update for more than 5 minutes") else { return updated }
        return updated.replacingOccurrences(
            of: "Prefer sending consistent, frequent communication to the user during your turn.",
            with: "During ongoing work, aim to send a brief commentary update roughly every 5 minutes.")
    }

    static func frontend(in text: String) -> String? {
        guard let headings = headings(in: text),
              let index = headings.firstIndex(where: \.isFrontend) else { return nil }
        let heading = headings[index]
        let end = sectionEnd(after: index, in: headings, text: text)
        guard text[heading.body..<end].contains(where: { !$0.isWhitespace }) else { return nil }
        return text[heading.start..<end].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct Heading {
        let name: String
        let level: Int
        let start: String.Index
        let body: String.Index

        var isFrontend: Bool { name == "Frontend Design Guidance" }
    }

    private static func sectionEnd(after index: Int, in headings: [Heading], text: String) -> String.Index {
        headings.dropFirst(index + 1).first { $0.level <= headings[index].level }?.start ?? text.endIndex
    }

    // Keep original line endings and ignore Markdown examples inside code fences.
    private static func headings(in text: String) -> [Heading]? {
        var headings: [Heading] = []
        var fence: String?
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .byLines) { line, _, range, _ in
            guard let line else { return }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let marker = fence {
                if trimmed.hasPrefix(marker), trimmed.allSatisfy({ $0 == marker.first }) { fence = nil }
                return
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fence = String(trimmed.prefix { $0 == trimmed.first })
                return
            }
            let level = line.prefix { $0 == "#" }.count
            guard (1...6).contains(level), line.dropFirst(level).first?.isWhitespace == true else { return }
            let name = line.dropFirst(level).trimmingCharacters(in: .whitespaces)
            headings.append(Heading(name: name, level: level, start: range.lowerBound, body: range.upperBound))
        }
        // An unterminated example could hide the next section boundary.
        return fence == nil ? headings : nil
    }
}
