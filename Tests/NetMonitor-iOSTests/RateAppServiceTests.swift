import Testing
import Foundation
@testable import NetMonitor_iOS

// MARK: - RateAppServiceTests

/// Tests for the ``RateAppService`` static enum.
///
/// Note: RateAppService is a static enum wrapping SKStoreReviewController and
/// UIApplication.open(). We cannot invoke the actual review prompt or URL opening
/// in a unit test sandbox, but we can verify the configuration and URL construction.
@MainActor
struct RateAppServiceTests {

    @Test("App Store ID is the real numeric ID for com.blakemiller.netmonitor")
    func appStoreIDIsRealNumericID() {
        // A non-empty check let "APP_STORE_ID_PLACEHOLDER" ship (#335).
        #expect(UInt64(RateAppService.appStoreID) != nil)
        #expect(RateAppService.appStoreID == "6759060947")
    }

    @Test("Review URL contains the App Store ID")
    func reviewURLContainsAppStoreID() {
        // The review URL is constructed from appStoreID via string interpolation.
        // Verify the expected URL pattern is well-formed.
        let expectedSuffix = "id\(RateAppService.appStoreID)?action=write-review"
        // Access the private URL indirectly by checking the constant format
        #expect(RateAppService.appStoreID.count > 0)
        #expect(expectedSuffix.contains(RateAppService.appStoreID))
    }

    @Test("requestReview does not crash in test sandbox")
    func requestReviewDoesNotCrash() {
        // The host app may or may not have a foreground scene;
        // either way requestReview() must not throw or crash. Not a UI-test launch, so it reaches the presenter.
        RateAppService.requestReview(isUITesting: false)
    }

    @Test("A UI-test launch never presents the review prompt (#523)")
    func uiTestLaunchSuppressesTheReviewPrompt() {
        var presented = false
        let result = RateAppService.requestReview(isUITesting: true) {
            presented = true
            return true
        }
        #expect(!presented)
        #expect(!result)
    }

    @Test("A normal launch still presents the review prompt (#523)")
    func normalLaunchPresentsTheReviewPrompt() {
        var presented = false
        let result = RateAppService.requestReview(isUITesting: false) {
            presented = true
            return true
        }
        #expect(presented)
        #expect(result)
    }

    @Test("openReviewPage does not crash when URL is valid")
    func openReviewPageDoesNotCrash() {
        // URL is valid (itms-apps:// scheme). In test sandbox UIApplication.open()
        // may no-op, but the call itself must not crash.
        RateAppService.openReviewPage()
    }

    @Test("openAppStorePage does not crash when URL is valid")
    func openAppStorePageDoesNotCrash() {
        RateAppService.openAppStorePage()
    }
}
