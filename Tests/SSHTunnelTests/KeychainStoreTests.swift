import XCTest
@testable import SSHTunnel

final class KeychainStoreTests: XCTestCase {
    static let testID = UUID(uuidString: "DEADBEEF-0000-4000-8000-000000000001")!

    override func tearDown() {
        try? KeychainStore().delete(id: Self.testID)
        super.tearDown()
    }

    func testSetThenGet() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["CI"] != nil)
        let store = KeychainStore()
        try store.set(id: Self.testID, secret: "s3cret")
        XCTAssertEqual(try store.get(id: Self.testID), "s3cret")
    }

    func testSetTwiceReturnsNewValue() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["CI"] != nil)
        let store = KeychainStore()
        try store.set(id: Self.testID, secret: "old")
        try store.set(id: Self.testID, secret: "new")
        XCTAssertEqual(try store.get(id: Self.testID), "new")
    }

    func testDeleteThenGetNil() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["CI"] != nil)
        let store = KeychainStore()
        try store.set(id: Self.testID, secret: "gone")
        try store.delete(id: Self.testID)
        XCTAssertNil(try store.get(id: Self.testID))
        // delete is idempotent: deleting again must not throw
        XCTAssertNoThrow(try store.delete(id: Self.testID))
    }
}
