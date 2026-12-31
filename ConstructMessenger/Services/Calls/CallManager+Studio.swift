//
//  CallManager+Studio.swift
//  Construct Messenger
//
//  Studio added to a call in progress (`decisions/studio-mode-on-desktop.md`, steps 3–4): the host
//  makes Studio's channels and offers again; the guest makes its own before it answers. Once both
//  channels are open the host invites on `studio-control` with the program's format and its
//  decoder cookie; when the guest accepts, the host's capture runs into `studio-program` and the
//  guest plays it through its ring and drift loop.
//
//  The host's DAW windows go with the program as a send-only video section, made with the same
//  offer as the channels; the guest holds each frame for the program's buffer depth
//  (`StudioScreenRenderer`, step 5).
//
//  Behind `StudioFeature`, on by default on a Mac while the Desktop build goes only to its testers:
//  no invite screen, no path choice (always relay) — those are step 6.
//

import Foundation
import SwiftProtobuf
import Synchronization
#if canImport(WebRTC)
import WebRTC
#endif

/// Studio mode, while it is built. On by default on a Mac since 2026-10-23: the Desktop build is
/// handed only to the testers who asked for Studio. Off by hand:
/// `defaults write <Desktop bundle id> StudioDebug -bool NO`. A user default rather than a Debug
/// build, so the notarised build can be tried on two Macs.
enum StudioFeature {
    static let defaultsKey = "StudioDebug"

    static var isEnabled: Bool {
        #if os(macOS)
        UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true
        #else
        false
        #endif
    }
}

/// What an offer says about Studio. Pure, so the rule is tested apart from WebRTC.
enum StudioOffer {
    /// Whether the offer has a data section — the only thing a call puts one there for is Studio.
    /// By line: SDP ends its lines with CRLF, which Swift reads as one character, so a search for
    /// "\nm=application" never matches.
    static func carriesStudio(sdp: String) -> Bool {
        sdp.split(whereSeparator: \.isNewline).contains { $0.hasPrefix("m=application") }
    }
}

/// What captures the program on this machine — the Desktop's process tap. Started on the main
/// actor; feeds `packetizer` on its own thread.
protocol StudioProgramCapture: AnyObject {
    /// A line for the log: what is being captured.
    var sourceDescription: String { get }
    /// Called once, on the main actor, when what it captures through is no longer what it started
    /// with: the output device went, or runs at another rate. It wants to be replaced.
    var onLost: (@MainActor () -> Void)? { get set }
    func start(into packetizer: StudioCapturePacketizer) throws
    func stop()
}

/// What plays the program on this machine — the Desktop's output with its drift loop. Started and
/// stopped on the main actor; reads `playout` on the audio render thread.
protocol StudioProgramOutput: AnyObject {
    func stop()
}

#if canImport(WebRTC)
/// What captures the DAW's windows on this machine — the Desktop's ScreenCaptureKit stream.
/// Started and stopped on the main actor; writes frames into `feed` on its own queue.
@MainActor
protocol StudioScreenCapture: AnyObject {
    /// A line for the log: what is being captured, at what size.
    var sourceDescription: String { get }
    func start(into feed: StudioScreenFeed) async throws
    /// Capture what is chosen now (`StudioScreenSource.stored()`, the stored DAW) into the same
    /// feed, without a new offer: the host changed it while Studio is on.
    func retarget() async throws
    func stop()
}
#endif

/// The program receiver the `studio-program` channel feeds, swapped on the main actor when the
/// format changes and read on WebRTC's thread for every packet.
final class StudioProgramRoute: Sendable {
    private let current = Mutex<StudioProgramReceiver?>(nil)

    func use(_ receiver: StudioProgramReceiver?) { current.withLock { $0 = receiver } }

    func deliver(_ data: Data) { current.withLock { $0 }?.receive(data) }
}

/// One studio on one call: the control link and whatever runs for it on this side.
@MainActor
final class StudioRun {
    let link: StudioLink
    let route = StudioProgramRoute()
    /// Host: made with the invite, whose magic cookie is its encoder's.
    var sender: StudioProgramSender?
    var capture: (any StudioProgramCapture)?
    /// Host: what the capture feeds the sender through. Kept so another application's capture
    /// can take over without a new invite: its frames count on from the same position.
    var packetizer: StudioCapturePacketizer?
    /// Guest.
    var receiver: StudioProgramReceiver?
    var output: (any StudioProgramOutput)?
    /// Guest: the depth the invite asked for.
    var bufferMs = StudioBuffer.defaultMs
    var inviteTimeout: Task<Void, Never>?
    #if canImport(WebRTC)
    /// Host: the screen's section feed, and what captures into it.
    var screenFeed: StudioScreenFeed?
    var screenCapture: (any StudioScreenCapture)?
    /// Guest: the host's screen while it is shown, and the track it is attached through.
    var screenRenderer: StudioScreenRenderer?
    var screenTrack: RTCVideoTrack?
    #endif

    init(link: StudioLink) { self.link = link }

    func stop() {
        inviteTimeout?.cancel()
        inviteTimeout = nil
        #if canImport(WebRTC)
        screenCapture?.stop()
        screenCapture = nil
        hideScreen()
        #endif
        capture?.stop()
        capture = nil
        output?.stop()
        output = nil
        route.use(nil)
        if let sender {
            Log.info("Studio program sent: \(sender.sent) packets, \(sender.refused) refused", category: "Calls")
        }
        if let receiver {
            let c = receiver.counts
            Log.info(
                "Studio program received: \(c.packets) packets, \(c.otherEpoch) of another format, "
                + "\(c.malformed) malformed, \(c.undecodable) undecodable; \(receiver.playout.gapFrames) frames of gap, "
                + "\(receiver.playout.underruns) underruns, \(receiver.playout.droppedSamples) samples dropped",
                category: "Calls"
            )
        }
        sender = nil
        receiver = nil
    }

    #if canImport(WebRTC)
    /// Guest: take the host's screen off, and its window with it.
    func hideScreen() {
        guard let screenRenderer else { return }
        screenTrack?.remove(screenRenderer)
        screenRenderer.stop()
        StudioScreenPresenter.shared.hide(screenRenderer)
        self.screenRenderer = nil
        screenTrack = nil
    }
    #endif
}

/// The program's buffer depth until question 5 of the decision (fixed or adaptive) is settled.
enum StudioBuffer {
    static let defaultMs: UInt32 = 400
    /// What a guest takes from an invite: deep enough for a resend to arrive, short enough that a
    /// mistaken value cannot hold the program back for seconds.
    static func targetSeconds(invite bufferMs: UInt32) -> Double {
        let ms = bufferMs == 0 ? defaultMs : min(max(bufferMs, 100), 2_000)
        return Double(ms) / 1_000
    }
}

#if canImport(WebRTC)
extension CallManager {
    /// What makes the host's capture on this machine; set by the Desktop app at launch.
    nonisolated(unsafe) static var makeStudioCapture: (() throws -> any StudioProgramCapture)?
    /// What plays the program on this machine; set by the Desktop app at launch.
    nonisolated(unsafe) static var makeStudioOutput: ((StudioPlayout) throws -> any StudioProgramOutput)?
    /// What captures the DAW's windows on this machine; set by the Desktop app at launch. Without
    /// it a studio carries the program alone.
    nonisolated(unsafe) static var makeStudioScreen: (() -> any StudioScreenCapture)?

    /// How long the host waits for the guest's answer.
    static let studioInviteTimeout: Duration = .seconds(30)

    /// Host: add Studio to the call in progress. Once both channels are open the invite goes out
    /// on `studio-control`; the program starts when the guest accepts. `screen` false sends the
    /// sound alone: no screen section in the offer.
    func startStudio(screen: Bool = true) async {
        guard StudioFeature.isEnabled else { return }
        guard let active, let webrtc = active.webrtc as? WebRTCSession else {
            Log.info("Studio: no call to add it to", category: "Calls")
            return
        }
        guard active.studio == nil else {
            Log.info("Studio: already on", category: "Calls")
            return
        }
        guard Self.makeStudioCapture != nil else {
            Log.error("Studio: nothing on this machine can capture the program", category: "Calls")
            return
        }
        // A second studio in this call makes its channels on the ids of the first.
        await webrtc.studioChannelsClosed()
        guard self.active === active, active.studio == nil else { return }
        studioProblemInCall = nil
        let run = makeStudioRun(role: .host, on: webrtc, for: active)
        if screen, Self.makeStudioScreen != nil {
            run.screenFeed = webrtc.addStudioScreen()
        }
        studioHosting = true
        studioScreenSection = run.screenFeed != nil
        do {
            // The call is named by its id: `ActiveCall` is the main actor's and does not cross
            // to WebRTC's thread, where this is called.
            let callId = active.session.id
            webrtc.onStudioChannelsOpen = { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, let active = self.active, active.session.id == callId,
                              active.studio === run else { return }
                        self.inviteToStudio(run, on: webrtc, for: active)
                    }
                }
            }
            try webrtc.openStudioChannels()
            let sdp = try await webrtc.createOffer()
            guard self.active === active else { return }
            try sendOffer(sdp: sdp, toUserId: active.session.peerUserId, isIceRestart: false)
            Log.info("Studio offer sent call_id=\(active.session.id.prefix(8))…", category: "Calls")
        } catch {
            Log.error("Studio not started: \(error)", category: "Calls")
            endStudio(run, for: active)
        }
    }

    /// Guest: the peer offered Studio; make our channels before the answer, so the answer accepts
    /// them. The invite follows on `studio-control`.
    func joinStudioIfOffered(sdp: String, on webrtc: any WebRTCSessionProtocol) async {
        guard StudioFeature.isEnabled, StudioOffer.carriesStudio(sdp: sdp), let active,
              let webrtc = webrtc as? WebRTCSession else { return }
        // A second studio in this call: the channels of the first may still be closing.
        await webrtc.studioChannelsClosed()
        guard self.active === active, !webrtc.studioChannelsOpen, active.studio == nil else { return }
        let run = makeStudioRun(role: .guest, on: webrtc, for: active)
        do {
            webrtc.onStudioChannelsOpen = { Log.info("Studio: channels open as guest", category: "Calls") }
            try webrtc.openStudioChannels()
        } catch {
            Log.error("Studio offered, channels not made: \(error)", category: "Calls")
            endStudio(run, for: active)
        }
    }

    /// Host: the program's sound now comes from the application chosen (`StudioSource.stored()`),
    /// and the studio stays on — until 2026-12-04 the host had to leave and start again to change
    /// it. The old capture stops, the new one feeds the same packetizer and sender, so the guest
    /// hears a short pause in one stream, not a new invite.
    func switchStudioSound() {
        guard let active, let run = active.studio, run.link.state.role == .host,
              let old = run.capture, let packetizer = run.packetizer, let make = Self.makeStudioCapture else { return }
        // Stopped first: the packetizer and the sender are fed by one capture thread at a time.
        old.stop()
        run.capture = nil
        do {
            let capture = try make()
            try capture.start(into: packetizer)
            run.capture = capture
            replaceWhenLost(capture, of: run)
            Log.info("Studio program: now capturing \(capture.sourceDescription)", category: "Calls")
        } catch {
            Log.error("Studio program not switched: \(error)", category: "Calls")
            studioProblemInCall = (active.session.id, StudioProblem(captureError: error))
            run.link.handle(.leave)
        }
    }

    /// Host: the output device the capture is clocked by went or changed its rate. The program is
    /// captured anew on the present one, as when the host picks another application; if that one
    /// cannot carry it (not 48 kHz), the studio ends and says so, as it would have at the start.
    /// Until 2026-12-24 it went on: 44.1 kHz sent as 48, too fast and with holes (vault todo 457).
    private func replaceWhenLost(_ capture: any StudioProgramCapture, of run: StudioRun) {
        capture.onLost = { [weak self, weak run, weak capture] in
            guard let self, let run, let capture, run.capture === capture, self.active?.studio === run else { return }
            Log.info("Studio program: the output device changed under the capture", category: "Calls")
            self.switchStudioSound()
        }
    }

    /// Host: the screen now shows what is chosen, or nothing, and the studio stays on. Possible only
    /// when it started with a screen section: a screen added later needs a new offer.
    func switchStudioScreen(sends: Bool) {
        guard let active, let run = active.studio, run.link.state.role == .host, run.screenFeed != nil else { return }
        let callId = active.session.id
        guard sends else {
            run.screenCapture?.stop()
            run.screenCapture = nil
            run.link.handle(.setScreen(false))
            return
        }
        guard let capture = run.screenCapture else {
            // Hidden before (none chosen, or the capture failed): shown again from a new capture.
            run.link.handle(.setScreen(true))
            startStudioScreen(run, callId: callId)
            return
        }
        Task { [weak self, weak run] in
            do {
                try await capture.retarget()
                Log.info("Studio screen: now capturing \(capture.sourceDescription)", category: "Calls")
                if self?.studioProblemInCall?.callId == callId { self?.studioProblemInCall = nil }
            } catch {
                Log.error("Studio screen not switched: \(error)", category: "Calls")
                guard let run, run.screenCapture === capture else { return }
                self?.studioProblemInCall = (callId, .screenNotCaptured)
                capture.stop()
                run.screenCapture = nil
                run.link.handle(.setScreen(false))
            }
        }
    }

    /// Leave the studio; the call goes on.
    func stopStudio() {
        guard let active else { return }
        if let run = active.studio {
            run.link.handle(.leave)
        } else {
            (active.webrtc as? WebRTCSession)?.closeStudioChannels()
        }
    }

    private func makeStudioRun(role: StudioControlMachine.Role, on webrtc: WebRTCSession, for active: ActiveCall) -> StudioRun {
        let run = StudioRun(link: StudioLink(role: role) { webrtc.sendStudio($0, on: .control) })
        active.studio = run
        studioCallId = active.session.id
        let route = run.route
        // Control messages go to the main actor in arrival order (a queue, not a task per
        // message, whose order is not promised); program packets stay off it.
        webrtc.setStudioReceiver { [weak run] channel, data in
            switch channel {
            case .control:
                DispatchQueue.main.async { [weak run] in MainActor.assumeIsolated { run?.link.receive(data) } }
            case .program:
                route.deliver(data)
            }
        }
        run.link.onInvite = { [weak self, weak run, weak active] invite in
            guard let self, let run, let active else { return }
            self.answerStudioInvite(invite, run: run, for: active)
        }
        run.link.onUseFormat = { [weak self, weak run, weak active] format in
            guard let self, let run, let active else { return }
            switch role {
            case .host: self.startStudioProgram(format, run: run, on: webrtc, for: active)
            case .guest: self.playStudioProgram(format, run: run, for: active)
            }
        }
        run.link.onScreenShown = { [weak self, weak run, weak active] shown in
            guard let self, let run, let active, role == .guest else { return }
            self.showStudioScreen(shown, run: run, for: active)
        }
        // A guest that crashed and came back into the call has none of this studio's channels:
        // the host's program and screen would go nowhere, the guest would never say it left.
        webrtc.onPeerRestarted = { [weak run] in run?.link.handle(.channelClosed) }
        run.link.onEnd = { [weak self, weak run, weak active] reason in
            Log.info("Studio ended: \(reason)", category: "Calls")
            guard let self, let run, let active else { return }
            self.endStudio(run, for: active)
        }
        return run
    }

    private func inviteToStudio(_ run: StudioRun, on webrtc: WebRTCSession, for active: ActiveCall) {
        guard let send = webrtc.studioSender(on: .program) else { return }
        do {
            let sender = try StudioProgramSender(format: .lossless, epoch: 0, send: send)
            run.sender = sender
            var invite = StudioInvite()
            invite.program = StudioAudioFormat.lossless.program(magicCookie: sender.magicCookie)
            invite.bufferMs = StudioBuffer.defaultMs
            invite.screen = run.screenFeed != nil
            invite.screenHeight = invite.screen ? UInt32(StudioScreen.maxHeight) : 0
            // Relay: the path choice comes with the invite screen (step 6).
            run.link.handle(.invite(invite, ownPath: .relay, veil: false))
            Log.info("Studio invite sent (FLAC 48/24, \(invite.bufferMs) ms, screen \(invite.screen))", category: "Calls")
            run.inviteTimeout = Task { [weak run] in
                try? await Task.sleep(for: Self.studioInviteTimeout)
                guard !Task.isCancelled else { return }
                run?.link.handle(.inviteTimedOut)
            }
        } catch {
            Log.error("Studio invite not made: \(error)", category: "Calls")
            endStudio(run, for: active)
        }
    }

    /// Guest. There is no invite screen until step 6, and the switch that turns Studio on is set
    /// by hand on this Mac: setting it is the consent, so the invite is taken here — on relay.
    private func answerStudioInvite(_ invite: StudioInvite, run: StudioRun, for active: ActiveCall) {
        guard Self.makeStudioOutput != nil else {
            Log.error("Studio invite declined: nothing on this machine can play the program", category: "Calls")
            run.link.handle(.decline)
            return
        }
        run.bufferMs = invite.bufferMs
        Log.info("Studio invite accepted (\(invite.program.codec), \(invite.bufferMs) ms)", category: "Calls")
        run.link.handle(.accept(ownPath: .relay, veil: false))
    }

    private func startStudioProgram(_ format: StudioProgramFormat, run: StudioRun, on webrtc: WebRTCSession, for active: ActiveCall) {
        run.inviteTimeout?.cancel()
        guard run.capture == nil else {
            // A format change mid-studio needs a new encoder and a new invite cookie; not built yet.
            Log.error("Studio: a change of format is not supported yet", category: "Calls")
            return
        }
        guard let sender = run.sender, format.epoch == sender.epoch, let make = Self.makeStudioCapture else { return }
        do {
            let capture = try make()
            // The sender is the capture thread's from here on: it is fed only there, and read on
            // this actor again only after the capture has stopped (`StudioRun.stop`).
            nonisolated(unsafe) let sender = sender
            let packetizer = StudioCapturePacketizer(format: sender.format) { samples, firstFrame in
                do { try sender.submit(samples, firstFrame: firstFrame) } catch {
                    Log.error("Studio program not encoded: \(error)", category: "Calls")
                }
            }
            try capture.start(into: packetizer)
            run.capture = capture
            run.packetizer = packetizer
            replaceWhenLost(capture, of: run)
            Log.info("Studio program: capturing \(capture.sourceDescription) → FLAC 48/24", category: "Calls")
            startStudioScreen(run, callId: active.session.id)
        } catch {
            Log.error("Studio program not started: \(error)", category: "Calls")
            studioProblemInCall = (active.session.id, StudioProblem(captureError: error))
            run.link.handle(.leave)
        }
    }

    private func playStudioProgram(_ format: StudioProgramFormat, run: StudioRun, for active: ActiveCall) {
        guard let makeOutput = Self.makeStudioOutput else {
            run.link.handle(.leave)
            return
        }
        do {
            let receiver = try StudioProgramReceiver(
                program: format, targetSeconds: StudioBuffer.targetSeconds(invite: run.bufferMs)
            )
            let output = try makeOutput(receiver.playout)
            run.output?.stop()
            run.output = output
            run.receiver = receiver
            run.route.use(receiver)
            if run.link.state.screenShown { showStudioScreen(true, run: run, for: active) }
            Log.info("Studio program: playing \(format.codec) \(format.sampleRate / 1_000) kHz, buffer \(Int(StudioBuffer.targetSeconds(invite: run.bufferMs) * 1_000)) ms", category: "Calls")
        } catch {
            Log.error("Studio program not played: \(error)", category: "Calls")
            run.link.handle(.leave)
        }
    }

    /// Host: capture the DAW's windows into the screen's section. The program does not wait for
    /// it, and does not stop with it: a screen that cannot be captured (no permission, the DAW
    /// has no window) is said hidden to the guest, and the studio goes on as sound.
    private func startStudioScreen(_ run: StudioRun, callId: String) {
        guard let feed = run.screenFeed, run.screenCapture == nil, let make = Self.makeStudioScreen else { return }
        let capture = make()
        run.screenCapture = capture
        Task { [weak self, weak run] in
            do {
                try await capture.start(into: feed)
                Log.info("Studio screen: capturing \(capture.sourceDescription)", category: "Calls")
            } catch {
                Log.error("Studio screen not captured: \(error)", category: "Calls")
                guard let run, run.screenCapture === capture else { return }
                self?.studioProblemInCall = (callId, .screenNotCaptured)
                run.screenCapture = nil
                run.link.handle(.setScreen(false))
            }
        }
    }

    /// Guest: show or hide the host's screen, held for the program's buffer depth.
    private func showStudioScreen(_ shown: Bool, run: StudioRun, for active: ActiveCall) {
        guard shown else {
            run.hideScreen()
            (active.webrtc as? WebRTCSession)?.releaseStudioScreenTrack()
            return
        }
        guard run.screenRenderer == nil, let webrtc = active.webrtc as? WebRTCSession else { return }
        guard let track = webrtc.studioScreenTrack() else {
            Log.error("Studio: the host shows a screen, and the offer has no screen section", category: "Calls")
            return
        }
        let renderer = StudioScreenRenderer(delay: StudioBuffer.targetSeconds(invite: run.bufferMs))
        track.add(renderer)
        renderer.start()
        run.screenRenderer = renderer
        run.screenTrack = track
        StudioScreenPresenter.shared.show(renderer)
        Log.info("Studio screen: shown, held \(Int(renderer.delay * 1_000)) ms to match the program", category: "Calls")
    }

    private func endStudio(_ run: StudioRun, for active: ActiveCall) {
        run.stop()
        if active.studio === run {
            active.studio = nil
            if studioCallId == active.session.id { studioCallId = nil }
            studioHosting = false
            studioScreenSection = false
        }
        guard let webrtc = active.webrtc as? WebRTCSession else { return }
        webrtc.setStudioReceiver(nil)
        webrtc.onStudioChannelsOpen = nil
        webrtc.onPeerRestarted = nil
        webrtc.closeStudioChannels()
        webrtc.releaseStudioScreenTrack()
    }
}
#else
extension CallManager {
    func joinStudioIfOffered(sdp: String, on webrtc: any WebRTCSessionProtocol) async {}
}
#endif
