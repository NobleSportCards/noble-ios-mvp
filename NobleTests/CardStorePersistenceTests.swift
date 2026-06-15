@testable import Noble
import XCTest

/// Locks the duplicate-card fix: one capture must persist at most one row,
/// even if the processing `.task` fires more than once.
@MainActor
final class CardStorePersistenceTests: XCTestCase {
    func testPersistCaptureIsIdempotent() {
        let captureID = UUID()
        let before = CardStore.count()

        let first = CardStore.persistCapture(captureID: captureID) {
            CardEntity(id: captureID, holderType: .raw, frontImagePath: "", rectifiedFrontPath: "")
        }
        XCTAssertNotNil(first, "First persist should insert the entity")
        XCTAssertEqual(CardStore.count(), before + 1)

        let second = CardStore.persistCapture(captureID: captureID) {
            CardEntity(id: captureID, holderType: .raw, frontImagePath: "", rectifiedFrontPath: "")
        }
        XCTAssertNil(second, "Re-persisting the same capture must not insert a second row")
        XCTAssertEqual(CardStore.count(), before + 1, "Row count must not change on the duplicate call")

        XCTAssertTrue(CardStore.hasPersisted(captureID: captureID))

        if let first { CardStore.delete(first) }
    }
}
