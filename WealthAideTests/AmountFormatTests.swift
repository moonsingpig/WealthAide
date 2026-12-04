import XCTest
@testable import WealthAide

/// 数字的千分位格式（每 3 位一个逗号）。
final class AmountFormatTests: XCTestCase {

    func testAmount() {
        XCTAssertEqual(AmountFormat.amount(1_234_567.89), "1,234,567.89")
        XCTAssertEqual(AmountFormat.amount(123_456_789.1), "123,456,789.10")
        XCTAssertEqual(AmountFormat.amount(12345), "12,345.00")
        XCTAssertEqual(AmountFormat.amount(999.99), "999.99")  // 不足 4 位不分节
        XCTAssertEqual(AmountFormat.amount(-12_345.6), "-12,345.60")
        XCTAssertEqual(AmountFormat.amount(0), "0.00")
    }

    func testSigned() {
        XCTAssertEqual(AmountFormat.signed(123_456.7), "+123,456.70")
        XCTAssertEqual(AmountFormat.signed(-123_456.7), "-123,456.70")
        XCTAssertEqual(AmountFormat.signed(0), "+0.00")
    }

    func testNumber() {
        XCTAssertEqual(AmountFormat.number(1_000_000), "1,000,000")
        XCTAssertEqual(AmountFormat.number(12345.6789), "12,345.6789")
        XCTAssertEqual(AmountFormat.number(1234.5), "1,234.5")
        XCTAssertEqual(AmountFormat.number(1_234_567.5), "1,234,567.5")
        XCTAssertEqual(AmountFormat.number(-100_000), "-100,000")
        XCTAssertEqual(AmountFormat.number(0.5), "0.5")
        XCTAssertEqual(AmountFormat.number(19.8110), "19.811")  // 小数末尾的 0 去掉
    }
}
