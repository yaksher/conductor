import XCTest
@testable import ConductorMobile

final class PairingTests: XCTestCase {
    private let code = "0123456789ABCDEFGHJKMNPQRS"

    func testScannedFragmentIsSeparatedFromCanonicalOrigin() throws {
        var input = PairingInput()
        try input.scan("https://MAC.example:8443/#code=" + code)
        XCTAssertEqual(input.address, "https://mac.example:8443")
        let review = try input.confirmation()
        XCTAssertEqual(review.origin.absoluteString, input.address)
        XCTAssertEqual(review.code, code)
        XCTAssertNil(review.origin.fragment)
        XCTAssertNil(review.origin.query)
    }

    func testAddressOnlyScanCannotReuseAnotherCode() throws {
        var input = PairingInput()
        try input.scan("https://first.example#code=" + code)
        try input.scan("https://second.example/")
        XCTAssertEqual(input.address, "https://second.example")
        XCTAssertTrue(input.code.isEmpty)
        XCTAssertThrowsError(try input.confirmation())
    }

    func testInvalidScanClearsStaleInput() {
        var input = PairingInput()
        for payload in ["", "http://mac.example", "https://mac.example/pair",
                        "https://user@mac.example", "https://mac.example/?code=" + code,
                        "https://mac.example/#code=", "https://mac.example/#token=" + code,
                        "https://mac.example/#code=" + code + "&x=1",
                        "https://mac.example/#code=" + code + "#code=" + code] {
            input.address = "https://old.example"
            input.code = code
            XCTAssertThrowsError(try input.scan(payload))
            XCTAssertTrue(input.address.isEmpty)
            XCTAssertTrue(input.code.isEmpty)
        }
    }

    func testManualReviewIsImmutableAndValidatesNameAndCode() throws {
        var input = PairingInput(address: "https://mac.example", code: "01234-56789 abcde-fghjk-mnpqrs", name: " Phone ")
        let review = try input.confirmation()
        input.address = "https://second.example"
        XCTAssertEqual(review.origin.absoluteString, "https://mac.example")
        XCTAssertEqual(review.code, code)
        XCTAssertEqual(review.name, "Phone")
        for invalid in [" ", "A\nB", String(repeating: "é", count: 33)] {
            input.name = invalid
            XCTAssertThrowsError(try input.confirmation())
        }
        input.name = "Phone"
        for invalid in ["", code + "1", String(repeating: "I", count: 26), String(repeating: "ß", count: 13)] {
            input.code = invalid
            XCTAssertThrowsError(try input.confirmation())
        }
        input.address = "https://mac.example/#code=" + code
        input.code = code
        XCTAssertThrowsError(try input.confirmation())
    }
}
