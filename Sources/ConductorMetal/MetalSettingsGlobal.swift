import AppKit
import ConductorCore
import ServiceManagement

@MainActor final class MetalSettingsGlobal {
    let dialog = Dialog("Global settings", icon: "gearshape")
    private let background: BackgroundMode
    private let preferences: UserDefaults
    private let service = MetalSettingsForm(frame: NSRect(x: 0, y: 0, width: 472, height: 220))
    private let limits = MetalSettingsForm(frame: NSRect(x: 0, y: 0, width: 490, height: 110))
    private let initial: [Int]
    private var edited: [String]
    private var watch: Task<Void, Never>?

    init(background: BackgroundMode? = nil, preferences: UserDefaults = MetalPreferenceImport.shared) {
        self.background = background ?? .shared
        self.preferences = preferences
        let values = MetalSettingsDefaults.limits(defaults: preferences)
        initial = [values.workers, values.coordinators, values.subagents]
        edited = initial.map(String.init)
    }

    func present(_ parent: NSWindow) {
        dialog.section("Appearance", icon: "circle.lefthalf.filled")
        let modes = ["system", "light", "dark"]
        let mode = MetalSettingsDefaults.appearance(defaults: preferences)
        let appearance = dialog.tabs(modes.map(\.capitalized), selected: modes.firstIndex(of: mode) ?? 0)
        limits.bind(appearance) { [preferences] in
            guard modes.indices.contains(appearance.selectedSegment) else { return }
            preferences.set(modes[appearance.selectedSegment], forKey: "appAppearance")
            MetalSettingsDefaults.applyAppearance(defaults: preferences)
        }
        dialog.label("Applies immediately to all windows. System follows your Mac’s appearance.")
        dialog.section("Background activity", icon: "menubar.rectangle")
        background.refresh()
        renderService()
        // Keep the section height stable while macOS changes the login item status.
        let container = NSScrollView()
        container.drawsBackground = false
        container.hasVerticalScroller = true
        container.autohidesScrollers = true
        container.documentView = service
        dialog.custom(container, height: min(218, max(150, service.frame.height)))
        dialog.section("Concurrent turns for new projects", icon: "person.3")
        for (i, name) in ["Workers", "Coordinators", "One-shot subagents"].enumerated() {
            limits.limit(name, edited[i]) { [self] text in
                edited[i] = text
                update()
            }
        }
        dialog.custom(limits, height: limits.frame.height)
        dialog.label("The conductor has its own slot. Existing projects keep their limits.")
        dialog.shouldClose = { [weak self] index in self?.shouldClose(index) ?? true }
        dialog.present(["Save"], parent: parent) { [self] _ in
            watch?.cancel()
            service.clear()
            limits.clear()
        }
        update()
        watch = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self, !dialog.busy else { continue }
                let status = background.status, explanation = background.explanation
                let changing = background.changing
                await background.checkConnection()
                guard !Task.isCancelled, !dialog.busy else { continue }
                if status != background.status || explanation != background.explanation || changing != background.changing {
                    renderService()
                }
            }
        }
    }

    private func update() {
        let values = edited.compactMap(MetalSettingsDefaults.value)
        dialog.buttons.first?.isEnabled = values.count == 3 && values != initial && !dialog.busy
        dialog.problem(values.count == 3 ? "" : MetalSettingsDefaults.invalidMessage)
        MetalChrome.refresh(in: limits)
    }

    private func shouldClose(_ index: Int?) -> Bool {
        guard !dialog.busy else { return false }
        let values = edited.compactMap(MetalSettingsDefaults.value)
        if index == nil {
            guard values != initial else { return true }
            Dialog("Discard unsaved turn limits?", "Appearance and background changes already took effect.")
                .present(["Discard changes"], close: "Keep editing", cautious: true, parent: dialog.panel) { [weak self] in
                    if $0 == 0 { self?.dialog.dismiss() }
                }
            return false
        }
        guard values.count == 3 else { update(); return false }
        for i in values.indices where values[i] != initial[i] {
            preferences.set(values[i], forKey: MetalSettingsDefaults.keys[i])
        }
        return true
    }

    private func perform(_ action: @escaping @MainActor () async -> Void) {
        guard !dialog.busy else { return }
        dialog.busy = true
        renderService()
        Task {
            await action()
            dialog.busy = false
            renderService()
            update()
        }
    }

    private func renderService() {
        service.clear()
        let available = !background.changing && !dialog.busy
        service.check("Run Conductor in the background", on: background.enabled,
                      enabled: available && (background.enabled || background.canRegister)) { [self] on in
            perform {
                if on { _ = await self.background.prepare(allowRegistration: true) }
                else {
                    await self.background.disable {
                        Dialog("Turn off background activity anyway?",
                               "Conductor hasn’t reconnected to both services. Turning off the menu bar item now may interrupt work, multiplayer hosting or mobile control.")
                            .show(["Turn off"], cautious: true, parent: self.dialog.panel) == 0
                    }
                }
            }
        }
        service.note("Keep agents, multiplayer hosting and mobile control running after you quit. A menu bar item starts at login. Changes apply immediately.")
        if let message = background.explanation { service.note(message, warning: true) }
        if background.enabled {
            service.button("Restart Menu Bar Item", enabled: available) { [self] in perform { await self.background.restart() } }
            service.button("Repair Menu Bar Registration", enabled: available) { [self] in perform { await self.background.repair() } }
        } else if background.status == .requiresApproval {
            service.button("Open Login Items…", enabled: available) { SMAppService.openSystemSettingsLoginItems() }
            service.button("Remove Request", enabled: available) { [self] in perform { await self.background.disable() } }
        }
        MetalChrome.refresh(in: service)
    }
}
