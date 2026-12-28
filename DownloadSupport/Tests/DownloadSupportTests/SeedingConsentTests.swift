import XCTest
@testable import DownloadSupport

final class SeedingConsentTests: XCTestCase {
    func testAChoiceIsKeptAcrossRestartsUntilForgotten() throws {
        let suite = "seeding-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertFalse(SeedingConsent(defaults: defaults).allows("aa"))
        SeedingConsent(defaults: defaults).allow("aa")
        SeedingConsent(defaults: defaults).allow("bb")
        XCTAssertTrue(SeedingConsent(defaults: defaults).allows("aa"))
        SeedingConsent(defaults: defaults).forget("aa")
        XCTAssertFalse(SeedingConsent(defaults: defaults).allows("aa"))
        XCTAssertTrue(SeedingConsent(defaults: defaults).allows("bb"))
    }
}
