import SwiftUI

@main
@MainActor
struct ConductorMobileApp: App {
    @State private var session = AppSession(client: PhoneClient())

    var body: some Scene {
        WindowGroup {
            SessionRoot(session: session)
                .background(PrivacyCover())
        }
    }
}

@Observable @MainActor
final class AppSession {
    let store: MobileStore
    private let client: any PhoneAPI
    private(set) var connection: PhoneConnection?
    private(set) var restored = false
    private(set) var recoveryMessage: String?
    var settingsOpen = false
    var pairingNotice: String?
    private static let unconfirmed = "Couldn’t confirm revocation. Revoke this device on the Mac."

    init(client: any PhoneAPI) {
        self.client = client
        store = MobileStore(client: client)
    }

    func restore() async {
        recoveryMessage = nil
        do {
            _ = try await client.restore()
            connection = await client.info()
            restored = true
        } catch {
            recoveryMessage = error.localizedDescription
        }
    }

    func pair(_ url: URL, _ code: String, _ name: String) async throws {
        try await client.pair(origin: url.absoluteString, code: code, name: name)
        guard let info = await client.info() else { throw PhoneClientError.unauthorized }
        pairingNotice = nil
        store.reset()
        connection = info
    }

    func disconnect(expired: Bool = false) async {
        do {
            try await client.disconnect()
            clearSession(expired: expired)
        } catch {
            clearSession(expired: false)
            restored = false
            recoveryMessage = error.localizedDescription
        }
    }

    func revoke() async throws {
        do {
            try await client.logout()
            clearSession(expired: false)
        } catch {
            // An expired access token or a lost renewal does not prove that
            // the Mac revoked the pairing. Clear this device in either case.
            await disconnect(expired: true)
            pairingNotice = Self.unconfirmed
            if recoveryMessage != nil { recoveryMessage = Self.unconfirmed + " " + PhoneClientError.storage.localizedDescription }
            throw error
        }
    }

    private func clearSession(expired: Bool) {
        settingsOpen = false
        connection = nil
        store.reset()
        if expired { pairingNotice = Self.unconfirmed }
    }

    func updateConnection() async {
        if let info = await client.info(), info.deviceID == connection?.deviceID {
            connection = info
        }
    }

    func run(active: Bool) async {
        await client.setActive(active)
        guard active, !Task.isCancelled else { return }
        // The first authorized read reconnects and rotates credentials if due.
        // Let the store report errors and pace offline retries.
        await store.run()
    }
}

struct SessionRoot: View {
    @Environment(\.scenePhase) private var scenePhase
    @Bindable var session: AppSession

    var body: some View {
        Group {
            if let message = session.recoveryMessage {
                ContentUnavailableView {
                    Label("Connection unavailable", systemImage: "lock.circle")
                } description: {
                    Text(message)
                } actions: {
                    Button("Try again") { Task { await session.restore() } }
                }
            } else if !session.restored {
                ProgressView("Opening Conductor…")
            } else if session.connection != nil {
                ProjectBrowser()
                    .environment(session.store)
                    .environment(session)
                    .sheet(isPresented: $session.settingsOpen) {
                        if let info = session.connection, let url = URL(string: info.origin) {
                            ConnectionView(
                                origin: url, deviceName: info.deviceName, deviceID: info.deviceID,
                                expiresAt: info.expiresAt,
                                isOffline: session.store.isOffline,
                                onRetry: { Task { await session.store.refresh() } },
                                onDisconnect: { Task { await session.disconnect() } },
                                onRevoke: session.revoke
                            )
                            .task { await session.updateConnection() }
                        }
                    }
            } else {
                PairingView(onPair: session.pair)
                    .alert("Pair again", isPresented: Binding(
                        get: { session.pairingNotice != nil },
                        set: { if !$0 { session.pairingNotice = nil } }
                    )) {
                        Button("OK", role: .cancel) { }
                    } message: { Text(session.pairingNotice ?? "") }
            }
        }
        .task { if !session.restored { await session.restore() } }
        .task(id: scenePhase == .active ? session.connection?.deviceID : nil) {
            await session.run(active: scenePhase == .active && session.connection != nil)
        }
        .onChange(of: session.store.unauthorized) { _, value in
            if value { Task { await session.disconnect(expired: true) } }
        }
    }
}
