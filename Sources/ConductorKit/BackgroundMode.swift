import ConductorCore
import ServiceManagement
import SwiftUI

struct BackgroundSettings: View {
    let mode: BackgroundMode

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Toggle("Run Conductor in the background", isOn: Binding(get: { mode.enabled }, set: { enable in
                    Task {
                        if enable { await mode.prepare(allowRegistration: true) }
                        else { await mode.disable(confirmInterruption: confirmInterruption) }
                    }
                }))
                .toggleStyle(.switch)
                .disabled(mode.changing || (!mode.enabled && !mode.canRegister))
                if mode.changing { ProgressView().controlSize(.small) }
            }
            Text("Keep agents, multiplayer hosting and mobile control running after you quit. A menu bar item starts at login. Changes apply immediately.")
                .font(.callout).foregroundStyle(Color.mutedInk)
            if let explanation = mode.explanation {
                Text(explanation).font(.callout).foregroundStyle(Color.trouble)
            }
            if mode.enabled {
                HStack {
                    Button("Restart Menu Bar Item") { Task { await mode.restart() } }
                        .help("Restart the menu bar item without changing your login settings.")
                    Button("Repair Menu Bar Registration") { Task { await mode.repair() } }
                        .help("Remove and register the login item again if it stopped launching after an update.")
                }
                .disabled(mode.changing)
            }
            if mode.status == .requiresApproval {
                HStack {
                    Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                    Button("Remove Request") { Task { await mode.disable() } }
                }
                .disabled(mode.changing)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .task {
            while !Task.isCancelled {
                await mode.checkConnection()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func confirmInterruption() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Turn off background activity anyway?"
        alert.informativeText = "Conductor hasn’t reconnected to both services. Turning off the menu bar item now may interrupt work, multiplayer hosting or mobile control."
        alert.addButton(withTitle: "Keep On")
        alert.addButton(withTitle: "Turn Off Anyway").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }
}
