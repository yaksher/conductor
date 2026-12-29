import AppKit
import ConductorCore

enum MetalCommand {
    static func checkedDirectory(_ path: URL) -> URL? {
        guard path.isFileURL else { return nil }
        let directory = path.resolvingSymlinksInPath()
        guard LocalCommand.reviewable(directory.path), !directory.path.contains("\n"), !directory.path.contains("\t"),
              FileManager.default.isExecutableFile(atPath: directory.path),
              (try? directory.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return nil }
        return directory
    }
}

extension Desktop {
    private func commandDirectory(for agentID: String?) -> URL? {
        guard !view.loading, view.localWidgets, let engine, engine.location == location else { return nil }
        var path = engine.location.root
        if let agentID {
            guard view.selected == agentID, let agent = view.snapshot.state.agents[agentID], !agent.retired else { return nil }
            if agent.workspaceID != nil {
                guard let tree = view.snapshot.state.workspace(for: agent) else { return nil }
                path = tree.git.path
            }
        }
        return MetalCommand.checkedDirectory(path)
    }

    func reviewCommand(_ source: String, agentID: String?) {
        guard widgetPanel == nil, window.attachedSheet == nil, let engine,
              LocalCommand.reviewable(source), let directory = commandDirectory(for: agentID) else {
            return notify("The command or its working directory is unavailable.")
        }
        let command = LocalCommand(source: source, directory: directory, agentID: agentID)
        let panel = WidgetPanel(command: command)
        widgetPanel = panel
        panel.show(in: window, review: true) { [weak self] in
            guard let self, self.engine === engine else { return false }
            return self.commandDirectory(for: agentID) == directory
        }
    }
}
