//
//  LegalLinks.swift
//  Construct Messenger
//
//  Where the full privacy policy and terms of use are published (construct-landing).
//

import Foundation

enum LegalLinks {
    enum Page: String, CaseIterable {
        case privacy
        case terms
    }

    static let supportEmail = "support@konstruct.cc"

    /// The languages the site has under a prefix of their own; English is at the bare address.
    /// Same list as `vercel.json` in construct-landing.
    static let siteLanguages: Set<String> = ["fr", "hy", "ja", "ru", "tr", "uk"]

    /// The page in the language the app is shown in; English where the site has no such language.
    static func url(
        _ page: Page,
        localization: String = Bundle.main.preferredLocalizations.first ?? "en"
    ) -> URL {
        let language = localization.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
        let site = URL(string: "https://\(ServerConfig.inviteHost)")!
        let root = siteLanguages.contains(language) ? site.appendingPathComponent(language) : site
        return root.appendingPathComponent(page.rawValue)
    }

    /// Where the app's own source is: the MPL asks that whoever gets the app is told.
    static let sourceCode = URL(string: "https://github.com/konstruct-msg")!

    static var supportMail: URL { URL(string: "mailto:\(supportEmail)")! }
}
