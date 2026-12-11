import AppUpdaterSparkle
import XCTest

final class SparkleInstallConsentTests: XCTestCase {
    @MainActor
    func testApprovedQuitWithoutAnOfferDoesNotStartAnUpdateOrHoldExit() {
        let updater = StandardSparkleUpdater()
        XCTAssertFalse(updater.prepareForApprovedQuit { _ in
            XCTFail("A quit without a pending update should finish through the host")
        })
        XCTAssertFalse(updater.isAwaitingRelaunch)
    }

    func testOptOutRequiresExplicitInstallEvenAfterManualCheck() {
        let configuration = SparkleUpdater.Configuration(autoInstall: { true }, installOnQuit: { false })
        XCTAssertFalse(configuration.shouldStageUpdate(userInitiated: false))
        XCTAssertFalse(configuration.shouldStageUpdate(userInitiated: true))
    }

    func testOptInStillRespectsAutomaticDownloadSetting() {
        let manualCheck = SparkleUpdater.Configuration(autoInstall: { false }, installOnQuit: { true })
        XCTAssertFalse(manualCheck.shouldStageUpdate(userInitiated: false))
        XCTAssertTrue(manualCheck.shouldStageUpdate(userInitiated: true))
        XCTAssertTrue(SparkleUpdater.Configuration().shouldStageUpdate(userInitiated: false))
    }
}
