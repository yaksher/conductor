import AppKit
import ConductorCore

struct MetalProjectPickerModel {
    enum Page { case main, remove, widgets }
    enum Command {
        case perform(Action), page(Page), forget(String), reveal, install, review(ProjectWidget)
    }
    struct Row {
        var title: String
        var icon: String
        var command: Command?
        var help: String?
        var detail: String?
        var divider = false
        var expands: Bool {
            if case .page(let target) = command { return target != .main }
            return false
        }
        var height: CGFloat { detail == nil ? 31 : 46 }

        init(_ title: String, _ icon: String, _ command: Command?, help: String? = nil,
             detail: String? = nil, divider: Bool = false) {
            self.title = title
            self.icon = icon
            self.command = command
            self.help = help
            self.detail = detail
            self.divider = divider
        }
    }

    var paths: [String]
    var history: Set<String>
    var current: String?
    var live: Bool
    var widgets: [ProjectWidget]?
    var mobile: Bool

    func rows(_ page: Page) -> [Row] {
        switch page {
        case .remove:
            return [Row("Remove from Projects", "chevron.left", .page(.main))] + paths.map {
                Row(($0 as NSString).abbreviatingWithTildeInPath, "minus.circle", .forget($0),
                    help: "Remove from the list without closing the project or deleting files\n" + $0)
            }
        case .widgets:
            let items = widgets ?? []
            return [
                Row("Project Widgets", "chevron.left", .page(.main)),
                Row("Add Install App Widget", "plus.square", items.contains { $0.name == "Install App" } ? nil : .install, divider: true),
                Row("Ask Conductor to Create a Widget…", "bubble.left", .perform(.inspect(.askForWidget)))
            ] + items.enumerated().map { index, widget in
                Row(widget.name, "square.grid.2x2", .review(widget), help: "Review " + widget.name, divider: index == 0)
            }
        case .main:
            let groups = Dictionary(grouping: paths) { ($0 as NSString).lastPathComponent }
            var list = paths.map { path in
                let name = (path as NSString).lastPathComponent
                let parent = ((path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath
                let detail = (groups[name]?.count ?? 0) > 1 ? parent : nil
                return Row(name + (history.contains(path) ? "  (History)" : ""),
                           current == path ? "checkmark" : "folder", .perform(.recent(path)), help: path, detail: detail)
            }
            list.append(Row("Open Project…", "folder", .perform(.open), divider: !paths.isEmpty))
            list.append(Row("New Project…", "folder.badge.plus", .perform(.setup)))
            list.append(Row("Remove from Projects", "minus.circle", paths.isEmpty ? nil : .page(.remove),
                            help: "Remove from the list without closing the project or deleting files"))
            if current != nil { list.append(Row("Show in Finder", "magnifyingglass", .reveal, divider: true)) }
            if widgets != nil { list.append(Row("Project Widgets", "square.grid.2x2", .page(.widgets))) }
            if live { list.append(Row("Project Settings…", "gearshape", .perform(.settings))) }
            if mobile { list.append(Row("Mobile Control…", "iphone", .perform(.mobile))) }
            return list
        }
    }
}

extension Desktop {
    func refreshProjectList() {
        let listing = MetalPreferenceImport.listing(shared: sharedPreferences, local: preferences,
                                                   sessions: Array(projects.sessions.keys))
        view.recent = listing.recent
        historyPaths = listing.history
    }

    var pickerModel: MetalProjectPickerModel {
        var seen = Set(sharedPreferences.stringArray(forKey: "hiddenProjects") ?? [])
        let paths = (view.recent + projects.sessions.keys.sorted()).filter { seen.insert($0).inserted }
        return MetalProjectPickerModel(paths: paths, history: historyPaths, current: location?.id,
                                       live: engine != nil, widgets: engine != nil && view.localWidgets ? view.snapshot.state.widgets ?? [] : nil,
                                       mobile: mobileControl != nil || engine != nil)
    }

    func toggleProjectPicker() {
        if let picker = view.projectPicker { return picker.dismiss() }
        guard window.attachedSheet == nil else { return }
        refreshProjectList()
        let picker = MetalProjectPicker(model: pickerModel) { [weak self] command in
            guard let self, !view.loading else { return }
            switch command {
            case .perform(let action): handle(action)
            case .reveal:
                if let location { NSWorkspace.shared.activateFileViewerSelecting([location.root]) }
            case .review(let widget): reviewWidget(widget)
            case .install:
                if view.snapshot.state.widgets?.contains(where: { $0.name == "Install App" }) != true { addInstallAppWidget() }
            case .forget(let path): forgetProject(path)
            case .page: break
            }
        }
        picker.present(on: view)
    }

    func forgetProject(_ path: String) {
        var hidden = Set(sharedPreferences.stringArray(forKey: "hiddenProjects") ?? [])
        hidden.insert(path)
        sharedPreferences.set(hidden.sorted(), forKey: "hiddenProjects")
        view.recent.removeAll { $0 == path }
        historyPaths.remove(path)
        for (store, key) in [(sharedPreferences, "recentProjects"), (preferences, "metal.recent")] {
            let recent = store.stringArray(forKey: key) ?? []
            store.set(recent.filter { $0 != path }, forKey: key)
        }
        let markers = preferences.stringArray(forKey: "metal.history") ?? []
        preferences.set(markers.filter { $0 != path }, forKey: "metal.history")
        view.refresh()
    }
}
