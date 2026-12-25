import XCTest

final class BetaFeatureTests: XCTestCase {
    func testStableBuildsLeaveBetaFeaturesOut() {
        XCTAssertTrue(BetaFeature.areEnabled(inVersion: "2.1.0-b1"))
        #if DEBUG
        XCTAssertTrue(BetaFeature.areEnabled(inVersion: "2.1.0"))
        #else
        XCTAssertFalse(BetaFeature.areEnabled(inVersion: "2.1.0"))
        #endif
    }
}
