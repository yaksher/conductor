import Foundation
@testable import ConductorCore
@testable import ConductorKit

extension ProjectWindow {
    /// Test the same typed requests the desktop sends, without launching a service
    /// or connecting an inference provider. The test owns the fixture engine.
    convenience init(engine: ProjectEngine, initial: ProjectSnapshot, preferences: UserDefaults = .standard,
                     events: AsyncStream<ProjectEvent>? = nil, mobileClient: MobileClient? = nil) {
        let client = ProjectClient(location: engine.location, initialSnapshot: initial, events: events ?? engine.events) { request in
            if case .connect = request { return .ok }
            return try await request.execute(on: engine)
        }
        self.init(client: client, mobileClient: mobileClient ?? MobileClient(local: engine), preferences: preferences)
    }
}
