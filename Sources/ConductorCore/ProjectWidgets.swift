import Foundation

public struct ProjectWidget: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let revision: UUID
    public let name: String
    public let icon: String
    public let script: String

    func description(source: Bool) -> JSONValue {
        var result: JSONValue = ["id": .string(id), "name": .string(name), "icon": .string(icon)]
        if source { result["script"] = .string(script) }
        return result
    }
}

struct WidgetGrant {
    let revision: UUID
    let expires: ContinuousClock.Instant
}

extension ProjectEngine {
    private func checkWidgetAccess() throws {
        try writable()
        guard !isClient, mayRun(state.conductor) else { throw ConductorError("Widgets require a local project.") }
    }

    func widgetTool(_ args: JSONValue, agent: Agent) throws -> String {
        try checkWidgetAccess()
        guard agent.id == Agent.mainID, agent.role == .conductor, agent.multiplayerSession == nil else {
            throw ConductorError("Only the local Conductor can manage widgets.")
        }
        var widgets = state.widgets ?? []
        let action = args["action"].string
        if action == "list" { return JSONValue.array(widgets.map { $0.description(source: false) }).compact }
        let existing = widgets.firstIndex { $0.id == args["id"].string }
        if action == "inspect", let existing { return widgets[existing].description(source: true).compact }
        if action == "remove", let existing {
            try removeWidget(widgets[existing])
            return "Removed."
        }
        guard (action == "install" && args["id"] == .null && widgets.count < 32) ||
                (action == "update" && existing != nil) else {
            throw ConductorError("List existing widgets and check the id. Each project supports 32 widgets.")
        }
        guard let name = args["name"].string?.trimmed, (1...48).contains(name.count),
              !name.unicodeScalars.contains(where: { $0.properties.isBidiControl || CharacterSet.controlCharacters.contains($0) }),
              let icon = args["icon"].string, (1...80).contains(icon.count),
              icon.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == ".") }),
              let script = args["script"].string, !script.trimmed.isEmpty, script.utf8.count <= 32768,
              !script.unicodeScalars.contains(where: { $0.properties.isBidiControl ||
                  ($0.properties.generalCategory == .control && $0 != "\n" && $0 != "\t") }) else {
            throw ConductorError("Supply a short name, an SF Symbol name and reviewable zsh source up to 32 KiB.")
        }
        let id = existing.map { widgets[$0].id } ?? uniqueID("widget")
        guard !widgets.contains(where: { $0.id != id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
            throw ConductorError("That name is already used. Update the existing widget by id.")
        }
        let item = ProjectWidget(id: id, revision: UUID(), name: name, icon: icon, script: script)
        if let existing {
            if widgets[existing].description(source: true) == item.description(source: true) {
                return item.description(source: false).compact
            }
            widgets[existing] = item
        } else { widgets.append(item) }
        state.widgets = widgets
        guard checkpoint() else { throw ConductorError("Could not save widgets.") }
        return item.description(source: false).compact
    }

    package func removeWidget(_ widget: ProjectWidget) throws {
        try checkWidgetAccess()
        guard let index = state.widgets?.firstIndex(of: widget) else { throw ConductorError("Widget changed. Reopen it.") }
        state.widgets?.remove(at: index)
        guard checkpoint() else { throw ConductorError("Could not remove widget.") }
    }

    // Only the authenticated desktop receives this capability. It never enters the shell or journal.
    package func beginWidget(_ widget: ProjectWidget) throws -> UUID {
        try checkWidgetAccess()
        guard state.widgets?.contains(widget) == true, !state.paused, !state.conductor.paused else {
            throw ConductorError("The project is paused or the widget changed. Review the current version.")
        }
        widgetRuns = widgetRuns.filter { $0.value.expires > .now }
        let run = UUID()
        widgetRuns[run] = WidgetGrant(revision: widget.revision, expires: .now.advanced(by: .seconds(3600)))
        return run
    }

    package func endWidget(_ run: UUID) { widgetRuns[run] = nil }

    package func widgetCall(_ run: UUID, name: String, args: JSONValue) async throws -> String {
        try checkWidgetAccess()
        try Task.checkCancellation()
        guard let grant = widgetRuns[run], grant.expires > .now,
              state.widgets?.contains(where: { $0.revision == grant.revision }) == true,
              !state.paused, !state.conductor.paused, args.object != nil,
              ProjectTools.definitions(for: state.conductor).contains(where: { $0.name == name }) else {
            throw ConductorError("This widget or project tool is no longer available.")
        }
        var caller = state.conductor
        caller.run = nil
        let call = ToolCall(id: .null, threadID: "", turnID: "", name: name, arguments: args)
        return try await executeProjectTool(call, agent: caller, widgetRun: run)
    }
}

extension ProjectWidget {
    // A template installed on demand. The desktop reviews the same source that runs.
    static let appInstaller = #"""
    set -eu
    fail() { print -ru2 -- "$1"; exit 1; }
    [[ -n "$WIDGET_FILE" && "$WIDGET_FILE" == /*.app && -d "$WIDGET_FILE" && ! -L "$WIDGET_FILE" ]] ||
        fail 'Drop a local .app bundle onto Install App.'
    sourceApp="${WIDGET_FILE:A}"
    applications=/Applications
    destination="$applications/${sourceApp:t}"
    [[ "$sourceApp" != "$destination" && "$sourceApp" != "$destination/"* && ! -L "$destination" ]] ||
        fail 'Choose a separate source bundle and a real destination.'
    bundleID() { /usr/bin/plutil -extract CFBundleIdentifier raw "$1/Contents/Info.plist"; }
    /usr/bin/codesign --verify --deep --strict "$sourceApp"
    identifier=$(bundleID "$sourceApp")
    [[ -n "$identifier" ]] || fail 'Missing bundle identifier.'
    if [[ -e "$destination" ]]; then
        [[ -d "$destination" && "$(bundleID "$destination")" == "$identifier" ]] ||
            fail 'The installed app has a different bundle identifier.'
    fi
    staging=$(/usr/bin/mktemp -d "$applications/.widget-install.XXXXXXXX")
    print -r -- "Staging in $staging"
    /usr/bin/ditto "$sourceApp" "$staging/new.app"
    /usr/bin/codesign --verify --deep --strict "$staging/new.app"
    [[ "$(bundleID "$staging/new.app")" == "$identifier" ]] || fail 'The staged app changed.'
    if [[ -e "$destination" ]]; then
        /bin/mv "$destination" "$staging/previous.app"
        print -r -- "Previous version saved at $staging/previous.app"
    fi
    if ! /bin/mv "$staging/new.app" "$destination"; then
        if [[ -d "$staging/previous.app" && ! -e "$destination" ]]; then
            /bin/mv "$staging/previous.app" "$destination"
        fi
        fail 'Could not install the app.'
    fi
    if [[ ! -e "$staging/previous.app" ]]; then /bin/rmdir "$staging"; fi
    print -r -- "Installed $destination. Quit and reopen it to use this build."
    """#
}

extension ProjectEngine {
    package func installAppWidget() throws {
        _ = try widgetTool(["action": "install", "name": "Install App", "icon": "square.and.arrow.down",
                            "script": .string(ProjectWidget.appInstaller)], agent: state.conductor)
    }
}
