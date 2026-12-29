import ServiceManagement
import XCTest
@testable import PonderApp

final class LaunchAtLoginDefaultTests: XCTestCase {
    func testRegistersAnAppMacOSHasNeverSeen() {
        XCTAssertTrue(LaunchAtLoginDefault.shouldRegister(status: .notFound, hasLegacyKey: false))
    }

    func testRepairsMacsWhereTheOldDefaultNeverRegistered() {
        XCTAssertTrue(LaunchAtLoginDefault.shouldRegister(status: .notFound, hasLegacyKey: true))
    }

    func testKeepsItOffForSomeoneWhoTurnedItOff() {
        XCTAssertFalse(LaunchAtLoginDefault.shouldRegister(status: .notRegistered, hasLegacyKey: true))
    }

    func testLeavesExistingRegistrationsAlone() {
        for status in [SMAppService.Status.enabled, .requiresApproval] {
            XCTAssertFalse(LaunchAtLoginDefault.shouldRegister(status: status, hasLegacyKey: false))
            XCTAssertFalse(LaunchAtLoginDefault.shouldRegister(status: status, hasLegacyKey: true))
        }
    }

    func testOnlyRegistersAnInstalledApp() {
        func can(_ path: String) -> Bool {
            LaunchAtLoginDefault.canRegister(bundleURL: URL(fileURLWithPath: path))
        }
        XCTAssertTrue(can("/Applications/Ponder.app"))
        XCTAssertFalse(can("/tmp/PonderApp/.build/debug"))
        XCTAssertFalse(can("/private/var/folders/ab/cd/T/AppTranslocation/1234-ABCD/d/Ponder.app"))
    }
}
