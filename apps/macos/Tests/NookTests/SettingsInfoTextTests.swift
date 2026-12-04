import XCTest
#if canImport(NookCore)
@testable import NookCore
#endif

/// A long explanation under a Settings section shows its first sentence; the rest sits behind the ⓘ.
final class SettingsInfoTextTests: XCTestCase {
    func testShortExplanationStaysWhole() {
        let info = "Wat een nieuwe sessie voorstelt; kies je daar iets anders, dan onthoudt Nook dat."
        XCTAssertEqual(SettingsInfoText.lead(of: info), info)
    }

    func testLongExplanationKeepsItsFirstSentence() {
        let info = "Een CLIProxyAPI-hub bundelt de logins van meerdere accounts achter één adres. Nook leest alleen wat "
            + "de hub zelf meldt: welke accounts erin zitten en of ze nu requests aannemen. De beheersleutel staat in de Keychain."
        XCTAssertEqual(SettingsInfoText.lead(of: info),
                       "Een CLIProxyAPI-hub bundelt de logins van meerdere accounts achter één adres.")
    }

    func testAbbreviationDoesNotEndTheSentence() {
        let info = "Stuurt traces naar een eigen ontvanger, bijv. een collector of Grafana, zodat je ziet wat er gebeurt. "
            + "Vul per signaal het OTLP HTTP-adres in; een leeg veld stuurt niets, en de omgeving gaat voor deze velden."
        XCTAssertEqual(SettingsInfoText.lead(of: info),
                       "Stuurt traces naar een eigen ontvanger, bijv. een collector of Grafana, zodat je ziet wat er gebeurt.")
    }

    func testFewWordsLeftAreNotHidden() {
        let info = String(repeating: "Een lange eerste zin die bijna alles zegt over deze sectie ", count: 3) + ". Kort."
        XCTAssertEqual(SettingsInfoText.lead(of: info), info)
    }
}
