//
//  VideoNoteJoin.swift
//  Construct Messenger
//
//  A video note's segments as one file. Copied as they are when they all lie the same way; a note
//  of both cameras does not — the front one is recorded as a mirror, which is the track's
//  transform, and a track has one transform for its whole length. That one is rendered, each
//  segment turned its own way.
//

#if os(iOS)
import AVFoundation

enum VideoNoteJoin {
    /// Where one segment starts in the joined file, and how its picture lies.
    private struct Piece {
        let start: CMTime
        let size: CGSize
        let transform: CGAffineTransform
    }

    static func join(_ segments: [URL]) async throws -> URL {
        let composition = AVMutableComposition()
        guard let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw VideoNoteRecorder.RecorderError.configurationFailed }
        // Made by the first segment with sound: an encode refuses a track with nothing in it.
        var audio: AVMutableCompositionTrack?
        var cursor = CMTime.zero
        var pieces: [Piece] = []
        for url in segments {
            let asset = AVURLAsset(url: url)
            let duration = try await asset.load(.duration)
            guard duration > .zero else { continue }
            let range = CMTimeRange(start: .zero, duration: duration)
            if let v = try await asset.loadTracks(withMediaType: .video).first {
                try video.insertTimeRange(range, of: v, at: cursor)
                let (size, transform) = try await v.load(.naturalSize, .preferredTransform)
                pieces.append(Piece(start: cursor, size: size, transform: transform))
            }
            if let a = try await asset.loadTracks(withMediaType: .audio).first {
                audio = audio ?? composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                try audio?.insertTimeRange(range, of: a, at: cursor)
            }
            cursor = cursor + duration
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("note-\(UUID().uuidString)").appendingPathExtension("mov")
        let export: AVAssetExportSession?
        if let first = pieces.first, pieces.contains(where: { $0.transform != first.transform || $0.size != first.size }) {
            export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHEVC1920x1080)
                ?? AVAssetExportSession(asset: composition, presetName: AVAssetExportPreset1920x1080)
            export?.videoComposition = turning(pieces, on: video, duration: cursor)
        } else {
            video.preferredTransform = pieces.first?.transform ?? .identity
            export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)
        }
        guard let export else { throw VideoNoteRecorder.RecorderError.configurationFailed }
        try await export.export(to: url, as: .mov)
        return url
    }

    /// Each segment turned upright its own way, on a canvas the shape of the first.
    private static func turning(_ pieces: [Piece], on track: AVCompositionTrack, duration: CMTime) -> AVVideoComposition {
        let composition = AVMutableVideoComposition()
        let canvas = upright(pieces[0].size, pieces[0].transform).size
        composition.renderSize = canvas
        composition.frameDuration = CMTime(value: 1, timescale: 30)
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        for piece in pieces {
            layer.setTransform(placement(of: piece.size, transform: piece.transform, on: canvas), at: piece.start)
        }
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        instruction.layerInstructions = [layer]
        composition.instructions = [instruction]
        return composition
    }

    /// The transform that turns a picture of `size` upright and fills `canvas` with its middle.
    static func placement(of size: CGSize, transform: CGAffineTransform, on canvas: CGSize) -> CGAffineTransform {
        let placed = upright(size, transform)
        let scale = max(canvas.width / placed.width, canvas.height / placed.height)
        return transform
            .concatenating(CGAffineTransform(translationX: -placed.midX, y: -placed.midY))
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: canvas.width / 2, y: canvas.height / 2))
    }

    private static func upright(_ size: CGSize, _ transform: CGAffineTransform) -> CGRect {
        CGRect(origin: .zero, size: size).applying(transform)
    }
}
#endif
