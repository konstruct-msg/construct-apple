//
//  StoreTooNewView.swift
//  Construct Messenger
//
//  A newer build wrote `construct.db` (`LocalStoreSession.Failure.schemaTooNew`): this one may not
//  read it, and must not create another over it. The whole window is this until the app is updated.
//  No button: a retry cannot help, and erasing is what the person must not do here.
//

import SwiftUI

struct StoreTooNewView: View {
    var body: some View {
        VStack(spacing: CTLayout.sectionGap) {
            Spacer()
            Image(systemName: "arrow.down.circle")
                .font(CTFont.ui(40, weight: .light))
                .foregroundStyle(Color.CT.textDim)
                .accessibilityHidden(true)
            VStack(spacing: CTLayout.chromeGap) {
                Text(LocalizedStringKey("store_too_new_title"))
                    .font(CTFont.headline)
                    .foregroundStyle(Color.CT.text)
                    .accessibilityAddTraits(.isHeader)
                Text(LocalizedStringKey("store_too_new_body"))
                    .font(CTFont.secondary)
                    .foregroundStyle(Color.CT.textDim)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(.horizontal, CTLayout.edgePad)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ctBackground()
    }
}

#if DEBUG
#Preview {
    StoreTooNewView()
}
#endif
