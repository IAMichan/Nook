import XCTest

/// Versions of the Mac and the phone (`CompanionProtocol`, `CompanionCompatibility`): which side to update, and that
/// messages of a side that predates versions still read.
final class CompanionCompatibilityTests: XCTestCase {
    func testSameAndUnversionedPeersWork() {
        XCTAssertEqual(CompanionCompatibility.check(macVersion: CompanionProtocol.version, oldestPhone: CompanionProtocol.oldestPhone), .ok)
        XCTAssertEqual(CompanionCompatibility.check(macVersion: nil, oldestPhone: nil), .ok, "a Mac before versions is version 1")
        XCTAssertTrue(CompanionCompatibility.phoneSupported(nil), "a phone before versions still works with this Mac")
    }

    func testAMacOlderThanThePhoneSupportsIsTooOld() {
        XCTAssertEqual(CompanionCompatibility.check(macVersion: 2, oldestPhone: 1, phoneVersion: 4, oldestMac: 3), .macTooOld)
        XCTAssertEqual(CompanionCompatibility.check(macVersion: nil, oldestPhone: nil, phoneVersion: 4, oldestMac: 2), .macTooOld)
    }

    func testAPhoneOlderThanTheMacSupportsIsTooOld() {
        XCTAssertEqual(CompanionCompatibility.check(macVersion: 5, oldestPhone: 3, phoneVersion: 2, oldestMac: 1), .phoneTooOld)
        XCTAssertFalse(CompanionCompatibility.phoneSupported(1, oldestPhone: 2))
        XCTAssertTrue(CompanionCompatibility.phoneSupported(2, oldestPhone: 2))
    }

    func testUnknownFeaturesAreReportedWithoutDuplicates() {
        XCTAssertEqual(CompanionCompatibility.unknownFeatures([CompanionFeature.start, "future", "future"]), ["future"])
    }

    func testKnownFeaturesAreNotUnknown() {
        XCTAssertEqual(CompanionCompatibility.unknownFeatures(CompanionFeature.all), [])
    }

    func testMissingFeatureInformationIsDistinctFromAnEmptyList() {
        XCTAssertNil(CompanionCompatibility.unknownFeatures(nil))
        XCTAssertEqual(CompanionCompatibility.unknownFeatures([]), [])
    }

    func testAMacTooOldWinsOverAPhoneTooOld() {
        // Both are out of range: the Mac is the one that cannot even say what it needs.
        XCTAssertEqual(CompanionCompatibility.check(macVersion: 1, oldestPhone: 9, phoneVersion: 2, oldestMac: 2), .macTooOld)
    }

    func testTheResponseCarriesTheVersions() {
        var response = CompanionResponse(id: "a", ok: true)
        response.protocolVersion = 7
        response.oldestPhone = CompanionProtocol.version + 1
        XCTAssertEqual(CompanionCompatibility.check(response), .phoneTooOld)
        response.oldestPhone = 1
        XCTAssertEqual(CompanionCompatibility.check(response), .ok)
    }

    func testMessagesWithoutVersionsStillDecode() throws {
        let request = try JSONDecoder().decode(CompanionRequest.self, from: Data(#"{"id":"r","sent":1,"op":"list"}"#.utf8))
        XCTAssertNil(request.protocolVersion)
        XCTAssertNil(request.appVersion)
        let response = try JSONDecoder().decode(CompanionResponse.self, from: Data(#"{"id":"r","ok":true}"#.utf8))
        XCTAssertNil(response.protocolVersion)
        XCTAssertEqual(CompanionCompatibility.check(response), .ok)
        let device = try JSONDecoder().decode(PairedDevice.self, from: Data(#"{"id":"d","name":"iPhone","pairedAt":0}"#.utf8))
        XCTAssertNil(device.protocolVersion)
    }

    func testVersionedRequestsRoundTrip() throws {
        let request = CompanionRequest.versioned(.hello, text: "iPhone")
        XCTAssertEqual(request.protocolVersion, CompanionProtocol.version)
        let back = try JSONDecoder().decode(CompanionRequest.self, from: JSONEncoder().encode(request))
        XCTAssertEqual(back, request)
    }

    func testAppVersionsAreCleaned() {
        XCTAssertEqual(CompanionProtocol.cleanVersion(" 1.4.0\n"), "1.4.0")
        XCTAssertNil(CompanionProtocol.cleanVersion("\u{7}"))
        XCTAssertNil(CompanionProtocol.cleanVersion(nil))
        XCTAssertEqual(CompanionProtocol.cleanVersion(String(repeating: "9", count: 100))?.count, 40)
    }

    func testRequestUpdateIsKeptOnceAndOffered() {
        XCTAssertTrue(CommandReceipts.keeps(.requestUpdate))
        XCTAssertTrue(CompanionFeature.all.contains(CompanionFeature.requestUpdate))
    }

    func testInstallingAnUpdateFromThePhoneIsKeptOnceAndNeedsOperate() {
        XCTAssertTrue(CommandReceipts.keeps(.installUpdate))
        XCTAssertTrue(CompanionFeature.all.contains(CompanionFeature.installUpdate))
        XCTAssertEqual(CompanionScopes.table[.installUpdate], .scope(.operate))
        // An older Mac sends a home without `update`; it still decodes.
        let old = #"{"lines":[],"events":[],"suggestions":[],"accounts":[]}"#
        XCTAssertNil(try JSONDecoder().decode(HomeDigest.self, from: Data(old.utf8)).update)
        let offer = #"{"lines":[],"events":[],"suggestions":[],"accounts":[],"update":{"version":"0.2.0","state":"available","changes":3}}"#
        XCTAssertEqual(try JSONDecoder().decode(HomeDigest.self, from: Data(offer.utf8)).update,
                       UpdateOffer(version: "0.2.0", state: "available", changes: 3))
    }

    /// A "For you" row names the session or chat it is about, so a tap on the phone opens it; an older Mac's row names
    /// neither and still decodes.
    func testAHomeRowNamesWhatItOpens() throws {
        let old = #"{"id":"agent-1","title":"Claude waits","subtitle":"nook","icon":"agent:Claude Code","tone":"amber"}"#
        let line = try JSONDecoder().decode(HomeDigest.Line.self, from: Data(old.utf8))
        XCTAssertNil(line.session)
        XCTAssertNil(line.chat)
        let new = #"{"id":"run-1","title":"Claude waits","subtitle":"nook","icon":"agent:Claude Code","tone":"amber","session":"1"}"#
        XCTAssertEqual(try JSONDecoder().decode(HomeDigest.Line.self, from: Data(new.utf8)).session, "1")
    }
}

/// The gentle notice when both work together but one speaks an older protocol (`CompanionCompatibility.notice`).
final class CompanionVersionNoticeTests: XCTestCase {
    func testTheSameVersionSaysNothing() {
        XCTAssertNil(CompanionCompatibility.notice(macVersion: CompanionProtocol.version))
    }

    func testAnOlderMacIsBehind() {
        XCTAssertEqual(CompanionCompatibility.notice(macVersion: 2, phoneVersion: 3), .macBehind)
        XCTAssertEqual(CompanionCompatibility.notice(macVersion: nil, phoneVersion: 3), .macBehind, "a Mac before versions is version 1")
    }

    func testANewerMacMeansThePhoneIsBehind() {
        XCTAssertEqual(CompanionCompatibility.notice(macVersion: 4, phoneVersion: 3), .phoneBehind)
    }

    func testNoNoticeWhenTheyCannotWorkTogetherAtAll() {
        XCTAssertNil(CompanionCompatibility.notice(macVersion: 1, phoneVersion: 4, oldestMac: 2), "that is macTooOld, said louder")
        XCTAssertNil(CompanionCompatibility.notice(macVersion: 5, oldestPhone: 4, phoneVersion: 3))
    }

    func testTheNoticeReadsFromAnAnswer() {
        var response = CompanionResponse(id: "1", ok: true)
        response.protocolVersion = CompanionProtocol.version - 1
        XCTAssertEqual(CompanionCompatibility.notice(response), .macBehind)
    }

    func testTheMacSeesAPhoneBehind() {
        XCTAssertTrue(CompanionCompatibility.phoneBehind(2, macVersion: 3))
        XCTAssertTrue(CompanionCompatibility.phoneBehind(nil, macVersion: 3))
        XCTAssertFalse(CompanionCompatibility.phoneBehind(3, macVersion: 3))
        XCTAssertFalse(CompanionCompatibility.phoneBehind(0, macVersion: 3), "one that is not supported is outdated, not behind")
    }

    func testThisBuildSpeaksVersionThree() {
        XCTAssertGreaterThanOrEqual(CompanionProtocol.version, 3, "pull requests, files and snoozing to a moment came with 3")
    }
}
