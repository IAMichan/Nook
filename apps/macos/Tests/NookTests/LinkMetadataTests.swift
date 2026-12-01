import XCTest

/// A link's card is read the quick way (`LinkMetadata`): a video site's oEmbed answer or a page's `<head>`, the same for
/// every chat app.
final class LinkMetadataTests: XCTestCase {
    private let base = URL(string: "https://example.com/news/item")!

    func testOpenGraphComesFirst() {
        let html = """
        <html><head><title>Plain title</title>
        <meta property="og:title" content="Rich &amp; full title">
        <meta name="twitter:image" content="https://cdn.example.com/twitter.jpg">
        <meta property='og:image' content='/images/card.jpg' />
        </head><body><meta property="og:image" content="https://other.com/body.jpg"></body></html>
        """
        let page = LinkMetadata.parse(html, base: base)
        XCTAssertEqual(page.title, "Rich & full title")
        XCTAssertEqual(page.image?.absoluteString, "https://example.com/images/card.jpg", "relative to the page")
    }

    func testFallsBackToTwitterAndTitleTag() {
        let html = """
        <HEAD><TITLE>
          It&#39;s a   title &#x2014; site
        </TITLE><meta content="https://cdn.example.com/t.png" name="twitter:image:src"></HEAD>
        """
        let page = LinkMetadata.parse(html, base: base)
        XCTAssertEqual(page.title, "It's a title — site")
        XCTAssertEqual(page.image?.absoluteString, "https://cdn.example.com/t.png")
    }

    func testIgnoresTheBodyAndDataPictures() {
        let html = #"<head><meta property="og:image" content="data:image/png;base64,AAAA"></head><body><title>No</title>"#
        let page = LinkMetadata.parse(html, base: base)
        XCTAssertNil(page.title)
        XCTAssertNil(page.image)
        XCTAssertTrue(page.isEmpty)
    }

    func testImageSourceLink() {
        let page = LinkMetadata.parse(#"<head><link rel="image_src" href="//cdn.example.com/a.jpg"></head>"#, base: base)
        XCTAssertEqual(page.image?.absoluteString, "https://cdn.example.com/a.jpg")
    }

    func testKnowsWhenTheHeadIsIn() {
        XCTAssertFalse(LinkMetadata.hasHead(Data("<html><head><meta".utf8)))
        XCTAssertTrue(LinkMetadata.hasHead(Data("<head></head>".utf8)))
        XCTAssertTrue(LinkMetadata.hasHead(Data("<html><body>".utf8)))
    }

    func testYouTubeLinks() {
        for link in ["https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=10", "https://youtu.be/dQw4w9WgXcQ?si=abc",
                     "https://m.youtube.com/shorts/dQw4w9WgXcQ", "https://www.youtube.com/embed/dQw4w9WgXcQ",
                     "https://youtube.com/live/dQw4w9WgXcQ"] {
            XCTAssertEqual(LinkMetadata.youTubeID(URL(string: link)!), "dQw4w9WgXcQ", link)
        }
        XCTAssertNil(LinkMetadata.youTubeID(URL(string: "https://www.youtube.com/@channel")!))
        XCTAssertNil(LinkMetadata.youTubeID(URL(string: "https://notyoutube.com/watch?v=dQw4w9WgXcQ")!))
        XCTAssertEqual(LinkMetadata.youTubeThumbnail(URL(string: "https://youtu.be/dQw4w9WgXcQ")!)?.absoluteString,
                       "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg")
    }

    func testOEmbedEndpoints() {
        let youtube = LinkMetadata.oEmbed(URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=10")!)
        XCTAssertEqual(youtube?.host, "www.youtube.com")
        // The video's own address goes whole, its `&` included.
        let query = URLComponents(url: youtube!, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(query?.first { $0.name == "url" }?.value, "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=10")
        XCTAssertEqual(LinkMetadata.oEmbed(URL(string: "https://vimeo.com/76979871")!)?.host, "vimeo.com")
        XCTAssertEqual(LinkMetadata.oEmbed(URL(string: "https://www.tiktok.com/@a/video/1")!)?.host, "www.tiktok.com")
        XCTAssertEqual(LinkMetadata.oEmbed(URL(string: "https://open.spotify.com/track/1")!)?.host, "open.spotify.com")
        XCTAssertNil(LinkMetadata.oEmbed(URL(string: "https://example.com/a")!))
    }

    func testOEmbedAnswer() {
        let json = #"{"title":"A  video &amp; more","thumbnail_url":"https://i.ytimg.com/vi/x/hqdefault.jpg"}"#
        let page = LinkMetadata.parseOEmbed(Data(json.utf8))
        XCTAssertEqual(page.title, "A video & more")
        XCTAssertEqual(page.image?.absoluteString, "https://i.ytimg.com/vi/x/hqdefault.jpg")
        XCTAssertTrue(LinkMetadata.parseOEmbed(Data("not json".utf8)).isEmpty)
    }

    func testStableKeyIsTheSameEveryLaunch() {
        XCTAssertEqual(LinkMetadata.stableKey("https://example.com"), LinkMetadata.stableKey("https://example.com"))
        XCTAssertNotEqual(LinkMetadata.stableKey("https://example.com/a"), LinkMetadata.stableKey("https://example.com/b"))
        // FNV-1a of the empty text is its offset basis.
        XCTAssertEqual(LinkMetadata.stableKey(""), "cbf29ce484222325")
    }

    func testKnowsACookieWall() {
        XCTAssertTrue(LinkMetadata.isConsentWall(URL(string: "https://myprivacy.dpgmedia.nl/consent?siteKey=a")!))
        XCTAssertTrue(LinkMetadata.isConsentWall(URL(string: "https://consent.youtube.com/m?continue=x")!))
        XCTAssertTrue(LinkMetadata.isConsentWall(URL(string: "https://www.nu.nl/privacy-gate/accept")!))
        XCTAssertFalse(LinkMetadata.isConsentWall(URL(string: "https://www.nu.nl/economie/123/artikel.html")!))
    }
}
