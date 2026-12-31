//
//  InviteBinaryCodec.swift
//  Construct Messenger
//
//  Text-boundary helpers around invite bytes. The invite format itself (CIv1, its checks, its
//  signature) is the core's since 0.88 (`inviteDecode`, `inviteParse`, `inviteText`…).
//

import Foundation

enum InviteBinaryCodec {
    static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    static func data(hex: String) -> Data? {
        let hex = hex.lowercased()
        guard hex.count % 2 == 0, !hex.isEmpty else { return nil }
        var data = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }

    /// base64url without padding (RFC 4648 §5): what a QR shows as text and a link carries.
    static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Recover raw QR byte-mode payload when AVFoundation exposes it as a Latin-1 string.
    static func dataFromLatin1QRString(_ string: String) -> Data? {
        var bytes = [UInt8]()
        bytes.reserveCapacity(string.unicodeScalars.count)
        for scalar in string.unicodeScalars {
            guard scalar.value <= 0xFF else { return nil }
            bytes.append(UInt8(scalar.value))
        }
        return Data(bytes)
    }
}
