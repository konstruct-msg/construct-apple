//
//  HistoryCoreTransfer.swift
//  Construct Messenger
//
//  A transfer the core runs whole (`HistoryExport`, `HistoryImport`): it reads and writes the store
//  and the media files, and decides whom to believe. This moves its bytes over a connection and puts
//  its question to the person. Today it carries a chat a contact hands over (`SharedChat`).
//

import Foundation

enum HistoryCoreTransfer {

    /// Off the main actor: the core reads the store and seals files on the caller's thread.
    ///
    /// `next` is the next connection somebody opens to us; the core's opening goes to each until one
    /// answers. `asking` runs once the other person is shown what is offered, `progress` from their
    /// yes on. nil: they closed the connection instead, which is a no.
    @concurrent
    static func send(
        _ export: HistoryExport,
        to next: @Sendable () async throws -> HistoryByteTransport,
        asking: @Sendable () async -> Void,
        progress: @Sendable (HistoryExportSummary) async -> Void
    ) async throws -> HistoryExportSummary? {
        var opening = Data()
        var answered: HistoryByteTransport?
        var isTaken = false
        defer { answered?.close() }
        while true {
            try Task.checkCancellation()
            switch try export.next() {
            case .write(let data):
                guard let answered else {
                    opening.append(data)
                    continue
                }
                if !data.isEmpty { try await answered.send(data) }
                if isTaken { await progress(export.summary()) }
            case .awaitReply:
                let (transport, reply) = try await HistoryNearbyChannel.answer(to: opening, from: next)
                answered = transport
                try export.acceptReply(reply: reply)
            case .awaitConsent:
                guard let answered else { throw NearbyTransferError.malformedFrame }
                await asking()
                guard let consent = try await consent(over: answered) else { return nil }
                try export.acceptConsent(consent: consent)
                isTaken = true
                await progress(export.summary())
            case .needMedia:
                // iOS keeps no file where the core cannot read it, so it names none to ask for.
                try export.supplyMedia(bytes: nil)
            case .done:
                return export.summary()
            }
        }
    }

    /// The other person's yes; nil when their device closed the connection.
    private static func consent(over transport: HistoryByteTransport) async throws -> Data? {
        do {
            return try await transport.receiveExact(Int(historyConsentLen()), within: NetworkTiming.HistoryNearby.person)
        } catch NearbyTransferError.connectionClosed, HistoryByteTransportError.closed {
            return nil
        }
    }

    /// `account`: every device the directory lists for the sender. `consent`: whether the person
    /// takes what is offered; nothing is written before. nil: they did not.
    ///
    /// Stopped halfway, cancelled included, the core is told the input is over: the half of a file it
    /// was writing goes, whole messages stay, and another transfer adds the rest.
    @concurrent
    static func receive(
        into transfer: HistoryImport,
        over transport: HistoryByteTransport,
        account: @Sendable () async throws -> [OfferedPeerDevice],
        consent: @Sendable (SharedChatOffer) async throws -> Bool,
        progress: @Sendable (HistoryImportSummary) async -> Void
    ) async throws -> HistoryImportSummary? {
        do {
            while true {
                try Task.checkCancellation()
                let need = Int(try transfer.need())
                let data = need > 0 ? try await transport.receiveExact(need) : Data()
                switch try transfer.feed(data: data) {
                case .needMore:
                    await progress(transfer.summary())
                case .awaitKeys:
                    if let reply = try transfer.acceptSender(account: try await account()) {
                        try await transport.send(reply)
                    }
                case .awaitConsent:
                    guard let offer = transfer.offer() else { throw NearbyTransferError.malformedFrame }
                    guard try await consent(offer) else {
                        // To the core a no is a transfer cut short; here it is an answer.
                        _ = try? transfer.endOfInput()
                        return nil
                    }
                    try await transport.send(try transfer.consent())
                case .skipped:
                    _ = try transfer.endOfInput()
                    return nil
                case .done:
                    return try transfer.endOfInput()
                }
            }
        } catch {
            _ = try? transfer.endOfInput()
            throw error
        }
    }
}
