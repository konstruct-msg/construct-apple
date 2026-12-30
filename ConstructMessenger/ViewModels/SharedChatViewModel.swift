//
//  SharedChatViewModel.swift
//  Construct Messenger
//
//  A contact's card → hand the chat over, or receive it (`SharedChat`). Leaving the screen ends the
//  transfer: what has arrived stays, and another one adds the rest.
//

import Foundation

@MainActor
@Observable
final class SharedChatViewModel {
    enum Step: Equatable {
        case preparing
        /// Giving: how much there is, and the way to the camera.
        case ready(SharedChatSize)
        /// The other device is not here yet; `isLong`: say what is needed.
        case waiting(isLong: Bool)
        /// Taking: what the contact offers, and nothing of it is written yet.
        case asked(SharedChatOffer)
        /// Giving: the other person reads that. No message was sent yet.
        case awaitingAnswer
        case running
        case given(HistoryExportSummary)
        case taken(HistoryImportSummary)
        /// Giving: they do not take it.
        case declined
        /// Taking: we do not, and there is nothing left to do here.
        case refused
        case failed(SharedChatFailure, partly: Bool)
    }

    typealias LocalNetworkReport = @MainActor @Sendable (_ denied: Bool) -> Void

    /// The local network, the directory and this device; a test brings its own.
    struct World {
        var device: @MainActor () throws -> HistoryCoreTransfer.Device
        var listed: @Sendable (_ account: String) async throws -> [DeviceBundleData]
        var offer: @MainActor (_ name: String, @escaping LocalNetworkReport) throws -> HistoryNearbyChannel.Place
        var connect: @MainActor (_ name: String, @escaping LocalNetworkReport) async throws -> HistoryByteTransport

        static func current() -> World {
            let channel = HistoryNearbyChannel()
            return World(
                device: { try .current() },
                listed: { try await KeyServiceClient.shared.getPreKeyBundles(userId: $0, consumeOneTimePrekey: false) },
                offer: { try channel.place(named: $0, onLocalNetwork: $1) },
                connect: { try await channel.connect(instanceName: $0, onLocalNetwork: $1) }
            )
        }
    }

    let contact: String
    /// We kept the chat and hand it over; otherwise we lost our account and take it.
    let isGiving: Bool

    private(set) var step: Step = .preparing
    /// Messages moved so far, and the media's bytes once there are any.
    private(set) var messagesMoved: UInt64 = 0
    private(set) var progress: HistoryTransferProgress?
    /// Taking: our code, for them to scan. One for as long as the screen is open: they may have
    /// scanned it already when a connection breaks.
    private(set) var code: String?
    /// What was scanned is not a code of this kind.
    private(set) var isNotACode = false
    private(set) var localNetworkDenied = false
    var withMedia = false
    /// The camera is open.
    var isScanning = false

    @ObservationIgnored private let world: World
    @ObservationIgnored private var size: SharedChatSize?
    /// The code read off their screen: a transfer that broke starts over without another scan.
    @ObservationIgnored private var theirs: TakeChatCode?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var patience: Task<Void, Never>?
    @ObservationIgnored private var question: NearbyWait.Answer<Bool>?

    init(contact: String, isGiving: Bool, world: World = .current()) {
        self.contact = contact
        self.isGiving = isGiving
        self.world = world
    }

    // MARK: - What the person does

    func start() {
        guard step == .preparing, work == nil else { return }
        if isGiving { measure() } else { take() }
    }

    /// What the camera read.
    func read(_ text: String) {
        isScanning = false
        guard case .ready = step else { return }
        theirs = readTakeChatQr(text: text)
        isNotACode = theirs == nil
        if let theirs { give(to: theirs) }
    }

    /// Their word on what `Step.asked` shows.
    func answer(takes: Bool) {
        question?.yield(takes)
    }

    /// After a break. A code that is not theirs is scanned again; any other is still good on both sides.
    func again() {
        guard case .failed(let failure, _) = step else { return }
        if !isGiving {
            take()
        } else if let theirs, failure != .notTheirCode {
            give(to: theirs)
        } else {
            measure()
        }
    }

    /// Giving goes back to its start; taking has nothing to go back to but the card.
    func cancel() {
        leave()
        if let size { step = .ready(size) }
    }

    func leave() {
        work?.cancel()
        work = nil
        patience?.cancel()
    }

    // MARK: - The work

    private func measure() {
        step = .preparing
        run { [self] in
            let device = try world.device()
            size = try await SharedChat.size(for: contact, on: device)
            guard let size else { throw HistoryExportError.NothingToShare }
            return .ready(size)
        }
    }

    private func give(to code: TakeChatCode) {
        waitForThem()
        run { [self] in
            let device = try world.device()
            // Made before the wait: a code that is not theirs is refused now, not when it connects.
            let export = try await SharedChat.export(
                for: contact, withMedia: withMedia, code: code, listed: try await world.listed(contact), on: device
            )
            let place = try world.offer(SharedChat.placeName(receiver: contact, device: code.deviceId), localNetwork)
            defer { place.close() }
            let sent = try await HistoryCoreTransfer.send(
                export, to: place.next,
                asking: { await self.show(.awaitingAnswer) },
                progress: { await self.moved($0.messages, bytes: $0.mediaBytesSent, of: $0.mediaBytesTotal) }
            )
            Log.info("shared_chat given messages=\(sent?.messages ?? 0) media=\(sent?.media ?? 0) taken=\(sent != nil)", category: "HistorySync")
            return sent.map(Step.given) ?? .declined
        }
    }

    private func take() {
        waitForThem()
        run { [self] in
            let device = try world.device()
            let code = try self.code ?? device.core.takeChatQr()
            self.code = code
            let transport = try await world.connect(
                SharedChat.placeName(receiver: device.account, device: device.deviceId), localNetwork
            )
            defer { transport.close() }
            let transfer = try SharedChat.import(from: contact, code: code, on: device)
            let listed = world.listed, contact = contact
            do {
                let got = try await HistoryCoreTransfer.receive(
                    into: transfer, over: transport,
                    account: { PeerDeviceVetting.offered(try await listed(contact)) },
                    consent: { try await self.ask($0) },
                    progress: { await self.moved($0.messagesAdded + $0.messagesKept, bytes: $0.mediaBytesReceived, of: $0.mediaBytesTotal) }
                )
                await HistoryCoreTransfer.settle(transfer.summary().chats, on: device)
                Log.info("shared_chat taken messages=\(got?.messagesAdded ?? 0) kept=\(got?.messagesKept ?? 0) media=\(got?.mediaAdded ?? 0) refused=\(got?.mediaRefused ?? 0) accepted=\(got != nil)", category: "HistorySync")
                return got.map(Step.taken) ?? .refused
            } catch {
                let arrived = transfer.summary()
                await HistoryCoreTransfer.settle(arrived.chats, on: device)
                throw arrived.messagesAdded > 0 ? Partly(reason: error) : error
            }
        }
    }

    /// Some of the messages are here already.
    private struct Partly: Error {
        let reason: any Error
    }

    /// One piece of work at a time, from now to the step it ends with. iOS does not suspend the app
    /// under it at once when the person looks at something else.
    private func run(_ body: @escaping @MainActor () async throws -> Step) {
        work?.cancel()
        work = Task {
            let end: Step
            do {
                end = try await BackgroundAssertion.run("shared-chat", body)
            } catch {
                guard !Task.isCancelled else { return }
                let reason = (error as? Partly)?.reason ?? error
                Log.error("shared_chat stopped giving=\(isGiving) step=\(Self.name(step)): \(reason)", category: "HistorySync")
                end = .failed(.of(reason, giving: isGiving), partly: error is Partly)
            }
            guard !Task.isCancelled else { return }
            step = end
        }
    }

    private func waitForThem() {
        isNotACode = false
        progress = nil
        messagesMoved = 0
        step = .waiting(isLong: false)
        patience?.cancel()
        patience = Task {
            try? await Task.sleep(for: NetworkTiming.HistoryNearby.notSeen)
            if !Task.isCancelled, step == .waiting(isLong: false) { step = .waiting(isLong: true) }
        }
    }

    private var localNetwork: LocalNetworkReport {
        { [weak self] denied in self?.localNetworkDenied = denied }
    }

    private func ask(_ offer: SharedChatOffer) async throws -> Bool {
        show(.asked(offer))
        defer { question = nil }
        let takes = try await NearbyWait.first { question = $0 }
        if takes { show(.running) }
        return takes
    }

    private func show(_ next: Step) {
        guard !Task.isCancelled else { return }
        step = next
    }

    /// The screen moves by whole percents, not by each piece of a file.
    private func moved(_ messages: UInt64, bytes: UInt64, of total: UInt64) {
        guard !Task.isCancelled else { return }
        if step != .running { step = .running }
        if messagesMoved != messages { messagesMoved = messages }
        guard total > 0 else { return }
        var now = progress ?? HistoryTransferProgress(totalBytes: total, startedAt: Date())
        guard progress == nil || bytes >= total || bytes - now.doneBytes >= max(total / 100, 1) else { return }
        now.doneBytes = min(bytes, total)
        if progress != now { progress = now }
    }

    /// For the log: the step without what it carries.
    private static func name(_ step: Step) -> String {
        String(String(describing: step).prefix { $0 != "(" })
    }
}
