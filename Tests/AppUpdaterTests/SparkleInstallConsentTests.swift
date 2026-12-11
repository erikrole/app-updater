import AppUpdaterSparkle
import XCTest

final class SparkleInstallConsentTests: XCTestCase {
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
