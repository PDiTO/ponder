import Foundation
import XCTest
@testable import PonderApp

final class VersionNumberTests: XCTestCase {
    func testParsesDottedNumbers() {
        XCTAssertEqual(VersionNumber.components("0.3.1"), [0, 3, 1])
        XCTAssertEqual(VersionNumber.components("v0.3.10"), [0, 3, 10])
        XCTAssertEqual(VersionNumber.components("V1.2"), [1, 2])
        XCTAssertEqual(VersionNumber.components(" 2 "), [2])
    }

    func testRejectsUnparseable() {
        for bad in ["", "v", "dev", "0.3.1-beta", "0..1", "0.3.", ".3", "1.+2", "0.3.x", "v v1", "1.99999999999999999999"] {
            XCTAssertNil(VersionNumber.components(bad), bad)
        }
    }

    func testComparesNumerically() {
        XCTAssertEqual(VersionNumber.compare("0.3.10", "0.3.9"), .orderedDescending)
        XCTAssertEqual(VersionNumber.compare("0.3.9", "0.3.10"), .orderedAscending)
        XCTAssertEqual(VersionNumber.compare("0.3.0", "0.3.1"), .orderedAscending)
        XCTAssertEqual(VersionNumber.compare("1.0.0", "0.99.99"), .orderedDescending)
        XCTAssertEqual(VersionNumber.compare("v0.3.1", "0.3.1"), .orderedSame)
        XCTAssertEqual(VersionNumber.compare("0.3", "0.3.0"), .orderedSame)
        XCTAssertEqual(VersionNumber.compare("0.3", "0.3.1"), .orderedAscending)
        XCTAssertNil(VersionNumber.compare("0.3.1", "dev"))
        XCTAssertNil(VersionNumber.compare("garbage", "0.3.1"))
    }

    func testServerOlderOnlyWhenStrictlyLower() {
        XCTAssertTrue(VersionNumber.isServer("0.3.0", olderThan: "0.3.1"))
        XCTAssertTrue(VersionNumber.isServer("0.3.9", olderThan: "0.3.10"))
        XCTAssertFalse(VersionNumber.isServer("0.3.1", olderThan: "0.3.1"))
        XCTAssertFalse(VersionNumber.isServer("0.4.0", olderThan: "0.3.1"))
        XCTAssertFalse(VersionNumber.isServer("0.3.10", olderThan: "0.3.9"))
    }

    func testNoWarningWhenEitherSideCannotBeCompared() {
        XCTAssertFalse(VersionNumber.isServer("0.3.0", olderThan: nil))
        XCTAssertFalse(VersionNumber.isServer("0.3.0", olderThan: "dev"))
        XCTAssertFalse(VersionNumber.isServer("unknown", olderThan: "0.3.1"))
        XCTAssertFalse(VersionNumber.isServer("0.2.0-rc1", olderThan: "0.3.1"))
    }
}

final class AppVersionTests: XCTestCase {
    func testReadsInfoDictionary() {
        let v = AppVersion(infoDictionary: ["CFBundleShortVersionString": "0.3.1", "CFBundleVersion": "7"])
        XCTAssertEqual(v.short, "0.3.1")
        XCTAssertEqual(v.build, "7")
        XCTAssertEqual(v.footerLabel, "v0.3.1")
        XCTAssertEqual(v.tooltip, "Ponder 0.3.1 (build 7)")
        XCTAssertEqual(v.displayValue, "0.3.1")
        XCTAssertEqual(v.accessibilityLabel, "Ponder version 0.3.1")
    }

    func testMissingBuildNumber() {
        let v = AppVersion(short: "0.3.1", build: nil)
        XCTAssertEqual(v.tooltip, "Ponder 0.3.1")
    }

    func testMissingBundleVersion() {
        for v in [AppVersion(infoDictionary: nil), AppVersion(infoDictionary: [:]), AppVersion(short: "  ", build: "")] {
            XCTAssertNil(v.short)
            XCTAssertNil(v.build)
            XCTAssertNil(v.footerLabel)
            XCTAssertNil(v.tooltip)
            XCTAssertEqual(v.displayValue, "dev")
            XCTAssertEqual(v.accessibilityLabel, "Ponder development build")
        }
    }

    func testIgnoresNonStringValues() {
        let v = AppVersion(infoDictionary: ["CFBundleShortVersionString": 3, "CFBundleVersion": 7])
        XCTAssertNil(v.short)
        XCTAssertNil(v.build)
    }
}
