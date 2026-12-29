import Foundation

/// The only process that owns delegated app-servers and phone listeners.
/// Project mutations, tool execution and durable data remain in the host.
public enum ManagementDaemon {
    @MainActor
    public static func run() async {
        let services = ManagementServices()
        await DaemonService.run(.management, onStop: {
            await services.retire(stopping: true)
        }, onAppDetach: {
            await services.cancelPairings()
        }, onIdle: {
            await services.endAccess()
        }, onHostDetach: {
            await services.retire(stopping: false)
        }) { method, payload in
            try await services.handle(method, payload)
        }
    }
}

/// Transport fences a replacement host until retire() returns. Drop access
/// to the outgoing generation before suspending, then wait for subprocesses
/// (including already-closing ones) to exit before creating fresh services.
@MainActor final class ManagementServices {
    struct Generation: Sendable {
        let providers: ManagementProviders
        let chats: ManagementSideChats
        let mobile: ManagementMobile

        @MainActor init(providers: ManagementProviders = ManagementProviders(),
                        chats: ManagementSideChats = ManagementSideChats(),
                        mobile: ManagementMobile? = nil) {
            self.providers = providers
            self.chats = chats
            self.mobile = mobile ?? ManagementMobile()
        }

        func handle(_ method: String, _ payload: Data) async throws -> Data {
            switch method {
            case "provider.call":
                let request = try DaemonRPC.decode(ProviderRequest.self, from: payload)
                return try await DaemonRPC.encode(providers.call(request))
            case "side.reply", "side.cancel":
                return try await chats.handle(method, payload)
            case "mobile.control":
                return try await mobile.handle(payload)
            default:
                throw ConductorError("Unknown management request.")
            }
        }
    }

    private let makeGeneration: @MainActor () -> Generation
    private var current: Generation?
    private var retirement: Task<Void, Never>?
    private var stopping = false

    init(makeGeneration: @escaping @MainActor () -> Generation = { Generation() }) {
        self.makeGeneration = makeGeneration
        current = makeGeneration()
    }

    func handle(_ method: String, _ payload: Data) async throws -> Data {
        try Task.checkCancellation()
        guard let current else { throw ConductorError("The project host is reconnecting.") }
        return try await current.handle(method, payload)
    }

    func endAccess() async { await current?.mobile.endAccess() }
    func cancelPairings() async { await current?.mobile.cancelPairings() }

    func retire(stopping: Bool) async {
        if stopping { self.stopping = true }
        if let retirement { await retirement.value; return }
        guard let generation = current else { return }
        current = nil
        let retirement = Task {
            async let providers: Void = generation.providers.stop()
            async let chats: Void = generation.chats.stop()
            generation.mobile.stop()
            _ = await (providers, chats)
        }
        self.retirement = retirement
        await retirement.value
        self.retirement = nil
        if !self.stopping { current = makeGeneration() }
    }
}
