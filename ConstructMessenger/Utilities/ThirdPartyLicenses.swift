//
//  ThirdPartyLicenses.swift
//  Construct Messenger
//
//  The licences of the code the app ships. The file is written by
//  scripts/third_party_licenses.py, never by hand.
//

import Foundation

struct ThirdPartyLicenses: Decodable {
    struct Component: Decodable, Identifiable, Hashable {
        let name: String
        /// Places in `ThirdPartyLicenses.texts`: many components share one text.
        let texts: [Int]

        var id: String { name }
    }

    let components: [Component]
    let texts: [String]

    func texts(of component: Component) -> [String] {
        component.texts.map { texts[$0] }
    }

    static func load(from bundle: Bundle = .main) throws -> ThirdPartyLicenses {
        guard let url = bundle.url(forResource: "third_party_licenses", withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try JSONDecoder().decode(ThirdPartyLicenses.self, from: Data(contentsOf: url))
    }
}
