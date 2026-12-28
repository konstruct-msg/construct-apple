import SwiftUI

/// Full-screen Safety Number verification view.
///
/// With an account key on the contact's side, two numbers: our account's and theirs, each read from
/// the key (`SafetyNumberModel`). Comparing them is what takes a new key of the contact's.
///
/// Without one, both parties compute the same 60-digit fingerprint from their device IDs: one number
/// per device of the contact: a session is a ratchet between two devices, and a
/// substituted key is a device of its own — comparing one device says nothing about the others
/// (`decisions/a-new-device-is-the-security-event.md`).
struct SafetyNumberView: View {
    let theirDisplayName: String
    @State private var model: SafetyNumberModel
    private var theirDeviceIds: [String] { model.deviceIds }

    init(contactId: String, theirDisplayName: String) {
        self.init(model: SafetyNumberModel(contactId: contactId), theirDisplayName: theirDisplayName)
    }

    init(model: SafetyNumberModel, theirDisplayName: String) {
        _model = State(initialValue: model)
        self.theirDisplayName = theirDisplayName
    }

    /// Device id → the number, or nil where the core could not name one.
    @State private var numbers: [String: String] = [:]
    @State private var copiedDeviceId: String?

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(showsIndicators: false) {
                switch model.state {
                case .loading:
                    ProgressView().frame(maxWidth: .infinity).padding(.vertical, CTLayout.sectionGap)
                case .account(let numbers):
                    accountNumbers(numbers)
                case .devices(let loaded):
                    VStack(alignment: .leading, spacing: CTSpace.xs) {
                        if !loaded { loadFailedBlock }
                        deviceNumbers
                    }
                }
            }
        }
        .ctBackground()
        .screenTitle(NSLocalizedString("safety_numbers", comment: ""))
        .task { await model.load() }
        .onChange(of: model.state) { refreshSafetyNumbers() }
    }

    // MARK: - The accounts' numbers

    private func accountNumbers(_ numbers: SafetyNumberModel.AccountNumbers) -> some View {
        VStack(alignment: .leading, spacing: CTSpace.xs) {
            instructionBlock("safety_numbers_instruction_key_fmt")
            sectionTitle(NSLocalizedString("safety_numbers_yours", comment: ""))
            if let own = numbers.own {
                numberGrid(own, columns: 3)
            } else {
                note(NSLocalizedString("safety_numbers_own_missing", comment: ""))
            }
            sectionTitle(String(format: NSLocalizedString("safety_numbers_theirs_fmt", comment: ""), theirDisplayName))
            numberGrid(numbers.theirs, columns: 3)
            outcome
            if !model.isMatched { warningBlock }
        }
    }

    @ViewBuilder private var outcome: some View {
        switch model.check {
        case .matched(let deviceLeft):
            Label(
                String(
                    format: NSLocalizedString(deviceLeft ? "safety_numbers_checked_device_fmt" : "safety_numbers_checked_fmt", comment: ""),
                    theirDisplayName
                ),
                systemImage: deviceLeft ? "exclamationmark.shield.fill" : "checkmark.shield.fill"
            )
            .font(CTFont.body)
            .foregroundStyle(deviceLeft ? Color.CT.danger : Color.CT.accent)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, CTSpace.l)
        case .not, .working, .failed:
            VStack(alignment: .leading, spacing: CTLayout.chromeGap) {
                if model.check == .failed {
                    Text(NSLocalizedString("safety_numbers_check_failed", comment: ""))
                        .font(CTFont.secondary)
                        .foregroundStyle(Color.CT.danger)
                }
                CTButton(
                    label: NSLocalizedString("safety_numbers_match", comment: ""),
                    isEnabled: model.check != .working,
                    isLoading: model.check == .working
                ) {
                    Task { await model.numbersMatch() }
                }
            }
            .padding(.horizontal, CTSpace.l)
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(CTFont.bodyEmphasis)
            .foregroundStyle(Color.CT.text)
            .padding(.horizontal, CTSpace.l)
            .padding(.top, CTSpace.m)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(CTFont.body)
            .foregroundStyle(Color.CT.textDim)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, CTSpace.l)
            .padding(.vertical, CTSpace.m)
    }

    private var loadFailedBlock: some View {
        VStack(alignment: .leading, spacing: CTLayout.chromeGap) {
            Text(String(format: NSLocalizedString("safety_numbers_load_failed_fmt", comment: ""), theirDisplayName))
                .font(CTFont.body)
                .foregroundStyle(Color.CT.textDim)
                .fixedSize(horizontal: false, vertical: true)
            CTButton(label: NSLocalizedString("retry", comment: ""), role: .secondary) {
                Task { await model.load() }
            }
        }
        .padding(.horizontal, CTSpace.l)
        .padding(.top, CTSpace.l)
    }

    // MARK: - The devices' numbers

    private var deviceNumbers: some View {
        VStack(alignment: .leading, spacing: 0) {
            instructionBlock("safety_numbers_instruction")

            Rectangle().fill(Color.CT.noise).frame(height: 1)
            if theirDeviceIds.isEmpty {
                unavailableRow
                Rectangle().fill(Color.CT.noise).frame(height: 1)
            }
            ForEach(theirDeviceIds, id: \.self) { deviceId in
                if theirDeviceIds.count > 1 {
                    deviceHeader(deviceId)
                }
                if let number = numbers[deviceId] {
                    numberGrid(number)
                    Rectangle().fill(Color.CT.noise).frame(height: 1)
                    copyRow(number, deviceId: deviceId)
                } else {
                    unavailableRow
                }
                Rectangle().fill(Color.CT.noise.opacity(0.4)).frame(height: 1)
            }

            warningBlock
        }
    }

    // MARK: - Sections

    private func instructionBlock(_ key: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(">")
                    .font(CTFont.ui(12, weight: .bold))
                    .foregroundStyle(Color.CT.accent)
                Text(NSLocalizedString("safety_numbers_verify_title", comment: "").uppercased())
                    .font(CTFont.ui(12, weight: .bold))
                    .foregroundStyle(Color.CT.accent)
                    .tracking(2)
            }

            Text(String(format: NSLocalizedString(key, comment: ""),
                        theirDisplayName))
                .font(CTFont.body)
                .foregroundStyle(Color.CT.textDim)
                .lineSpacing(4)
        }
        .padding(.horizontal, CTSpace.l)
        .padding(.vertical, 16)
    }

    private func deviceHeader(_ deviceId: String) -> some View {
        Text(String(format: NSLocalizedString("safety_numbers_device_fmt", comment: ""), String(deviceId.prefix(8))))
            .font(CTFont.badge)
            .foregroundStyle(Color.CT.textDim)
            .tracking(2)
            .padding(.horizontal, CTSpace.l)
            .padding(.top, 14)
    }

    private var unavailableRow: some View {
        Text(NSLocalizedString("safety_numbers_unavailable", comment: ""))
            .font(CTFont.body)
            .foregroundStyle(Color.CT.textDim)
            .padding(.horizontal, CTSpace.l)
            .padding(.vertical, 14)
    }

    private func numberGrid(_ number: String, columns: Int = 4) -> some View {
        // Indexed: two chunks of one number can be equal, and an id of the chunk would drop one.
        let chunks = number.split(separator: " ").map(String.init)
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: columns), spacing: 10) {
            ForEach(Array(chunks.enumerated()), id: \.offset) { _, chunk in
                Text(chunk)
                    .font(CTFont.mono(16, weight: .bold))
                    .foregroundStyle(Color.CT.text)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Color.CT.noise.opacity(0.25))
            }
        }
        .padding(.horizontal, CTSpace.l)
        .padding(.vertical, 16)
    }

    private func copyRow(_ number: String, deviceId: String) -> some View {
        let copied = copiedDeviceId == deviceId
        return Button {
            PlatformClipboard.copy(number)
            withAnimation { copiedDeviceId = deviceId }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                withAnimation { if copiedDeviceId == deviceId { copiedDeviceId = nil } }
            }
        } label: {
            HStack {
                Text(copied
                     ? NSLocalizedString("safety_numbers_copied", comment: "")
                     : NSLocalizedString("safety_numbers_copy", comment: ""))
                    .font(CTFont.body)
                    .foregroundStyle(copied ? Color.CT.accent : Color.CT.text)
                Spacer()
                // The copy action's own affordance. `[C]` needed a legend.
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(CTIcon.font(CTIcon.row, weight: .semibold))
                    .foregroundStyle(copied ? Color.CT.accent : Color.CT.textDim)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, CTSpace.l)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var warningBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("!")
                    .font(CTFont.badge)
                    .foregroundStyle(Color.CT.accent.opacity(0.7))
                Text(NSLocalizedString("safety_numbers_mismatch_header", comment: "").uppercased())
                    .font(CTFont.badge)
                    .foregroundStyle(Color.CT.accent.opacity(0.7))
                    .tracking(2)
            }

            Text(NSLocalizedString("safety_numbers_mismatch_body", comment: ""))
                .font(CTFont.secondary)
                .foregroundStyle(Color.CT.textDim)
                .lineSpacing(4)
        }
        .padding(.horizontal, CTSpace.l)
        .padding(.vertical, 16)
    }

    // MARK: - Computation

    /// Named apart from the core's `computeSafetyNumber` on purpose: an unqualified call to a
    /// global of the same name from inside a method of that name is a recursion, not a call.
    private func refreshSafetyNumbers() {
        guard let myDeviceId = AuthSessionManager.shared.currentDeviceId, !myDeviceId.isEmpty else {
            numbers = [:]
            return
        }
        var out: [String: String] = [:]
        for theirDeviceId in theirDeviceIds {
            // The core computes it. This view carried its own 1024-round SHA-512 until 2026-08-27,
            // under a comment promising the algorithm matched `crypto/recovery.rs` — which is the
            // comment that should have been this call.
            //
            // `nil` means the core could not read one of the ids. It used to answer anyway, with
            // a number derived from empty bytes — so every unreadable id produced the *same*
            // number and two people who had verified nothing would have been shown a match.
            // There is no such thing as a partial safety number: either it is the value that
            // differs when a key was substituted, or there is nothing to show.
            if let computed = computeSafetyNumber(myDeviceId: myDeviceId, theirDeviceId: theirDeviceId) {
                out[theirDeviceId] = computed
            } else {
                Log.error("Safety number: the core declined to name a value for \(theirDeviceId.prefix(8))…", category: "Security")
            }
        }
        numbers = out
    }
}
