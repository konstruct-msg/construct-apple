//
//  QRScanRouter.swift
//  Construct Messenger
//
//  Where a scanned string goes. Extracted from `QRScannerView` because the decision
//  was a chain of `if` branches inside a SwiftUI view, with nothing asserting it —
//  and a whole category of code was missing from it for as long as vouchers existed.
//
//  A `konstruct://veil-config?d=…` QR matched none of the invite prefixes and is not
//  base64-like (it contains `://`), so it fell through to the error branch and was
//  reported as "scan a Konstruct contact code". `onCodeScanned` was never called, so
//  no call site could have handled it — including the two whose only job is to.
//  A bare capability failed differently and just as silently: `isBase64Like` accepted
//  it and rewrote it as `konstruct://add?invite=…`, which the config importer then
//  read as malformed.
//
//  The scanner is shared by contact, device-link, settings and onboarding screens, so
//  it must not interpret what it lets through — it decides only *whether* a payload is
//  recognisable, and hands the string to the parent verbatim.
//

import Foundation

enum QRScanRoute: Equatable {
    /// Hand this payload to the parent's `onCodeScanned`.
    case deliver(String)
    /// Nothing here we recognise.
    case invalid
}

enum QRScanRouter {

    /// Shortest string still worth treating as a bare invite payload. Lives here, not
    /// in the view: the view is iOS-only and this decision is not.
    static let minBase64Length = 40

    /// A decoded QR, as the camera, the clipboard or a picture gave it, to where it goes.
    /// Every source calls this and nothing else (vault todo 376): a code read from a file is
    /// not parsed a second way.
    static func resolve(scanned code: String) -> QRScanRoute {
        // Compact binary invite in QR byte mode (AVFoundation may surface as Latin-1 string).
        if let binary = InviteBinaryCodec.dataFromLatin1QRString(code),
           (try? inviteDecode(data: binary)) != nil {
            return .deliver("konstruct://add?invite=\(InviteBinaryCodec.base64URLEncode(binary))")
        }
        return route(normalize(code))
    }

    /// Of the codes found in one picture, the one to act on: the first this router delivers,
    /// else the first at all — so a picture whose only code is foreign says "not a Konstruct
    /// code", and only a picture with no code says there is none. Nil for no code.
    static func pick(_ codes: [String]) -> String? {
        codes.first { if case .deliver = resolve(scanned: $0) { true } else { false } } ?? codes.first
    }

    static func normalize(_ code: String) -> String {
        var value = code.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("https://https://") {
            value = value.replacingOccurrences(of: "https://https://", with: "https://")
        } else if value.hasPrefix("http://https://") {
            value = value.replacingOccurrences(of: "http://https://", with: "https://")
        }
        if value.hasPrefix("konstruct.cc/") { value = "https://\(value)" }
        return value
    }

    static func route(_ normalized: String) -> QRScanRoute {
        // veil-front access config. Delivered verbatim: it is not an invite, and
        // wrapping it as one is what broke it before.
        if let url = URL(string: normalized), DeepLinkHandler.veilConfigBlob(from: url) != nil {
            return .deliver(normalized)
        }

        let lower = normalized.lowercased()
        // Signed dynamic invites + device-link QR only (legacy /c/ is rejected by LinkParser).
        if lower.hasPrefix("https://konstruct.cc/add") ||
           lower.hasPrefix("https://web.konstruct.cc/add") ||
           lower.hasPrefix(InviteConfig.qrCodePrefixScheme) ||
           // Device link flows (Settings → Link Replica, onboarding join-request from Desktop)
           lower.hasPrefix("konstruct://link") ||
           // Another device of the account, shown to be known by this one (`DeviceCodeCheck`)
           lower.hasPrefix("konstruct://check?") ||
           // A contact's new account, taking the chat its owner lost (`SharedChat`)
           lower.hasPrefix("konstruct://take-chat?") {
            return .deliver(normalized)
        }
        if isBase64Like(normalized) {
            return .deliver("konstruct://add?invite=\(normalized)")
        }
        return .invalid
    }

    static func isBase64Like(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= minBase64Length else { return false }
        let allowed = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=_-"
        )
        return trimmed.rangeOfCharacter(from: allowed.inverted) == nil
    }
}
