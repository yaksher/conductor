import ConductorCore
import Foundation

do {
    let arguments = Array(CommandLine.arguments.dropFirst())
    if arguments == ["doctor"] {
        let codex = CodexTransport()
        do {
            try await codex.start()
            print("Codex app server connected.")
            let result = try await codex.call("account/read", params: ["refreshToken": false])
            guard result["account"]["type"] == "chatgpt" else {
                throw ConductorError("ChatGPT login required. Open Conductor and select Sign in with ChatGPT.")
            }
            print("Signed in with ChatGPT.")
            let catalog = try await codex.call("model/list", params: ["modelProvider": "openai", "includeHidden": false])
            for model in catalog["data"].array ?? [] {
                let efforts = model["supportedReasoningEfforts"].array?.compactMap { $0["reasoningEffort"].string } ?? []
                print("  \(model["model"].string ?? "unknown")\t\(efforts.joined(separator: ", "))\(model["isDefault"] == true ? " (default)" : "")")
            }
            await codex.stop()
        } catch {
            await codex.stop()
            throw error
        }
    } else {
        let info = try ShellBoard.run(arguments)
        if !info.isEmpty { print(info) }
    }
} catch {
    FileHandle.standardError.write(Data("conductorctl: \(error.localizedDescription)\n".utf8))
    exit(1)
}
