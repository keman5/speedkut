#if os(macOS)
import AppKit
import XCTest
@testable import SpeedCutMac

@MainActor
final class WindowPinTests: XCTestCase {
    func testPinOnlyChangesItsOwnWindow() {
        let first = NSWindow()
        let second = NSWindow()
        let a = WindowPinAnchor()
        let b = WindowPinAnchor()
        a.pinned = true
        first.contentView = a
        second.contentView = b
        XCTAssertEqual(first.level, .floating)
        XCTAssertEqual(second.level, .normal)
        b.pinned = true
        a.pinned = false
        XCTAssertEqual(first.level, .normal)
        XCTAssertEqual(second.level, .floating)
        b.pinned = false
        XCTAssertEqual(second.level, .normal)
    }
}
#endif
