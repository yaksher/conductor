import AppKit
import ConductorCore
import SwiftUI

enum PromptDefaults {
    private static let key = "newProjectPrompts"
    static var saved: PromptLibrary? {
        guard let data = UserDefaults.standard.data(forKey: key),
              let value = try? JSONDecoder().decode(PromptLibrary.self, from: data),
              (try? value.validate()) != nil else { return nil }
        return value
    }

    static func save(_ value: PromptLibrary) throws {
        try value.validate()
        UserDefaults.standard.set(try JSONEncoder().encode(value), forKey: key)
    }
}

struct PromptSettings: View {
    @Binding var library: PromptLibrary
    var standing: String
    @State private var role: AgentRole
    @State private var selected: String?
    @State private var previewing = false
    @State private var deleteID: String?
    @State private var replacement: PromptLibrary?
    @State private var savedDefaults: PromptLibrary?
    @FocusState private var focusName: Bool

    init(library: Binding<PromptLibrary>, standing: String, role: AgentRole, selectedID: String? = nil) {
        _library = library
        self.standing = standing
        _role = State(initialValue: role)
        _selected = State(initialValue: selectedID ?? library.wrappedValue.assigned(to: role).first?.id ??
                          library.wrappedValue.prompts.first?.id)
    }

    private var assigned: [InstructionPrompt] { library.assigned(to: role) }
    private var others: [InstructionPrompt] {
        let current = Set(assigned.map(\.id))
        return library.prompts.filter { !current.contains($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Picker("Role", selection: $role) {
                    ForEach(AgentRole.allCases, id: \.self) { Text($0.title).tag($0) }
                }.pickerStyle(.segmented).labelsHidden()
                Button {
                    previewing.toggle()
                } label: {
                    Label(previewing ? "Edit prompts" : "Preview prompt", systemImage: previewing ? "pencil" : "eye")
                        .frame(width: 126)
                }
            }
            HStack(alignment: .top, spacing: 16) {
                promptList.frame(width: 222)
                Line(vertical: true)
                Group {
                    if previewing {
                        preview
                    } else if let selected, let prompt = library.prompt(selected) {
                        editor(prompt).id(selected)
                    } else {
                        VStack(spacing: 10) {
                            Text("Add a prompt to get started.").foregroundStyle(Color.mutedInk)
                            Button("New prompt", action: create)
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            HStack {
                Text("Prompts are joined in order, followed by standing instructions. Changes apply next turn.")
                    .font(.callout).foregroundStyle(Color.mutedInk).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Menu("Defaults") {
                    Button("Load saved defaults…") { replacement = savedDefaults }
                        .disabled(savedDefaults == nil)
                    Button("Restore built-in prompts…") { replacement = .defaults }
                }.fixedSize()
            }
        }
        .onAppear { savedDefaults = PromptDefaults.saved }
        .onChange(of: role) { _, _ in selected = assigned.first?.id ?? library.prompts.first?.id }
        .confirmationDialog("Remove this prompt from the project?",
                            isPresented: Binding(get: { deleteID != nil }, set: { if !$0 { deleteID = nil } }),
                            titleVisibility: .visible, presenting: deleteID) { id in
            Button("Delete prompt", role: .destructive) {
                library.remove(id)
                selected = assigned.first?.id ?? library.prompts.first?.id
            }
        } message: { _ in
            Text("This deletes the prompt for every role. To remove it from one role, uncheck that role instead.")
        }
        .confirmationDialog("Replace the project’s prompts and role assignments?",
                            isPresented: Binding(get: { replacement != nil }, set: { if !$0 { replacement = nil } }),
                            titleVisibility: .visible, presenting: replacement) { newValue in
            Button("Replace prompts", role: .destructive) {
                library = newValue
                selected = assigned.first?.id
                previewing = false
            }
        } message: { _ in
            Text("This replaces the whole prompt library. Cancel project settings to discard changes.")
        }
    }

    private var promptList: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                GroupHeading("Assigned to \(role.rawValue)")
                Spacer()
                IconButton("plus", "Create and assign a new prompt", size: 13, action: create)
            }
            ScrollViewReader { scroller in
                OverflowScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if assigned.isEmpty {
                            Text("No prompts assigned").font(.callout).foregroundStyle(Color.faintInk).padding(6)
                        }
                        ForEach(Array(assigned.enumerated()), id: \.element.id) { offset, prompt in
                            promptRow(prompt, position: offset).id(prompt.id)
                        }
                        if !others.isEmpty {
                            GroupHeading("Other prompts").padding(.top, 10).padding(.bottom, 4)
                            ForEach(others) { prompt in promptRow(prompt).id(prompt.id) }
                        }
                    }
                }
                .onChange(of: selected) { _, value in if let value { scroller.scrollTo(value) } }
            }
            Button(action: create) {
                Label("New prompt", systemImage: "plus").padding(.horizontal, 5).frame(height: 24)
            }.buttonStyle(HoverStyle())
        }
    }

    private func promptRow(_ prompt: InstructionPrompt, position: Int? = nil) -> some View {
        let active = selected == prompt.id && !previewing
        return HStack(spacing: 1) {
            Button {
                selected = prompt.id
                previewing = false
            } label: {
                HStack(spacing: 6) {
                    if let position {
                        Text("\(position + 1)").font(.callout.monospacedDigit()).foregroundStyle(Color.mutedInk)
                            .frame(minWidth: 12)
                    }
                    Text(prompt.name.isEmpty ? "Untitled" : prompt.name)
                        .font(.system(size: 12, weight: active ? .medium : .regular)).lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }.padding(.leading, 6).frame(minHeight: 31)
            }.buttonStyle(HoverStyle())
            if let position {
                IconButton("chevron.up", "Move \(prompt.name) earlier", size: 10) {
                    library.move(prompt.id, for: role, by: -1)
                }.disabled(position == 0)
                IconButton("chevron.down", "Move \(prompt.name) later", size: 10) {
                    library.move(prompt.id, for: role, by: 1)
                }.disabled(position == assigned.count - 1)
            } else {
                IconButton("plus.circle", "Assign \(prompt.name) to \(role.rawValue)", size: 13) {
                    library.assign(prompt.id, to: role)
                    selected = prompt.id
                }
            }
        }
        .padding(.trailing, 2)
        .background(active ? Color.selection : .clear, in: RoundedRectangle(cornerRadius: 7))
    }

    private func field(_ key: WritableKeyPath<InstructionPrompt, String>, of prompt: InstructionPrompt) -> Binding<String> {
        Binding(get: { (library.prompt(prompt.id) ?? prompt)[keyPath: key] }, set: { value in
            guard var edited = library.prompt(prompt.id) else { return }
            edited[keyPath: key] = value
            library.update(edited)
        })
    }

    private func editor(_ prompt: InstructionPrompt) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 5) {
                TextField("Prompt name", text: field(\.name, of: prompt))
                    .textFieldStyle(.roundedBorder).focused($focusName)
                IconButton("plus.square.on.square", "Duplicate prompt", size: 13) {
                    add(name: prompt.name + " copy", text: prompt.text)
                }
                IconButton("trash", "Delete prompt", size: 13) { deleteID = prompt.id }
            }
            GroupHeading("Use for")
            HStack(spacing: 11) {
                ForEach(AgentRole.allCases, id: \.self) { item in
                    Toggle(item.title, isOn: Binding(
                        get: { library.roles(for: prompt.id).contains(item) },
                        set: { library.assign(prompt.id, to: item, enabled: $0) }
                    )).toggleStyle(.checkbox).controlSize(.small)
                }
            }
            GroupHeading("Instructions").padding(.top, 3)
            PlainTextEditor(text: field(\.text, of: prompt), label: "Prompt instructions")
                .padding(6)
                .background(Color.raised, in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.strongStroke))
                .accessibilityLabel("Instructions for \(prompt.name)")
            let count = library.roles(for: prompt.id).count
            Text(count > 1 ? "Edits update all \(count) selected roles." :
                count == 0 ? "This prompt is saved in the library only." : "Check another role to share this prompt.")
                .font(.caption).foregroundStyle(Color.mutedInk)
        }
    }

    private var preview: some View {
        let prompt = library.systemPrompt(for: role, standingInstructions: standing)
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                GroupHeading("\(role.title) system prompt")
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(prompt, forType: .string)
                }.disabled(prompt.isEmpty)
            }
            OverflowScrollView {
                Text(verbatim: prompt.isEmpty ? "No custom system prompt." : prompt)
                    .textSelection(.enabled).font(.system(size: 13))
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }.background(Color.tintPanel, in: RoundedRectangle(cornerRadius: 8))
            Text("Codex also receives the thread identity and tool instructions from Conductor.")
                .font(.caption).foregroundStyle(Color.mutedInk)
        }
    }

    private func create() { add(name: "New prompt", text: "") }
    private func add(name: String, text: String) {
        let prompt = InstructionPrompt(name: name, text: text)
        library.add(prompt, to: [role])
        selected = prompt.id
        previewing = false
        DispatchQueue.main.async { focusName = true }
    }
}
