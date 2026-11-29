import XCTest
@testable import HomeLand

final class PriceRangeTests: XCTestCase {
    func testWithoutBoundsEverythingMatches() {
        let range = PriceRange()
        XCTAssertFalse(range.isActive)
        XCTAssertTrue(range.contains(50_000))
        XCTAssertTrue(range.contains(nil))
    }

    func testMinimumOnly() {
        let range = PriceRange(minimum: 200_000, maximum: nil)
        XCTAssertFalse(range.contains(199_999))
        XCTAssertTrue(range.contains(200_000))
        XCTAssertTrue(range.contains(900_000))
    }

    func testMaximumOnly() {
        let range = PriceRange(minimum: nil, maximum: 350_000)
        XCTAssertTrue(range.contains(350_000))
        XCTAssertFalse(range.contains(350_001))
    }

    func testBothBounds() {
        let range = PriceRange(minimum: 200_000, maximum: 350_000)
        XCTAssertFalse(range.contains(150_000))
        XCTAssertTrue(range.contains(275_000))
        XCTAssertFalse(range.contains(400_000))
    }

    func testUnpricedItemsAreHiddenOnlyWhenFiltering() {
        XCTAssertFalse(PriceRange(minimum: 1, maximum: nil).contains(nil))
        XCTAssertTrue(PriceRange().contains(nil))
    }

    func testSummaryDescribesTheRange() {
        XCTAssertEqual(PriceRange().summary, "any price")
        XCTAssertTrue(PriceRange(minimum: 200_000, maximum: 350_000).summary.contains("200,000"))
        XCTAssertTrue(PriceRange(minimum: 200_000, maximum: 350_000).summary.contains(" to "))
        XCTAssertTrue(PriceRange(minimum: 200_000, maximum: nil).summary.hasPrefix("from "))
        XCTAssertTrue(PriceRange(minimum: nil, maximum: 350_000).summary.hasPrefix("up to "))
    }
}
