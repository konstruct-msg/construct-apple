//
//  CallVideoTests.swift
//  ConstructMessengerTests
//
//  Video calls, stage 1 (TODO 105): the camera state the peer is told, the `MediaUpdate` that
//  carries it, the capture format, and the video section every call now offers. Each test names
//  the mutation that reddens it.
//

import SwiftProtobuf
import XCTest
@testable import Construct_Messenger

final class CallVideoTests: XCTestCase {

    // MARK: - What the peer is told

    /// Mutation: drop `!isInBackground` — the peer watches a frozen frame while we are away.
    func testABackgroundedCameraIsAnnouncedOff() {
        var state = CallVideoState(canSend: true, localCameraOn: true)
        XCTAssertTrue(state.announcedCameraOn)
        state.isInBackground = true
        XCTAssertFalse(state.announcedCameraOn)
    }

    /// Mutation: drop `canSend` — a callee offered audio only claims a camera it cannot send.
    func testNoSenderMeansNoCamera() {
        let state = CallVideoState(canSend: false, localCameraOn: true)
        XCTAssertFalse(state.announcedCameraOn)
    }

    // MARK: - Our own picture

    /// Mutation: `shownFacing == .back` — the self-view moves the wrong way, as Desktop's did.
    func testTheSelfViewIsAMirrorOnlyFacingUs() {
        XCTAssertTrue(CallVideoState(shownFacing: .front).mirrorsSelfView)
        XCTAssertFalse(CallVideoState(shownFacing: .back).mirrorsSelfView)
    }

    /// A flip keeps the picture as it is until the other camera's first one comes, both ways.
    /// Mutation: mirror by `facing` — the face on the screen turns over first.
    func testAFlipDoesNotTurnTheOldPictureOver() {
        var state = CallVideoState(canSend: true, localCameraOn: true)
        _ = state.apply({ $0.facing = $0.facing.flipped }, canSend: true)
        XCTAssertEqual(state.facing, .back)
        XCTAssertTrue(state.mirrorsSelfView, "the front camera's last picture is still on the screen")

        state.shownFacing = .back
        XCTAssertFalse(state.mirrorsSelfView)

        _ = state.apply({ $0.facing = $0.facing.flipped }, canSend: true)
        XCTAssertFalse(state.mirrorsSelfView, "the back camera's last picture is still on the screen")
    }

    /// Desktop's call window is not built into the tests, so the self-view is read from its file:
    /// it mirrors by the same rule as iOS. Mutation: drop the `scaleEffect` — this reddens.
    func testTheDesktopSelfViewMirrors() throws {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Construct Desktop/Views/DesktopCallViews.swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        guard let start = text.range(of: "CallVideoView(side: .local)") else {
            return XCTFail("the Desktop self-view moved; point this test at it")
        }
        let modifiers = text[start.upperBound...].prefix(300)
        XCTAssertTrue(modifiers.contains(".scaleEffect(x: model.mirrorsSelfView ? -1 : 1)"),
                      "Desktop draws our own picture unmirrored")
    }

    /// The build 716 desync: the callee turns the camera on and the caller must hear of it.
    /// Mutation: read "before" after the change in `apply` — this returns nil and the caller keeps
    /// showing the callee's avatar.
    func testTurningTheCameraOnIsAnnounced() {
        var state = CallVideoState(canSend: true)
        XCTAssertEqual(state.apply({ $0.localCameraOn = true }, canSend: true), true)
        XCTAssertEqual(state.apply({ $0.localCameraOn = false }, canSend: true), false)
    }

    /// A flip changes nothing the peer shows; nothing is sent.
    func testAFlipIsNotAnnounced() {
        var state = CallVideoState(canSend: true, localCameraOn: true)
        XCTAssertNil(state.apply({ $0.facing = $0.facing.flipped }, canSend: true))
    }

    /// The callee's sender appears with the offer: a camera asked for before then is announced
    /// when the sender arrives.
    func testASenderArrivingWithTheCameraOnIsAnnounced() {
        var state = CallVideoState(canSend: false)
        XCTAssertNil(state.apply({ $0.localCameraOn = true }, canSend: false))
        XCTAssertEqual(state.apply({ _ in }, canSend: true), true)
    }

    /// A video call is answered with the camera on; an audio call, or video calls off, without.
    /// Mutation: return false — the caller of a video call sees the callee's avatar (2026-10-05).
    func testAVideoCallIsAnsweredWithTheCamera() {
        XCTAssertTrue(CallVideoSignal.answersWithCamera(offerCallType: .video, videoEnabled: true))
        XCTAssertFalse(CallVideoSignal.answersWithCamera(offerCallType: .audio, videoEnabled: true))
        XCTAssertFalse(CallVideoSignal.answersWithCamera(offerCallType: .video, videoEnabled: false))
    }

    /// The push's `call_type`, as the server writes it (`ApnsPayload::voip_incoming_call`), rings
    /// the call as video. Mutation: return false — every video call rings as audio, as before
    /// 2026-10-06. Mutation: drop `videoEnabled` — a build with video off rings video it cannot do.
    func testAPushedVideoCallRingsAsVideo() {
        XCTAssertTrue(CallVideoSignal.pushRingsAsVideo(["call_id": "c", "call_type": "video"], videoEnabled: true))
        XCTAssertFalse(CallVideoSignal.pushRingsAsVideo(["call_type": "audio"], videoEnabled: true))
        XCTAssertFalse(CallVideoSignal.pushRingsAsVideo(["call_id": "c"], videoEnabled: true), "a server that sends no type rings audio")
        XCTAssertFalse(CallVideoSignal.pushRingsAsVideo(["call_type": "video"], videoEnabled: false))
    }

    /// "Without video" holds when the offer comes after the answer (the push beats it by seconds).
    /// Mutation: drop `!answeredWithoutCamera` — the camera comes on behind the person's back.
    func testAnsweringWithoutVideoKeepsTheCameraOff() {
        XCTAssertFalse(CallVideoSignal.turnsCameraOn(offerCallType: .video, videoEnabled: true, answeredWithoutCamera: true))
        XCTAssertTrue(CallVideoSignal.turnsCameraOn(offerCallType: .video, videoEnabled: true, answeredWithoutCamera: false))
        XCTAssertFalse(CallVideoSignal.turnsCameraOn(offerCallType: .audio, videoEnabled: true, answeredWithoutCamera: false))
    }

    /// The app's own incoming screen is for a call that rings as video, while it rings.
    /// Mutation: drop `ringsAsVideo` — every audio call gets a screen offering "without video".
    func testOnlyARingingVideoCallGetsTheIncomingScreen() {
        let session = CallSession(id: "c", uuid: UUID(), peerUserId: "u", peerName: "p", direction: .incoming)
        var video = CallVideoState()
        XCTAssertNil(IncomingVideoScreen.session(for: .incoming(session), video: video))
        video.ringsAsVideo = true
        XCTAssertEqual(IncomingVideoScreen.session(for: .incoming(session), video: video)?.id, "c")
        XCTAssertNil(IncomingVideoScreen.session(for: .connecting(session), video: video), "answered: the call screen")
    }

    /// An older client never sends `MediaUpdate`; its avatar is what it is sending.
    func testThePeerStartsWithTheCameraOff() {
        XCTAssertFalse(CallVideoState().remoteCameraOn)
    }

    // MARK: - MediaUpdate

    /// Mutation: always return `true` — turning the camera off leaves the peer on a frozen frame.
    func testTheUpdateRoundTripsBothWays() {
        for on in [true, false] {
            let update = CallVideoSignal.mediaUpdate(cameraOn: on, atMs: 1)
            XCTAssertEqual(CallVideoSignal.remoteCameraOn(after: update), on)
        }
    }

    /// Mutation: drop the `mediaType == .video` guard — a microphone mute hides the peer's face.
    func testAnUpdateAboutAnotherMediaIsNotAboutTheCamera() {
        var update = CallVideoSignal.mediaUpdate(cameraOn: false, atMs: 1)
        update.mediaType = .audio
        XCTAssertNil(CallVideoSignal.remoteCameraOn(after: update))
        update.mediaType = .screen
        XCTAssertNil(CallVideoSignal.remoteCameraOn(after: update))
    }

    func testTheUpdateSurvivesTheWire() throws {
        var signal = Shared_Proto_Signaling_V1_WebRTCSignal()
        signal.callID = "c"
        signal.signal = .mediaUpdate(CallVideoSignal.mediaUpdate(cameraOn: true, atMs: 7))
        let decoded = try Shared_Proto_Signaling_V1_WebRTCSignal(serializedBytes: signal.serializedBytes() as [UInt8])
        guard case .mediaUpdate(let update) = decoded.signal else { return XCTFail("not a MediaUpdate") }
        XCTAssertEqual(CallVideoSignal.remoteCameraOn(after: update), true)
    }

    // MARK: - Capture format

    private func format(_ w: Int32, _ h: Int32, _ ranges: [ClosedRange<Double>] = [1...30], preferred: Bool = true) -> CallVideoCapture.Candidate {
        CallVideoCapture.Candidate(width: w, height: h, rateRanges: ranges, isPreferredPixelFormat: preferred)
    }

    /// Mutation: pick the largest format overall — 1080p goes up the uplink the design budgets
    /// for 720p.
    func testThePickIsTheLargestWithin720p() {
        let formats = [format(640, 480), format(1920, 1080), format(1280, 720), format(352, 288)]
        XCTAssertEqual(CallVideoCapture.choose(formats)?.index, 2)
    }

    func testACameraWithNothingSmallGivesItsSmallest() {
        XCTAssertEqual(CallVideoCapture.choose([format(3840, 2160), format(1920, 1080)])?.index, 1)
        XCTAssertNil(CallVideoCapture.choose([]).map(\.index))
    }

    /// The build 716 crash: a back camera lists its 1280×720 formats, slow-motion ones last, and a
    /// slow-motion format cannot run at 30. Asked to, AVFoundation raises on WebRTC's capture
    /// queue and the app dies.
    /// Mutation: drop `canRun` from the filter — the 240 fps format is picked, at 30.
    func testASlowMotionTwinIsNeverPicked() throws {
        // The only 1280×720 is the slow-motion one; the largest format that can run is smaller.
        let formats = [
            format(640, 480, [1...30]),
            format(1280, 720, [240...240]),
        ]
        let pick = try XCTUnwrap(CallVideoCapture.choose(formats))
        XCTAssertEqual(pick.index, 0)
        XCTAssertTrue(formats[pick.index].rateRanges.contains { $0.contains(Double(pick.fps)) })
    }

    /// Of equals, the ordinary format over the faster one, and the capturer's pixel format over a
    /// converted one. Mutation: drop the tie-breaks — `min(by:)` returns whichever came first.
    func testOfEqualsTheOrdinaryPreferredFormatWins() {
        XCTAssertEqual(CallVideoCapture.choose([format(1280, 720, [1...60]), format(1280, 720, [1...30])])?.index, 1)
        XCTAssertEqual(CallVideoCapture.choose([format(1280, 720, preferred: false), format(1280, 720)])?.index, 1)
    }

    func testTheFrameRateIsCappedAt30() {
        XCTAssertEqual(CallVideoCapture.choose([format(1280, 720, [1...60])])?.fps, 30)
        XCTAssertEqual(CallVideoCapture.choose([format(1280, 720, [1...24])])?.fps, 24)
    }
}

// MARK: - The negotiated video section

#if os(iOS) && canImport(WebRTC)
/// Real peer connections, no network: the offer and answer are read as text. This is the part a
/// later WebRTC update or a constraint edit can break without any other test noticing.
@MainActor
final class CallVideoNegotiationTests: XCTestCase {

    private func videoSection(of sdp: String) -> String? {
        guard let start = sdp.range(of: "m=video") else { return nil }
        let rest = sdp[start.lowerBound...]
        let end = rest.dropFirst().range(of: "\r\nm=")?.lowerBound ?? rest.endIndex
        return String(rest[..<end])
    }

    /// Mutation: add the transceiver only when the call starts with the camera — turning it on
    /// mid-call would need an offer.
    /// Mutation: put `"OfferToReceiveVideo": "false"` back — the section goes out `sendonly`.
    func testEveryCallOffersVideoBothWays() async throws {
        let caller = try WebRTCSession(loopbackRole: .caller, video: true)
        defer { caller.close() }
        XCTAssertTrue(caller.canSendVideo)
        let offer = try await caller.createOffer()
        let video = try XCTUnwrap(videoSection(of: offer), "no video section in the offer")
        XCTAssertTrue(video.contains("a=sendrecv"), video)
    }

    /// Mutation: drop `adoptOfferedVideo()` — the callee answers `recvonly` and can never send.
    func testTheCalleeTakesUpTheOfferedVideo() async throws {
        let caller = try WebRTCSession(loopbackRole: .caller, video: true)
        let callee = try WebRTCSession(loopbackRole: .callee, video: true)
        defer { caller.close(); callee.close() }
        XCTAssertFalse(callee.canSendVideo, "nothing to take up before the offer")

        try await callee.setRemoteOffer(sdp: caller.createOffer())
        XCTAssertTrue(callee.canSendVideo)
        let answer = try await callee.createAnswer()
        let video = try XCTUnwrap(videoSection(of: answer))
        XCTAssertTrue(video.contains("a=sendrecv"), video)
        XCTAssertEqual(answer.components(separatedBy: "m=video").count - 1, 1, "one video section, not two")
    }

    /// An audio-only caller — Android today, or this app with video off — gets an audio-only
    /// answer, and the callee has no camera to offer.
    func testAnAudioOnlyOfferStaysAudioOnly() async throws {
        let caller = try WebRTCSession(loopbackRole: .caller, video: false)
        let callee = try WebRTCSession(loopbackRole: .callee, video: true)
        defer { caller.close(); callee.close() }

        let offer = try await caller.createOffer()
        XCTAssertNil(videoSection(of: offer))
        try await callee.setRemoteOffer(sdp: offer)
        XCTAssertFalse(callee.canSendVideo)
        let answer = try await callee.createAnswer()
        XCTAssertNil(videoSection(of: answer))
    }

    /// A callee with video off still answers a video offer — receiving only, as every build
    /// before this one did — so a call from a video-capable build connects.
    func testAVideoOfferToAnAudioOnlyCalleeIsAnsweredWithoutSending() async throws {
        let caller = try WebRTCSession(loopbackRole: .caller, video: true)
        let callee = try WebRTCSession(loopbackRole: .callee, video: false)
        defer { caller.close(); callee.close() }

        try await callee.setRemoteOffer(sdp: caller.createOffer())
        XCTAssertFalse(callee.canSendVideo)
        let answer = try await callee.createAnswer()
        XCTAssertTrue(answer.contains("m=audio"))
        if let video = videoSection(of: answer) {
            XCTAssertFalse(video.contains("a=sendrecv"), video)
        }
    }
}
#endif
