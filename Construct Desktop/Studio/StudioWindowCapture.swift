//
//  StudioWindowCapture.swift
//  Construct Desktop
//
//  The host's screen for Studio (`decisions/studio-mode-on-desktop.md`, step 5 and 2026-11-29),
//  through ScreenCaptureKit, as the host chose (`StudioScreenSource`):
//  - the DAW's own windows, its plug-in windows included, nothing else: another app's window over
//    the DAW, a notification, the desktop picture are not in the stream. The display is the one
//    the DAW's largest window is on. When none of its windows is on the desktop (Space) shown
//    now — the DAW on another desktop, or the host gone to another one — its largest window alone,
//    wherever it is; the stream switches between the two as the desktops change (2026-12-04:
//    testers saw nothing on the guest's side with the DAW on another desktop);
//  - a whole display, everything on it but Konstruct's own windows — no chat, no call window;
//  - one window, wherever it is.
//  At about 1440p, up to 30 frames a second, with the cursor.
//
//  The first start asks for the system's screen-recording permission; refused, the start
//  throws, and the studio goes on as sound (`CallManager.startStudioScreen`).
//

import AppKit
import CoreMedia
import Foundation
import ScreenCaptureKit
import WebRTC

@MainActor
final class StudioWindowCapture: StudioScreenCapture {
    private var bundleIdentifier: String
    private var source: StudioScreenSource
    private(set) var sourceDescription: String
    private var stream: SCStream?
    private var output: Output?
    /// What the stream captures now, to switch only when that changes.
    private var targetKey: String?
    private var spaceObserver: NSObjectProtocol?
    private let queue = DispatchQueue(label: "studio.screen.capture", qos: .userInteractive)

    /// What the host chose: the DAW (whose sound is the program) and what of the screen goes.
    static func make() -> any StudioScreenCapture {
        StudioWindowCapture(bundleIdentifier: StudioSource.stored() ?? "", source: StudioScreenSource.stored())
    }

    init(bundleIdentifier: String, source: StudioScreenSource) {
        self.bundleIdentifier = bundleIdentifier
        self.source = source
        self.sourceDescription = source.storedValue
    }



    /// What is captured, and a line for the log. Window titles are not in it: they can carry
    /// anything a document or a page is called.
    struct Target {
        let filter: SCContentFilter
        let description: String
        /// Names what is captured (a display filter on one display, or one window), so a switch
        /// happens only when it changes.
        let key: String
    }

    /// Why there is no target, for the check before a call.
    enum Unavailable: Error, CustomStringConvertible {
        case permissionMissing
        case notRunning(String)
        case noWindow(String)
        case noDisplay
        /// The chosen window was closed, or the chosen display unplugged.
        case choiceGone

        var description: String {
            switch self {
            case .permissionMissing: "no screen-recording permission"
            case .notRunning(let id): "\(id) is not running"
            case .noWindow(let name): "\(name) has no window on screen"
            case .noDisplay: "no display to capture"
            case .choiceGone: "the chosen window or display is gone"
            }
        }
    }

    static func target(source: StudioScreenSource, bundleIdentifier: String) async throws -> Target {
        // Asked for, not checked first: the first call is what makes the system ask the person.
        let content: SCShareableContent
        do {
            // Every desktop's windows, not only the one shown: a window on another desktop is still the
            // host's to show.
            content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        } catch {
            if !CGPreflightScreenCaptureAccess() { throw Unavailable.permissionMissing }
            throw error
        }
        switch source {
        case .appWindows:
            guard let app = content.applications.first(where: { $0.bundleIdentifier == bundleIdentifier }) else {
                throw Unavailable.notRunning(bundleIdentifier)
            }
            let windows = content.windows.filter {
                $0.owningApplication?.bundleIdentifier == bundleIdentifier && $0.windowLayer == 0
                    && $0.frame.width >= 120 && $0.frame.height >= 80
            }
            let pick = StudioScreen.appWindowsTarget(windows.map {
                StudioScreen.Window(id: $0.windowID, area: Double(area($0.frame)), onScreen: $0.isOnScreen)
            })
            switch pick {
            case .shownOnDisplayOf(let id)?:
                guard let main = windows.first(where: { $0.windowID == id }),
                      let display = content.displays.max(by: {
                          area($0.frame.intersection(main.frame)) < area($1.frame.intersection(main.frame))
                      })
                else {
                    throw Unavailable.noDisplay
                }
                return Target(
                    filter: SCContentFilter(display: display, including: [app], exceptingWindows: []),
                    description: "\(app.applicationName), \(windows.filter(\.isOnScreen).count) windows on display \(display.displayID)",
                    key: "display \(display.displayID)"
                )
            case .aloneFromAnyDesktop(let id)?:
                guard let main = windows.first(where: { $0.windowID == id }) else { throw Unavailable.noWindow(app.applicationName) }
                return Target(
                    filter: SCContentFilter(desktopIndependentWindow: main),
                    description: "\(app.applicationName), its largest window, off the desktop shown",
                    key: "window \(id)"
                )
            case nil:
                throw Unavailable.noWindow(app.applicationName)
            }
        case .display(let id):
            guard let display = content.displays.first(where: { $0.displayID == id }) else { throw Unavailable.choiceGone }
            let own = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
            return Target(
                filter: SCContentFilter(display: display, excludingApplications: own, exceptingWindows: []),
                description: "display \(id), Konstruct's windows left out",
                key: "display \(id) all"
            )
        case .window(let id):
            guard let window = content.windows.first(where: { $0.windowID == id }) else { throw Unavailable.choiceGone }
            return Target(
                filter: SCContentFilter(desktopIndependentWindow: window),
                description: "one window of \(window.owningApplication?.applicationName ?? "an application")",
                key: "window \(id)"
            )
        }
    }

    func start(into feed: StudioScreenFeed) async throws {
        let target = try await Self.target(source: source, bundleIdentifier: bundleIdentifier)
        let config = Self.configuration(for: target.filter)

        let output = Output(feed: feed)
        let stream = SCStream(filter: target.filter, configuration: config, delegate: output)
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        self.stream = stream
        self.output = output
        targetKey = target.key
        sourceDescription = "\(target.description), \(config.width)×\(config.height)"
        followDesktops()
    }

    func retarget() async throws {
        bundleIdentifier = StudioSource.stored() ?? bundleIdentifier
        source = StudioScreenSource.stored()
        try await apply(reason: "chosen")
        followDesktops()
    }

    /// The stream on the target that is right now; nothing when it is already that.
    private func apply(reason: String) async throws {
        guard let stream else { return }
        let target = try await Self.target(source: source, bundleIdentifier: bundleIdentifier)
        guard target.key != targetKey else { return }
        let config = Self.configuration(for: target.filter)
        try await stream.updateContentFilter(target.filter)
        try await stream.updateConfiguration(config)
        targetKey = target.key
        sourceDescription = "\(target.description), \(config.width)×\(config.height)"
        Log.info("Studio screen: \(reason) — now \(sourceDescription)", category: "Calls")
    }

    /// The DAW's windows follow the desktops: on the one shown, all of them; off it, the largest.
    private func followDesktops() {
        guard source == .appWindows, spaceObserver == nil else { return }
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { @MainActor in
                    do { try await self.apply(reason: "desktop changed") } catch {
                        Log.error("Studio screen not switched after a desktop change: \(error)", category: "Calls")
                    }
                }
            }
        }
    }

    private static func configuration(for filter: SCContentFilter) -> SCStreamConfiguration {
        let scale = CGFloat(filter.pointPixelScale)
        let size = StudioScreen.fit(width: Int(filter.contentRect.width * scale), height: Int(filter.contentRect.height * scale))
        let config = SCStreamConfiguration()
        config.width = size.width
        config.height = size.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(StudioScreen.maxFps))
        // What the encoder takes without a conversion.
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        config.showsCursor = true
        config.queueDepth = 5
        return config
    }

    func stop() {
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
        spaceObserver = nil
        guard let stream else { return }
        self.stream = nil
        if let output { Log.info("Studio screen sent: \(output.frames) frames", category: "Calls") }
        output = nil
        Task { try? await stream.stopCapture() }
    }

    private static func area(_ rect: CGRect) -> CGFloat {
        rect.isNull ? 0 : rect.width * rect.height
    }

    /// The stream's frames, on the capture queue, into the screen's section. Only complete
    /// frames: ScreenCaptureKit also sends "idle" ones, with no picture, while nothing changes.
    private final class Output: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
        let feed: StudioScreenFeed
        /// Touched on the capture queue only, read once at the stop.
        private(set) var frames = 0

        init(feed: StudioScreenFeed) { self.feed = feed }

        func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
            guard type == .screen, sampleBuffer.isValid,
                  let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]],
                  let status = (attachments.first?[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:)),
                  status == .complete,
                  let pixelBuffer = sampleBuffer.imageBuffer
            else { return }
            let timeNs = Int64(CMTimeGetSeconds(sampleBuffer.presentationTimeStamp) * 1_000_000_000)
            feed.deliver(pixelBuffer, timeNs: timeNs)
            frames += 1
        }

        func stream(_ stream: SCStream, didStopWithError error: Error) {
            Log.error("Studio screen capture stopped: \(error)", category: "Calls")
        }
    }
}
