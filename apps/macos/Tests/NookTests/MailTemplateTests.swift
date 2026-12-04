import XCTest

final class MailTemplateTests: XCTestCase {
    func testHeadersInOtherLanguages() {
        let mail = MailTemplate.fenced("Aan: jan@example.com\nOnderwerp: Zips\nCci: x@example.com\n\nHoi Jan,")
        XCTAssertEqual(mail.to, "jan@example.com")
        XCTAssertEqual(mail.subject, "Zips")
        XCTAssertEqual(mail.bcc, "x@example.com")
        XCTAssertEqual(mail.body, "Hoi Jan,")
    }

    func testMailBlockWithoutHeadersIsAllText() {
        let mail = MailTemplate.fenced("Hoi Jan,\n\nTot morgen.")
        XCTAssertEqual(mail.to, "")
        XCTAssertEqual(mail.body, "Hoi Jan,\n\nTot morgen.")
    }

    func testDraftHeaderKeepsTheSavedDraftsLink() {
        let mail = MailTemplate.fenced("To: a@b.nl\nSubject: Re: Plan\nDraft: <https://calendar.infaris.com/dashboard/mail?uid=7>\n\nHa Arjan,")
        XCTAssertEqual(mail.draftURL?.absoluteString, "https://calendar.infaris.com/dashboard/mail?uid=7")
        XCTAssertEqual(mail.body, "Ha Arjan,")
        XCTAssertNil(MailTemplate.fenced("Draft: javascript:alert(1)\n\nHi").draftURL, "only a web link opens")
        XCTAssertNil(MailTemplate.fenced("Hi").draftURL)
    }

    func testReplyScriptAddsBlindCopies() {
        let script = MailActions.replyScript(id: "a@b", body: "Hi", to: ["x@y.nl"], cc: [], bcc: ["z@y.nl"], openWindow: false)
        XCTAssertTrue(script.contains("make new bcc recipient at end of bcc recipients of m with properties {address:\"z@y.nl\"}"))
    }
}

// These read the answer through MarkdownBlock, which the core tests leave out on Linux (scripts/core-tests.sh).
#if os(macOS)
extension MailTemplateTests {
    func testMailBlockReadsItsHeaders() {
        let text = """
        Here is the mail:

        ```mail
        To: jan@example.com
        Cc: lisa@example.com
        Bcc: archive@example.com
        **Subject:** Latest versions

        Hi Jan,

        Attached are the latest versions.

        Regards,
        Michan
        ```
        """
        guard case .mail(let mail) = MarkdownBlock.parse(text).last else { return XCTFail("no mail") }
        XCTAssertEqual(mail.to, "jan@example.com")
        XCTAssertEqual(mail.cc, "lisa@example.com")
        XCTAssertEqual(mail.bcc, "archive@example.com")
        XCTAssertEqual(mail.subject, "Latest versions")
        XCTAssertTrue(mail.body.hasPrefix("Hi Jan,"))
        XCTAssertTrue(mail.body.hasSuffix("Michan"))
    }

    func testQuotedDraftBecomesAMail() {
        let text = """
        Een conceptantwoord:

        > Hoi Jan,
        >
        > In de bijlage vind je de meest recente versies, elk als aparte zip.
        >
        > Laat het weten als je nog iets nodig hebt.
        >
        > Groet,
        > Michan
        """
        guard case .mail(let mail) = MarkdownBlock.parse(text).last else { return XCTFail("no mail") }
        XCTAssertEqual(mail.subject, "")
        XCTAssertTrue(mail.body.hasPrefix("Hoi Jan,"))
        XCTAssertTrue(mail.body.hasSuffix("Michan"))
    }

    func testOrdinaryQuoteStaysAQuote() {
        guard case .quote = MarkdownBlock.parse("> Simple is better than complex.\n> — Tim Peters").first else {
            return XCTFail("a quote that is no mail stays a quote")
        }
        guard case .quote = MarkdownBlock.parse("> [!NOTE]\n> Hi there,\n> Regards,").first else {
            return XCTFail("a call-out stays a quote")
        }
    }

    /// The answer that asked for this: headers in a list, the text as a quote without a sign-off, the link further down.
    func testListedHeadersAndQuoteBecomeASavedDraft() {
        let text = """
        Je antwoord aan Arjan staat als concept in je postvak.

        - **Aan:** arjan@example.com, **Cc:** noah@example.com (Arjan stuurde de mail aan jullie allebei)
        - **Onderwerp:** Re: Wat we nu kunnen met Claude Team
        - **Tekst:**

        > Ha Arjan,
        >
        > Bedankt voor het overzicht.
        >
        > Zullen we volgende week een uur plannen?

        Het concept is opgeslagen met de reply-flow.

        Concept: https://calendar.example.com/dashboard/mail?folder=Concepten&uid=7
        """
        let blocks = MarkdownBlock.parse(text)
        XCTAssertEqual(blocks.count, 3, "intro, card, the note after it; the list and the link line are in the card")
        guard case .mail(let mail) = blocks[1] else { return XCTFail("no mail") }
        XCTAssertEqual(mail.to, "arjan@example.com")
        XCTAssertEqual(mail.cc, "noah@example.com")
        XCTAssertEqual(mail.subject, "Re: Wat we nu kunnen met Claude Team")
        XCTAssertTrue(mail.body.hasPrefix("Ha Arjan,"))
        XCTAssertEqual(mail.draftURL?.host, "calendar.example.com")
    }

    func testOrdinaryListAboveAQuoteStaysAList() {
        let blocks = MarkdownBlock.parse("- Snel\n- Simpel\n\n> Simple is better than complex.")
        guard case .list = blocks.first, case .quote = blocks.last else { return XCTFail("a list and a quote") }
    }

    func testGreetingHaOpensAQuotedMail() {
        guard case .mail = MarkdownBlock.parse("> Ha Jan,\n>\n> Tot morgen.\n>\n> Groet,\n> Michan").first else {
            return XCTFail("no mail")
        }
    }

    func testQuotedHeadersBecomeAMail() {
        guard case .mail(let mail) = MarkdownBlock.parse("> To: a@b.nl\n> Subject: Hello\n>\n> Short note.").first else {
            return XCTFail("no mail")
        }
        XCTAssertEqual(mail.to, "a@b.nl")
        XCTAssertEqual(mail.body, "Short note.")
    }
}
#endif
