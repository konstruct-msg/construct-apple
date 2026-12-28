//
//  QRScannerView.swift
//  Construct Messenger
//
//  Created by Maxim Eliseyev on 30.12.2025.
//

#if os(iOS)
import SwiftUI
import AVFoundation
import Observation
import PhotosUI

struct QRScannerView: View {
    @Environment(\.dismiss) private var dismiss
    /// Offers "from photo" beside the camera. Off for the device-link scanner until vault
    /// todo 248 decides whether linking may start from a picture.
    let acceptsImages: Bool
    /// Offers "paste" beside the camera. Off where the code must come from a screen the person
    /// stands in front of.
    let acceptsPaste: Bool
    let onCodeScanned: (String) -> Void

    /// `imageHint` is the Mac's, which has no camera to point.
    init(
        acceptsImages: Bool = true, acceptsPaste: Bool = true, imageHint: LocalizedStringKey? = nil,
        onCodeScanned: @escaping (String) -> Void
    ) {
        self.acceptsImages = acceptsImages
        self.acceptsPaste = acceptsPaste
        self.onCodeScanned = onCodeScanned
    }

    @State private var scanner = QRCodeScanner()
    @State private var pickedPhoto: PhotosPickerItem?
    @State private var showingPermissionAlert = false
    @State private var showDebugInfo = false

    private var testMode: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return false
        #endif
    }

    var body: some View {
        NavigationStack {
            ZStack {
                // Camera preview (full screen including safe areas)
                QRCodeScannerViewRepresentable(scanner: scanner)
                    .ignoresSafeArea()

                // Dim overlay + corner brackets, computed from safe-area content size
                GeometryReader { geo in
                    let scanSize = min(geo.size.width * 0.72, 260.0)
                    let scanRect = CGRect(
                        x: (geo.size.width - scanSize) / 2,
                        y: (geo.size.height - scanSize) / 2 - 30,
                        width: scanSize,
                        height: scanSize
                    )

                    ScannerDimOverlay(scanRect: scanRect)
                        .fill(Color.CT.mediaGround.opacity(0.6), style: FillStyle(eoFill: true))

                    ScannerCornerBrackets(scanRect: scanRect)
                        .stroke(Color.CT.accent, lineWidth: 3)
                }
                .ignoresSafeArea()

                if scanner.watch.isResting { restingPanel }

                // UI panels
                VStack {
                    if showDebugInfo {
                        debugPanel.padding(.top, 60)
                    }
                    Spacer()
                    bottomPanel.padding(.bottom, 60)
                }
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("cancel") { dismiss() }
                        .foregroundColor(Color.CT.onMedia)
                }
                // The camera debug panel is a developer surface; until 2026-10-06 its button was in
                // every build, release included.
                #if DEBUG
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showDebugInfo.toggle()
                    } label: {
                        Image(systemName: showDebugInfo ? "info.circle.fill" : "info.circle")
                            .foregroundColor(Color.CT.onMedia)
                    }
                    .accessibilityLabel(Text(LocalizedStringKey("diagnostics")))
                }
                #endif
            }
            .onAppear { checkCameraPermission() }
            .onDisappear { scanner.stopScanning() }
            .alert("camera_access_required", isPresented: $showingPermissionAlert) {
                Button("open_settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                Button("cancel", role: .cancel) { dismiss() }
            } message: {
                Text("allow_camera_access_for_qr")
            }
            .onChange(of: scanner.scannedCode) { _, newValue in
                if let code = newValue { handleScannedCode(code) }
            }
            .onChange(of: pickedPhoto) { _, item in
                if let item { Task { await readPhoto(item) } }
            }
        }
    }

    // MARK: - Bottom Panel

    private var bottomPanel: some View {
        VStack(spacing: 14) {
            Text("scan_qr_code")
                .font(CTFont.ui(17, weight: .semibold))
                .foregroundColor(Color.CT.onMedia)

            Text("position_qr_code_within_frame")
                .font(CTFont.ui(15))
                .foregroundColor(Color.CT.onMediaDim)

            // Side by side while they fit, stacked on a narrow screen or a large type size.
            ViewThatFits {
                HStack(spacing: CTSpace.s) { pasteButton; photoButton }
                VStack(spacing: CTSpace.s) { pasteButton; photoButton }
            }

            if testMode {
                Button { simulateQRCodeScan() } label: {
                    Label("Simulate QR Scan", systemImage: "camera.viewfinder")
                        .padding()
                        .background(Color.CT.accent)
                        .foregroundColor(Color.CT.onFill)
                        .cornerRadius(8)
                }
            }
        }
        .padding()
        .background(Color.CT.mediaGround.opacity(0.7))
        .cornerRadius(12)
        .padding(.horizontal)
    }

    /// Nobody has shown a code for a while: the camera is off until somebody is there again.
    private var restingPanel: some View {
        VStack(spacing: CTSpace.s) {
            Text("scanner_camera_resting")
                .font(CTFont.ui(15))
                .foregroundColor(Color.CT.onMedia)
                .multilineTextAlignment(.center)
            Button { scanner.startScanning() } label: {
                Label("continue", systemImage: "camera").scannerCapsule()
            }
            .accessibilityIdentifier(A11y.QRScanner.resume)
        }
        .padding()
        .background(Color.CT.mediaGround.opacity(0.7))
        .cornerRadius(12)
        .padding(.horizontal)
    }

    @ViewBuilder
    private var pasteButton: some View {
        if acceptsPaste {
            Button { handleClipboardPaste() } label: {
                Label("paste_invite_link", systemImage: "doc.on.clipboard").scannerCapsule()
            }
            .accessibilityIdentifier(A11y.QRScanner.paste)
        }
    }

    @ViewBuilder
    private var photoButton: some View {
        if acceptsImages {
            PhotosPicker(selection: $pickedPhoto, matching: .images) {
                Label("qr_from_photo", systemImage: "photo").scannerCapsule()
            }
            .accessibilityIdentifier(A11y.QRScanner.photo)
        }
    }

    // MARK: - Debug Panel

    private var debugPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Camera Debug Info")
                .font(.headline)
                .foregroundColor(Color.CT.onMedia)

            Divider().background(Color.CT.onMedia)

            debugInfoRow("Session Ready",
                         value: scanner.isSessionReady ? "✅ Yes" : "❌ No",
                         color: scanner.isSessionReady ? Color.green : .red)
            debugInfoRow("Permission", value: permissionStatusString, color: permissionStatusColor)
            debugInfoRow("Device", value: deviceInfo, color: .white)

            if let deviceName = AVCaptureDevice.default(for: .video)?.localizedName {
                debugInfoRow("Camera", value: deviceName, color: .white)
            }

            Button { simulateQRCodeScan() } label: {
                HStack {
                    Image(systemName: "qrcode")
                    Text("Test Scan")
                }
                .font(.caption)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.CT.accent)
                .foregroundColor(Color.CT.onFill)
                .cornerRadius(6)
            }
            .padding(.top, 4)
        }
        .padding()
        .background(Color.CT.mediaGround.opacity(0.85))
        .cornerRadius(12)
        .padding(.horizontal)
    }

    private func debugInfoRow(_ label: String, value: String, color: Color) -> some View {
        HStack {
            Text(label + ":").font(.caption).foregroundColor(Color.CT.textDim)
            Text(value).font(.caption).foregroundColor(color)
        }
    }

    // MARK: - Helpers

    private var permissionStatusString: String {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: "✅ Authorized"
        case .notDetermined: "⏳ Not Determined"
        case .denied: "❌ Denied"
        case .restricted: "Restricted"
        @unknown default: "Unknown"
        }
    }

    private var permissionStatusColor: Color {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: Color.AppStatus.success
        case .notDetermined: .orange
        case .denied, .restricted: .red
        @unknown default: .gray
        }
    }

    private var deviceInfo: String {
        #if targetEnvironment(simulator)
        "📱 Simulator (no camera)"
        #else
        "📱 Real Device"
        #endif
    }

    private func simulateQRCodeScan() {
        let generator = InviteGenerator()
        guard let userId = AuthSessionManager.shared.currentUserId else {
            Log.info("No authenticated user — cannot simulate invite")
            return
        }
        do {
            // Not journalled: this mints an invite to feed straight back into the scanner
            // on this same device, so it is never handed to anyone and listing it under
            // "issued invites" would be a row the user cannot account for.
            let testCode = try generator.generateLink(userId: userId, server: ServerConfig.inviteHost)
            Log.info("QRScannerView: Simulating Dynamic Invite scan")
            handleScannedCode(testCode.artifact)
        } catch {
            Log.info("Failed to generate test invite: \(error)")
        }
    }

    private func handleClipboardPaste() {
        guard let text = PlatformClipboard.paste()?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            dismiss()
            ErrorRouter.shared.report(.said(UserText("clipboard_no_valid_invite")))
            return
        }
        Log.debug("QRScannerView: pasting from clipboard: \(text.prefix(80))", category: "QRScannerView")
        handleScannedCode(text)
    }

    /// A picture from Photos: its codes, through the same `handleScannedCode` as the camera.
    private func readPhoto(_ item: PhotosPickerItem) async {
        pickedPhoto = nil
        let data = try? await item.loadTransferable(type: Data.self)
        let codes = await Task.detached(priority: .userInitiated) {
            data.map(QRImageDecoder.codes(inImageData:)) ?? []
        }.value
        guard let code = QRScanRouter.pick(codes) else {
            dismiss()
            ErrorRouter.shared.report(.said(UserText("qr_no_code_in_image")))
            return
        }
        handleScannedCode(code)
    }

    private func checkCameraPermission() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            scanner.startScanning()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    if granted { scanner.startScanning() }
                    else { showingPermissionAlert = true }
                }
            }
        case .denied, .restricted:
            showingPermissionAlert = true
        @unknown default:
            showingPermissionAlert = true
        }
    }

    private func handleScannedCode(_ code: String) {
        scanner.stopScanning()
        Log.debug("QRScannerView: scanned=\(Log.link(code))", category: "QRScannerView")

        switch QRScanRouter.resolve(scanned: code) {
        case .deliver(let payload):
            deliverScannedInvite(payload)
        case .invalid:
            #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            #endif
            dismiss()
            ErrorRouter.shared.report(.said(UserText("invalid_qr_code_construct")))
        }
    }

    /// Haptic success + hand off to parent. Parent dismisses sheet after redeem/navigation.
    private func deliverScannedInvite(_ payload: String) {
        #if os(iOS)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        #endif
        onCodeScanned(payload)
    }
}

private extension View {
    /// The scanner's secondary actions over the camera: paste, from photo.
    nonisolated func scannerCapsule() -> some View {
        font(CTFont.ui(15))
            .lineLimit(1)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color.CT.onMedia.opacity(0.15))
            .foregroundColor(Color.CT.onMedia)
            .clipShape(Capsule())
    }
}

// MARK: - Scanner Overlay Shapes

/// Full-screen dark mask with a rounded-rect hole cut out at scanRect (even-odd fill rule)
private struct ScannerDimOverlay: Shape {
    let scanRect: CGRect

    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        path.addRoundedRect(in: scanRect, cornerSize: CGSize(width: 12, height: 12))
        return path
    }
}

/// Four L-shaped corner brackets drawn around scanRect
private struct ScannerCornerBrackets: Shape {
    let scanRect: CGRect
    var length: CGFloat = 24
    var radius: CGFloat = 4

    func path(in rect: CGRect) -> Path {
        var p = Path()
        let r = scanRect

        // Top-left
        p.move(to: CGPoint(x: r.minX, y: r.minY + length))
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + radius))
        p.addQuadCurve(to: CGPoint(x: r.minX + radius, y: r.minY), control: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.minX + length, y: r.minY))

        // Top-right
        p.move(to: CGPoint(x: r.maxX - length, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX - radius, y: r.minY))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.minY + radius), control: CGPoint(x: r.maxX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY + length))

        // Bottom-left
        p.move(to: CGPoint(x: r.minX, y: r.maxY - length))
        p.addLine(to: CGPoint(x: r.minX, y: r.maxY - radius))
        p.addQuadCurve(to: CGPoint(x: r.minX + radius, y: r.maxY), control: CGPoint(x: r.minX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + length, y: r.maxY))

        // Bottom-right
        p.move(to: CGPoint(x: r.maxX - length, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX - radius, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.maxX, y: r.maxY - radius), control: CGPoint(x: r.maxX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - length))

        return p
    }
}

// MARK: - How long the camera looks

/// Ends a look nobody answers. A camera left open heats the phone: on a 13 mini at a charger the
/// system reported `serious` after four and a half minutes, with the app itself at 0.1% of the
/// processor (vault todo 466).
@MainActor
@Observable
final class CameraWatch {
    /// The camera is off because the time ran out, not because a code was read or the screen left.
    private(set) var isResting = false

    @ObservationIgnored private let limit: Duration
    @ObservationIgnored private var timer: Task<Void, Never>?

    init(limit: Duration = .seconds(60)) { self.limit = limit }

    /// The camera is on. `stop` turns it off when the time is over; a new start counts from zero.
    func started(stop: @escaping @MainActor () -> Void) {
        ended()
        timer = Task { [weak self, limit] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled, let self else { return }
            isResting = true
            stop()
        }
    }

    /// A code was read, or the screen is gone.
    func ended() {
        timer?.cancel()
        timer = nil
        isResting = false
    }
}

// MARK: - QR Code Scanner Logic
@MainActor
@Observable
class QRCodeScanner: NSObject, AVCaptureMetadataOutputObjectsDelegate {
    var scannedCode: String?
    var isSessionReady = false  // ✅ NEW: Track when session is ready

    let watch = CameraWatch()

    private var captureSession: AVCaptureSession?
    private var previewLayer: AVCaptureVideoPreviewLayer?

    func startScanning() {
        // After a rest: the preview on screen is this session's.
        if let captureSession { return run(captureSession) }

        // FIX: Setup session SYNCHRONOUSLY first
        let session = AVCaptureSession()

        guard let videoCaptureDevice = AVCaptureDevice.default(for: .video) else {
            Log.debug("No video capture device available")
            return
        }

        let videoInput: AVCaptureDeviceInput
        do {
            videoInput = try AVCaptureDeviceInput(device: videoCaptureDevice)
        } catch {
            Log.debug("Failed to create video input: \(error)")
            return
        }

        if session.canAddInput(videoInput) {
            session.addInput(videoInput)
        } else {
            Log.debug("Cannot add video input")
            return
        }

        let metadataOutput = AVCaptureMetadataOutput()
        if session.canAddOutput(metadataOutput) {
            session.addOutput(metadataOutput)
            metadataOutput.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
            metadataOutput.metadataObjectTypes = [.qr]
        } else {
            Log.debug("Cannot add metadata output")
            return
        }

        // FIX: Set captureSession BEFORE starting - this is key!
        self.captureSession = session

        // FIX: Notify that session is ready for preview layer
        DispatchQueue.main.async {
            self.isSessionReady = true
            Log.debug("Camera session ready")
        }

        run(session)
    }

    private func run(_ session: AVCaptureSession) {
        watch.started { [weak self] in self?.captureSession?.stopRunning() }
        // Only startRunning() is async - setup is sync
        // startRunning() blocks, so Apple has it run off the main thread; this block is the
        // only thing handed the session, and stopScanning() calls stopRunning(), which AVFoundation allows from any thread.
        nonisolated(unsafe) let sessionToStart = session
        DispatchQueue.global(qos: .userInitiated).async {
            sessionToStart.startRunning()
            Log.debug("Camera session started")
        }
    }

    func stopScanning() {
        watch.ended()
        captureSession?.stopRunning()
    }

    nonisolated func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
        // Delivered on DispatchQueue.main (see setMetadataObjectsDelegate). The AVFoundation
        // objects are read here; only the plain values cross into the main actor.
        let readable = metadataObjects.first as? AVMetadataMachineReadableCodeObject
        let isCode = readable != nil
        let value = readable?.stringValue
        MainActor.assumeIsolated { handleMetadata(isCode: isCode, stringValue: value) }
    }

    private func handleMetadata(isCode: Bool, stringValue: String?) {
        guard scannedCode == nil else { return }
        guard isCode else { return }

        // Prefer stringValue (UTF-8 text / base64url invite QR). For legacy byte-mode
        // CIv1 codes, AVFoundation may still surface a Latin-1 stringValue — recovery
        // happens in handleScannedCode. If both are nil, the frame is a no-op.
        guard let stringValue, !stringValue.isEmpty else {
            #if DEBUG
            Log.debug(
                "QRScanner: QR detected but stringValue nil/empty (byte-mode without Latin-1 surface?)",
                category: "QRScannerView"
            )
            #endif
            return
        }

        AudioServicesPlaySystemSound(SystemSoundID(kSystemSoundID_Vibrate))
        scannedCode = stringValue
    }

    func getPreviewLayer() -> AVCaptureVideoPreviewLayer? {
        guard let captureSession = captureSession else { return nil }

        let previewLayer = AVCaptureVideoPreviewLayer(session: captureSession)
        previewLayer.videoGravity = .resizeAspectFill

        // Set orientation to portrait since app is portrait-only
        if let connection = previewLayer.connection {
            if connection.isVideoRotationAngleSupported(0) {
                connection.videoRotationAngle = 90 // portrait
            }
        }

        return previewLayer
    }
}

// MARK: - UIViewRepresentable for Camera Preview
struct QRCodeScannerViewRepresentable: UIViewRepresentable {
    var scanner: QRCodeScanner

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .black
        Log.debug("makeUIView called - creating camera view")
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        Log.debug("updateUIView called - isSessionReady: \(scanner.isSessionReady), hasLayer: \(context.coordinator.previewLayer != nil)")

        // FIX: Only add preview layer when session is ready AND not already added
        if scanner.isSessionReady && context.coordinator.previewLayer == nil {
            if let previewLayer = scanner.getPreviewLayer() {
                Log.debug("Adding preview layer to view")
                previewLayer.frame = uiView.bounds
                uiView.layer.insertSublayer(previewLayer, at: 0)
                context.coordinator.previewLayer = previewLayer
            } else {
                Log.debug("getPreviewLayer returned nil")
            }
        }

        // Update preview layer frame when view size changes
        if let previewLayer = context.coordinator.previewLayer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            previewLayer.frame = uiView.bounds
            CATransaction.commit()
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    class Coordinator {
        var previewLayer: AVCaptureVideoPreviewLayer?
    }
}

#Preview {
    QRScannerView { code in
        Log.info("Scanned: \(Log.link(code))")
    }
}

#else
import SwiftUI
import UniformTypeIdentifiers

// macOS: no camera to scan with, so a QR comes from an image file — a screenshot of an
// invite, the PNG of a VEIL front — through the same `QRScanRouter` as the phone's camera
// (vault todo 376).
struct QRScannerView: View {
    /// Kept for the iOS signature; a Mac has only the file path.
    let acceptsImages: Bool
    /// Where the picture comes from, when it is not an invite.
    let imageHint: LocalizedStringKey
    let onCodeScanned: (String) -> Void

    init(
        acceptsImages: Bool = true, acceptsPaste: Bool = true, imageHint: LocalizedStringKey? = nil,
        onCodeScanned: @escaping (String) -> Void
    ) {
        self.acceptsImages = acceptsImages
        self.imageHint = imageHint ?? "qr_scanning_unavailable_mac_hint"
        self.onCodeScanned = onCodeScanned
    }

    @State private var importing = false
    @State private var failure: LocalizedStringKey?

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "qrcode.viewfinder")
                .font(CTIcon.font(CTIcon.hero, weight: .ultraLight))
                .foregroundStyle(.secondary)
            Text(LocalizedStringKey("qr_scanning_unavailable_mac"))
                .font(CTFont.ui(17, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(imageHint)
                .font(CTFont.ui(15))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
            if acceptsImages {
                CTButton(label: NSLocalizedString("qr_from_image", comment: ""), systemImage: "photo", role: .secondary) {
                    importing = true
                }
                .accessibilityIdentifier(A11y.QRScanner.photo)
            }
            if let failure {
                Text(failure)
                    .font(CTFont.ui(13))
                    .foregroundStyle(Color.CT.danger)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(40)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.image]) { result in
            guard case .success(let url) = result else { return }
            read(url)
        }
    }

    private func read(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let codes = (try? Data(contentsOf: url)).map(QRImageDecoder.codes(inImageData:)) ?? []
        guard let code = QRScanRouter.pick(codes) else {
            failure = "qr_no_code_in_image"
            return
        }
        switch QRScanRouter.resolve(scanned: code) {
        case .deliver(let payload):
            failure = nil
            onCodeScanned(payload)
        case .invalid:
            failure = "invalid_qr_code_construct"
        }
    }
}
#endif
