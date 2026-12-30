import XCTest
@testable import Mila

final class LengthTextTests: XCTestCase {
    func test_under_a_minute_it_is_seconds() {
        for (seconds, text) in [(28.0, "28 sec"), (31, "31 sec"), (59.4, "59 sec"), (59.6, "1 min"), (60, "1 min"),
                                (89, "1 min"), (91, "2 min"), (3600, "1 h"), (5400, "1 h 30 min")] {
            XCTAssertEqual(LengthText.length(seconds), text)
        }
    }
}
