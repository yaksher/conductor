import AppKit
import ConductorCore
import SwiftUI

enum WorkerLimitPreference {
    static let key = "defaultMaxWorkers"

    static var value: Int {
        let stored = UserDefaults.standard.integer(forKey: key)
        return ProjectSettings.workerLimitRange.contains(stored) ? stored : ProjectSettings.defaultMaxWorkers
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

struct GlobalSettingsView: View {
    @AppStorage(AppAppearance.preferenceKey) private var appearance = AppAppearance.system
    @AppStorage(WorkerLimitPreference.key) private var savedLimit = ProjectSettings.defaultMaxWorkers
    @State private var editedText: String?

    var body: some View {
        let fallback = ProjectSettings.workerLimitRange.contains(savedLimit) ? savedLimit : ProjectSettings.defaultMaxWorkers
        let text = Binding(get: { editedText ?? String(fallback) }, set: { editedText = $0 })
        let value = WorkerLimitField.value(text.wrappedValue)

        VStack(alignment: .leading, spacing: 14) {
            Picker("Appearance", selection: $appearance) {
                ForEach(AppAppearance.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            Line()
            HStack(spacing: 18) {
                Labeled("Default concurrent workers") {
                    Text("Applies when a project is first opened in Conductor. Each project can set its own limit.")
                        .font(.callout).foregroundStyle(Color.mutedInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
                WorkerLimitField(text: text, fallback: fallback, title: "Default concurrent workers")
            }
            if value == nil {
                Text(WorkerLimitField.invalidMessage).font(.callout).foregroundStyle(Color.trouble)
            }
            HStack {
                Spacer()
                Button("Save") {
                    guard let value = WorkerLimitField.value(text.wrappedValue) else { return }
                    savedLimit = value
                    editedText = nil
                }
                .keyboardShortcut(.defaultAction)
                .disabled(value == nil || value == fallback)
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
        .onDisappear { editedText = nil }
    }
}
