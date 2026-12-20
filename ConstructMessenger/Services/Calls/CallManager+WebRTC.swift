//
//  CallManager+WebRTC.swift
//  Construct Messenger
//
//  Part of CallManager: WebRTC glue: ICE restart, WebRTC session setup, remote offer/candidates, sending answer/offer/ICE candidates.
//  Moved verbatim from CallManager.swift (TODO 183); stored state lives there.
//

import Foundation
import AVFoundation
import CoreData
import GRPCCore
import SwiftProtobuf
#if os(iOS)
import UIKit
#endif

extension CallManager {
    /// ICE reports the path disconnected. The machine decides (`mediaQuality`): only the caller
    /// restarts, once media has been up, after the grace, at most three times — the deadline lands
    /// in `deadlinePassed` as `.restartIce`.
    private func iceDisconnected() {
        guard let active else { return }
        // The same network carries the stream the peer's next signal comes down: one dead with it
        // would bring the hang-up a minute late (Android, 2026-10-03).
        MessageStreamManager.shared.check()
        switch withMachine({ $0.mediaQuality(reconnecting: true, nowMs: Self.nowMs()) }) {
        case .schedule:
            Log.info("ICE disconnected — scheduling restart for call_id=\(active.session.id.prefix(8))…", category: "Calls")
        case .calleeWaits:
            Log.info("ICE disconnected on callee side — waiting for caller-driven restart", category: "Calls")
        case .skip:
            break
        }
    }

    /// The grace passed with ICE still down: send the restart offer. The machine has counted the
    /// attempt; `iceRestartSent` lets the next one be scheduled.
    func performIceRestart(for active: ActiveCall) async {
        guard self.active === active else { return }
        defer {
            if self.active === active { withMachine { $0.iceRestartSent() } }
        }

        do {
            try? openStreamIfNeeded()
            guard let sdp = try await active.webrtc?.restartIce(), !sdp.isEmpty else {
                throw WebRTCSessionError.invalidState("restartIce returned empty SDP")
            }
            guard self.active === active else { return }
            try sendOffer(sdp: sdp, toUserId: active.session.peerUserId, isIceRestart: true)
            Log.info(
                "ICE restart offer sent (at most \(callTimings().maxIceRestarts) per connection) call_id=\(active.session.id.prefix(8))…",
                category: "Calls"
            )
        } catch {
            Log.error("ICE restart failed for call_id=\(active.session.id.prefix(8))…: \(error)", category: "Calls")
        }
    }

    // MARK: - WebRTC (Phase 3)

    func ensureWebRTC(role: WebRTCSessionRole) throws {
        guard let active else { throw RPCError(code: .failedPrecondition, message: "No active call") }
        if active.webrtc != nil { return }

        let webrtc = try WebRTCSession(role: role, turn: active.turn, video: CallsFeature.isVideoEnabled,
                                       veilOn: VeilProxyManager.shared.mode == .on)
        webrtc.onLocalIceCandidate = { [weak self] c in
            Task { @MainActor in
                self?.sendIceCandidate(c)
            }
        }
        webrtc.onConnectionFailed = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                Log.error("WebRTC connection failed — ending call", category: "Calls")
                self.endActiveCall(reason: .local("ICE connection failed"))
            }
        }
        webrtc.onConnected = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                // Media path is up — from now on the call survives signaling-stream drops
                // (see receive-loop close handler in openStreamIfNeeded).
                let firstConnect = self.machineCall?.mediaConnected == false
                self.withMachine { $0.mediaConnected() }
                // Promote the call to "answered" server-side so the aggressive
                // ringing-without-answer reaper stops applying (E2EE answer never reaches
                // the signaling stream). Non-SDP presence signal; note_connected is idempotent.
                self.sendConnected()
                // The peer has assumed the camera is off; say otherwise. Again on every
                // reconnect, which costs one message and covers one lost on the way.
                if self.video.announcedCameraOn { self.sendMediaUpdate(cameraOn: true) }
                // Media is up — stop the ringback tone (its AVAudioEngine otherwise
                // holds the shared .playAndRecord playback bus and silences WebRTC's
                // voice-processing unit) and, as a safety net, enable audio if CallKit
                // never delivered didActivate. Idempotent — peerConnectionState may
                // bounce through .connected on reconnects.
                #if os(iOS)
                CallAudioController.shared.notifyMediaConnected(hasAnswered: self.machineCall?.answeredAtMs != nil)
                if CallVideoAudio.movesToSpeakerWhenMediaConnects(
                    firstConnect: firstConnect,
                    isSending: self.video.canSend && self.video.localCameraOn,
                    outputIsEarpiece: Self.outputIsEarpiece()
                ) {
                    CallAudioController.setSpeaker(true)
                }
                #endif
            }
        }
        webrtc.onQualityChanged = { [weak self] q in
            Task { @MainActor in
                guard let self else { return }
                self.callQuality = q
                switch q {
                case .reconnecting:
                    self.iceDisconnected()
                case .good:
                    self.withMachine { $0.mediaQuality(reconnecting: false, nowMs: Self.nowMs()) }
                }
            }
        }
        webrtc.onCameraShown = { [weak self] facing in
            Task { @MainActor in self?.video.shownFacing = facing }
        }
        callQuality = .good   // reset for a fresh call
        active.webrtc = webrtc
        // The caller's sender exists now; the callee's appears with the offer (`applyCamera`
        // again after `setRemoteOffer`). Through `setCameraOn`, so a video call asks for camera
        // access like the button does.
        if active.startsWithCamera { setCameraOn(true) } else { applyCamera() }
        Log.info("WebRTC session created (role=\(role), turn=\(active.turn != nil ? "yes" : "STUN-only"))", category: "Calls")
    }

    /// Hold an offer for a call the user has not answered. The SDP goes where `answer()` looks for
    /// it, so consent is what starts negotiation (`call_on_offer`: `HoldUntilAnswered`).
    ///
    /// `offer.sdp` is plaintext by the time it is here, and there is one way for it to arrive:
    /// `handleCallSignalProto`, after the whole `WebRTCSignal` came out of the Double Ratchet.
    /// Until 2026-08-21 this went through `decryptSdp`, which took an unprefixed value and returned
    /// it unchanged, so the three writers of `pendingRemoteOfferSdp` disagreed about whether what
    /// they stored was ciphertext or not and none of them could tell. `pendingRemoteOfferSdp` holds
    /// plaintext SDP, from every path that writes it.
    func holdRemoteOffer(_ offer: Shared_Proto_Signaling_V1_CallOffer, for call: ActiveCall) {
        // An offer without SDP never gets here: the machine ends the call over it (`.fail`).
        let sdp = offer.sdp
        call.pendingRemoteOfferSdp = sdp
        Log.info(
            "Holding offer for unanswered call \(call.session.id.prefix(8))… — negotiation waits for the user (sdp=\(sdp.utf8.count)b)",
            category: "Calls"
        )
        // Already waiting on an SDP because the user answered first? Then consent exists and the
        // answer can finish now — once its WebRTC session is up. Before that the answer is still
        // fetching TURN, and finds this SDP itself when it is done.
        guard machineCall?.awaitingOfferAfterAnswer == true, call.webrtc != nil else { return }
        Log.info("Offer arrived after the user answered — resuming the answer (call_id=\(call.session.id.prefix(8))…)", category: "Calls")
        PerformanceMetrics.shared.record(.answerBeforeOffer, label: "resumed")
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.applyOfferAndAnswer(sdp: sdp, for: call)
            } catch {
                Log.error("Failed to answer with the late offer: \(error)", category: "Calls")
                self.endActiveCall(reason: .local("Accept failed"))
            }
        }
    }

    func handleRemoteOffer(_ offer: Shared_Proto_Signaling_V1_CallOffer, for session: CallSession) async {
        guard let active, active.session == session else { return }
        do {
            // Plaintext already: the only caller is `handleCallSignalProto`, past the ratchet.
            let sdp = offer.sdp
            // Renegotiation path. `setRemoteOffer("")` would fail deeper in WebRTC with an error
            // that names neither the call nor the offer, so refuse it where both are still in hand.
            guard offerSdpIsUsable(sdp) else {
                throw WebRTCSessionError.invalidState("remote offer carries no SDP")
            }
            Log.info("Remote offer for \(session.id.prefix(8))… sdp=\(sdp.utf8.count)b", category: "Calls")
            try ensureWebRTC(role: .callee)
            guard let webrtc = active.webrtc else {
                throw WebRTCSessionError.invalidState("WebRTC nil after ensureWebRTC")
            }
            try await webrtc.setRemoteOffer(sdp: sdp)
            applyCamera()
            await joinStudioIfOffered(sdp: sdp, on: webrtc)
            let answerSdp = try await webrtc.createAnswer()
            guard !answerSdp.isEmpty else {
                throw WebRTCSessionError.invalidState("createAnswer returned empty SDP")
            }
            // The call may have ended/changed during the awaits above (hangup, or a new
            // call). Don't apply a stale answer or clobber the current call's state.
            guard self.active === active else {
                Log.info("Call changed during offer handling — discarding stale answer", category: "Calls")
                return
            }
            sendAnswer(sdp: answerSdp)
            // The setup metric ends on the first answer only. The machine stamps the answer once
            // too: duration and the completed/missed verdict count from it, and restamping it on an
            // ICE restart would report a two-minute call as ten seconds.
            if machineCall?.answeredAtMs == nil {
                PerformanceMetrics.shared.end(.callSetupStart, endEvent: .callSetupEnd, label: String(session.id.prefix(8)))
            }
            withMachine { $0.answered(nowMs: Self.nowMs()) }
        } catch {
            Log.error("Failed to handle offer: \(error)", category: "Calls")
            endActiveCall(reason: .local("Offer handling failed"))
        }
    }

    func handleRemoteIceCandidate(_ c: Shared_Proto_Signaling_V1_IceCandidate, for session: CallSession) async {
        guard let active, active.session == session else { return }
        do {
            guard let device = machineCall?.chosen ?? SessionAddressing.pinnedDevice(ofPeer: session.peerUserId) else {
                Log.error("ICE candidate on the stream with no device to open it — dropping", category: "Calls")
                return
            }
            let candidateSdp = try CallSignalCrypto.shared.decryptCandidate(c.candidate, fromDevice: device)
            try ensureWebRTC(role: active.session.direction == .outgoing ? .caller : .callee)
            let ice = WebRTCIceCandidate(sdp: candidateSdp, sdpMid: c.sdpMid, sdpMLineIndex: Int32(c.sdpMLineIndex))
            try await active.webrtc?.addRemoteIceCandidate(ice)
        } catch {
            Log.error("Failed to add ICE candidate: \(error)", category: "Calls")
        }
    }

    func handleRemoteIceCandidateBatch(_ batch: Shared_Proto_Signaling_V1_IceCandidateBatch, for session: CallSession) async {
        for c in batch.candidates {
            await handleRemoteIceCandidate(c, for: session)
        }
    }

    func sendAnswer(sdp: String) {
        guard let active else { return }
        var answer = Shared_Proto_Signaling_V1_CallAnswer()
        answer.sdp = sdp
        answer.answererDeviceID = Self.currentDeviceId()
        answer.answererUserID = AuthSessionManager.shared.currentUserId ?? ""
        answer.answeredAt = Self.nowMs()
        var sig = Shared_Proto_Signaling_V1_WebRTCSignal()
        sig.callID = active.session.id
        sig.senderDeviceID = Self.currentDeviceId()
        sig.timestamp = Self.nowMs()
        sig.signal = .answer(answer)
        sendCallSignalProto(sig, to: active.session.peerUserId)
        Log.info("Answer (proto) sent via E2EE to \(active.session.peerUserId.prefix(8))…", category: "Calls")
    }

    func sendOffer(toUserId: String) async throws {
        guard let active else { throw RPCError(code: .failedPrecondition, message: "No active call") }
        try await prepareOfferDevices(for: toUserId)
        guard self.active === active else {
            throw RPCError(code: .failedPrecondition, message: "Call replaced while waiting for session")
        }
        try ensureWebRTC(role: .caller)
        // Was `?? ""`, which turned "there is no WebRTC session" into "an offer carrying no SDP"
        // and sent it. The callee has no way to tell that apart from a real offer: it files the
        // empty string, buffers ICE against it, and fails 45 s later. `createAnswer` and
        // `restartIce` have both refused an empty SDP for a while; the first offer was the one
        // path out of the three without the check.
        guard let webrtc = active.webrtc else {
            throw WebRTCSessionError.invalidState("WebRTC not ready after ensureWebRTC")
        }
        let plainSdp = try await webrtc.createOffer()
        try sendOffer(sdp: plainSdp, toUserId: toUserId, isIceRestart: false)
    }

    func sendOffer(sdp plainSdp: String, toUserId: String, isIceRestart: Bool) throws {
        guard let active else { return }
        // The one place every offer leaves through, so the refusal belongs here rather than at
        // each producer. An offer with no SDP cannot be negotiated by anybody; sending it only
        // moves the failure to the far side, where it looks like a network problem.
        //
        // Ending the call is right for the *first* offer — there is no call yet to protect, and
        // failing now is what the caller's own catch already does. It is wrong for an ICE restart:
        // that runs on a call the user is in, and `restartIce` deliberately only logs its failures
        // so a recoverable blip does not become a dropped call. Same refusal, different remedy.
        guard offerSdpIsUsable(plainSdp) else {
            Log.error(
                "Refusing to send an offer with no SDP to \(toUserId.prefix(8))… "
                + "(iceRestart=\(isIceRestart), call_id=\(active.session.id.prefix(8))…)",
                category: "Calls"
            )
            if !isIceRestart {
                throw WebRTCSessionError.invalidState("Offer carries no SDP")
            }
            return
        }
        var offer = Shared_Proto_Signaling_V1_CallOffer()
        offer.sdp = plainSdp
        offer.callType = video.announcedCameraOn || active.startsWithCamera ? .video : .audio
        offer.callerDeviceID = Self.currentDeviceId()
        offer.callerUserID = AuthSessionManager.shared.currentUserId ?? ""
        offer.offeredAt = Self.nowMs()
        var sig = Shared_Proto_Signaling_V1_WebRTCSignal()
        sig.callID = active.session.id
        sig.senderDeviceID = Self.currentDeviceId()
        sig.timestamp = Self.nowMs()
        sig.signal = .offer(offer)
        if !isIceRestart, machineCall?.chosen == nil, case .outgoing = active.session.direction {
            let devices = Self.offerDevices(ofPeer: toUserId)
            withMachine { $0.offerSent(devices: devices) }
            Log.info("Offer goes to \(devices.count) device(s) of \(toUserId.prefix(8))…", category: "Calls")
        }
        let encrypt = sendCallSignalProto(sig, to: toUserId)
        let kind = isIceRestart ? "ICE restart offer" : "Offer"
        switch encrypt {
        case .encrypted:
            Log.info(
                "\(kind) (proto) sent via E2EE to \(toUserId.prefix(8))… call_id=\(active.session.id.prefix(8))… sdp=\(plainSdp.utf8.count)b",
                category: "Calls"
            )
        case .sessionMissing:
            Log.error(
                "\(kind) not encrypted — no session with \(toUserId.prefix(8))… (call_id=\(active.session.id.prefix(8))…)",
                category: "Calls"
            )
            if !isIceRestart {
                throw RPCError(code: .failedPrecondition, message: "No session with contact")
            }
        case .failed:
            Log.error(
                "\(kind) encrypt failed to \(toUserId.prefix(8))… (call_id=\(active.session.id.prefix(8))…)",
                category: "Calls"
            )
            if !isIceRestart {
                throw RPCError(code: .internalError, message: "Call offer encrypt failed")
            }
        }
    }

    /// ICE candidates are batched with a 200ms debounce before sending to stay under the
    /// server's 10/sec signal rate limit. A burst of 10 candidates uses 1 signal slot, not 10.
    private func sendIceCandidate(_ c: WebRTCIceCandidate) {
        guard let active else { return }
        let peerUserId = active.session.peerUserId

        // Trickle candidates over E2EE (MessagingService) — the same reliable, queued
        // path the offer/answer/hangup use. The signaling-stream relay is real-time
        // with NO buffering: the two peers' signaling streams join the call at
        // different times (the callee's opens only when it answers), so candidates
        // flushed before the peer joined were dropped server-side → neither side ever
        // received the other's candidates → ICE stuck at `checking` → medialess,
        // silent call. E2EE delivery is persisted/queued, so it arrives regardless of
        // join order. Batch with a 200ms debounce to coalesce the initial burst.
        active.pendingOutgoingIce.append(c)
        active.iceFlushTask?.cancel()
        active.iceFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let self, let active = self.active else { return }
            let plain = active.pendingOutgoingIce
            guard !plain.isEmpty else { return }
            active.pendingOutgoingIce.removeAll()
            active.iceFlushTask = nil
            // Every candidate is sealed once per device the call is talking to, on that device's
            // ratchet, and goes in that device's own signal: a candidate sealed to one device
            // opens nowhere else (`decisions/a-call-rings-every-device.md`).
            for device in self.callSignalTargets(callId: active.session.id, peerUserId: peerUserId) {
                self.flushIce(plain, to: device, of: active, peerUserId: peerUserId)
            }
        }
    }

    private func flushIce(_ plain: [WebRTCIceCandidate], to device: String, of active: ActiveCall, peerUserId: String) {
        var batch: [Shared_Proto_Signaling_V1_IceCandidate] = []
        for c in plain {
            var ice = Shared_Proto_Signaling_V1_IceCandidate()
            do {
                ice.candidate = try CallSignalCrypto.shared.encryptCandidate(c.sdp, forDevice: device)
            } catch {
                Log.error("Failed to encrypt ICE candidate for \(device.prefix(8))…: \(error) — dropping", category: "Calls")
                continue
            }
            ice.sdpMid = c.sdpMid
            ice.sdpMLineIndex = UInt32(max(0, c.sdpMLineIndex))
            batch.append(ice)
        }
        guard !batch.isEmpty else { return }

        // Split the flush into size-bounded signals: each candidate field is an
        // `CallSignalFrame` carrying a whole wire payload (a PQ-ratchet blob on suite-3
        // sessions, a KEM identity answer until the peer proves itself), so one
        // burst can exceed the Rust E2EE padding cap of 65536 bytes (observed on
        // device: a 134KB batch → CALL_SIGNAL_ENCRYPT_FAILED → the whole batch
        // silently lost). Chunks stay well under the cap, leaving headroom for the
        // outer WebRTCSignal proto + DR overhead. A burst of 24 candidates becomes
        // ~2–4 signals — still far below the server's 10/sec signal rate limit.
        let maxSignalBytes = 40_000
        var chunks: [[Shared_Proto_Signaling_V1_IceCandidate]] = []
        var current: [Shared_Proto_Signaling_V1_IceCandidate] = []
        var currentBytes = 0
        for candidate in batch {
            let size = candidate.candidate.count + candidate.sdpMid.utf8.count + 16
            if !current.isEmpty, currentBytes + size > maxSignalBytes {
                chunks.append(current)
                current = []
                currentBytes = 0
            }
            current.append(candidate)
            currentBytes += size
        }
        if !current.isEmpty { chunks.append(current) }

        for chunk in chunks {
            var sig = Shared_Proto_Signaling_V1_WebRTCSignal()
            sig.callID = active.session.id
            sig.senderDeviceID = Self.currentDeviceId()
            sig.timestamp = Self.nowMs()
            if chunk.count == 1 {
                sig.signal = .iceCandidate(chunk[0])
            } else {
                var candidates = Shared_Proto_Signaling_V1_IceCandidateBatch()
                candidates.candidates = chunk
                sig.signal = .iceCandidates(candidates)
            }
            self.sendCallSignalProto(sig, to: peerUserId, devices: [device])
        }
        Log.info("Flushed \(batch.count) ICE candidate(s) in \(chunks.count) signal(s) via E2EE to \(device.prefix(8))… (call_id=\(active.session.id.prefix(8))…)", category: "Calls")
    }
}

extension CallManager {
    /// The devices an outgoing offer rings: every device of the peer the core plans a send to —
    /// none of our own (`plan_send` with no own devices) — that we hold a session with.
    static func offerDevices(ofPeer peerUserId: String) -> [String] {
        let planned = planSend(
            recipientDeviceIds: SessionAddressing.deviceIds(ofPeer: peerUserId),
            ownDeviceIds: [],
            ourDeviceId: "",
            recipientIsSelf: false
        ).filter { $0.audience == .recipient }.map(\.deviceId)
        return CallDeviceRouting.offerDevices(
            planned: planned,
            hasSession: { CryptoManager.shared.hasSession(for: $0) },
            pinned: SessionAddressing.pinnedDevice(ofPeer: peerUserId)
        )
    }
}
