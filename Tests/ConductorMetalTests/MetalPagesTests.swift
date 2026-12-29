import XCTest
import ConductorCore
@testable import ConductorMetal

final class MetalPagesTests: XCTestCase {
    func testFilteredOutlineRetainsContextAndFlattensClosedParents() {
        let tickets = [
            Ticket(id: "p", title: "Parent", status: .done),
            Ticket(id: "c", title: "Child", parentID: "p", labels: ["work"]),
            Ticket(id: "l", title: "Leaf", details: "Find me", parentID: "c", assignee: "worker")
        ]
        func outline(_ query: String, _ statuses: Set<TicketStatus>, _ collapsed: Set<String> = []) -> MetalOutline {
            MetalOutline(tickets: tickets, query: query, statuses: statuses, collapsed: collapsed)
        }
        XCTAssertEqual(outline("", MetalOutline.defaultStatuses, ["p"]).rows.map(\.depth), [0,1])
        let results = outline("FIND ME", [.todo])
        XCTAssertEqual(results.matching, 1)
        XCTAssertEqual(results.rows.map(\.id), ["p","c","l"])
        XCTAssertEqual(outline("work", [.todo]).matching, 2)
        XCTAssertEqual(outline("", [.todo], ["p"]).rows.map(\.id), ["p"])
        XCTAssertTrue(outline("", []).rows.isEmpty)
    }

    @MainActor func testBoardPagingAndLiveDelivery() async {
        let pages = MetalPages()
        func post(_ sequence: Int64) -> BoardPost {
            var post = BoardPost(sender: "/user", text: "Message")
            post.sequence = sequence
            return post
        }
        pages.posts = [post(106)]
        pages.acceptPosts((5...105).map(post), older: false)
        XCTAssertTrue(pages.hasOlder)
        XCTAssertEqual(pages.posts.map(\.sequence), Array(6...106))
        pages.acceptPosts((1...5).map(post), older: true)
        XCTAssertFalse(pages.hasOlder)
        XCTAssertEqual(pages.posts.map(\.sequence), Array(1...106))
        pages.acceptPosts([], older: false, previousSequence: 105)
        XCTAssertEqual(pages.posts.map(\.sequence), [106])
        pages.posts = [] // Changing the query clears the old result set.
        pages.acceptPosts([post(50)], older: false)
        XCTAssertEqual(pages.posts.map(\.sequence), [50])
    }
}
