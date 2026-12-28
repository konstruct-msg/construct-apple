//
//  SuspendedAccountBar.swift
//  Construct Messenger
//
//  Where the message field was, while the account is suspended (`SuspendedAccount`): what is
//  closed, what is not, and where to write. iOS and Desktop.
//

import SwiftUI

struct SuspendedAccountBar: View {
    var body: some View {
        VStack(alignment: .leading, spacing: CTSpace.s) {
            Text(NSLocalizedString("account_suspended_title", comment: ""))
                .font(CTFont.bodyEmphasis)
                .foregroundStyle(Color.CT.text)
            Text(NSLocalizedString("account_suspended_body", comment: ""))
                .font(CTFont.secondary)
                .foregroundStyle(Color.CT.textDim)
            Link(LegalLinks.supportEmail, destination: Self.mail(deviceId: AuthSessionManager.shared.currentDeviceId))
                .font(CTFont.secondary)
                .foregroundStyle(Color.CT.accent)
                .frame(minHeight: CTLayout.hitTarget)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, CTLayout.edgePad)
        .padding(.top, CTLayout.edgePad)
        // The transcript runs under it, as under the message field.
        .background(Color.CT.bgMsg)
        .clipShape(CTShape.card())
        .accessibilityElement(children: .contain)
    }

    /// The letter names the device: the server knows no name or address to find the account by.
    /// The person sees the text before sending it.
    nonisolated static func mail(deviceId: String?) -> URL {
        var parts = URLComponents()
        parts.scheme = "mailto"
        parts.path = LegalLinks.supportEmail
        var items = [URLQueryItem(name: "subject", value: NSLocalizedString("account_suspended_title", comment: ""))]
        if let deviceId, !deviceId.isEmpty { items.append(URLQueryItem(name: "body", value: "ID: \(deviceId)")) }
        parts.queryItems = items
        return parts.url ?? LegalLinks.supportMail
    }
}
