//
//  LicensesView.swift
//  Construct Messenger
//
//  The open-source projects the app is built with, each with its licence. Shown as a sheet with
//  a navigation of its own: LegalView is also a pane of the Mac's settings, where nothing pushes.
//

import SwiftUI

struct LicensesView: View {
    @State private var licenses: ThirdPartyLicenses?

    var body: some View {
        ScrollView {
            LazyVStack(spacing: .zero) {
                Text(LocalizedStringKey("licenses_intro"))
                    .font(CTFont.body)
                    .foregroundStyle(Color.CT.textDim)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(CTLayout.edgePad)
                Link(destination: LegalLinks.sourceCode) {
                    CTSettingsRow(
                        label: NSLocalizedString("licenses_source", comment: ""),
                        icon: "chevron.left.forwardslash.chevron.right",
                        disclosure: true
                    )
                }
                .buttonStyle(.plain)
                if let licenses {
                    ForEach(licenses.components) { component in
                        ConstructRowDivider(indent: CTLayout.edgePad)
                        NavigationLink {
                            LicenseTextView(title: component.name, texts: licenses.texts(of: component))
                        } label: {
                            CTSettingsRow(label: component.name, disclosure: true)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .ctBackground()
        .screenTitle(NSLocalizedString("licenses_title", comment: ""))
        .task {
            guard licenses == nil else { return }
            do {
                licenses = try await Task.detached { try ThirdPartyLicenses.load() }.value
            } catch {
                Log.error("licences are not readable: \(error)", category: "Licenses")
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 480)
        #endif
    }
}

private struct LicenseTextView: View {
    let title: String
    let texts: [String]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: CTSpace.m) {
                ForEach(Array(texts.enumerated()), id: \.offset) { _, text in
                    // Not localized: a licence is the text its author wrote.
                    Text(verbatim: text)
                        .font(CTFont.caption)
                        .foregroundStyle(Color.CT.text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(CTLayout.edgePad)
        }
        .ctBackground()
        .screenTitle(title)
    }
}

#if DEBUG
#Preview {
    LicensesView().sheetNavigation()
}
#endif
