//
//  ChatKeyChangeBannerView.swift
//  Construct Messenger
//
//  First-class trust event: a new device, a different address, or a failed KT proof.
//  Not a tiny nav badge — requires user attention.
//

import SwiftUI

/// Prominent banner for a contact's `ContactTrustAlert`.
///
/// Actions:
/// - **Verify** → open Safety Numbers (OOB compare), one per device of the contact
/// - **I've checked** → acknowledge; the banner goes until the next event
/// - **Hide**, when the account's key changed: the banner goes and the warning stays in the card,
///   until the numbers are compared
struct ChatKeyChangeBannerView: View {
    let alert: ContactTrustAlert?
    let contactName: String
    let onVerify: () -> Void
    let onAccept: () -> Void
    let onHide: () -> Void

    var body: some View {
        if let alert, alert.isInChat {
            let putAway = NSLocalizedString(
                alert.canBeAcknowledged ? "security_notice_acknowledge" : "security_notice_hide", comment: ""
            )
            VStack(alignment: .leading, spacing: CTLayout.chromeGap) {
                HStack(alignment: .top, spacing: CTLayout.chromeGap) {
                    Image(systemName: "exclamationmark.shield.fill")
                        .font(CTFont.ui(18))
                        .foregroundStyle(Color.CT.danger)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(NSLocalizedString(alert.titleKey, comment: ""))
                            .font(CTFont.ui(12, weight: .bold))
                            .foregroundStyle(Color.CT.text)
                        Text(alert.subtitle(contactName: contactName))
                            .font(CTFont.caption)
                            .foregroundStyle(Color.CT.textDim)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 0)
                }

                HStack(spacing: CTLayout.inlinePad) {
                    Button(action: onVerify) {
                        Text(NSLocalizedString("key_change_verify", comment: ""))
                            .font(CTFont.ui(12, weight: .bold))
                            .foregroundStyle(Color.CT.bg)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.CT.danger)
                            .clipShape(CTShape.control())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(NSLocalizedString("key_change_verify", comment: ""))

                    Button(action: alert.canBeAcknowledged ? onAccept : onHide) {
                        Text(putAway)
                            .font(CTFont.secondary)
                            .foregroundStyle(Color.CT.accent)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.CT.bgMsg)
                            .clipShape(CTShape.control())
                            .overlay(
                                CTShape.control()
                                    .strokeBorder(Color.CT.accent.opacity(0.5), lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(putAway)

                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, CTLayout.edgePad)
            .padding(.vertical, CTLayout.chromeGap)
            .chatBannerCard(tint: Color.CT.danger, fill: 0.10, stroke: 0.45, lineWidth: 1)
            .transition(.move(edge: .top).combined(with: .opacity))
            .accessibilityElement(children: .contain)
        }
    }
}
