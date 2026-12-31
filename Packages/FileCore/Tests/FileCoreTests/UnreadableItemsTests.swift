import FileCore
import XCTest

final class UnreadableItemsTests: XCTestCase {
    private struct Unreadable: Error {}

    func testSingleItemsAreSkippedAndNamed() throws {
        var items = UnreadableItems(limitInARow: 3)
        XCTAssertNil(items.summary)
        for index in 0..<10 {
            try items.skip("IMG_\(index).HEIC", because: Unreadable())
            items.read()
        }
        XCTAssertEqual(items.names.count, 10)
        XCTAssertTrue(items.summary!.hasPrefix("10 items, such as “IMG_0.HEIC”"))
    }

    func testManyFailuresInARowStopTheRun() throws {
        var items = UnreadableItems(limitInARow: 3)
        try items.skip("a", because: Unreadable())
        try items.skip("b", because: Unreadable())
        XCTAssertThrowsError(try items.skip("c", because: Unreadable())) { XCTAssertTrue($0 is Unreadable) }
    }

    func testStoppingIsNotAnUnreadableItem() {
        var items = UnreadableItems()
        XCTAssertThrowsError(try items.skip("a", because: CancellationError()))
        XCTAssertNil(items.summary)
    }
}
