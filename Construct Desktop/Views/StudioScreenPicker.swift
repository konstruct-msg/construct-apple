//
//  StudioScreenPicker.swift
//  Construct Desktop
//
//  What of the screen Studio sends with the DAW's sound: none, the DAW's windows, a whole display
//  or one window (`StudioScreenSource`). In the call window and in the check before a call.
//

import SwiftUI

struct StudioScreenPicker: View {
    let model: DesktopCallModel
    /// After a choice: the check restarts its preview on it.
    var onChange: () -> Void = {}

    var body: some View {
        VStack(spacing: CTSpace.s) {
            Picker(NSLocalizedString("studio_screen", comment: ""), selection: Binding(
                get: { model.studioSendsScreen ? Optional(model.studioScreenSource) : nil },
                set: { model.setStudioScreen($0); onChange() }
            )) {
                Text(NSLocalizedString("studio_screen_off", comment: "")).tag(StudioScreenSource?.none)
                Text(String(format: NSLocalizedString("studio_screen_app_windows", comment: ""),
                            model.studioSource?.name ?? NSLocalizedString("studio_source_generic", comment: "")))
                    .tag(Optional(StudioScreenSource.appWindows))
                Section(NSLocalizedString("studio_screen_displays", comment: "")) {
                    ForEach(model.studioDisplays) { option in
                        Text(option.label).tag(Optional(option.source))
                    }
                }
                if !model.studioWindows.isEmpty {
                    Section(NSLocalizedString("studio_screen_windows", comment: "")) {
                        ForEach(model.studioWindows) { option in
                            Text(option.label).tag(Optional(option.source))
                        }
                    }
                }
            }
            .pickerStyle(.menu)
            .disabled(!model.studioScreenChangeable)
            .onAppear(perform: model.refreshStudioScreens)

            if model.studioSendsScreen, case .display = model.studioScreenSource {
                Text(NSLocalizedString("studio_screen_display_hint", comment: ""))
                    .font(CTFont.caption)
                    .foregroundStyle(Color.CT.textDim)
                    .multilineTextAlignment(.center)
            }
        }
    }
}
