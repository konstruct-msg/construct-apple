//
//  VeilFrontExternalDialer.swift
//  Construct Messenger
//
//  Host-terminated TLS path for veil-front (review §3.1 variant A).
//
//  Why this exists: the Rust client dials the front with rustls carrying a
//  "Chrome131" profile, which is a unique, cheap-to-fingerprint ClientHello — no
//  GREASE, no compress_certificate/status_request/SCT (see construct-veil
//  tls_fingerprint.rs). A phase-0 spike confirmed Network.framework emits the
//  native Apple hello with all of those (cipher 0x4a4a GREASE, ext 27/5/18…), so
//  moving TLS termination here swaps our unique fingerprint for the generic Apple
//  stack (URLSession et al.) — a large anonymity set.
//
//  How it works (persistent-listener form): WE own the stable local gRPC
//  listener. `start()` binds 127.0.0.1:0 once and returns that port for the life
//  of the VEIL session. For every accepted local gRPC connection we dial a FRESH
//  native NWConnection to the relay (native hello, SPKI-pinned), derive the TLS
//  exporter Rust binds AUTH to, and hand Rust that ONE (local socket, decrypted
//  relay duplex) pair via `veil_front_ferry_fd`. Rust runs the veil-front framing
//  (AUTH bound to the exporter, DATA/CHAFF codec) over the plaintext.
//
//  Why not let Rust own the listener: one relay duplex authenticates once and
//  carries exactly one tunnel, so a Rust-side listener could serve only ONE gRPC
//  connection before the port died — every reconnect then forced a fresh port +
//  proxy restart (the startup flap). Keeping the listener here lets the port
//  outlive any single gRPC connection; a reconnect is just the next accept.
//
//  The spike proved the two fiddly halves: SPKI pinning here
//  (the SPKI of the leaf hashes to the pin)
//  and that one NWConnection send() maps to one TLS record (so record-size
//  control survives via one-frame-per-send on the Rust side).
//
//  Not wired on by default — VeilProxy chooses this path only behind
//  `VeilProxyStore.veilFrontNativeTLS`; the rustls coordinator stays the default
//  and the only path on platforms without Network.framework.
//

import Foundation
// DispatchWorkItem is documented thread-safe (cancel() may be called from any thread).
@preconcurrency import Dispatch
import Network
import Security
import CryptoKit
import os

/// Owns the host-terminated veil-front session: one stable local gRPC listener
/// plus one native NWConnection per accepted connection. Retain the instance for
/// the life of the tunnel; `stop()` (or deinit) closes the listener and tears down
/// every active connection, which EOFs each Rust ferry.
///
/// `@unchecked Sendable`: every mutable field is guarded by `lock`; the inputs are `let`.
/// The instance crosses into `acceptQueue` and per-connection callbacks by design.
final class VeilFrontExternalDialer: @unchecked Sendable {

    enum DialError: Error, CustomStringConvertible {
        case invalidExporter
        case pinMismatch
        case handshakeFailed(String)
        case listenFailed(Int32)
        case socketpairFailed(Int32)
        case ffiFailed(Int32)
        case stopped

        var description: String {
            switch self {
            case .invalidExporter:         return "TLS exporter unavailable or wrong length"
            case .pinMismatch:             return "leaf SPKI did not match the pin"
            case .handshakeFailed(let m):  return "TLS handshake failed: \(m)"
            case .listenFailed(let e):     return "local listener setup failed: errno \(e)"
            case .socketpairFailed(let e): return "socketpair() failed: errno \(e)"
            case .ffiFailed(let rc):       return "veil_front_ferry_fd returned \(rc)"
            case .stopped:                 return "dialer stopped during start"
            }
        }
    }

    /// A handshaken, pin-verified native connection plus the exporter Rust binds
    /// AUTH to for it.
    struct Prepared: Sendable {
        let conn: NWConnection
        let exporter: Data
    }

    // Manager state.
    private let acceptQueue = DispatchQueue(label: "veil.front.external.accept", qos: .userInitiated)
    private let lock = NSLock()               // guards listenFD / sessions / stopped
    private var listenFD: Int32 = -1
    private var stopped = false
    private var sessions: [ObjectIdentifier: Session] = [:]  // active per-connection ferries

    // Inputs.
    private let host: String
    private let port: UInt16
    private let sni: String
    private let pinnedSpkiHex: String
    private let capabilityV2B64: String
    private let veilSkHex: String
    private let ticketB64: String
    /// Told after each handshake that got as far as the front's key: whether it was the pinned one.
    private let met: @Sendable (_ itsKey: Bool) -> Void

    /// - Parameters mirror `VeilRelay`: `host:port` split out, `sni` = tlsServerName,
    ///   `pinnedSpkiHex` = pinnedSpki, and the AUTH material (v3 capability+sk, or v2 ticket).
    init(host: String, port: UInt16, sni: String, pinnedSpkiHex: String,
         capabilityV2B64: String, veilSkHex: String, ticketB64: String,
         met: @escaping @Sendable (_ itsKey: Bool) -> Void = { _ in }) {
        self.host = host
        self.port = port
        self.sni = sni
        self.pinnedSpkiHex = pinnedSpkiHex
        self.capabilityV2B64 = capabilityV2B64
        self.veilSkHex = veilSkHex
        self.ticketB64 = ticketB64
        self.met = met
    }

    deinit { stop() }

    /// Binds the stable local gRPC listener and returns its port. `prepared` is the connection
    /// that showed the front reachable and its key the pinned one; it serves the first gRPC
    /// connection. Throws `DialError` on any failure, everything left torn down.
    func startListening(first prepared: Prepared) throws -> UInt16 {
        // This port outlives any single gRPC connection — each later accept dials its own
        // fresh NWConnection.
        let bound: (fd: Int32, port: UInt16)
        do {
            bound = try Self.bindLoopbackListener()
        } catch {
            prepared.conn.cancel()
            throw error
        }

        guard adoptListener(bound.fd) else {
            prepared.conn.cancel()
            close(bound.fd)
            throw DialError.stopped
        }

        // Serve the validated connection as the first accepted, then loop.
        acceptQueue.async { [weak self] in self?.runAcceptLoop(first: prepared) }
        return bound.port
    }

    /// Publishes the bound listener fd unless `stop()` already ran. Kept synchronous
    /// so the lock is never held across a suspension.
    private func adoptListener(_ fd: Int32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if stopped { return false }
        listenFD = fd
        return true
    }

    /// Closes the listener (which unblocks the accept loop) and tears down every
    /// active connection. Idempotent and synchronous.
    func stop() {
        lock.lock()
        if stopped { lock.unlock(); return }
        stopped = true
        let fd = listenFD
        listenFD = -1
        let active = Array(sessions.values)
        sessions.removeAll()
        lock.unlock()

        if fd >= 0 { close(fd) }   // unblocks the blocking accept()
        for s in active { s.teardown() }
    }

    // MARK: - Accept loop

    private func runAcceptLoop(first: Prepared?) {
        var first = first
        while true {
            let fd = currentListenFD()
            if fd < 0 { break }
            let localFD = accept(fd, nil, nil)
            if localFD < 0 {
                let err = errno
                switch Self.afterAcceptFailure(errno: err, listenerCurrent: currentListenFD() == fd) {
                case .retry:
                    continue
                case .retryAfterPause:
                    Thread.sleep(forTimeInterval: Self.acceptPauseSeconds)
                    continue
                case .stop:
                    if currentListenFD() == fd {
                        Log.error("VEIL native-TLS: accept failed errno \(err), listener ends", category: "VEIL")
                    }
                }
                break
            }
            let prepared = first
            first = nil
            serve(localFD: localFD, prepared: prepared)
        }
        // A validated-but-never-served connection (stop() before any accept) is dropped.
        first?.conn.cancel()
    }

    enum AcceptFailure: Equatable { case retry, retryAfterPause, stop }

    /// Pause after running out of descriptors or buffers, so the loop does not spin.
    static let acceptPauseSeconds: TimeInterval = 0.1

    /// What a failed `accept` means for the listener. Until 2026-10-18 any failure ended the loop,
    /// so one connection reset before it was accepted (`ECONNABORTED`) left gRPC pointed at a port
    /// nobody accepted on, with nothing to say so. Android hit the same class (TODO 164).
    static func afterAcceptFailure(errno err: Int32, listenerCurrent: Bool) -> AcceptFailure {
        guard listenerCurrent else { return .stop }   // stop() closed it, or a new listener replaced it
        switch err {
        case EINTR, ECONNABORTED: return .retry
        case EMFILE, ENFILE, ENOBUFS, ENOMEM: return .retryAfterPause
        default: return .stop
        }
    }

    private func currentListenFD() -> Int32 {
        lock.lock(); defer { lock.unlock() }
        return listenFD
    }

    /// Wire one accepted local gRPC socket to a native NWConnection (the validated
    /// one for the first connection, a fresh dial otherwise) and hand the pair to Rust.
    private func serve(localFD: Int32, prepared: Prepared?) {
        Task { [weak self] in
            guard let self else { close(localFD); return }

            // A fresh connection per accept — except the very first, which reuses
            // the connection that won the race (saves one handshake).
            let ready: Prepared
            if let prepared {
                ready = prepared
            } else {
                do {
                    ready = try await self.connect()
                } catch {
                    Log.info("VEIL native-TLS: per-connection dial failed, dropping gRPC conn: \(error)",
                             category: "VEIL")
                    close(localFD)
                    return
                }
            }

            self.startSession(localFD: localFD, ready: ready)
        }
    }

    /// Create the socketpair, hand Rust the (localFD, relay duplex, exporter) triple,
    /// and start pumping our socketpair end ↔ the NWConnection.
    private func startSession(localFD: Int32, ready: Prepared) {
        // socketpair: Rust gets one end (decrypted relay duplex), we pump the other.
        guard Self.refusesSigpipe(localFD), let (swiftFD, rustFD) = Self.makeSessionPair() else {
            ready.conn.cancel()
            close(localFD)
            Log.info("VEIL native-TLS: socketpair failed errno \(errno)", category: "VEIL")
            return
        }

        // Rust adopts localFD and rustFD unconditionally (it closes both), so we
        // must not touch them after the call. We keep swiftFD for the pump.
        let ffiRC: Int32 = ready.exporter.withUnsafeBytes { expBuf -> Int32 in
            let expPtr = expBuf.bindMemory(to: UInt8.self).baseAddress
            return capabilityV2B64.withCString { capPtr in
                veilSkHex.withCString { skPtr in
                    ticketB64.withCString { ticketPtr in
                        veil_front_ferry_fd(localFD, rustFD, expPtr, 32, capPtr, skPtr, ticketPtr)
                    }
                }
            }
        }
        guard ffiRC == 0 else {
            // localFD + rustFD already owned/closed by Rust; tear down our side.
            close(swiftFD)
            ready.conn.cancel()
            Log.info("VEIL native-TLS: \(DialError.ffiFailed(ffiRC))", category: "VEIL")
            return
        }

        // Track the session so stop() can tear it down; the session removes itself
        // when its pump sees EOF (the ferry ended).
        let session = Session(conn: ready.conn, swiftFD: swiftFD) { [weak self] s in
            self?.removeSession(s)
        }
        var shouldStart = true
        lock.lock()
        if stopped {
            shouldStart = false
        } else {
            sessions[ObjectIdentifier(session)] = session
        }
        lock.unlock()

        if shouldStart {
            session.startPump()
        } else {
            session.teardown()   // raced stop() — clean up immediately
        }
    }

    /// The socketpair of one session: our end (non-blocking, pumped by DispatchIO) and Rust's.
    ///
    /// Both refuse SIGPIPE. A write to a socket whose peer has closed raises SIGPIPE, and its
    /// default action ends the app: our pump writes the relay's bytes after Rust's ferry has
    /// ended, and the ferry writes after a VEIL stop closed our end. Until 2026-11-14 neither
    /// end, nor the accepted gRPC socket, was guarded, and a front demoted with sends in
    /// flight killed the app (todo 313; construct-veil tests/ferry_sigpipe.rs reproduces it).
    static func makeSessionPair() -> (swiftFD: Int32, rustFD: Int32)? {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { return nil }
        guard refusesSigpipe(fds[0]), refusesSigpipe(fds[1]) else {
            close(fds[0])
            close(fds[1])
            return nil
        }
        _ = fcntl(fds[0], F_SETFL, fcntl(fds[0], F_GETFL, 0) | O_NONBLOCK)
        return (fds[0], fds[1])
    }

    /// Writes on `fd` fail with EPIPE instead of raising SIGPIPE (Darwin's SO_NOSIGPIPE).
    static func refusesSigpipe(_ fd: Int32) -> Bool {
        var on: Int32 = 1
        return setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    private func removeSession(_ session: Session) {
        lock.lock()
        sessions.removeValue(forKey: ObjectIdentifier(session))
        lock.unlock()
    }

    // MARK: - TLS dial (fresh native NWConnection, handshaken, pin-verified)

    /// One more connection to a front that is up, and a second beside it if the first stays silent.
    func connect() async throws -> Prepared {
        let outcome = try await FrontRace<Prepared>(
            native: { [self] _, timeout in try await handshake(timeout: timeout) },
            discard: { $0.conn.cancel() }
        ).run([host])
        if let prepared = outcome.value { return prepared }
        throw outcome.error ?? DialError.handshakeFailed("not dialed")
    }

    /// Opens one native NWConnection, waits for the pinned TLS 1.3 handshake, and
    /// derives the exporter. Cancelling the task cancels the connection.
    func handshake(timeout: Duration) async throws -> Prepared {
        // Per-connection serial queue for the verify block, handshake handler, and
        // NWConnection callbacks. It must NOT be `acceptQueue`, which is parked in a
        // blocking accept() — a verify block dispatched there would never run and the
        // handshake would stall to the timeout.
        let connQueue = DispatchQueue(label: "veil.front.external.conn", qos: .userInitiated)
        let refused = OSAllocatedUnfairLock(initialState: false)
        let conn = makeConnection(callbackQueue: connQueue) { [met] itsKey in
            if !itsKey { refused.withLock { $0 = true } }
            met(itsKey)
        }
        let dialStarted = Date()

        do {
            let exporter = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
                    // NWConnection's handshake wait is otherwise unbounded: a stalled or
                    // censored handshake would never emit .ready or .failed. Arm a one-shot
                    // timeout on the same serial queue as the state handler so the two can't
                    // race a double-resume — whichever fires first clears the handler and
                    // cancels the timer.
                    let deadline = DispatchWorkItem {
                        conn.stateUpdateHandler = nil
                        // todo 320: after a network change this waited the whole 8 s while rustls to
                        // the same front took 0.4 s. Which path the connection was on says whether it
                        // waited on the one that had just gone.
                        Log.info("VEIL native-TLS: handshake timed out on path \(Self.describe(conn.currentPath))", category: "VEIL")
                        conn.cancel()
                        cont.resume(throwing: DialError.handshakeFailed("timeout after \(timeout)"))
                    }
                    connQueue.asyncAfter(deadline: .now() + timeout / .seconds(1), execute: deadline)
                    conn.stateUpdateHandler = { [weak self] state in
                        // A refused key ends the dial here. Network.framework puts the connection
                        // into `.waiting` instead of `.failed` and would sit there until the
                        // deadline: 15 s for every VEIL start, rustls included, on a front whose
                        // key had changed (iPhone, 2026-12-20).
                        if refused.withLock({ $0 }) {
                            deadline.cancel()
                            conn.stateUpdateHandler = nil
                            conn.cancel()
                            cont.resume(throwing: DialError.pinMismatch)
                            return
                        }
                        switch state {
                        case .ready:
                            deadline.cancel()
                            conn.stateUpdateHandler = nil
                            guard let self, let data = self.deriveExporter(conn) else {
                                cont.resume(throwing: DialError.invalidExporter); return
                            }
                            cont.resume(returning: data)
                        case .failed(let error):
                            deadline.cancel()
                            conn.stateUpdateHandler = nil
                            cont.resume(throwing: DialError.handshakeFailed("\(error)"))
                        case .cancelled:
                            deadline.cancel()
                            conn.stateUpdateHandler = nil
                            cont.resume(throwing: DialError.handshakeFailed("cancelled"))
                        case .waiting(let error):
                            // Network.framework waits for a better path here, and the handshake
                            // timer keeps running. Logged only, for now (todo 320, measure first).
                            let ms = Int(Date().timeIntervalSince(dialStarted) * 1000)
                            Log.info("VEIL native-TLS: handshake waiting after \(ms)ms: \(error) path \(Self.describe(conn.currentPath))", category: "VEIL")
                        default:
                            break
                        }
                    }
                    conn.start(queue: connQueue)
                }
            } onCancel: {
                // Started or not, a cancelled NWConnection reports `.cancelled` once it has a queue.
                conn.cancel()
            }
            guard exporter.count == 32 else { conn.cancel(); throw DialError.invalidExporter }
            let ms = Int(Date().timeIntervalSince(dialStarted) * 1000)
            Log.info("VEIL native-TLS: \(host) handshake in \(ms)ms", category: "VEIL")
            return Prepared(conn: conn, exporter: exporter)
        } catch {
            conn.cancel()
            throw error
        }
    }

    /// A path as one log word: its status and the kinds of interface it runs over — never a name
    /// or an address.
    private static func describe(_ path: NWPath?) -> String {
        guard let path else { return "none" }
        let kinds = path.availableInterfaces.map { interface -> String in
            switch interface.type {
            case .wifi: return "wifi"
            case .cellular: return "cellular"
            case .wiredEthernet: return "wired"
            case .loopback: return "loopback"
            case .other: return "other"
            @unknown default: return "unknown"
            }
        }
        return "\(path.status)[\(kinds.joined(separator: ","))]"
    }

    private func makeConnection(
        callbackQueue: DispatchQueue, checked: @escaping @Sendable (_ itsKey: Bool) -> Void
    ) -> NWConnection {
        let tls = NWProtocolTLS.Options()
        // Offer TLS 1.2+1.3 (not 1.3-only) so our ClientHello sits in the largest
        // iOS crowd — a plain Safari/NWConnection hello — rather than a rarer
        // TLS1.3-only profile. On-wire measurement (2026-10-08, iOS 27 / Rostelecom):
        // forcing .TLSv13 yielded a distinct TLS1.3-only fingerprint (JA3
        // 245862ef…, 3 ciphers, no EMS/renegotiation_info) whereas Safari offers
        // 1.2+1.3 (JA3 ecdf4f49…). The relay still negotiates TLS 1.3, so this is a
        // fingerprint/blending change only — not a protocol downgrade.
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "h2")
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, sni)
        // Never resume a TLS session to a relay: the relay issued the ticket, so a resumed
        // session names this device's previous connection to it — across an IP change,
        // whatever AUTH carries (decisions/veil-relay-sees-no-stable-device-id.md, todo 311).
        // Measured 2026-11-13 (scripts/veil_tls_resumption_probe): Network.framework sent no
        // PSK on a reconnect with or without this line, and the ClientHello's extensions are
        // the same with it — it fixes the behaviour without changing the fingerprint.
        sec_protocol_options_set_tls_resumption_enabled(tls.securityProtocolOptions, false)
        sec_protocol_options_set_verify_block(
            tls.securityProtocolOptions,
            { [pinnedSpkiHex] _, trust, complete in
                let itsKey = Self.spkiMatchesPin(trust, pinHex: pinnedSpkiHex)
                checked(itsKey)
                complete(itsKey)
            },
            callbackQueue
        )
        return NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port)!,
            using: NWParameters(tls: tls)
        )
    }

    /// The exact exporter Rust binds AUTH to: `EXPORTER_LABEL`, empty context, 32 bytes.
    private func deriveExporter(_ conn: NWConnection) -> Data? {
        guard let md = conn.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata
        else { return nil }
        let sec = md.securityProtocolMetadata
        let label = "construct veil-front auth v1"   // must equal construct_veil_protocol::EXPORTER_LABEL
        return label.withCString { c -> Data? in
            guard let secret = sec_protocol_metadata_create_secret(sec, strlen(c), c, 32) else { return nil }
            // sec_protocol_metadata_create_secret returns dispatch_data_t; erase to
            // Any so the compiler allows the runtime bridge to Data (verified by the
            // phase-0 spike, which read the exporter bytes back this way).
            guard let data = (secret as Any) as? Data else { return nil }
            let h6 = SHA256.hash(data: data).prefix(6).map { String(format: "%02x", $0) }.joined()
            Log.info("VEIL native-TLS: exporter derived, len=\(data.count) sha6=\(h6)", category: "VEIL")
            return data
        }
    }

    /// Whether the leaf's key is the pinned one. Until 2026-12-20 the SPKI was rebuilt from the raw key
    /// behind a P-256 header; a front set up again with a P-384 key read as a forged one.
    private static func spkiMatchesPin(_ trust: sec_trust_t, pinHex: String) -> Bool {
        let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
        guard let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate],
              let leaf = chain.first else { return false }
        return spkiSha256(ofCertificate: SecCertificateCopyData(leaf) as Data) == pinHex.lowercased()
    }

    /// SHA-256 of the SubjectPublicKeyInfo as the certificate carries it, whatever the key's type;
    /// nil when it does not read. RFC 5280, 4.1: Certificate { TBSCertificate { [0] version, serial,
    /// signature, issuer, validity, subject, subjectPublicKeyInfo, … } … }.
    static func spkiSha256(ofCertificate der: Data) -> String? {
        var outer = DerReader(der)
        guard var certificate = outer.enter(0x30), var tbs = certificate.enter(0x30) else { return nil }
        if tbs.nextTag == 0xA0 { guard tbs.element() != nil else { return nil } }
        for tag: UInt8 in [0x02, 0x30, 0x30, 0x30, 0x30] {
            guard tbs.nextTag == tag, tbs.element() != nil else { return nil }
        }
        guard tbs.nextTag == 0x30, let spki = tbs.element() else { return nil }
        return SHA256.hash(data: spki).map { String(format: "%02x", $0) }.joined()
    }

    /// DER elements one after another, as far as a certificate needs: one-byte tags, lengths up to
    /// four bytes. What runs past the end is nil.
    private struct DerReader {
        private var rest: Data
        init(_ data: Data) { rest = data }

        var nextTag: UInt8? { rest.first }

        /// The next element, its tag and length included.
        mutating func element() -> Data? {
            guard let size = measure() else { return nil }
            defer { rest = rest.dropFirst(size.header + size.content) }
            return rest.prefix(size.header + size.content)
        }

        /// What is inside the next element, if its tag is this one.
        mutating func enter(_ tag: UInt8) -> DerReader? {
            guard nextTag == tag, let size = measure(), let whole = element() else { return nil }
            return DerReader(whole.dropFirst(size.header))
        }

        private func measure() -> (header: Int, content: Int)? {
            let head = [UInt8](rest.prefix(6))
            guard head.count >= 2 else { return nil }
            var (header, content) = (2, Int(head[1]))
            if head[1] >= 0x80 {
                let count = Int(head[1] & 0x7F)
                guard (1...4).contains(count), head.count >= 2 + count else { return nil }
                header += count
                content = head[2..<(2 + count)].reduce(0) { $0 << 8 | Int($1) }
            }
            guard content <= rest.count - header else { return nil }
            return (header, content)
        }
    }

    // MARK: - Local listener

    /// Bind a blocking loopback TCP listener on an ephemeral port. Returns the fd
    /// and the port. The accept loop runs on `acceptQueue`; `stop()` closes the fd
    /// to unblock it.
    private static func bindLoopbackListener() throws -> (fd: Int32, port: UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DialError.listenFailed(errno) }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0  // ephemeral
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")  // network byte order

        let bindRC = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0 else { let e = errno; close(fd); throw DialError.listenFailed(e) }
        guard listen(fd, 16) == 0 else { let e = errno; close(fd); throw DialError.listenFailed(e) }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRC = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard nameRC == 0 else { let e = errno; close(fd); throw DialError.listenFailed(e) }
        let port = UInt16(bigEndian: boundAddr.sin_port)
        guard port > 0 else { close(fd); throw DialError.listenFailed(0) }
        return (fd, port)
    }
}

// MARK: - Per-connection ferry session

/// Why a ferry session ended — one log line per session, so a phone's export says how its relay
/// sessions die (todo 315: after a suspend an RPC went into a session that no longer reached the
/// relay and waited out its 15 s timeout, and nothing in the log said why).
enum FerrySessionEnd: String, Equatable, Sendable {
    /// The relay closed the stream (EOF).
    case relayClosed = "relay-closed"
    /// A receive from the relay failed.
    case relayError = "relay-error"
    /// The connection to the relay went `.failed` after it was ready.
    case relayFailed = "relay-failed"
    /// A send to the relay failed: what we wrote never left.
    case sendFailed = "send-failed"
    /// Our side closed (the gRPC connection behind the socketpair ended).
    case localClosed = "local-closed"
    /// VEIL stopped, or the session raced a stop.
    case stopped = "stopped"

    /// Whether a state the relay connection reports after `.ready` ends the session. `.failed` is
    /// final: the connection will carry nothing more, and the gRPC connection behind it must hear
    /// EOF now rather than wait out its own timeout. `.waiting` is not — Network.framework may
    /// bring the same connection back — so it is only logged. `.cancelled` is our own teardown.
    static func ending(_ state: NWConnection.State) -> FerrySessionEnd? {
        if case .failed = state { return .relayFailed }
        return nil
    }

    /// Whether a send's completion ends the session: any error does. Until 2026-11-14 the
    /// completion was ignored, so a session whose relay connection had died kept taking bytes.
    static func ending(sendError: NWError?) -> FerrySessionEnd? {
        sendError == nil ? nil : .sendFailed
    }
}

/// One accepted gRPC connection bridged to one native NWConnection. Owns the
/// NWConnection and our socketpair end; pumps bytes both ways. When either side
/// EOFs it tears down and calls `onClosed` so the dialer forgets it.
/// `@unchecked Sendable`: `channel` / `swiftFD` / `closed` / the counters are guarded by `lock`;
/// the rest are `let`.
private final class Session: @unchecked Sendable {
    private let queue = DispatchQueue(label: "veil.front.external.session", qos: .userInitiated)
    private let lock = NSLock()
    private let conn: NWConnection
    private var channel: DispatchIO?
    private var swiftFD: Int32
    private var closed = false
    private let onClosed: @Sendable (Session) -> Void
    // Wall clock on purpose: a suspend counts, and a session that lived through one is the case
    // the end line is for.
    private let startedAt = Date()
    private var lastReceivedAt: Date?
    private var bytesUp = 0
    private var bytesDown = 0

    init(conn: NWConnection, swiftFD: Int32, onClosed: @escaping @Sendable (Session) -> Void) {
        self.conn = conn
        self.swiftFD = swiftFD
        self.onClosed = onClosed
    }

    /// Begin pumping: Rust→relay (socketpair→NWConnection) and relay→Rust
    /// (NWConnection→socketpair). Called once.
    func startPump() {
        // The handshake cleared the handler at `.ready`; from here a state change is the
        // connection's life after the handshake (`FerrySessionEnd.ending`).
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .waiting(let error) = state {
                Log.info("VEIL native-TLS: relay session waiting: \(error)", category: "VEIL")
            }
            if let end = FerrySessionEnd.ending(state) { self.finish(end) }
        }

        lock.lock()
        let fd = swiftFD
        lock.unlock()
        let ch = DispatchIO(type: .stream, fileDescriptor: fd, queue: queue) { [weak self] _ in
            // Cleanup handler: the channel is done with the fd — close it here (the
            // one place swiftFD is closed once a channel exists) and end the session.
            guard let self else { return }
            self.lock.lock()
            if self.swiftFD >= 0 { close(self.swiftFD); self.swiftFD = -1 }
            self.lock.unlock()
            self.finish(.localClosed)
        }
        ch.setLimit(lowWater: 1)   // deliver bytes as soon as any arrive

        lock.lock()
        if closed {
            lock.unlock()
            ch.close(flags: .stop)
            return
        }
        channel = ch
        lock.unlock()

        // Rust → relay: bytes Rust writes to its socketpair end arrive here; send them.
        ch.read(offset: 0, length: Int.max, queue: queue) { [weak self] done, data, _ in
            if let self, let data, !data.isEmpty {
                self.lock.lock()
                self.bytesUp += data.count
                self.lock.unlock()
                self.conn.send(content: Data(data), completion: .contentProcessed { [weak self] error in
                    if let end = FerrySessionEnd.ending(sendError: error) { self?.finish(end) }
                })
            }
            if done { self?.finish(.localClosed) }   // EOF from Rust side → end session
        }

        // relay → Rust: decrypted bytes from NWConnection get written to our end.
        pumpDown()
    }

    private func pumpDown() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.lock.lock()
                let ch = self.channel
                self.bytesDown += data.count
                self.lastReceivedAt = Date()
                self.lock.unlock()
                if let ch {
                    let dd = data.withUnsafeBytes { DispatchData(bytes: $0) }
                    ch.write(offset: 0, data: dd, queue: self.queue) { _, _, _ in }
                }
            }
            if error != nil {
                self.finish(.relayError)
                return
            }
            if isComplete {
                self.finish(.relayClosed)    // relay closed → end session
                return
            }
            self.pumpDown()
        }
    }

    /// Tear down and notify the dialer. Safe to call multiple times / from either pump.
    private func finish(_ end: FerrySessionEnd) {
        teardown(end)
        onClosed(self)
    }

    /// Cancel the NWConnection and close the socketpair end. Idempotent; the first caller's
    /// reason is the one logged.
    func teardown(_ end: FerrySessionEnd = .stopped) {
        lock.lock()
        if closed { lock.unlock(); return }
        closed = true
        let ch = channel
        channel = nil
        let fd = swiftFD
        let now = Date()
        let age = Int(now.timeIntervalSince(startedAt))
        let quiet = lastReceivedAt.map { Int(now.timeIntervalSince($0)) }
        let up = bytesUp, down = bytesDown
        lock.unlock()

        // Counts and times only — no address, no identifier.
        Log.info(
            "VEIL native-TLS: session ended reason=\(end.rawValue) age=\(age)s up=\(up)B down=\(down)B quiet=\(quiet.map { "\($0)s" } ?? "never")",
            category: "VEIL"
        )
        conn.stateUpdateHandler = nil
        conn.cancel()
        if let ch {
            ch.close(flags: .stop)   // its cleanup handler closes swiftFD
        } else if fd >= 0 {
            close(fd)
            lock.lock(); swiftFD = -1; lock.unlock()
        }
    }
}
