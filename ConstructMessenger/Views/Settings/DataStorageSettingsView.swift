//
//  DataStorageSettingsView.swift
//  Construct Messenger
//
//  Data & Storage settings: media cache usage, quota, and auto-eviction.
//

import SwiftUI

struct DataStorageSettingsView: View {
    private static let byteCountFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        formatter.includesUnit = true
        formatter.isAdaptive = true
        return formatter
    }()

    var showNavBar: Bool = true

    // MARK: - Persisted settings

    @AppStorage(MediaManager.maxDiskCacheBytesKey)
    private var maxDiskCacheBytesRaw: Int = MediaManager.defaultMaxDiskCacheBytes

    @AppStorage(MediaManager.evictAfterDaysKey)
    private var evictAfterDays: Int = 0

    @AppStorage(MediaAutoDownloadSetting.defaultsKey)
    private var autoDownloadRaw: Int = MediaAutoDownloadSetting.default.rawValue

    

    // MARK: - View state

    @State private var cacheSize: Int64 = 0
    /// The files notes hold: beside the cache, not in it.
    @State private var notesSize: Int64 = 0
    @State private var isClearing = false
    @State private var showClearConfirm = false
    @State private var quotaSliderIndex: Double = 0
    @State private var hasLoadedInitialCacheState = false


    // MARK: - Options

    private let quotaOptions: [(label: String, bytes: Int)] = [
        ("256 MB",  DataStorageSettingsConfig.quarterGBInBytes),
        ("512 MB",  DataStorageSettingsConfig.halfGBInBytes),
        ("1 GB",    DataStorageSettingsConfig.oneGBInBytes),
        ("2 GB",    DataStorageSettingsConfig.twoGBInBytes),
        ("5 GB",    DataStorageSettingsConfig.fiveGBInBytes),
        (NSLocalizedString("storage_no_limit", comment: ""), 0),
    ]

    private let autoDownloadOptions: [(label: String, setting: MediaAutoDownloadSetting)] = [
        (NSLocalizedString("media_autodownload_never", comment: ""), .never),
        (NSLocalizedString("media_autodownload_unmetered", comment: ""), .unmetered),
        (NSLocalizedString("media_autodownload_always", comment: ""), .always),
    ]

    private let evictOptions: [(label: String, days: Int)] = [
        (NSLocalizedString("storage_keep_forever", comment: ""), 0),
        (NSLocalizedString("storage_keep_7_days", comment: ""),  DataStorageSettingsConfig.evictAfterOneWeekDays),
        (NSLocalizedString("storage_keep_30_days", comment: ""), DataStorageSettingsConfig.evictAfterOneMonthDays),
        (NSLocalizedString("storage_keep_90_days", comment: ""), DataStorageSettingsConfig.evictAfterThreeMonthsDays),
    ]

    private var currentQuotaLabel: String {
        quotaOptions[selectedQuotaIndex].label
    }
    private var selectedQuotaIndex: Int {
        Int(quotaSliderIndex.rounded())
    }

    #if os(macOS)
    // MARK: - Choices, the Mac's way

    /// The limit, the download rule and how long media stays: one card of menus, each with its
    /// note under its name. The phone spells every option out, which here made the pane twice as
    /// tall as the window.
    private var choices: some View {
        CTSectionGroup {
            choice("storage_limit",
                   note: maxDiskCacheBytesRaw == 0 ? "storage_no_limit_footer" : "storage_limit_footer",
                   selection: $maxDiskCacheBytesRaw, options: quotaOptions.map { ($0.label, $0.bytes) })
            ConstructRowDivider(indent: CTLayout.edgePad)
            choice("media_autodownload", note: "media_autodownload_footer",
                   selection: $autoDownloadRaw, options: autoDownloadOptions.map { ($0.label, $0.setting.rawValue) })
            ConstructRowDivider(indent: CTLayout.edgePad)
            choice("storage_auto_clear", note: "storage_auto_clear_footer",
                   selection: $evictAfterDays, options: evictOptions.map { ($0.label, $0.days) })
        }
        .padding(.top, CTLayout.sectionTitleTop)
    }

    private func choice(_ title: String, note: String,
                        selection: Binding<Int>, options: [(label: String, value: Int)]) -> some View {
        HStack(spacing: CTSpace.l) {
            VStack(alignment: .leading, spacing: CTSpace.xs) {
                Text(LocalizedStringKey(title))
                    .font(CTFont.body)
                    .foregroundStyle(Color.CT.text)
                Text(LocalizedStringKey(note))
                    .font(CTFont.caption)
                    .foregroundStyle(Color.CT.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Picker(LocalizedStringKey(title), selection: selection) {
                ForEach(options, id: \.value) { Text($0.label).tag($0.value) }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
        }
        .padding(.horizontal, DataStorageSettingsLayout.rowHorizontalPadding)
        .padding(.vertical, SettingsLayout.compactRowVerticalPadding)
    }
    #endif

    // MARK: - Body

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {

                VStack(spacing: 0) {

                    // MARK: Usage
                    CTSettingsSectionHeader(title: NSLocalizedString("storage_media_cache", comment: ""))
                    CTSectionGroup {
                        // Usage row
                        HStack(spacing: DataStorageSettingsLayout.rowContentSpacing) {
                            Image(systemName: "internaldrive")
                                .font(CTFont.ui(DataStorageSettingsLayout.usageIconFontSize))
                                .foregroundStyle(Color.CT.textDim)
                                .frame(width: SettingsLayout.rowIconMinWidth)
                            Text(NSLocalizedString("storage_media_cache", comment: ""))
                                .font(CTFont.body)
                                .foregroundStyle(Color.CT.text)
                                .tracking(DataStorageSettingsLayout.sectionTitleTracking)
                            Spacer()
                            Text(formatBytes(cacheSize))
                                .font(CTFont.mono(14, weight: .bold))
                                .foregroundStyle(cacheSize > 0 ? Color.CT.accent : Color.CT.textDim)
                                .monospacedDigit()
                        }
                        .padding(.horizontal, DataStorageSettingsLayout.rowHorizontalPadding)
                        .padding(.top, DataStorageSettingsLayout.usageRowTopPadding)
                        .padding(
                            .bottom,
                            maxDiskCacheBytesRaw > 0
                            ? DataStorageSettingsLayout.usageRowBottomPaddingWithQuota
                            : DataStorageSettingsLayout.usageRowBottomPaddingWithoutQuota
                        )

                        // Storage bar (only when quota is set)
                        if maxDiskCacheBytesRaw > 0 {
                            let fraction = min(Double(cacheSize) / Double(maxDiskCacheBytesRaw), 1.0)
                            VStack(alignment: .leading, spacing: DataStorageSettingsLayout.usageBarSpacing) {
                                GeometryReader { geo in
                                    ZStack(alignment: .leading) {
                                        Rectangle()
                                            .fill(Color.CT.noise)
                                            .frame(height: DataStorageSettingsLayout.usageBarHeight)
                                        Rectangle()
                                            .fill(
                                                fraction > DataStorageSettingsConfig.usageWarningThreshold
                                                ? Color.orange
                                                : Color.CT.accent
                                            )
                                            .frame(
                                                width: geo.size.width * fraction,
                                                height: DataStorageSettingsLayout.usageBarHeight
                                            )
                                            .animation(
                                                .easeInOut(duration: DataStorageSettingsLayout.usageFractionAnimationDuration),
                                                value: fraction
                                            )
                                    }
                                }
                                .frame(height: DataStorageSettingsLayout.usageBarHeight)
                                Text(String(format: NSLocalizedString("storage_of_quota", comment: ""),
                                            formatBytes(cacheSize), formatBytes(Int64(maxDiskCacheBytesRaw))))
                                    .font(CTFont.micro)
                                    .foregroundStyle(Color.CT.textDim)
                            }
                            .padding(.horizontal, DataStorageSettingsLayout.rowHorizontalPadding)
                            .padding(.bottom, DataStorageSettingsLayout.usageRowBottomPaddingWithoutQuota)
                        }

                        ConstructRowDivider(indent: CTLayout.edgePad)

                        ConstructActionRow(
                            systemImage: "trash",
                            title: isClearing
                                ? LocalizedStringKey("storage_clearing")
                                : LocalizedStringKey("storage_clear_media_cache"),
                            role: .destructive,
                            isLoading: isClearing
                        ) {
                            showClearConfirm = true
                        }
                        .disabled(isClearing || cacheSize == 0)
                        .opacity(
                            (isClearing || cacheSize == 0)
                            ? DataStorageSettingsLayout.clearActionDisabledOpacity
                            : 1
                        )
                    }
                    CTSectionFooter("storage_media_cache_footer")

                    #if os(macOS)
                    choices
                    #else
                    // MARK: Storage Limit
                    CTSettingsSectionHeader(title: NSLocalizedString("storage_limit", comment: ""))
                    CTSectionGroup {
                        VStack(alignment: .leading, spacing: DataStorageSettingsLayout.quotaSectionSpacing) {
                            HStack {
                                Text(NSLocalizedString("storage_limit", comment: ""))
                                    .font(CTFont.body)
                                    .foregroundStyle(Color.CT.textDim)
                                    .tracking(DataStorageSettingsLayout.sectionTitleTracking)
                                Spacer()
                                Text(currentQuotaLabel)
                                    .font(CTFont.headline)
                                    .foregroundStyle(Color.CT.accent)
                            }

                            Slider(
                                value: $quotaSliderIndex,
                                in: 0...Double(quotaOptions.count - 1),
                                step: 1
                            )
                            .tint(Color.CT.accent)
                            .onChange(of: quotaSliderIndex) { _, idx in
                                maxDiskCacheBytesRaw = quotaOptions[Int(idx.rounded())].bytes
                            }

                            // Tick labels under the slider
                            let quotas = quotaOptions
                            HStack(spacing: 0) {
                                ForEach(Array(quotas.enumerated()), id: \.offset) { pair in
                                    let i = pair.offset
                                    Text(pair.element.label)
                                        .font(CTFont.mono(DataStorageSettingsLayout.quotaTickFontSize))
                                        .foregroundStyle(
                                            selectedQuotaIndex == i
                                                ? Color.CT.accent : Color.CT.textDim
                                        )
                                        .frame(maxWidth: .infinity)
                                        .multilineTextAlignment(.center)
                                        .lineLimit(1)
                                        .minimumScaleFactor(DataStorageSettingsLayout.quotaTickMinimumScale)
                                }
                            }
                        }
                        .padding(.horizontal, DataStorageSettingsLayout.rowHorizontalPadding)
                        .padding(.vertical, SettingsLayout.rowVerticalPadding)
                    }
                    CTSectionFooter(maxDiskCacheBytesRaw == 0 ? "storage_no_limit_footer" : "storage_limit_footer")

                    // MARK: Auto-download
                    CTSettingsSectionHeader(title: NSLocalizedString("media_autodownload", comment: ""))
                    CTSectionGroup {
                        ForEach(Array(autoDownloadOptions.enumerated()), id: \.offset) { pair in
                            if pair.offset > 0 { ConstructRowDivider(indent: CTLayout.edgePad) }
                            let isSelected = autoDownloadRaw == pair.element.setting.rawValue
                            Button {
                                autoDownloadRaw = pair.element.setting.rawValue
                            } label: {
                                HStack(spacing: DataStorageSettingsLayout.rowContentSpacing) {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .font(CTFont.ui(DataStorageSettingsLayout.autoEvictionCheckIconSize))
                                        .foregroundStyle(isSelected ? Color.CT.accent : Color.CT.textDim)
                                        .frame(width: SettingsLayout.rowIconMinWidth)
                                    Text(pair.element.label)
                                        .font(CTFont.body)
                                        .foregroundStyle(Color.CT.text)
                                        .tracking(DataStorageSettingsLayout.sectionTitleTracking)
                                    Spacer()
                                }
                                .padding(.horizontal, DataStorageSettingsLayout.rowHorizontalPadding)
                                .padding(.vertical, DataStorageSettingsLayout.usageRowTopPadding)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    CTSectionFooter("media_autodownload_footer")

                    // MARK: Auto-eviction
                    CTSettingsSectionHeader(title: NSLocalizedString("storage_auto_clear", comment: ""))
                    CTSectionGroup {
                        let evicts = evictOptions
                        ForEach(Array(evicts.enumerated()), id: \.offset) { pair in
                            let i = pair.offset
                            if i > 0 { ConstructRowDivider(indent: CTLayout.edgePad) }
                            Button {
                                evictAfterDays = pair.element.days
                            } label: {
                                HStack(spacing: DataStorageSettingsLayout.rowContentSpacing) {
                                    Image(systemName: evictAfterDays == pair.element.days
                                          ? "checkmark.circle.fill" : "circle")
                                        .font(CTFont.ui(DataStorageSettingsLayout.autoEvictionCheckIconSize))
                                        .foregroundStyle(
                                            evictAfterDays == pair.element.days
                                                ? Color.CT.accent : Color.CT.textDim
                                        )
                                        .frame(width: SettingsLayout.rowIconMinWidth)
                                    Text(pair.element.label)
                                        .font(CTFont.body)
                                        .foregroundStyle(Color.CT.text)
                                        .tracking(DataStorageSettingsLayout.sectionTitleTracking)
                                    Spacer()
                                }
                                .padding(.horizontal, DataStorageSettingsLayout.rowHorizontalPadding)
                                .padding(.vertical, DataStorageSettingsLayout.usageRowTopPadding)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    CTSectionFooter("storage_auto_clear_footer")
                    #endif

                    // MARK: Notes
                    if notesSize > 0 {
                        CTSettingsSectionHeader(title: NSLocalizedString("notes_title", comment: ""))
                        CTSectionGroup {
                            CTSettingsRow(
                                label: NSLocalizedString("storage_notes", comment: ""),
                                value: formatBytes(notesSize),
                                icon: "note.text"
                            )
                        }
                        CTSectionFooter("storage_notes_footer")
                    }
                }
                .padding(.bottom, DataStorageSettingsLayout.screenBottomPadding)
            }
        }
        .background(Color.CT.bg.ignoresSafeArea())
        #if os(iOS)
        .screenTitle(NSLocalizedString("data_and_storage", comment: ""), shown: showNavBar)
        #endif
        .task {
            guard !hasLoadedInitialCacheState else { return }
            hasLoadedInitialCacheState = true
            measure()
            quotaSliderIndex = Double(
                quotaOptions.firstIndex(where: { $0.bytes == maxDiskCacheBytesRaw })
                    ?? (quotaOptions.count - 1)
            )
        }
        .confirmationDialog("storage_clear_confirm_title",
                            isPresented: $showClearConfirm,
                            titleVisibility: .visible) {
            Button("storage_clear_media_cache", role: .destructive) {
                Task { await clearCache() }
            }
            Button("cancel", role: .cancel) {}
        } message: {
            Text("storage_clear_confirm_message")
        }
    }

    // MARK: - Helpers


    private func clearCache() async {
        isClearing = true
        MediaManager.shared.clearCache(includingDisk: true)
        measure()
        isClearing = false
    }

    private func measure() {
        (cacheSize, notesSize) = MediaManager.shared.diskUsage()
    }

    private func formatBytes(_ bytes: Int64) -> String {
        Self.byteCountFormatter.string(fromByteCount: bytes)
    }
}

#if DEBUG
#Preview {
    NavigationStack {
        DataStorageSettingsView()
    }
    .preferredColorScheme(.dark)
}
#endif
