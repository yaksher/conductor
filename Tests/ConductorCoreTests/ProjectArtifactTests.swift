import Foundation
import XCTest
@testable import ConductorCore

final class ProjectArtifactTests: XCTestCase {
    func testMarkdownSharesUseSenderCheckoutAndExcludeCodeOrRemoteTargets() throws {
        let fixture = try ProjectFixture()
        let location = fixture.location
        let tree = location.worktrees.appending(path: "wt-1", directoryHint: .isDirectory)
        let worker = Agent(id: "designer", name: "Designer", path: "/main/designer", role: .worker, workspaceID: "wt-1")
        var state = ProjectState()
        state.agents[worker.id] = worker
        state.workspaces = [Workspace(id: "wt-1", name: "Design",
                                      git: .init(path: tree, branch: "design", base: "main", clonedFiles: 0))]
        var row = TranscriptItem(agentID: Agent.mainID, kind: .report, text: """
        ![Draft](images/demo%20v2.png) [again](<./images/demo v2.png>) [deck][1]
        [build](dist/My.app) [source](Sources/Main.swift#L20) [line](README.md#L12-L15) [remote](https://example.org/a.jpg)
        [also](\(location.root.appending(path: "reference.wav").absoluteString))
        [hidden](.git/private.png) [encoded](%2E%2E/private.png) [private](/etc/secret.pdf)
        [prefix](<\(tree.path)-other/secret.png>) [remote](file://server/x.png) [network](//server/x.png)
        [bad](%2F%2Fserver/x.png) [null](secret%00.png) [encoded](%2Eenv/private.png)
        `[sample](code.pdf)`
        ```
        [sample](snippet.txt)
        ```

        [1]: Presentation.key
        """)
        row.linkedAgent = worker.id
        row.author = MessageAuthor(worker)
        row.sequence = 14
        let files = ProjectArtifact.extract(from: row, state: state, location: location)
        XCTAssertEqual(files.map(\.name), ["demo v2.png", "Presentation.key", "My.app", "reference.wav"])
        XCTAssertEqual(files.map(\.kind), [.image, .file, .app, .audio])
        let expected = tree.appending(path: "images/demo v2.png", directoryHint: .notDirectory)
        XCTAssertEqual(files.first?.url, ProjectArtifact(selectedFile: expected)?.url)
        XCTAssertEqual(files.first?.senderName, "Designer")
        XCTAssertEqual(files.first?.agentID, Agent.mainID)
        XCTAssertEqual(files.first?.messageID, row.id)
        XCTAssertEqual(files.first?.sequence, 14)
        state.workspaces = []
        XCTAssertEqual(ProjectArtifact.extract(from: row, state: state, location: location).map(\.name), ["reference.wav"])
        row.kind = .command
        XCTAssertTrue(ProjectArtifact.extract(from: row, state: state, location: location).isEmpty)
    }

    func testOnlyExplicitUserFilesCanLeaveProjectAndRecheckAfterSwap() throws {
        let fixture = try ProjectFixture()
        let file = fixture.folder.appending(path: "chosen.png")
        let alias = fixture.location.root.appending(path: "alias.png")
        let nested = fixture.location.root.appending(path: "nested", directoryHint: .isDirectory)
        try Data([1]).write(to: file)
        try FileManager.default.createSymbolicLink(at: nested, withDestinationURL: fixture.folder)
        var row = TranscriptItem(agentID: "main", kind: .user, text: "[photo](\(file.absoluteString))")
        row.files = [file, file, URL(string: "https://example.org/p.png")!, URL(string: "file://server/share.png")!]
        let result = ProjectArtifact.extract(from: row, state: .init(), location: fixture.location)
        XCTAssertEqual(result.count, 1)
        let selected = try XCTUnwrap(result.first)
        XCTAssertNotNil(selected.availableURL)
        row.kind = .update
        XCTAssertTrue(ProjectArtifact.extract(from: row, state: .init(), location: fixture.location).isEmpty)
        row.text = "[nested](nested/chosen.png) [file](alias.png)"
        let shares = ProjectArtifact.extract(from: row, state: .init(), location: fixture.location)
        XCTAssertEqual(shares.count, 2)
        XCTAssertNil(shares.first?.availableURL)
        let retained = try XCTUnwrap(shares.last)
        XCTAssertNil(retained.availableURL)
        try Data([1]).write(to: alias)
        XCTAssertNotNil(retained.availableURL)
        XCTAssertNil(retained.imageData(maxBytes: 0))
        XCTAssertEqual(retained.imageData(maxBytes: 1), Data([1]))
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file)
        XCTAssertNil(retained.availableURL)
        XCTAssertNil(retained.imageData(maxBytes: 64))
        var message = DispatchMessage("Test", origin: .user, files: [alias, file])
        message.files.append(nested)
        let config = ThreadConfiguration(agent: .main, directory: fixture.location.root, instructions: "Test",
                                         permissions: .init(), tools: [], environment: [:])
        let params = CodexProvider.turnParams(thread: "main", message: message, prompt: "Test", config: config)
        XCTAssertEqual(params["input"].array?.compactMap { $0["path"].string }, [selected.id])
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.linkItem(at: file, to: alias)
        XCTAssertNil(retained.availableURL)
        XCTAssertNil(selected.availableURL)
    }

    func testGenerationRetainsOnlyCompletedSavedPath() throws {
        let fixture = try ProjectFixture()
        let output = fixture.location.root.appending(path: "art.png")
        var decoder = CodexEventDecoder()
        var params: JSONValue = ["threadId": "t", "turnId": "u",
                                 "item": ["type": "imageGeneration", "id": "i", "status": "completed",
                                          "result": "encoded", "revisedPrompt": "private"]]
        XCTAssertNil(decoder.notification("item/completed", params))
        params["item"]["savedPath"] = .string(output.path)
        XCTAssertNil(decoder.notification("item/started", params))
        guard case .item(_, let row) = decoder.notification("item/completed", params) else { return XCTFail() }
        XCTAssertEqual(row.files, [output])
        XCTAssertEqual(row.kind, .update)
        XCTAssertNil(row.detail)
        XCTAssertEqual(ProjectArtifact.extract(from: row, state: .init(), location: fixture.location).first?.name, "art.png")
        let saved = String(decoding: try JSONEncoder().encode(row), as: UTF8.self)
        XCTAssertFalse(saved.contains("encoded"))
        XCTAssertFalse(saved.contains("revisedPrompt"))
    }

    func testPagedHistorySkipsStreamingAndDeduplicatesAcrossAgents() throws {
        let fixture = try ProjectFixture()
        let location = fixture.location
        let journal = try ProjectJournal(storage: location.storage)
        try journal.transaction {
            for i in 0..<92 {
                try journal.put(.init(agentID: i.isMultiple(of: 2) ? "main" : "helper",
                                      kind: .assistant, text: "[Output](\(i).pdf)"))
            }
            for i in 0..<110 {
                try journal.put(.init(agentID: "main", kind: .command, text: "[test](ignored-\(i).png)"))
            }
            try journal.put(.init(agentID: "main", kind: .result, text: "[Latest](1.pdf)"))
            try journal.put(.init(agentID: "main", kind: .assistant, text: "[draft](draft.png)", streaming: true))
        }
        var all = [ProjectArtifact]()
        var before: Int64? = .max
        while let cursor = before {
            let page = try ArtifactPage.read(location: location, state: .init(), before: cursor, excluding: Set(all.map(\.id)))
            XCTAssertLessThanOrEqual(page.items.count, 40)
            all += page.items
            before = page.before
        }
        XCTAssertEqual(all.count, 92)
        XCTAssertEqual(Set(all.map(\.id)).count, 92)
        XCTAssertEqual(all.first?.name, "1.pdf")
        XCTAssertEqual(all.last?.name, "0.pdf")
        XCTAssertEqual(all.map(\.sequence), all.map(\.sequence).sorted(by: >))
    }
}
