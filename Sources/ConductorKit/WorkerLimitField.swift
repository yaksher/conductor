import AppKit
import ConductorCore
import SwiftUI

struct SlotPreference {
    static let workers = SlotPreference(key: "defaultMaxWorkers", fallback: ProjectSettings.defaultMaxWorkers)
    static let subagents = SlotPreference(key: "defaultMaxSubagents", fallback: ProjectSettings.defaultMaxSubagents)

    let key: String
    let fallback: Int

    var value: Int { checked(UserDefaults.standard.integer(forKey: key)) }

    func checked(_ stored: Int) -> Int {
        ProjectSettings.workerLimitRange.contains(stored) ? stored : fallback
    }
}

struct WorkerLimitField: View {
    @Binding var text: String
    let fallback: Int
    let title: String

    static let invalidMessage = "Enter a whole number from 1 to 64."

    static func value(_ text: String) -> Int? {
        guard let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              ProjectSettings.workerLimitRange.contains(value) else { return nil }
        return value
    }

    var body: some View {
        HStack(spacing: 6) {
            TextField(title, text: $text)
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .textFieldStyle(.roundedBorder)
                .frame(width: 54)
            Stepper(title, value: Binding(
                get: { Self.value(text) ?? fallback },
                set: { text = String($0) }
            ), in: ProjectSettings.workerLimitRange)
            .labelsHidden()
        }
        .fixedSize()
    }
}

struct SlotLimitFields: View {
    @Binding var workers: String
    @Binding var subagents: String
    let workerFallback: Int
    let subagentFallback: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            row("Workers and coordinators", $workers, workerFallback)
            row("One-shot subagents", $subagents, subagentFallback)
        }
    }

    private func row(_ title: String, _ text: Binding<String>, _ fallback: Int) -> some View {
        HStack {
            Text(title)
            Spacer()
            WorkerLimitField(text: text, fallback: fallback, title: title)
        }
    }
}

struct GlobalSettingsView: View {
    let background: BackgroundMode
    @AppStorage(AppAppearance.preferenceKey) private var appearance = AppAppearance.system
    @AppStorage(SlotPreference.workers.key) private var savedWorkers = ProjectSettings.defaultMaxWorkers
    @AppStorage(SlotPreference.subagents.key) private var savedSubagents = ProjectSettings.defaultMaxSubagents
    @State private var editedWorkers: String?
    @State private var editedSubagents: String?

    var body: some View {
        let workers = SlotPreference.workers.checked(savedWorkers)
        let subagents = SlotPreference.subagents.checked(savedSubagents)
        let workerText = Binding(get: { editedWorkers ?? String(workers) }, set: { editedWorkers = $0 })
        let subagentText = Binding(get: { editedSubagents ?? String(subagents) }, set: { editedSubagents = $0 })
        let workerValue = WorkerLimitField.value(workerText.wrappedValue)
        let subagentValue = WorkerLimitField.value(subagentText.wrappedValue)
        let invalid = workerValue == nil || subagentValue == nil

        VStack(alignment: .leading, spacing: 14) {
            Picker("Appearance", selection: $appearance) {
                ForEach(AppAppearance.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            Line()
            BackgroundSettings(mode: background)
            Line()
            Labeled("Concurrent turns for new projects") {
                SlotLimitFields(workers: workerText, subagents: subagentText,
                                workerFallback: workers, subagentFallback: subagents)
                Text("The conductor has its own slot. Existing projects keep their limits.")
                    .font(.callout).foregroundStyle(Color.mutedInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if invalid {
                Text(WorkerLimitField.invalidMessage).font(.callout).foregroundStyle(Color.trouble)
            }
            HStack {
                Spacer()
                Button("Save") {
                    guard let workerValue, let subagentValue else { return }
                    savedWorkers = workerValue
                    savedSubagents = subagentValue
                    editedWorkers = nil
                    editedSubagents = nil
                }
                .keyboardShortcut(.defaultAction)
                .disabled(invalid || (workerValue == workers && subagentValue == subagents))
            }
        }
        .padding(24)
        .frame(width: 430)
        .foregroundStyle(Color.ink)
        .tint(Color.brand)
        .background(Color.canvas)
        .onChange(of: appearance) { _, mode in
            NSApplication.shared.appearance = mode.nativeAppearance
        }
        .onDisappear {
            editedWorkers = nil
            editedSubagents = nil
        }
    }
}
