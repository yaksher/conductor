import AppKit
import ConductorCore
import SwiftUI

@MainActor @Observable
final class SettingsDraft {
    private(set) var initial: ProjectSettings
    var settings: ProjectSettings
    var workerLimitText: String {
        didSet {
            if let value = WorkerLimitField.value(workerLimitText) { settings.maxWorkers = value }
        }
    }
    var coordinatorLimitText: String {
        didSet {
            if let value = WorkerLimitField.value(coordinatorLimitText) { settings.maxCoordinators = value }
        }
    }
    var subagentLimitText: String {
        didSet {
            if let value = WorkerLimitField.value(subagentLimitText) { settings.maxSubagents = value }
        }
    }
    var useForNewProjects = false
    private(set) var saving = false
    var hasValidLimits: Bool {
        WorkerLimitField.value(workerLimitText) != nil && WorkerLimitField.value(coordinatorLimitText) != nil &&
            WorkerLimitField.value(subagentLimitText) != nil
    }
    var isProtected: Bool { saving || useForNewProjects || settings != initial || !hasValidLimits }

    init(_ settings: ProjectSettings) {
        initial = settings
        self.settings = settings
        workerLimitText = String(settings.maxWorkers)
        coordinatorLimitText = String(settings.maxCoordinators)
        subagentLimitText = String(settings.maxSubagents)
    }

    func setModel(_ id: String, enabled: Bool, catalog: [ModelOption]) {
        var proposed = settings
        proposed.modelOverrides[id] = enabled
        guard !proposed.enabledModels(from: catalog).isEmpty else { return }
        updateModelSettings(proposed, catalog: catalog)
    }

    func resetModels(catalog: [ModelOption]) {
        var proposed = settings
        proposed.modelOverrides.removeAll()
        updateModelSettings(proposed, catalog: catalog)
    }

    private func updateModelSettings(_ proposed: ProjectSettings, catalog: [ModelOption]) {
        var updated = proposed
        if !catalog.isEmpty {
            let enabledIDs = Set(updated.enabledModels(from: catalog).map(\.id))
            if let id = updated.defaultWorker.model, !enabledIDs.contains(id) { updated.defaultWorker = .init() }
            if let id = updated.defaultSubagent.model, !enabledIDs.contains(id) { updated.defaultSubagent = .init() }
        }
        settings = updated
    }

    /// Save one immutable edit. If the text view committed another edit while
    /// the dispatcher was busy, keep it open against the new baseline.
    func save(using configure: (ProjectSettings, ProjectSettings) async throws -> Void) async throws -> Bool {
        guard !saving else { return false }
        guard hasValidLimits else { throw ConductorError(WorkerLimitField.invalidMessage) }
        guard isProtected else { return true }
        let proposal = settings, saveDefaults = useForNewProjects
        saving = true
        defer { saving = false }
        try await configure(proposal, initial)
        initial = proposal
        if saveDefaults { try PromptDefaults.save(proposal.prompts) }
        return settings == proposal && useForNewProjects == saveDefaults && hasValidLimits
    }
}

struct SettingsSheet: View {
    let project: ProjectWindow
    @State var page: SettingsPage
    private let draft: SettingsDraft
    @Binding private var settings: ProjectSettings
    @Binding private var useForNewProjects: Bool
    @State private var problem: String?
    @State private var confirmAccess = false
    @State private var confirmDiscard = false
    @State private var promptRole: AgentRole
    @State private var promptID: String?
    @State private var scheduleEdit: ScheduleEdit?

    init(project: ProjectWindow, page: SettingsPage) {
        self.project = project
        self.page = page
        let draft = project.settingsDraft ?? SettingsDraft(project.state.settings)
        self.draft = draft
        self._settings = Bindable(draft).settings
        self._useForNewProjects = Bindable(draft).useForNewProjects
        self._promptRole = State(initialValue: project.remoteMode ? .worker : project.agent.role)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Project settings").font(.system(size: 19, weight: .semibold))
                Spacer()
                Text(project.location.name).foregroundStyle(Color.mutedInk).lineLimit(1)
            }
            Picker("Settings", selection: $page) {
                ForEach(SettingsPage.allCases.filter { !project.remoteMode || $0 != .schedules }, id: \.self) {
                    Text($0.rawValue).tag($0)
                }
            }.labelsHidden().pickerStyle(.segmented)
            Group {
                if page == .prompts {
                    PromptSettings(library: $settings.prompts, standing: settings.instructions, role: promptRole,
                                   selectedID: promptID)
                        .padding(.vertical, 3)
                } else {
                    settingsContent
                }
            }.frame(height: 374)
            if let problem = draft.hasValidLimits ? problem : WorkerLimitField.invalidMessage {
                Text(problem).font(.callout).foregroundStyle(Color.trouble).textSelection(.enabled)
            }
            HStack(spacing: 9) {
                if page == .prompts || useForNewProjects {
                    Toggle("Save these prompts as defaults for new projects", isOn: $useForNewProjects)
                        .toggleStyle(.checkbox).controlSize(.small)
                        .help("Copies this library and role order. Standing instructions, memory and files stay in this project.")
                }
                Spacer()
                if draft.saving { ProgressView().controlSize(.small) }
                Button("Cancel") {
                    if draft.isProtected { confirmDiscard = true }
                    else { project.finishSettings(draft) }
                }.buttonStyle(FilledStyle(prominent: false)).keyboardShortcut(.cancelAction)
                Button(draft.isProtected ? "Save changes" : "Done") {
                    if settings.permissions.sandbox == .full && draft.initial.permissions.sandbox != .full { confirmAccess = true }
                    else { save() }
                }.buttonStyle(FilledStyle()).keyboardShortcut(.defaultAction).disabled(!draft.hasValidLimits)
            }
        }
        .padding(24).frame(width: 734).background(Color.canvas)
        .disabled(draft.saving)
        .interactiveDismissDisabled(draft.isProtected)
        .confirmationDialog("Discard unsaved project settings?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard changes", role: .destructive) { project.finishSettings(draft) }
            Button("Keep editing", role: .cancel) {}
        }
        .confirmationDialog("Allow full access for workers?", isPresented: $confirmAccess, titleVisibility: .visible) {
            Button("Enable full access", role: .destructive) { save() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Workers and their subagents can run commands outside the workspace and use the network without a Codex sandbox. This affects future turns in this project.")
        }
        .sheet(item: $scheduleEdit) { edit in ScheduleSheet(project: project, existing: edit.value) }
    }

    private var settingsContent: some View {
        OverflowScrollView {
                VStack(alignment: .leading, spacing: 17) {
                    switch page {
                    case .project: projectSettings
                    case .prompts: EmptyView()
                    case .context: contextSettings
                    case .permissions: permissionSettings
                    case .account: accountSettings
                    case .schedules: schedules
                    }
                }.padding(.horizontal, 2).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func save() {
        problem = nil
        Task {
            guard draft === project.settingsDraft else { return }
            do {
                let finished = try await draft.save { settings, initial in
                    try await project.client.configure(settings, replacing: initial)
                }
                if finished { project.finishSettings(draft) }
            } catch { problem = error.localizedDescription }
        }
    }

    @ViewBuilder private var projectSettings: some View {
        let catalog = project.snapshot.allModels
        let enabled = settings.enabledModels(from: catalog)
        Labeled("Main checkout") {
            Text(project.location.root.path).font(.callout.monospaced()).textSelection(.enabled)
        }
        Labeled("Worker stop messages") {
            let state = project.snapshot.state
            let leads = state.orderedAgents.filter { $0.role == .coordinator && !$0.retired && state.isCurrentMember($0) }
            Picker("Send to", selection: $settings.workerStopRecipient) {
                Text("Conductor").tag(String?.none)
                ForEach(leads) { lead in
                    Text(lead.path).tag(Optional(lead.id))
                }
                if let old = settings.workerStopRecipient, !leads.contains(where: { $0.id == old }) {
                    Text("Conductor (coordinator unavailable)").tag(Optional(old))
                }
            }
            Text("Conductor receives the message if the selected coordinator is paused or unavailable.")
                .font(.callout).foregroundStyle(Color.mutedInk)
        }
        Labeled("Concurrent turns") {
            SlotLimitFields(workers: Bindable(draft).workerLimitText, coordinators: Bindable(draft).coordinatorLimitText,
                            subagents: Bindable(draft).subagentLimitText,
                            workerFallback: settings.maxWorkers,
                            coordinatorFallback: settings.maxCoordinators, subagentFallback: settings.maxSubagents)
            Text("Each active side chat reply uses one subagent slot. The conductor has its own slot. Lowering a limit lets running turns finish.")
                .font(.callout).foregroundStyle(Color.mutedInk)
        }
        Line()
        modelSettings(catalog: catalog, enabled: enabled)
        Labeled("New workers and coordinators") {
            let name = ModelOption.automatic(in: enabled)?.name
            ModelFields(models: enabled, selection: $settings.defaultWorker,
                        fallback: name.map { "Automatic · " + $0 } ?? "Automatic")
        }
        Labeled("One-shot subagents") {
            let inheritsWorker = enabled.contains { $0.id == settings.defaultWorker.model }
            ModelFields(models: enabled, selection: $settings.defaultSubagent,
                        fallback: inheritsWorker ? "Use worker default" : "Automatic")
        }
        Text("Automatic prefers a lightweight model from your account. Explicit choices in the composer or a dispatch take priority.")
            .font(.callout).foregroundStyle(Color.mutedInk)
        Line()
        Label("Local projects", systemImage: "desktopcomputer").fontWeight(.medium)
        Text("Workers start on separate Git branches from the current commit. Ticket edits are committed automatically to .conductor/tasks in your main checkout. Messages and worktrees stay on this Mac.")
            .font(.callout).foregroundStyle(Color.mutedInk)
        Button("Show local project data") { NSWorkspace.shared.activateFileViewerSelecting([project.location.storage]) }
    }

    @ViewBuilder private func modelSettings(catalog: [ModelOption], enabled: [ModelOption]) -> some View {
        HStack {
            GroupHeading("Available models")
            Spacer()
            Button("Reset to automatic") { draft.resetModels(catalog: catalog) }
                .disabled(settings.modelOverrides.isEmpty)
                .help("Clear this project's model overrides")
        }
        if catalog.isEmpty {
            Text(project.connected ? "Codex returned no models for this account." :
                    "Model choices will appear when Codex connects and loads your account’s catalog.")
                .font(.callout).foregroundStyle(Color.mutedInk)
        } else {
            let enabledIDs = Set(enabled.map(\.id))
            Text("Choose the models available in this project. Keep at least one model enabled.")
                .font(.callout).foregroundStyle(Color.mutedInk)
            VStack(alignment: .leading, spacing: 8) {
                ForEach(catalog) { model in
                    let isLast = enabledIDs.count == 1 && enabledIDs.contains(model.id)
                    Toggle(isOn: Binding(get: {
                        settings.enabledModels(from: catalog).contains { $0.id == model.id }
                    }, set: { enabled in
                        draft.setModel(model.id, enabled: enabled, catalog: catalog)
                    })) {
                        HStack {
                            Text(model.name)
                            if model.name != model.id {
                                Text(model.id).font(.caption.monospaced()).foregroundStyle(Color.mutedInk)
                            }
                            Spacer()
                            if settings.modelOverrides[model.id] == nil {
                                Text("Automatic").font(.caption).foregroundStyle(Color.mutedInk)
                            }
                        }
                    }
                    .toggleStyle(.checkbox)
                    .disabled(isLast)
                    .help(isLast ? "Enable another model before turning this one off." : model.id)
                }
            }
            .padding(12)
            .background(Color.panel, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    @ViewBuilder private var contextSettings: some View {
        Labeled("Standing instructions for all roles") {
            MultilineEditor(text: $settings.instructions, height: 80)
        }
        HStack {
            Text("These follow each role’s system prompt.")
                .font(.callout).foregroundStyle(Color.mutedInk)
            Spacer()
            Menu("Move to role…") {
                ForEach(AgentRole.allCases, id: \.self) { role in
                    Button(role.title) {
                        promptID = settings.moveStandingInstructions(to: role)
                        promptRole = role
                        page = .prompts
                    }
                }
            }.fixedSize().disabled(settings.instructions.clean.isEmpty)
                .help("Move this text into a new prompt for one role. You can share it with others in Prompts.")
        }
        Labeled("Project memory") { MultilineEditor(text: $settings.memory, height: 80) }
        Text("Included with new turns. Agents can append notes to memory. Avoid sharing secrets.")
            .font(.callout).foregroundStyle(Color.mutedInk)
        HStack {
            GroupHeading("Shared files and folders")
            Spacer()
            Button("Add…", action: addFiles)
        }
        ForEach(settings.sharedFiles, id: \.self) { file in
            HStack {
                Text(file).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                Spacer()
                IconButton("xmark", "Remove", size: 10) { settings.sharedFiles.removeAll { $0 == file } }
            }
        }
        Text("Shared paths point to the main checkout. Codex also reads the repository’s AGENTS.md instructions.")
            .font(.callout).foregroundStyle(Color.mutedInk)
    }

    private func addFiles() {
        let panel = NSOpenPanel()
        let root = project.location.root
        panel.directoryURL = root
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            let path = url.resolvingSymlinksInPath().path
            guard path.hasPrefix(root.path + "/") else {
                problem = "Choose files or folders inside the main checkout."
                continue
            }
            let relative = String(path.dropFirst(root.path.count + 1))
            if !settings.sharedFiles.contains(relative) { settings.sharedFiles.append(relative) }
        }
    }

    @ViewBuilder private var permissionSettings: some View {
        Labeled("Codex worker sandbox") {
            Picker("Worker sandbox", selection: $settings.permissions.sandbox) {
                ForEach(Sandbox.allCases, id: \.self) { sandbox in Text(sandbox.title).tag(sandbox) }
            }.labelsHidden().pickerStyle(.segmented)
        }
        Text(sandboxHelp).font(.callout).foregroundStyle(settings.permissions.sandbox == .full ? Color.trouble : Color.mutedInk)
        Labeled("Approval policy") {
            Picker("Approval policy", selection: $settings.permissions.mode) {
                ForEach(ApprovalMode.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
            }.labelsHidden().pickerStyle(.segmented)
        }
        switch settings.permissions.mode {
        case .ask: Text("Codex sends requests here for you to review.")
        case .autoReview: Text("Codex reviews eligible actions automatically. Requests that need a person still appear here.")
        case .never: Text("Codex rejects actions that would require approval. Existing sandbox limits still apply.")
        case .granular:
            VStack(alignment: .leading, spacing: 8) {
                Text("Choose which requests can be reviewed. Unchecked categories are denied.")
                    .font(.callout).foregroundStyle(Color.mutedInk)
                Toggle("Sandbox escalation", isOn: $settings.permissions.sandboxApproval)
                Toggle("Command rules", isOn: $settings.permissions.rules)
                Toggle("Skills", isOn: $settings.permissions.skills)
                Toggle("Additional permissions", isOn: $settings.permissions.requestPermissions)
                Toggle("MCP requests", isOn: $settings.permissions.mcpElicitations)
                Toggle("Use automatic review for eligible requests", isOn: $settings.permissions.autoReviewCustom)
            }
        }
        Line()
        Text("Coordinators always start with a read-only shell. Project tools can still dispatch workers, commit tickets and post messages. Changes apply to future turns. Managed Codex rules may further restrict available permissions.")
            .font(.callout).foregroundStyle(Color.mutedInk)
    }

    private var sandboxHelp: String {
        switch settings.permissions.sandbox {
        case .readOnly: "Commands can inspect files. Edits and network access require additional permission."
        case .workspace: "Codex can edit files inside the assigned checkout and temporary directories. Network access is off by default."
        case .full: "Full access removes the Codex sandbox for workers and subagents, including filesystem and network limits."
        }
    }

    @ViewBuilder private var accountSettings: some View {
        if let account = project.snapshot.account {
            Label("Signed in with ChatGPT", systemImage: "checkmark.circle.fill")
                .font(.headline).foregroundStyle(Color.success)
            if let email = account.email { Text(email).textSelection(.enabled) }
            let info = [account.plan?.capitalized, account.workspace].compactMap { $0 }.joined(separator: " · ")
            if !info.isEmpty { Text(info).foregroundStyle(Color.mutedInk) }
            if !account.windows.isEmpty {
                GroupHeading("Codex usage")
                TimelineView(.everyMinute) { tick in
                    ForEach(account.windows) { window in
                        UsageRow(window: window, now: tick.date)
                    }
                }
            }
            Button("Refresh account") { project.run { try await project.client.refreshAccount() } }
        } else if project.connected {
            Button("Refresh account") { project.run { try await project.client.refreshAccount() } }
        } else { ConnectionBanner(project: project) }
        Text("Conductor uses your existing local Codex sign-in. Only ChatGPT sessions can start turns. Account credentials are managed by Codex.")
            .font(.callout).foregroundStyle(Color.mutedInk)
        if let binary = CodexTransport.findExecutable() {
            Text(binary.path).font(.caption.monospaced()).foregroundStyle(Color.faintInk).textSelection(.enabled)
        }
    }

    @ViewBuilder private var schedules: some View {
        HStack {
            GroupHeading("Local schedules")
            Spacer()
            Button("Add schedule…") { scheduleEdit = ScheduleEdit(value: nil) }
        }
        ForEach(project.state.schedules) { schedule in
            HStack(spacing: 12) {
                Button {
                    scheduleEdit = ScheduleEdit(value: schedule)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(schedule.title).fontWeight(.medium)
                        Text((schedule.enabled ? schedule.nextRun.formatted() : "Off") +
                             (schedule.intervalMinutes.map { " · Every \($0) min" } ?? ""))
                            .font(.callout).foregroundStyle(Color.mutedInk)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.buttonStyle(.plain)
                Toggle("Enabled", isOn: Binding(get: { schedule.enabled }, set: { enabled in
                    var value = schedule
                    value.enabled = enabled
                    project.run { try await project.client.schedule(value) }
                })).labelsHidden().toggleStyle(.switch).controlSize(.small)
            }
        }
        Text("Schedules run while this project is open and the Mac is awake. Enable background activity in Global Settings to keep schedules running after you quit. Missed runs are combined when work resumes. Schedule changes are saved immediately.")
            .font(.callout).foregroundStyle(Color.mutedInk)
    }
}

private struct ScheduleEdit: Identifiable {
    let id = UUID()
    let value: ProjectSchedule?
}

struct ScheduleSheet: View {
    let project: ProjectWindow
    var existing: ProjectSchedule?
    @State private var value: ProjectSchedule
    @State private var customMinutes: String
    @State private var custom: Bool
    private var validInterval: Bool {
        !custom || Int(customMinutes).map { (1...525600).contains($0) } == true
    }
    @State private var deleting = false
    @Environment(\.dismiss) private var dismiss

    init(project: ProjectWindow, existing: ProjectSchedule?) {
        self.project = project
        self.existing = existing
        let interval = existing?.intervalMinutes
        _customMinutes = State(initialValue: String(interval ?? 5))
        _custom = State(initialValue: interval.map { ![60, 1440, 10080].contains($0) } ?? false)
        self._value = State(initialValue: existing ?? .init(title: "", prompt: "", nextRun: Date().addingTimeInterval(3600)))
    }

    var body: some View {
        SheetForm(title: existing == nil ? "New schedule" : "Edit schedule", submit: "Save schedule",
                  allowed: validInterval && !value.title.clean.isEmpty && !value.prompt.clean.isEmpty,
                  action: {
                      var schedule = value
                      if custom { schedule.intervalMinutes = Int(customMinutes) }
                      try await project.client.schedule(schedule)
                  }) {
            Labeled("Name") { TextField("Schedule name", text: $value.title).textFieldStyle(.roundedBorder) }
            Labeled("Prompt") { MultilineEditor(text: $value.prompt, height: 88) }
            Picker("Thread", selection: $value.agentID) {
                ForEach(project.state.orderedAgents.filter { !$0.retired && $0.role != .subagent }) { agent in
                    Text(agent.name).tag(agent.id)
                }
            }
            DatePicker("Next run", selection: $value.nextRun)
            Picker("Repeat", selection: Binding<Int?>(
                get: { custom ? 0 : value.intervalMinutes },
                set: { custom = $0 == 0; if !custom { value.intervalMinutes = $0 } }
            )) {
                Text("Once").tag(Int?.none)
                Text("Every few minutes…").tag(Optional(0))
                Text("Hourly").tag(Optional(60))
                Text("Daily").tag(Optional(1440))
                Text("Weekly").tag(Optional(10080))
            }
            if custom {
                HStack {
                    Text("Every")
                    TextField("Minutes", text: $customMinutes).frame(width: 76)
                    Text(customMinutes == "1" ? "minute" : "minutes")
                }
                if !validInterval { Text("Enter 1 to 525600 whole minutes.").foregroundStyle(Color.trouble) }
            }
            Text("Runs use your ChatGPT plan. Keep this project open and your Mac awake.")
                .font(.callout).foregroundStyle(Color.mutedInk)
            if existing != nil {
                HStack {
                    Toggle("Enabled", isOn: $value.enabled)
                    Spacer()
                    Button("Delete…", role: .destructive) { deleting = true }
                }
            }
        }
        .confirmationDialog("Delete this schedule?", isPresented: $deleting) {
            Button("Delete", role: .destructive) { project.run { try await project.client.removeSchedule(value.id); dismiss() } }
        }
    }
}
