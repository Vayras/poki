import XCTest
@testable import PokiCore

final class ForkEnhancementsTests: XCTestCase {
    func testExpandedGuardedAppsRequireApprovalEvenInNeverAskMode() {
        let rules = SensitivityRules().asked(.off)
        for bundleID in [
            "com.apple.Passbook",
            "com.apple.Passwords",
            "com.1password.1password",
            "com.yourcompany.PPClient",
            "com.phonepe.PhonePeApp",
            "com.one97.paytm",
            "com.revolut.revolut",
        ] {
            XCTAssertTrue(rules.guardedApps.contains(bundleID), "Expected \(bundleID) in guardedApps")
        }

        var config = CoreConfig()
        config.approvalMode = { .off }
        config.extraGuardedApps = { ["com.hdfcbank.mobilebanking", "com.zerodha.kite3"] }
        XCTAssertTrue(config.rules.guardedApps.contains("com.hdfcbank.mobilebanking"))
        XCTAssertTrue(config.rules.guardedApps.contains("com.zerodha.kite3"))
    }

    func testSkipTextAppScreenshotsOmitsJpegInSettingsWhenEnabled() async {
        let (core, _, _) = makeCore { config in
            config.skipTextAppScreenshots = { true }
        }
        let fastRead = await core.call("look", [:])
        XCTAssertNil(fastRead.jpeg, "Text-first read on com.apple.Preferences should omit redundant JPEG")

        let fullRead = await core.call("look", ["full": true])
        XCTAssertNotNil(fullRead.jpeg, "full=true should still include the JPEG screenshot")
    }

    func testRetryDroppedTapsRetriesOnceWhenEnabled() async {
        let (core, wda, _) = makeCore { config in
            config.quickRead = { true }
            config.retryDroppedTaps = { true }
            config.toolDeadline = 12
        }
        _ = await core.call("look", [:])

        let tapCount = LockedBox(0)
        wda.set("POST /wda/tap") { [wda] _ in
            tapCount.value += 1
            let n = tapCount.value
            if n == 2 {
                // Second tap succeeds and changes the screen!
                wda.tree([
                    Node("NavigationBar", "About", [0, 44, 390, 44], []),
                    Node("StaticText", "iOS 27.2.1", [20, 120, 200, 30], []),
                ], app: "Settings")
            }
            return (200, ["value": .null])
        }

        let result = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertEqual(tapCount.value, 2, "Expected dropped non-sensitive tap to retry once")
        XCTAssertTrue(result.text.contains("retried dropped tap once"), result.text)
        XCTAssertTrue(result.text.contains("screen_changed: true"), result.text)
    }
}
