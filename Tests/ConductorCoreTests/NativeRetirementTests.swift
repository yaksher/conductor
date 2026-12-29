import Foundation
import os
import XCTest
@testable import ConductorCore

extension NativeCodexTests {
    func testStopJoinsNativeRetirementEvenWhenCloseRacesOpen() async throws {
        let library = try NativeCodexLibrary(executable: fixture(), environment: [:])
        let server = NativeCodexServer(library: library)
        server.close()
        server.close()
        await server.waitForExit()
        XCTAssertEqual(library.waitForExit(1, 0), 0)
    }

    func testReconnectWaitsForDisconnectedNativeProvider() async throws {
        let project = try ProjectFixture()
        let library = try NativeCodexLibrary(executable: fixture(), environment: [:])
        let first = CodexTransport(nativeLibrary: { library })
        let opened = OSAllocatedUnfairLock(initialState: false)
        let engine = try ProjectEngine(location: project.location) {
            if opened.withLock({ wasOpen in defer { wasOpen = true }; return wasOpen }) {
                XCTAssertEqual(library.waitForExit(1, 0), 0, "Replacement raced upstream shutdown")
                return TestProvider()
            }
            return CodexProvider(transport: first)
        }
        await engine.connect()
        do {
            _ = try await first.call("turn/steer", params: ["mode": "disconnect"], timeout: 3)
            XCTFail("Expected disconnect")
        } catch is UnconfirmedDelivery {}
        try await eventually {
            if case .failed = await engine.snapshot().connection { return true }
            return false
        }
        await engine.connect()
        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.connection, .ready)
        await engine.shutdown()
        withExtendedLifetime(project) {}
    }
}
