//
//  MediaServiceClient.swift
//  Construct Messenger
//
//  gRPC MediaService client — replaces MediaAPI for media upload/download
//

import Foundation
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
import GRPCCore
import GRPCNIOTransportHTTP2TransportServices


final class MediaServiceClient: Sendable {
    static let shared = MediaServiceClient()

    private init() {}

    // MARK: - Models

    struct UploadedMedia: Codable, Sendable {
        let mediaId: String
        let mediaUrl: String
        let encryptionKey: Data
        /// Size of the encrypted payload in bytes (the data itself is not retained after upload).
        let encryptedSize: Int
        let hash: String
        let mimeType: String
    }
}

extension MediaServiceClient {



    // MARK: - Download Media (server streaming)

    /// - Parameter onProgress: called with cumulative bytes received as chunks arrive,
    ///   for real download progress UI. The caller knows the expected total (the
    ///   descriptor's encrypted `size`) and converts to a fraction.
    nonisolated func downloadEncryptedFile(
        mediaId: String,
        onProgress: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> Data {
        // No time limit in all, only on silence (`TransferSilence`).
        //
        // On media's channel with no token (as Android's `publicMedia`): the
        // server serves `DownloadMedia` to anyone holding the id, and over the signed-in
        // channel every download named the account and device that fetched it — who
        // received whose attachment. Avatars come through here too.
        try await GRPCChannelManager.shared.performSealedRPC(lane: .media) { grpcClient in
            try await TransferSilence.ends(replaced: { !GRPCChannelManager.shared.mediaHolds(grpcClient) }) { moved in
                let client = Shared_Proto_Services_V1_MediaService.Client(wrapping: grpcClient)

                var request = Shared_Proto_Services_V1_DownloadMediaRequest()
                request.mediaID = mediaId

                let data: Data = try await client.downloadMedia(
                    request: .init(message: request),
                    onResponse: { (response: StreamingClientResponse<Shared_Proto_Services_V1_DownloadMediaResponse>) async throws -> Data in
                        let contents: StreamingClientResponse<Shared_Proto_Services_V1_DownloadMediaResponse>.Contents
                        switch response.accepted {
                        case .success(let c):
                            contents = c
                        case .failure(let error):
                            throw error
                        }

                        var assembled = Data()
                        for try await part in contents.bodyParts {
                            switch part {
                            case .message(let chunk):
                                assembled.append(chunk.chunk)
                                moved()
                                onProgress?(Int64(assembled.count))
                            case .trailingMetadata:
                                break
                            }
                        }
                        return assembled
                    }
                )

                return data
            }
        }
    }


    // MARK: - High-Level: Upload Data

    /// - Parameter onProgress: called with cumulative upload fraction (0.0…1.0) as chunks
    ///   are written to the stream, for real send-progress UI. Best-effort; may be called
    ///   from a background task, so marshal to the main actor in the handler if updating UI.
    func uploadData(
        _ data: Data,
        mimeType: String = "application/octet-stream",
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> UploadedMedia {
        // The core pads and seals each live attempt. A persisted upload can instead pass those
        // same sealed bytes straight to the transport without reading or resealing plaintext.
        let sealed = try sealMedia(plaintext: data)
        let hashHex = sealed.sha256.map { String(format: "%02x", $0) }.joined()
        let uploaded = try await uploadEncryptedFile(sealed.blob, sha256Hex: hashHex, onProgress: onProgress)
        return UploadedMedia(
            mediaId: uploaded.mediaId,
            mediaUrl: uploaded.mediaURL,
            encryptionKey: sealed.key,
            encryptedSize: sealed.blob.count,
            hash: hashHex,
            mimeType: mimeType
        )
    }

    /// Mints a token and sends one complete ciphertext on the same connection. No content key
    /// or MIME type is needed, and `sha256Hex` is the core's digest of this exact ciphertext.
    func uploadEncryptedFile(
        _ ciphertext: Data,
        sha256Hex: String,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> (mediaId: String, mediaURL: String) {
        // No time limit in all, only on silence (`TransferSilence`).
        try await GRPCChannelManager.shared.performRPC(lane: .media) { grpcClient in
            try await TransferSilence.ends(replaced: { !GRPCChannelManager.shared.mediaHolds(grpcClient) }) { moved in
                let client = Shared_Proto_Services_V1_MediaService.Client(wrapping: grpcClient)
                let began = ContinuousClock.now

                var tokenRequest = Shared_Proto_Services_V1_GenerateUploadTokenRequest()
                tokenRequest.expectedSize = Int64(ciphertext.count)
                // `contentType` left unset on purpose: the server stores an opaque blob and never
                // read it, and a MIME type beside a padded size would name what the padding hides.
                let tokenResponse = try await client.generateUploadToken(
                    request: .init(message: tokenRequest)
                )
                let uploadToken = tokenResponse.uploadToken
                GRPCChannelManager.shared.noteUploadAnswer(on: grpcClient)
                moved()
                // Which of the three a slow upload stood in — no answer at all, the bytes, or the
                // server's last word — could not be told from the log of 2026-12-30.
                Log.debug("Upload token after \(began.duration(to: .now))", category: "MediaManager")

                let chunkSize = 64 * 1024
                let totalBytes = ciphertext.count
                let totalChunks = (totalBytes + chunkSize - 1) / chunkSize

                let uploadRequest = StreamingClientRequest<Shared_Proto_Services_V1_UploadMediaRequest>(
                    metadata: [],
                    producer: { writer in
                        for i in 0..<totalChunks {
                            let start = i * chunkSize
                            let end = min(start + chunkSize, totalBytes)
                            var req = Shared_Proto_Services_V1_UploadMediaRequest()
                            req.uploadToken = uploadToken
                            req.chunk = ciphertext.subdata(in: start..<end)
                            req.chunkNumber = Int32(i)
                            req.isLast = (i == totalChunks - 1)
                            req.totalSize = Int64(totalBytes)
                            req.fileHash = sha256Hex
                            try await writer.writePaced(req)
                            moved()
                            if let onProgress, totalBytes > 0 {
                                // Cap streamed-bytes fraction at 0.95 — the final 5% covers the
                                // server's assemble + ack round-trip after the last chunk.
                                onProgress(min(0.95, Double(end) / Double(totalBytes)))
                            }
                        }
                        Log.debug("Upload bytes handed over after \(began.duration(to: .now))", category: "MediaManager")
                    }
                )

                let uploadResponse: Shared_Proto_Services_V1_UploadMediaResponse =
                    try await client.uploadMedia(request: uploadRequest)
                return (uploadResponse.mediaID, uploadResponse.downloadURL)
            }
        }
    }
}
