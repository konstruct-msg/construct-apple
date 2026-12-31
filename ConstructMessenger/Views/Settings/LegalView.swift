//
//  LegalView.swift
//  Construct Messenger
//
//  Privacy and rules in short, readable without a connection; the full texts are on the site.
//  App Review asks for both inside the app (5.1.1 privacy policy, 1.2 rules for what people send).
//

import SwiftUI

struct LegalView: View {
    var showNavBar: Bool = true
    @State private var showingLicenses = false

    var body: some View {
        ScrollView {
            VStack(spacing: CTSpace.xs) {
                CTSettingsSectionHeader(title: NSLocalizedString("legal_privacy_section", comment: ""))
                CTSectionGroup {
                    statement(NSLocalizedString("legal_privacy_content", comment: ""))
                    statement(NSLocalizedString("legal_privacy_identity", comment: ""))
                    statement(NSLocalizedString("legal_privacy_server", comment: ""))
                    statement(NSLocalizedString("legal_privacy_device", comment: ""))
                    link(
                        NSLocalizedString("legal_privacy_full", comment: ""),
                        icon: "lock.doc",
                        to: LegalLinks.url(.privacy)
                    )
                }

                CTSettingsSectionHeader(title: NSLocalizedString("legal_rules_section", comment: ""))
                CTSectionGroup {
                    statement(NSLocalizedString("legal_rules_age", comment: ""))
                    statement(NSLocalizedString("legal_rules_people", comment: ""))
                    statement(NSLocalizedString("legal_rules_content", comment: ""))
                    statement(NSLocalizedString("legal_rules_law", comment: ""))
                    statement(NSLocalizedString("legal_rules_consequence", comment: ""))
                    link(
                        NSLocalizedString("legal_rules_full", comment: ""),
                        icon: "doc.text",
                        to: LegalLinks.url(.terms)
                    )
                }

                CTSettingsSectionHeader(title: NSLocalizedString("legal_report_section", comment: ""))
                CTSectionGroup {
                    // The button's own label, so the sentence cannot name one that is not there.
                    statement(String(
                        format: NSLocalizedString("legal_report_how", comment: ""),
                        NSLocalizedString("report_spam", comment: "")
                    ))
                    statement(NSLocalizedString("legal_report_write", comment: ""))
                    link(LegalLinks.supportEmail, icon: "envelope", to: LegalLinks.supportMail)
                }

                CTSettingsSectionHeader(title: NSLocalizedString("licenses_section", comment: ""))
                CTSectionGroup {
                    Button { showingLicenses = true } label: {
                        CTSettingsRow(
                            label: NSLocalizedString("licenses_title", comment: ""),
                            icon: "doc.plaintext",
                            disclosure: true
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(A11y.Settings.licenses)
                }
            }
            .padding(.bottom, SettingsRootLayout.listBottomPadding)
        }
        .ctBackground()
        .screenTitle(NSLocalizedString("legal_title", comment: ""), shown: showNavBar)
        .sheet(isPresented: $showingLicenses) { LicensesView().sheetNavigation() }
    }

    @ViewBuilder
    private func statement(_ text: String) -> some View {
        Text(text)
            .font(CTFont.body)
            .foregroundStyle(Color.CT.text)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, CTLayout.edgePad)
            .padding(.vertical, CTLayout.inlinePad)
        ConstructRowDivider(indent: CTLayout.edgePad)
    }

    private func link(_ label: String, icon: String, to url: URL) -> some View {
        Link(destination: url) {
            CTSettingsRow(label: label, icon: icon, disclosure: true)
        }
        .buttonStyle(.plain)
    }
}

#if DEBUG
#Preview {
    NavigationStack { LegalView() }
}
#endif
