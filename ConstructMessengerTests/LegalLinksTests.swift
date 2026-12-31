import XCTest
@testable import Construct_Messenger

final class LegalLinksTests: XCTestCase {
    func testEnglishIsAtTheBareAddress() {
        XCTAssertEqual(LegalLinks.url(.privacy, localization: "en").absoluteString, "https://konstruct.cc/privacy")
        XCTAssertEqual(LegalLinks.url(.terms, localization: "en").absoluteString, "https://konstruct.cc/terms")
    }

    func testALanguageOfTheSiteHasItsPrefix() {
        XCTAssertEqual(LegalLinks.url(.terms, localization: "ru").absoluteString, "https://konstruct.cc/ru/terms")
        XCTAssertEqual(LegalLinks.url(.privacy, localization: "ja").absoluteString, "https://konstruct.cc/ja/privacy")
    }

    /// The app's Armenian is `hy-AM`; the site's is `hy`.
    func testARegionIsDropped() {
        XCTAssertEqual(LegalLinks.url(.terms, localization: "hy-AM").absoluteString, "https://konstruct.cc/hy/terms")
        XCTAssertEqual(LegalLinks.url(.terms, localization: "fr_CA").absoluteString, "https://konstruct.cc/fr/terms")
    }

    func testALanguageTheSiteLacksGetsEnglish() {
        XCTAssertEqual(LegalLinks.url(.privacy, localization: "de").absoluteString, "https://konstruct.cc/privacy")
        XCTAssertEqual(LegalLinks.url(.privacy, localization: "").absoluteString, "https://konstruct.cc/privacy")
    }

    /// Every language the app ships reads the pages in it.
    func testEveryLocaleOfTheAppIsOnTheSite() {
        for locale in Bundle.main.localizations where locale != "Base" && !locale.hasPrefix("en") {
            let path = LegalLinks.url(.terms, localization: locale).path
            XCTAssertNotEqual(path, "/terms", "\(locale) falls back to English")
        }
    }
}
