import Foundation

struct PhoneProject: Codable, Identifiable, Equatable, Sendable {
    let id, name: String
    let ready: Bool
}

struct PhoneConnection: Codable, Equatable, Sendable {
    let origin, deviceName: String
    let expiresAt: Date
    let deviceID: UUID
}

protocol PhoneTerminalAPI: Sendable {
    func terminal(_ request: MobileTerminalRequest) async throws -> MobileTerminalResponse
}

protocol PhoneAPI: Sendable {
    func restore() async throws -> String?
    func info() async -> PhoneConnection?
    func pair(origin: String, code: String, name: String) async throws
    func projects() async throws -> [PhoneProject]
    func send(_ request: MobileRequest, projectID: String) async throws -> MobileResponse
    func logout() async throws
    func disconnect() async throws
    func reconnect() async throws
    func setActive(_ active: Bool) async
}

enum PhoneClientError: LocalizedError, Equatable {
    case invalidOrigin, unauthorized, rateLimited(Int), rejected(Int), invalidResponse, storage, offline

    var errorDescription: String? {
        switch self {
        case .invalidOrigin: "Enter an HTTPS address with no path, query, or fragment."
        case .unauthorized: "The Mac declined access. Pair again with a new code."
        case .rateLimited(let seconds): "Try again in \(seconds) second\(seconds == 1 ? "" : "s")."
        case .rejected(403): "This project is unavailable. Refresh the project list."
        case .rejected(let status): "The Mac declined the request (\(status))."
        case .invalidResponse: "Unexpected response from the Mac."
        case .storage: "Couldn’t access the Keychain. Unlock this device and try again."
        case .offline: "Couldn’t connect securely. Check the Mac, network and certificate."
        }
    }
}

protocol PhoneTransport: Sendable {
    func perform(_ request: URLRequest) async throws -> (Data, URLResponse)
}

final class PhoneTLS: NSObject, URLSessionTaskDelegate, PhoneTransport {
    static var configuration: URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        return config
    }

    private let session = URLSession(configuration: configuration)
    deinit { session.invalidateAndCancel() }

    func perform(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await session.bytes(for: request, delegate: self)
        let limit = 256 * 1024
        guard response.expectedContentLength <= limit else {
            bytes.task.cancel()
            throw PhoneClientError.invalidResponse
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else {
                bytes.task.cancel()
                throw PhoneClientError.invalidResponse
            }
            data.append(byte)
        }
        return (data, response)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

actor PhoneClient: PhoneAPI, PhoneTerminalAPI {
    private struct Grant: Codable {
        let info: PhoneConnection
        let access, refresh: String
        let accessDeadline: Date
    }

    private struct Tokens: Decodable {
        let token_type, access_token, refresh_token: String
        let expires_in, refresh_expires_in: Int
        let deviceID: UUID
    }

    private let vault: any PhoneVault
    private let removalMarker: PhoneRemovalMarker
    private let transport: any PhoneTransport
    private let now: @Sendable () -> Date
    private var grant: Grant?
    // The device may lock while a refresh is in flight. Keep its replacement
    // private until Keychain is writable again, never spend the old token twice.
    private static let rotating = Data("renewal-in-progress".utf8)
    private var pendingRotation: Grant?
    private var removalPending = false
    private var generation = UUID()
    private var renewal: Task<Void, Error>?
    private var outstanding = 0
    private var drain: CheckedContinuation<Void, Never>?
    private var timer: Task<Void, Never>?
    private var active = false
    private var retryAfter: Date?
    // A successful credential exchange starts an edition-wide quiet period.
    // All callers join one monotonic wait, including terminal traffic.
    private var accessReady: Task<Void, Never>?
    private let cooldown: @Sendable () async -> Void

    init(vault: any PhoneVault = PhoneKeychain(), transport: any PhoneTransport = PhoneTLS(),
         removalMarker: PhoneRemovalMarker = PhoneRemovalMarker(),
         now: @escaping @Sendable () -> Date = { Date() },
         cooldown: @escaping @Sendable () async -> Void = { try? await Task.sleep(for: .seconds(1)) }) {
        self.cooldown = cooldown
        self.vault = vault
        self.removalMarker = removalMarker
        self.transport = transport
        self.now = now
    }

    func info() -> PhoneConnection? { grant?.info }

    func restore() throws -> String? {
        if try removalPending || removalMarker.isPending() {
            try disconnect()
            return nil
        }
        try finishRotation()
        if grant == nil, let data = try vault.read() {
            if data == Self.rotating {
                try disconnect()
                return nil
            }
            guard let saved = try? JSONDecoder().decode(Grant.self, from: data),
                  try PhoneOrigin(saved.info.origin).string == saved.info.origin else { throw PhoneClientError.storage }
            grant = saved
        }
        guard let grant else { return nil }
        guard grant.info.expiresAt > now() else {
            try disconnect()
            return nil
        }
        schedule()
        return grant.info.origin
    }

    func pair(origin: String, code: String, name: String) async throws {
        let host = try PhoneOrigin(origin)
        if try removalPending || removalMarker.isPending() { try disconnect() }
        guard grant == nil else { throw PhoneClientError.rejected(409) }
        generation = UUID()
        let epoch = generation
        let start = now()
        let body = try JSONEncoder().encode(["code": code, "name": name])
        let data = try await post("/pair", host, body: body)
        guard epoch == generation, grant == nil else { throw CancellationError() }
        try save(data, origin: host.string, name: name, start: start)
    }

    private func save(_ data: Data, origin: String, name: String, start: Date) throws {
        let tokens: Tokens = try decode(data)
        guard tokens.token_type == "Bearer", (1...900).contains(tokens.expires_in),
              (1...604800).contains(tokens.refresh_expires_in),
              tokens.access_token != tokens.refresh_token,
              [tokens.access_token, tokens.refresh_token].allSatisfy({
                  (1...128).contains($0.utf8.count) && $0.utf8.allSatisfy { (33...126).contains($0) && $0 != 44 }
              }), grant.map({ $0.info.deviceID == tokens.deviceID && $0.refresh != tokens.refresh_token }) ?? true
        else { throw PhoneClientError.invalidResponse }
        let info = PhoneConnection(origin: origin, deviceName: name,
                                   expiresAt: start.addingTimeInterval(Double(tokens.refresh_expires_in)),
                                   deviceID: tokens.deviceID)
        let next = Grant(info: info, access: tokens.access_token, refresh: tokens.refresh_token,
                         accessDeadline: start.addingTimeInterval(Double(tokens.expires_in)))
        if grant != nil { pendingRotation = next }
        try commit(next)
    }

    private func finishRotation() throws {
        if let pendingRotation { try commit(pendingRotation) }
    }

    private func commit(_ next: Grant) throws {
        try vault.write(JSONEncoder().encode(next))
        pendingRotation = nil
        grant = next
        schedule(minimumDelay: 1)
    }

    func disconnect() throws {
        generation = UUID()
        outstanding = 0
        drain?.resume()
        drain = nil
        grant = nil
        pendingRotation = nil
        renewal = nil
        retryAfter = nil
        accessReady = nil
        timer?.cancel()
        timer = nil
        removalPending = true
        // Even if the filesystem cannot record intent, the Keychain may
        // still be writable. Never skip deletion for a marker write error.
        try? removalMarker.begin()
        try vault.clear()
        if try removalMarker.isPending() { try removalMarker.finish() }
        removalPending = false
    }

    func logout() async throws {
        _ = try await authorized("/logout")
    }

    func projects() async throws -> [PhoneProject] {
        struct Listing: Decodable { let projects: [PhoneProject] }
        let listing: Listing = try decode(await authorized("/projects"))
        guard listing.projects.allSatisfy({ UUID(uuidString: $0.id) != nil }),
              Set(listing.projects.map { $0.id.lowercased() }).count == listing.projects.count
        else { throw PhoneClientError.invalidResponse }
        return listing.projects
    }

    func send(_ request: MobileRequest, projectID: String) async throws -> MobileResponse {
        guard let project = UUID(uuidString: projectID) else { throw PhoneClientError.rejected(403) }
        let path = request.images?.isEmpty == false ? "/api/images" : "/api"
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let body = try encoder.encode(request)
        let response: MobileResponse = try decode(await authorized(path, body: body, project: project))
        guard response.id == request.id else { throw PhoneClientError.invalidResponse }
        return response
    }

    func terminal(_ request: MobileTerminalRequest) async throws -> MobileTerminalResponse {
        guard (request.input?.count ?? 0) <= 4096 else { throw PhoneClientError.rejected(413) }
        let body = try JSONEncoder().encode(request)
        let data = try await authorized("/terminal", body: body)
        guard data.count <= 64 * 1024 else { throw PhoneClientError.invalidResponse }
        return try decode(data)
    }

    func setActive(_ active: Bool) {
        self.active = active
        schedule()
    }

    private func schedule(minimumDelay: TimeInterval = 0) {
        timer?.cancel()
        timer = nil
        guard active, let grant else { return }
        let delay = max(minimumDelay, min(840, grant.accessDeadline.timeIntervalSince(now()) - 60))
        timer = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
                try Task.checkCancellation()
                try await self?.reconnect()
            } catch {
                if !Task.isCancelled { await self?.schedule(minimumDelay: 15) }
            }
        }
    }

    func reconnect() async throws {
        if let renewal { return try await renewal.value }
        try finishRotation()
        guard let grant else { throw PhoneClientError.unauthorized }
        guard grant.info.expiresAt > now() else {
            try disconnect()
            throw PhoneClientError.unauthorized
        }
        let remaining = grant.accessDeadline.timeIntervalSince(now())
        guard remaining <= 60 || remaining > 900 else { return }
        let epoch = generation
        // The flight owns the commit. A cancelled view or poll cannot abandon
        // a single-use refresh or let a second caller spend it concurrently.
        let flight = Task { try await rotate(grant, epoch: epoch) }
        renewal = flight
        try await flight.value
    }

    private func rotate(_ previous: Grant, epoch: UUID) async throws {
        guard generation == epoch else { throw CancellationError() }
        defer { if generation == epoch { renewal = nil } }
        // The Mac revalidates the exact access token after executing a command.
        // Let old-token responses finish before invalidating that token.
        if outstanding > 0 {
            await withCheckedContinuation { drain = $0 }
            guard generation == epoch else { throw CancellationError() }
        }
        let start = now()
        let info = previous.info
        // A crash after submission must not make a spent refresh available
        // on restart. Only a definitive pre-delivery failure or 429 is safe.
        try vault.write(Self.rotating)
        do {
            let data = try await post("/renew", PhoneOrigin(info.origin), device: info.deviceID,
                                      token: previous.refresh)
            guard generation == epoch else { throw CancellationError() }
            try save(data, origin: info.origin, name: info.deviceName, start: start)
        } catch {
            guard generation == epoch else { throw CancellationError() }
            if pendingRotation != nil { throw error }
            switch error {
            case PhoneClientError.rateLimited, is NotDelivered:
                pendingRotation = previous
                try vault.write(JSONEncoder().encode(previous))
                pendingRotation = nil
                if error is NotDelivered { throw PhoneClientError.offline }
                throw error
            default:
                // Keep the durable marker if deletion fails while locked.
                try? disconnect()
                throw PhoneClientError.unauthorized
            }
        }
    }

    private func authorized(_ path: String, body: Data = Data("{}".utf8), project: UUID? = nil) async throws -> Data {
        let epoch = generation
        try await reconnect()
        while let renewal, generation == epoch { try await renewal.value }
        try Task.checkCancellation()
        guard generation == epoch, let grant else { throw CancellationError() }
        outstanding += 1
        defer {
            if epoch == generation {
                outstanding -= 1
                if outstanding == 0 {
                    drain?.resume()
                    drain = nil
                }
            }
        }
        do {
            let result = try await post(path, PhoneOrigin(grant.info.origin), device: grant.info.deviceID,
                                        token: grant.access, project: project, body: body)
            guard generation == epoch else { throw CancellationError() }
            if path == "/logout" { try disconnect() }
            return result
        } catch {
            guard generation == epoch else { throw CancellationError() }
            if error as? PhoneClientError == .unauthorized {
                // An older in-flight request may lose a race with rotation.
                // Never replay an operation or evict a newer credential.
                guard self.grant?.access == grant.access, renewal == nil else {
                    throw PhoneClientError.rejected(401)
                }
                try disconnect()
            }
            throw error
        }
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        guard let value = try? JSONDecoder().decode(T.self, from: data) else { throw PhoneClientError.invalidResponse }
        return value
    }

    private struct NotDelivered: Error {}

    private func post(_ path: String, _ host: PhoneOrigin, device: UUID? = nil, token: String? = nil,
                      project: UUID? = nil, body: Data = Data("{}".utf8)) async throws -> Data {
        let limit = path == "/api/images" ? 6 * 1024 * 1024 : (["/api", "/terminal"].contains(path) ? 16384 : 1024)
        guard body.count <= limit else { throw PhoneClientError.rejected(413) }
        let epoch = generation
        await accessReady?.value
        try Task.checkCancellation()
        guard generation == epoch else { throw CancellationError() }
        if let retryAfter, retryAfter > now() {
            throw PhoneClientError.rateLimited(max(1, Int(ceil(retryAfter.timeIntervalSince(now())))))
        }
        var request = URLRequest(url: host.url.appendingPathComponent(String(path.dropFirst())))
        request.httpMethod = "POST"
        request.httpBody = body
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(host.string, forHTTPHeaderField: "Origin")
        request.setValue("ios", forHTTPHeaderField: "X-Mobile-Client")
        request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
        request.setValue(device?.uuidString, forHTTPHeaderField: "X-Mobile-Device")
        request.setValue(project?.uuidString, forHTTPHeaderField: "X-Mobile-Project")
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        let result: (Data, URLResponse)
        do { result = try await transport.perform(request) }
        catch let error as URLError where path == "/renew" &&
            [.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed].contains(error.code) {
            throw NotDelivered()
        } catch let error as PhoneClientError {
            throw error
        } catch {
            try Task.checkCancellation()
            throw PhoneClientError.offline
        }
        guard generation == epoch else { throw CancellationError() }
        guard let response = result.1 as? HTTPURLResponse, response.url == request.url else {
            throw PhoneClientError.invalidResponse
        }
        switch response.statusCode {
        case 200, 204:
            if path == "/pair" || path == "/renew" {
                accessReady = Task { [cooldown] in await cooldown() }
            }
            if path == "/logout", response.statusCode != 204 {
                guard let acknowledgement = try? JSONDecoder().decode([String: String].self, from: result.0),
                      acknowledgement.isEmpty else { throw PhoneClientError.invalidResponse }
            }
            return result.0
        case 401: throw PhoneClientError.unauthorized
        case 429:
            let seconds = min(3600, max(1, Int(response.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 1))
            retryAfter = now().addingTimeInterval(Double(seconds))
            throw PhoneClientError.rateLimited(seconds)
        default: throw PhoneClientError.rejected(response.statusCode)
        }
    }
}
