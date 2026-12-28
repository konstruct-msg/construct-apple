//
//  AuthServiceClient.swift
//  Construct Messenger
//
//  gRPC AuthService client — replaces AuthAPI for authentication
//

import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2TransportServices

// Defined here as AuthAPI.swift is removed
struct ChallengeResponse: Codable {
    let challenge: String
    let difficulty: UInt32
    let expiresAt: Int64
}

final class AuthServiceClient: Sendable {
    static let shared = AuthServiceClient()

    private init() {}

    // MARK: - PoW Challenge (replaces AuthAPI.getRegistrationChallenge)

    func getPowChallenge() async throws -> ChallengeResponse {
        try await GRPCChannelManager.shared.performRPC(timeout: GRPCTimeouts.powChallenge, allowAuthRetry: false) { grpcClient in
            let authClient = Shared_Proto_Services_V1_AuthService.Client(wrapping: grpcClient)

            let response = try await authClient.getPowChallenge(
                request: .init(message: .init())
            )

            return ChallengeResponse(
                challenge: response.challenge,
                difficulty: response.difficulty,
                expiresAt: response.expiresAt
            )
        }
    }

    // MARK: - Register Device (replaces AuthAPI.registerV2)

    func registerDevice(
        username: String?,
        deviceId: String,
        registrationBundle: RegistrationBundleFields,
        challenge: String,
        powSolution: PowSolution
    ) async throws -> RegisterSuccessData {
        return try await GRPCChannelManager.shared.performRPC(timeout: GRPCTimeouts.registerDevice, allowAuthRetry: false) { grpcClient in
            let authClient = Shared_Proto_Services_V1_AuthService.Client(wrapping: grpcClient)

            var publicKeys = Shared_Proto_Services_V1_DevicePublicKeys()
            publicKeys.verifyingKey = registrationBundle.verifyingKey
            publicKeys.identityPublic = registrationBundle.identityPublic
            publicKeys.signedPrekeyPublic = registrationBundle.signedPrekeyPublic
            publicKeys.signedPrekeySignature = registrationBundle.signature
            publicKeys.cryptoSuite = "Curve25519+Ed25519"

            var pow = Shared_Proto_Services_V1_PowSolution()
            pow.challenge = challenge
            pow.nonce = powSolution.nonce
            pow.hash = powSolution.hash

            var request = Shared_Proto_Services_V1_RegisterDeviceRequest()
            if let username, !username.isEmpty {
                request.username = username
            }
            request.deviceID = deviceId
            request.publicKeys = publicKeys
            request.powSolution = pow

            let response = try await authClient.registerDevice(
                request: .init(message: request)
            )

            return RegisterSuccessData(
                userId: response.tokens.userID,
                username: username ?? "",
                sessionToken: response.tokens.accessToken,
                refreshToken: response.tokens.refreshToken,
                expires: response.tokens.expiresAt,
                veilBridgeCert: response.tokens.hasVeilBridgeCert ? response.tokens.veilBridgeCert : nil
            )
        }
    }

    // MARK: - Authenticate Device (replaces AuthAPI.authenticateDevice)

    func authenticateDevice(deviceId: String, timestamp: Int64, signature: Data) async throws -> AuthResponse {
        try await GRPCChannelManager.shared.performRPC(timeout: GRPCTimeouts.authenticateDevice, allowAuthRetry: false) { grpcClient in
            let authClient = Shared_Proto_Services_V1_AuthService.Client(wrapping: grpcClient)

            var request = Shared_Proto_Services_V1_AuthenticateDeviceRequest()
            request.deviceID = deviceId
            request.timestamp = timestamp
            request.signature = signature

            let response = try await authClient.authenticateDevice(
                request: .init(message: request)
            )

            return AuthResponse(
                userId: response.tokens.userID,
                accessToken: response.tokens.accessToken,
                refreshToken: response.tokens.refreshToken,
                expiresAt: response.tokens.expiresAt,
                expiresIn: nil,
                veilBridgeCert: response.tokens.hasVeilBridgeCert ? response.tokens.veilBridgeCert : nil
            )
        }
    }

    // MARK: - Logout (replaces AuthAPI.logout)

    /// Signs this device out. `all_devices` is left unset: other devices are taken out by the
    /// primary device, one `RevokeDevice` each (vault decisions/access-renews-by-device-signature
    /// п. 5); the flag never took them out.
    func logout() async throws {
        try await GRPCChannelManager.shared.performRPC(timeout: GRPCTimeouts.logout) { grpcClient in
            let authClient = Shared_Proto_Services_V1_AuthService.Client(wrapping: grpcClient)

            var request = Shared_Proto_Services_V1_LogoutRequest()
            // Include the current access token so the server can add its JTI to the
            // Redis blocklist, preventing the token from being used for up to its 24h TTL.
            // Falls back to empty string if the token was already removed from Keychain
            // (e.g. crash before logout, race with refresh). The server returns
            // INVALID_ARGUMENT in that case, which we treat as a non-error below.
            request.accessToken = KeychainManager.shared.loadSessionToken() ?? ""

            do {
                _ = try await authClient.logout(
                    request: .init(message: request)
                )
            } catch let rpc as RPCError where rpc.code == .invalidArgument {
                // Token was absent or already expired — nothing to add to blocklist.
                // Refresh token is still revoked server-side; treat as success.
                Log.error("Logout: access token not invalidated (absent or expired) — continuing", category: "Auth")
            }
        }
    }

    // MARK: - Set Recovery Key

    struct RecoveryKeyResult {
        let fingerprint: String
    }

    /// Sets the hybrid recovery key, or upgrades the account's Ed25519 key to it.
    func setRecoveryKey(_ signed: RecoveryKey.Signed) async throws -> RecoveryKeyResult {
        try await GRPCChannelManager.shared.performRPC(timeout: GRPCTimeouts.recovery) { grpcClient in
            let authClient = Shared_Proto_Services_V1_AuthService.Client(wrapping: grpcClient)

            var request = Shared_Proto_Services_V1_SetRecoveryKeyRequest()
            request.recoveryPublicKey = signed.publicKey
            request.setupSignature = signed.signature
            request.timestamp = signed.timestamp

            let response = try await authClient.setRecoveryKey(
                request: .init(message: request)
            )
            return RecoveryKeyResult(fingerprint: response.fingerprint)
        }
    }

    // MARK: - Get Recovery Status

    struct RecoveryStatus {
        let isSetup: Bool
        let fingerprint: String?
        let lastUsedAt: Int64?
        /// The key has its ML-DSA-65 half. An account set up before construct-core 0.59.0 has
        /// not, until the phrase is entered once on some device (`AccountRecoveryViewModel`).
        let isHybrid: Bool
    }

    func getRecoveryStatus() async throws -> RecoveryStatus {
        try await GRPCChannelManager.shared.performRPC(timeout: GRPCTimeouts.recovery) { grpcClient in
            let authClient = Shared_Proto_Services_V1_AuthService.Client(wrapping: grpcClient)

            let response = try await authClient.getRecoveryStatus(
                request: .init(message: Shared_Proto_Services_V1_GetRecoveryStatusRequest())
            )
            return RecoveryStatus(
                isSetup: response.isSetup,
                fingerprint: response.hasFingerprint ? response.fingerprint : nil,
                lastUsedAt: response.hasLastUsedAt ? response.lastUsedAt : nil,
                isHybrid: response.isHybrid
            )
        }
    }

    // MARK: - Recover Account

    /// `claim` must name `deviceId` and `publicKeys`' verifying and identity keys: the server
    /// checks the signature over exactly these.
    func recoverAccount(
        claim: RecoveryKey.Signed,
        deviceId: String,
        deviceName: String,
        publicKeys: Shared_Proto_Services_V1_DevicePublicKeys
    ) async throws -> AuthResponse {
        try await GRPCChannelManager.shared.performRPC(timeout: GRPCTimeouts.recovery, allowAuthRetry: false) { grpcClient in
            let authClient = Shared_Proto_Services_V1_AuthService.Client(wrapping: grpcClient)

            var newDevice = Shared_Proto_Services_V1_NewDeviceForRecovery()
            newDevice.deviceID = deviceId
            newDevice.deviceName = deviceName
            newDevice.platform = .ios
            newDevice.publicKeys = publicKeys

            var request = Shared_Proto_Services_V1_RecoverAccountRequest()
            // No identifier: the account is the one this key belongs to (vault decision
            // `the-phrase-alone-names-the-account`).
            // The hybrid claim; `challenge` (the legacy one) stays empty.
            request.recoveryPublicKey = claim.publicKey
            request.timestamp = claim.timestamp
            request.recoverySignature = claim.signature
            request.newDevice = newDevice

            let response = try await authClient.recoverAccount(
                request: .init(message: request)
            )
            return AuthResponse(
                userId: response.userID,
                accessToken: response.tokens.accessToken,
                refreshToken: response.tokens.refreshToken,
                expiresAt: response.tokens.expiresAt,
                expiresIn: nil,
                veilBridgeCert: response.tokens.hasVeilBridgeCert ? response.tokens.veilBridgeCert : nil
            )
        }
    }

    // MARK: - Device Linking (Device A: initiator, requires JWT)

    struct DeviceLinkToken {
        let token: String
        let expiresAt: Int64
    }

    /// Device A calls this to get a link token to display as QR.
    /// Requires an authenticated JWT. Rate-limited to 1/day/device.
    func initiateDeviceLink() async throws -> DeviceLinkToken {
        return try await GRPCChannelManager.shared.performRPC(timeout: GRPCTimeouts.initiateDeviceLink) { grpcClient in
            let deviceClient = Shared_Proto_Services_V1_DeviceService.Client(wrapping: grpcClient)
            let response = try await deviceClient.initiateDeviceLink(
                request: .init(message: Shared_Proto_Services_V1_InitiateDeviceLinkRequest())
            )
            return DeviceLinkToken(token: response.linkToken, expiresAt: response.expiresAt)
        }
    }

    /// What became of a link token this device issued (Flow A).
    enum DeviceLinkResult: Equatable, Sendable {
        case pending
        /// A device linked with the token; `linkKeyProof` is empty from a client that predates
        /// device certificates.
        case confirmed(deviceId: String, linkKeyProof: Data)
        case expired
    }

    func getDeviceLinkResult(linkToken: String) async throws -> DeviceLinkResult {
        try await GRPCChannelManager.shared.performRPC(timeout: GRPCTimeouts.initiateDeviceLink) { grpcClient in
            let deviceClient = Shared_Proto_Services_V1_DeviceService.Client(wrapping: grpcClient)
            var request = Shared_Proto_Services_V1_GetDeviceLinkResultRequest()
            request.linkToken = linkToken
            let response = try await deviceClient.getDeviceLinkResult(request: .init(message: request))
            switch response.status {
            case .confirmed: return .confirmed(deviceId: response.deviceID, linkKeyProof: response.linkKeyProof)
            case .pending: return .pending
            default: return .expired
            }
        }
    }

    /// Publish the certificate by which this device vouches for `subjectDeviceId`, a device of
    /// the same account. The server stores it beside that device's bundle; peers verify it.
    func publishDeviceCertificate(subjectDeviceId: String, certificate: Data) async throws {
        try await GRPCChannelManager.shared.performRPC(timeout: GRPCTimeouts.revokeDevice) { grpcClient in
            let deviceClient = Shared_Proto_Services_V1_DeviceService.Client(wrapping: grpcClient)
            var request = Shared_Proto_Services_V1_PublishDeviceCertificateRequest()
            request.subjectDeviceID = subjectDeviceId
            request.certificate = certificate
            _ = try await deviceClient.publishDeviceCertificate(request: .init(message: request)) {
                try $0.message
            }
        }
    }

    /// The account's first key, or more of what belongs to the one it has.
    func publishAccountKey(_ upload: Shared_Proto_Services_V1_AccountKeyUpload) async throws {
        try await GRPCChannelManager.shared.performRPC(timeout: GRPCTimeouts.revokeDevice) { grpcClient in
            let deviceClient = Shared_Proto_Services_V1_DeviceService.Client(wrapping: grpcClient)
            var request = Shared_Proto_Services_V1_PublishAccountKeyRequest()
            request.upload = upload
            _ = try await deviceClient.publishAccountKey(request: .init(message: request)) {
                try $0.message
            }
        }
    }

    /// The account's next key, signed by its phrase. The server takes off every device it does not
    /// name; the same one sent again is answered as the first time.
    func replaceAccountKey(_ upload: Shared_Proto_Services_V1_AccountKeyUpload) async throws {
        try await GRPCChannelManager.shared.performRPC(timeout: GRPCTimeouts.revokeDevice) { grpcClient in
            let deviceClient = Shared_Proto_Services_V1_DeviceService.Client(wrapping: grpcClient)
            var request = Shared_Proto_Services_V1_ReplaceAccountKeyRequest()
            request.upload = upload
            _ = try await deviceClient.replaceAccountKey(request: .init(message: request)) {
                try $0.message
            }
        }
    }

    // MARK: - Device Linking (Device B: new device, no JWT required)

    struct ConfirmLinkResult {
        let userId: String
        let accessToken: String
        let refreshToken: String
        let expiresAt: Int64
        let veilBridgeCert: String?
    }

    /// Device B calls this after scanning the QR code.
    /// Sends the new device's public keys; receives JWT for the new device.
    /// Does NOT require an existing JWT (`allowAuthRetry: false`).
    /// `linkKeyProof`: the answer to the secret in the old device's QR (`deviceLinkKeyProof`), so
    /// the old device can vouch for these keys; empty when the QR carried no secret.
    func confirmDeviceLink(linkToken: String, deviceId: String, publicKeys: Shared_Proto_Services_V1_DevicePublicKeys, linkKeyProof: Data) async throws -> ConfirmLinkResult {
        return try await GRPCChannelManager.shared.performRPC(timeout: GRPCTimeouts.confirmDeviceLink, allowAuthRetry: false) { grpcClient in
            let linkClient = Shared_Proto_Services_V1_DeviceLinkService.Client(wrapping: grpcClient)

            var request = Shared_Proto_Services_V1_ConfirmDeviceLinkRequest()
            request.linkToken = linkToken
            request.deviceID = deviceId
            request.publicKeys = publicKeys
            request.linkKeyProof = linkKeyProof

            let response = try await linkClient.confirmDeviceLink(
                request: .init(message: request)
            )
            return ConfirmLinkResult(
                userId: response.tokens.userID,
                accessToken: response.tokens.accessToken,
                refreshToken: response.tokens.refreshToken,
                expiresAt: response.tokens.expiresAt,
                veilBridgeCert: response.tokens.hasVeilBridgeCert ? response.tokens.veilBridgeCert : nil
            )
        }
    }

    // MARK: - Device Management

    struct LinkedDevice: Identifiable, Sendable {
        let id: String          // deviceId
        let name: String
        let platform: Shared_Proto_Core_V1_DevicePlatform
        let lastSeen: Date
        let createdAt: Date
        let isCurrent: Bool
        /// The account's primary device, which `RevokeDevice` refuses to remove. Knowing it here
        /// is what lets the list say so instead of finding out by being refused.
        let isPrimary: Bool
        /// `DeviceInfo.sealed_metadata` — the name and platform this device sealed to its
        /// account's devices. Opaque until `DeviceMetadataService.open` is given our identity key,
        /// and empty for a device that has not published, or published before we were linked.
        let sealedMetadata: Data
    }

    /// Returns the list of devices linked to the current account.
    /// Server-side streaming — collects all items before returning.
    func listDevices() async throws -> [LinkedDevice] {
        return try await GRPCChannelManager.shared.performRPC(timeout: GRPCTimeouts.listDevices) { grpcClient in
            let deviceClient = Shared_Proto_Services_V1_DeviceService.Client(wrapping: grpcClient)
            return try await deviceClient.listDevices(
                request: .init(message: Shared_Proto_Services_V1_ListDevicesRequest())
            ) { response in
                var devices: [LinkedDevice] = []
                for try await info in response.messages {
                    let di = info.device           // DeviceInfo
                    let deviceId = di.device.deviceID
                    devices.append(LinkedDevice(
                        id: deviceId,
                        // No synthesised id in the name. `ListDevices` returns `device_name`
                        // empty for every device — the server stores none — so this branch is not
                        // a fallback, it is what every row gets, and it used to spell the device
                        // id's **last** eight characters while the row below spells its **first**
                        // eight. One value, two fragments, in two formats, at opposite ends of the
                        // same row: they read as two different identifiers and neither matches a
                        // log line. The id belongs in one place, and it is there.
                        name: di.deviceName.isEmpty
                            ? NSLocalizedString("device_unnamed", comment: "")
                            : di.deviceName,
                        platform: di.platform,
                        // `platform` and `deviceName` above are always empty on the wire — the
                        // server holds neither, by design. Both really come from
                        // `sealedMetadata`, which only this account can open; these two stay for
                        // the day a federated peer sends something.
                        lastSeen: di.lastSeen > 0
                            ? Date(timeIntervalSince1970: TimeInterval(di.lastSeen))
                            : Date(timeIntervalSince1970: TimeInterval(di.createdAt)),
                        createdAt: Date(timeIntervalSince1970: TimeInterval(di.createdAt)),
                        isCurrent: di.isCurrent,
                        isPrimary: di.isPrimary,
                        sealedMetadata: di.sealedMetadata
                    ))
                }
                return devices
            }
        }
    }

    /// Revoke (remotely log out) a device.
    ///
    /// The server refuses the account's **primary** device with `FAILED_PRECONDITION`, not the
    /// *current* one — deactivation is irreversible there (an inactive device cannot
    /// authenticate, and nothing sets `is_active` back), so revoking the device that owns the
    /// passwordless identity would end the account. Revoking the current device is allowed and
    /// blocklists this caller's own token.
    ///
    /// This comment said "cannot revoke the current device" until 2026-09-01. It was never true,
    /// and reading it as the contract is what sent one investigation down the wrong path: the
    /// server had no primary-device guard at all, which is the defect it hid.
    /// Store this device's sealed name and platform.
    ///
    /// Writes only the row named by our own token: a device cannot set another device's metadata,
    /// including its own account's. Over 1 KiB is `INVALID_ARGUMENT` rather than a silent
    /// truncation, so `DeviceMetadataService` checks the size before calling.
    func setDeviceMetadata(_ blob: Data) async throws {
        try await GRPCChannelManager.shared.performRPC(timeout: GRPCTimeouts.revokeDevice) { grpcClient in
            let deviceClient = Shared_Proto_Services_V1_DeviceService.Client(wrapping: grpcClient)
            var request = Shared_Proto_Services_V1_SetDeviceMetadataRequest()
            request.sealedMetadata = blob
            _ = try await deviceClient.setDeviceMetadata(request: .init(message: request)) {
                try $0.message
            }
        }
    }

    func revokeDevice(deviceId: String) async throws {
        try await GRPCChannelManager.shared.performRPC(timeout: GRPCTimeouts.revokeDevice) { grpcClient in
            let deviceClient = Shared_Proto_Services_V1_DeviceService.Client(wrapping: grpcClient)

            var request = Shared_Proto_Services_V1_RevokeDeviceRequest()
            request.deviceID = deviceId

            _ = try await deviceClient.revokeDevice(
                request: .init(message: request)
            )
        }
        // Our own device set just changed; without this the sender-sync fan-out kept the revoked
        // device for the rest of the cache's hour.
        await MultiDeviceSendCoordinator.shared.invalidateOwnDeviceCache()
    }

    // MARK: - Device Join Request (Flow B: Desktop submits; phone approves)

    /// Desktop/TUI registers its join request on the server before showing the QR.
    /// Unauthenticated — pending_device_id is the auth handle for polling.
    func submitJoinRequest(
        deviceId: String,
        bundle: RegistrationBundleFields,
        deviceName: String,
        platform: String
    ) async throws {
        try await GRPCChannelManager.shared.performRPC(timeout: GRPCTimeouts.confirmDeviceLink, allowAuthRetry: false) { grpcClient in
            let linkClient = Shared_Proto_Services_V1_DeviceLinkService.Client(wrapping: grpcClient)

            var payload = Shared_Proto_Services_V1_JoinRequestPayload()
            payload.pendingDeviceID = deviceId
            payload.identityPublic = bundle.identityPublic
            payload.verifyingKey = bundle.verifyingKey
            payload.signedPrekeyPublic = bundle.signedPrekeyPublic
            payload.signedPrekeySignature = bundle.signature
            payload.deviceName = deviceName
            payload.platform = platform
            // The deprecated `*_b64` string fields are deliberately NOT set: identity-service
            // has shipped the bytes fields (server 4e4f7f7) and prefers them. It still reads
            // the strings as a fallback for older builds already in TestFlight, so those keep
            // working — but nothing new puts base64 on the wire.

            _ = try await linkClient.submitJoinRequest(request: .init(message: payload))
        }
    }

    /// Called by the phone when it scanned a new device's "link-to-me" QR and the user confirmed.
    /// The new device polls `joinRequestStatus` and signs in with its own key. `approverProof`: our
    /// answer to the secret in its QR, which the server hands on; nil when the QR had none.
    func approveDeviceJoinRequest(pendingId: String, approverProof: Data?) async throws {
        try await GRPCChannelManager.shared.performRPC(timeout: GRPCTimeouts.authenticateDevice) { grpcClient in
            let authClient = Shared_Proto_Services_V1_AuthService.Client(wrapping: grpcClient)

            var request = Shared_Proto_Services_V1_ApproveJoinRequestRequest()
            request.pendingDeviceID = pendingId
            request.cryptoSuite = "Curve25519+Ed25519"
            if let approverProof { request.approverProof = approverProof }

            _ = try await authClient.approveJoinRequest(request: .init(message: request))
        }
    }

    /// Called by the new device while its QR is shown: the number of the request's status, for the
    /// core's `DeviceJoinWait`, and the approving device's answer to our secret, empty until there is
    /// one. The tokens come from `signInAsJoinedDevice`.
    func joinRequestStatus(pendingId: String) async throws -> (status: Int32, approverProof: Data) {
        try await GRPCChannelManager.shared.performRPC(timeout: GRPCTimeouts.confirmDeviceLink, allowAuthRetry: false) { grpcClient in
            let linkClient = Shared_Proto_Services_V1_DeviceLinkService.Client(wrapping: grpcClient)

            var request = Shared_Proto_Services_V1_CheckJoinRequestStatusRequest()
            request.pendingDeviceID = pendingId

            let response = try await linkClient.checkJoinRequestStatus(request: .init(message: request))
            return (Int32(response.status.rawValue), response.approverProof)
        }
    }

    /// `AuthenticateDevice` under the key this device asked to join with. Saves nothing.
    func signInAsJoinedDevice(deviceId: String) async throws -> ConfirmLinkResult {
        let timestamp = Int64(Date().timeIntervalSince1970)
        let response = try await authenticateDevice(
            deviceId: deviceId,
            timestamp: timestamp,
            signature: try CryptoManager.shared.signWithDeviceKey(deviceSignInMessage(deviceId: deviceId, timestamp: timestamp))
        )
        return ConfirmLinkResult(
            userId: response.userId,
            accessToken: response.accessToken,
            refreshToken: response.refreshToken,
            expiresAt: response.expiresAt ?? timestamp,
            veilBridgeCert: response.veilBridgeCert
        )
    }

    func getSenderCertificate() async throws -> Shared_Proto_Services_V1_GetSenderCertificateResponse {
        try await GRPCChannelManager.shared.performRPC(timeout: GRPCTimeouts.getSenderCertificate) { grpcClient in
            let authClient = Shared_Proto_Services_V1_AuthService.Client(wrapping: grpcClient)
            let request = Shared_Proto_Services_V1_GetSenderCertificateRequest()
            return try await authClient.getSenderCertificate(request: .init(message: request))
        }
    }

    // MARK: - Privacy Pass — issue blind tokens

    func issueTokens(blindedPoints: [Data]) async throws -> Shared_Proto_Services_V1_IssueTokensResponse {
        try await GRPCChannelManager.shared.performRPC(timeout: GRPCTimeouts.issueTokens) { grpcClient in
            let authClient = Shared_Proto_Services_V1_AuthService.Client(wrapping: grpcClient)
            var request = Shared_Proto_Services_V1_IssueTokensRequest()
            request.blindedPoints = blindedPoints
            return try await authClient.issueTokens(request: .init(message: request))
        }
    }

    // MARK: - Social Recovery Bundle (SLIP-39 Variant A)

    /// Upload encrypted recovery bundle (authenticated). Bundle must be ≤ 4096 bytes.
    func storeRecoveryBundle(ciphertext: Data) async throws {
        try await GRPCChannelManager.shared.performRPC(timeout: GRPCTimeouts.recovery) { grpcClient in
            let authClient = Shared_Proto_Services_V1_AuthService.Client(wrapping: grpcClient)
            var request = Shared_Proto_Services_V1_StoreRecoveryBundleRequest()
            request.bundleCiphertext = ciphertext
            _ = try await authClient.storeRecoveryBundle(request: .init(message: request))
        }
    }
}

extension AuthServiceClient.LinkedDevice {
    /// Whether this device may take the others out of the account: only the primary may, as the
    /// server holds it (`RevokeDevice` from a linked device is `PERMISSION_DENIED`; vault
    /// decisions/access-renews-by-device-signature п. 5). A list without this device in it says no.
    static func mayRemoveOthers(_ devices: [AuthServiceClient.LinkedDevice]) -> Bool {
        devices.first(where: \.isCurrent)?.isPrimary == true
    }
}
