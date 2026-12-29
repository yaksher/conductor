import Darwin
import Foundation
import XCTest
@testable import ConductorCore

private actor DaemonTestCounter {
    var count = 0
    func increment() { count += 1 }
}

final class DaemonRuntimeTests: XCTestCase {
    func testQuitActivityIncludesHostingQueuedWorkApprovalsAndReservations() throws {
        var snapshot = ProjectSnapshot()
        XCTAssertFalse(snapshot.hasQuitActivity)
        snapshot.multiplayer.mode = .hosting
        XCTAssertTrue(snapshot.hasQuitActivity)
        snapshot = ProjectSnapshot()
        var main = snapshot.state.conductor
        main.queue = [DispatchMessage("Waiting", origin: .direct)]
        snapshot.state.agents[main.id] = main
        XCTAssertTrue(snapshot.hasQuitActivity)
        snapshot = ProjectSnapshot()
        snapshot.reservedSubagentCount = 1
        XCTAssertTrue(snapshot.hasQuitActivity)
        let approval = try XCTUnwrap(Approval(id: .string("a"), method: Approval.Kind.command.rawValue, params: .null))
        snapshot = ProjectSnapshot(approvals: [.init(agentID: main.id, request: approval)])
        XCTAssertTrue(snapshot.hasQuitActivity)
    }

    func testConcurrentOpenSharesOneWriterAndPreservesActiveTurn() async throws {
        let fixture = try ProjectFixture()
        defer { withExtendedLifetime(fixture) {} }
        let location = ProjectLocation(root: fixture.location.root)
        let provider = TestProvider()
        let calls = DaemonTestCounter()
        let registry = HostRegistry { [storage = fixture.location] _, _, workers, _, _ in
            await calls.increment()
            try await Task.sleep(for: .milliseconds(50))
            return try ProjectEngine(location: storage, initialMaxWorkers: workers, provider: { provider })
        }
        let opening = Task { try await registry.open(location, initialMaxWorkers: 4) }
        try await eventually { await calls.count == 1 }
        let second = try await registry.open(location, initialMaxWorkers: 12)
        let first = try await opening.value
        XCTAssertTrue(first === second)
        await first.connect()
        try await first.submit("Keep running")
        try await eventually { await first.snapshot().state.conductor.run?.turnID != nil }
        let active = await first.snapshot().state.conductor.run?.turnID
        let other = ConductorInstallation.frontend.other
        let busy = await DaemonIdentity.caller.withValue(other) { await registry.hasActivity() }
        let visible = await DaemonIdentity.caller.withValue(other) { await registry.projectIDs() }
        let mobile = await registry.mobileEngines(for: other)
        XCTAssertTrue(busy)
        XCTAssertTrue(visible.isEmpty && mobile.isEmpty)
        let reattached = try await registry.open(location)
        let snapshot = await reattached.snapshot()
        let all = await registry.projectIDs()
        let times = await calls.count
        XCTAssertEqual(times, 1)
        XCTAssertEqual(all, [location.id])
        XCTAssertEqual(snapshot.state.settings.maxWorkers, 4)
        XCTAssertEqual(snapshot.state.conductor.run?.turnID, active)
        await registry.shutdown()
        let after = await registry.projectIDs()
        XCTAssertTrue(after.isEmpty)
        do {
            _ = try await registry.open(location)
            XCTFail("Reopened a stopping registry")
        } catch {}
    }

    func testSharedWriterScopesRestoreAndPhoneAccessToOpeningEditions() async throws {
        let fixture = try ProjectFixture()
        defer { withExtendedLifetime(fixture) {} }
        let registry = HostRegistry { [storage = fixture.location] _, _, _, _, _ in
            try ProjectEngine(location: storage, provider: { TestProvider() })
        }
        let location = ProjectLocation(root: fixture.location.root)
        let first = try await registry.open(location)
        let other = ConductorInstallation.frontend.other
        let hidden = await DaemonIdentity.caller.withValue(other) { await registry.projectIDs() }
        let before = await registry.mobileEngines(for: other)
        XCTAssertTrue(hidden.isEmpty && before.isEmpty)
        let second = try await DaemonIdentity.caller.withValue(other) { try await registry.open(location) }
        let after = await registry.mobileEngines(for: other)
        XCTAssertTrue(first === second && after.first === first)
        await registry.shutdown()
    }

    func testSharedHostReportsOnlyOwnEditionLeases() async throws {
        let leases = DaemonLeases(.host)
        _ = try await leases.attach(.app, family: .metal)
        _ = try await leases.attach(.management, family: .desktop)
        let desktop = try await leases.status(for: .desktop)
        let metal = try await leases.status(for: .metal)
        XCTAssertTrue(desktop.hasMenu && !desktop.hasApp)
        XCTAssertTrue(metal.hasApp && !metal.hasMenu)
        await leases.stop()
    }

    func testRegistryRejectsNonstandardStorageAndRecoversFromFailedOpen() async throws {
        let fixture = try ProjectFixture()
        defer { withExtendedLifetime(fixture) {} }
        let calls = DaemonTestCounter()
        let registry = HostRegistry { [storage = fixture.location] _, _, _, _, _ in
            await calls.increment()
            guard await calls.count > 1 else { throw ConductorError("First open failed") }
            return try ProjectEngine(location: storage, provider: { TestProvider() })
        }
        do {
            _ = try await registry.open(fixture.location)
            XCTFail("Accepted a supplied journal path")
        } catch {}
        let before = await calls.count
        XCTAssertEqual(before, 0)
        let location = ProjectLocation(root: fixture.location.root)
        do {
            _ = try await registry.open(location)
            XCTFail("Factory should have failed")
        } catch { XCTAssertEqual(error.localizedDescription, "First open failed") }
        let engine = try await registry.open(location)
        let found = try await registry.engine(location.id)
        XCTAssertTrue(found === engine)
        await registry.shutdown()
    }

    func testAppAndMenuLeasesAreIndependentAndLastAppCancelsPendingPairing() async throws {
        let losses = DaemonTestCounter()
        let leases = DaemonLeases(.host, onAppDetach: { await losses.increment() })
        await leases.start()
        let app = try await leases.attach(.app)
        let secondApp = try await leases.attach(.app)
        let menu = try await leases.attach(.management)
        await leases.detach(app)
        let stillAttached = try await leases.status()
        let before = await losses.count
        XCTAssertTrue(stillAttached.hasApp && stillAttached.hasMenu)
        XCTAssertEqual(before, 0)
        await leases.detach(secondApp)
        await leases.detach(secondApp)
        let onlyMenu = try await leases.status()
        let after = await losses.count
        XCTAssertFalse(onlyMenu.hasApp)
        XCTAssertTrue(onlyMenu.hasMenu)
        XCTAssertEqual(after, 1)
        await leases.detach(menu)
        let resume = try await leases.attach(.app)
        try await Task.sleep(for: .milliseconds(1100))
        let onlyApp = try await leases.status()
        XCTAssertTrue(onlyApp.hasApp)
        XCTAssertFalse(onlyApp.hasMenu)
        await leases.detach(resume)
        try await eventually { (try? await leases.status()) == nil }
        do {
            _ = try await leases.attach(.app)
            XCTFail("A closing service accepted a new lease")
        } catch {}
    }

    func testReplacementHostCannotDispatchUntilOldGenerationRetires() async throws {
        let retirement = AsyncStream<Void>.makeStream()
        let entered = DaemonTestCounter()
        let leases = DaemonLeases(.management, onHostDetach: {
            await entered.increment()
            for await _ in retirement.stream { break }
        })
        let old = DaemonIdentity(peer: .host, audit: Data([1]))
        let replacement = DaemonIdentity(peer: .host, audit: Data([2]))
        let app = DaemonIdentity(peer: .app, audit: Data([3]))
        try await leases.attachHost(old)
        let call = Task {
            try await leases.perform("provider.call", Data(), from: old) { _, _ in
                await entered.increment()
                try await Task.sleep(for: .seconds(20))
                return Data()
            }
        }
        try await eventually { await entered.count == 1 }
        let detach = Task { await leases.detachHost(old) }
        try await eventually { await entered.count == 2 }
        do {
            try await leases.attachHost(replacement)
            XCTFail("A new host raced the previous provider shutdown")
        } catch {}
        do {
            _ = try await leases.perform("mobile.control", Data(), from: app) { _, _ in Data() }
            XCTFail("Mobile commands must wait for host retirement")
        } catch {}
        retirement.continuation.finish()
        await detach.value
        if case .success = await call.result { XCTFail("The abandoned provider call remained active") }
        try await leases.attachHost(replacement)
        do {
            _ = try await leases.perform("provider.call", Data(), from: old) { _, _ in Data() }
            XCTFail("A request from the old host used the replacement's generation")
        } catch {}
        let reply = try await leases.perform("provider.call", Data([9]), from: replacement) { _, data in data }
        XCTAssertEqual(reply, Data([9]))
        await leases.stop()
    }

    func testAllowedMethodsAreScopedToAuthenticatedProcess() {
        XCTAssertTrue(DaemonPeer.app.permits("runtime.activity", on: .host))
        XCTAssertFalse(DaemonPeer.app.permits("runtime.activity", on: .management))
        XCTAssertFalse(DaemonPeer.management.permits("runtime.activity", on: .host))
        XCTAssertTrue(DaemonPeer.app.permits("project.open", on: .host))
        XCTAssertTrue(DaemonPeer.app.permits("mobile.control", on: .management))
        XCTAssertTrue(DaemonPeer.host.permits("provider.call", on: .management))
        XCTAssertTrue(DaemonPeer.management.permits("side.read", on: .host))
        XCTAssertFalse(DaemonPeer.app.permits("provider.call", on: .management))
        XCTAssertFalse(DaemonPeer.app.permits("mobile.session", on: .host))
        XCTAssertFalse(DaemonPeer.management.permits("project.call", on: .host))
        XCTAssertFalse(DaemonPeer.management.permits("runtime.projects", on: .host))
        XCTAssertFalse(DaemonPeer.host.permits("mobile.control", on: .management))
    }

    func testRejectsInvalidFrameHeadersBeforeReadingBodies() throws {
        func header(_ tag: UInt32, _ bytes: UInt32, _ version: UInt32 = 0x43445402) -> Data {
            [version, tag, bytes].map(\.bigEndian).withUnsafeBytes { Data($0) }
        }
        XCTAssertThrowsError(try DaemonChannel.parseHeader(Data()))
        XCTAssertThrowsError(try DaemonChannel.parseHeader(header(0, 1)))
        XCTAssertThrowsError(try DaemonChannel.parseHeader(header(129, 1)))
        XCTAssertThrowsError(try DaemonChannel.parseHeader(header(1, 1, 0x43445401)))
        XCTAssertThrowsError(try DaemonChannel.parseHeader(header(1, 1, 0)))
        XCTAssertThrowsError(try DaemonChannel.parseHeader(header(1, UInt32.max)))
        XCTAssertThrowsError(try DaemonChannel.parseHeader(header(1, UInt32(DaemonChannel.payloadLimit + 1))))
        XCTAssertEqual(try DaemonChannel.parseHeader(header(1, 0)).payload, 0)
        XCTAssertEqual(try DaemonChannel.parseHeader(header(128, 10_000_000)).payload, 10_000_000)
    }

    func testPrivateEndpointRejectsExistingFileAndOpenPermissions() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let endpoint = try DaemonEndpoint(.host, support: support)
        let socket = URL(fileURLWithPath: endpoint.path)
        let directory = socket.deletingLastPathComponent()
        defer {
            unlink(endpoint.path)
            unlink(endpoint.path + ".lock")
            rmdir(directory.path)
        }
        XCTAssertFalse(try endpoint.isOwned())
        let lock = Darwin.open(endpoint.path + ".lock", O_RDWR | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(lock, 0)
        XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0)
        XCTAssertTrue(try endpoint.isOwned())
        XCTAssertThrowsError(try endpoint.listen())
        Darwin.close(lock)
        XCTAssertFalse(try endpoint.isOwned())
        let sentinel = Data("fixture".utf8)
        try sentinel.write(to: socket)
        XCTAssertThrowsError(try endpoint.listen())
        XCTAssertEqual(try Data(contentsOf: socket), sentinel)
        XCTAssertEqual(chmod(directory.path, 0o755), 0)
        XCTAssertThrowsError(try DaemonEndpoint(.management, support: support))
    }

    func testSocketFramingCancellationAndPeerRejection() async throws {
        var pair: [Int32] = [-1, -1]
        try XCTSkipUnless(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0, "Unix socket pairs unavailable")
        let client = DaemonChannel(pair[0]), server = DaemonChannel(pair[1])
        defer { client.close(); server.close() }
        XCTAssertThrowsError(try DaemonPeer.authenticate(pair[1], on: .host, accepting: true), "The XCTest runner isn't an authorized app")
        let payload = Data(repeating: 0xF1, count: 1_500_000)
        let request = Task { try await client.request("project.test", payload, timeout: 5) }
        let (method, received) = try await server.receive()
        XCTAssertEqual(method, "project.test")
        XCTAssertEqual(received, payload)
        request.cancel()
        do {
            _ = try await request.value
            XCTFail("Cancellation should close the waiting socket")
        } catch is CancellationError {}
        await server.waitForDisconnect()
    }
}
