import XCTest
@testable import DownloadSupport

final class AppGroupResolverTests: XCTestCase {
    let configured = "group.com.example.app"

    /// A provisioning profile is a binary CMS blob that merely *contains* an XML plist.
    func profile(groups: [String]?, extra: [String: Any] = [:]) -> Data {
        var ent: [String: Any] = ["application-identifier": "TEAM.com.example.app"]
        if let groups { ent["com.apple.security.application-groups"] = groups }
        var root: [String: Any] = ["Name": "iOS Team Provisioning Profile", "Entitlements": ent]
        root.merge(extra) { a, _ in a }
        let xml = try! PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)
        return Data([0x30, 0x82, 0x1f, 0xff, 0x06, 0x09]) + xml + Data([0x00, 0x01, 0xfe, 0x30, 0x82])
    }
    func resolver(_ bundle: String? = "com.example.app", profile: Data?, existing: Set<String>) -> AppGroupResolver {
        AppGroupResolver(configuredDefault: configured, bundleIdentifier: bundle, profileData: { profile },
                         containerProvider: { existing.contains($0) ? URL(fileURLWithPath: "/containers/\($0)") : nil })
    }

    func testParsesGroupsFromABinaryWrappedProfile() {
        XCTAssertEqual(AppGroupResolver.groups(inProvisioningProfile: profile(groups: ["group.a", "group.b"])), ["group.a", "group.b"])
        XCTAssertEqual(AppGroupResolver.groups(inProvisioningProfile: profile(groups: nil)), [])
        XCTAssertEqual(AppGroupResolver.groups(inProvisioningProfile: Data("not a profile".utf8)), [])
        XCTAssertEqual(AppGroupResolver.groups(inProvisioningProfile: Data()), [])
        XCTAssertEqual(AppGroupResolver.groups(inProvisioningProfile: Data("<?xml broken </plist>".utf8)), [])
    }
    func testProfileGroupWinsWhenSigningToolAppendedATeamId() {
        let renamed = "group.com.example.app.5XU6VT9XTK"
        let r = resolver(profile: profile(groups: [renamed]), existing: [renamed]).resolve()
        XCTAssertEqual(r?.identifier, renamed); XCTAssertEqual(r?.source, .provisioningProfile)
        XCTAssertEqual(r?.containerURL.path, "/containers/\(renamed)")
    }
    func testRelatedGroupsAreFavouredOverUnrelatedOnesInTheSameProfile() {
        let p = profile(groups: ["group.other.app", "group.com.example.app.TEAM", "group.another"])
        let r = resolver(profile: p, existing: ["group.other.app", "group.com.example.app.TEAM"])
        XCTAssertEqual(r.candidates().first?.identifier, "group.com.example.app.TEAM")
        XCTAssertFalse(r.candidates().contains { $0.identifier == "group.other.app" })      // never borrow another app's group
    }
    func testCompletelyRenamedGroupIsAcceptedOnlyWhenItIsTheOnlyOne() {
        XCTAssertEqual(resolver(profile: profile(groups: ["group.zzz"]), existing: ["group.zzz"]).resolve()?.identifier, "group.zzz")
        XCTAssertNil(resolver(nil, profile: profile(groups: ["group.zzz", "group.yyy"]), existing: ["group.zzz", "group.yyy"]).resolve())
    }
    func testFallsBackToDerivedThenConfigured() {
        let d = resolver("com.example.app.TEAM1", profile: nil, existing: ["group.com.example.app.TEAM1"]).resolve()
        XCTAssertEqual(d?.source, .derivedFromBundleIdentifier); XCTAssertEqual(d?.identifier, "group.com.example.app.TEAM1")
        let c = resolver("com.other.id", profile: nil, existing: [configured]).resolve()   // derived name does not exist
        XCTAssertEqual(c?.source, .configuredDefault)
        XCTAssertEqual(resolver(profile: nil, existing: [configured]).resolve()?.source, .derivedFromBundleIdentifier)   // same name: derived wins the label
    }
    func testExtensionFindsItsHostsGroup() {
        XCTAssertEqual(AppGroupResolver.derivedGroup(fromBundleIdentifier: "com.example.app.TEAM.ProgressWidget"), "group.com.example.app.TEAM")
        XCTAssertEqual(AppGroupResolver.derivedGroup(fromBundleIdentifier: "com.example.app.ShareExtension"), "group.com.example.app")
        XCTAssertEqual(AppGroupResolver.derivedGroup(fromBundleIdentifier: "com.example.app"), "group.com.example.app")
        XCTAssertEqual(AppGroupResolver.derivedGroup(fromBundleIdentifier: "ProgressWidget"), "group.ProgressWidget")
    }
    func testNoUsableGroupReturnsNilInsteadOfCrashing() {
        XCTAssertNil(resolver(profile: profile(groups: ["group.com.example.app"]), existing: []).resolve())
        XCTAssertNil(resolver(profile: nil, existing: []).resolve())
    }
    func testCandidatesHaveNoDuplicatesAndKeepOrder() {
        let r = resolver(profile: profile(groups: [configured]), existing: [])
        let ids = r.candidates().map(\.identifier)
        XCTAssertEqual(ids, [configured])                                        // profile, derived and default all coincide
    }
    func testPrefersTheProfileOverTheConfiguredDefaultWhenBothExist() {
        let r = resolver(profile: profile(groups: ["group.com.example.app.T"]), existing: ["group.com.example.app.T", configured]).resolve()
        XCTAssertEqual(r?.identifier, "group.com.example.app.T")
    }
}
