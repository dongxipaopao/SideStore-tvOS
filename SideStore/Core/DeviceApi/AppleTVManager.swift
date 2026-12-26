import Foundation
import SwiftUI
import Combine
import SideSign
import TVPairCore

struct AppleTVIconRequest: Sendable {
    let bundleIdentifier: String
    var candidateBundleIdentifiers: [String] = []
    let destination: URL
}

/// The selected TV, never the iPhone hosting SideStore, owns device operations.
@MainActor
final class AppleTVManager: ObservableObject {
    static let shared = AppleTVManager()
    static let iconsDidChange = Notification.Name("SideTVstore.iconsDidChange")
    static let operationsDidFinish = Notification.Name("SideTVstore.operationsDidFinish")
    private var iconRefresh: Task<Void, Never>?
    private var pendingIconRequests: [AppleTVIconRequest] = []
    let discovery = BonjourDiscovery()
    private let vault = CredentialVault()
    @Published private(set) var saved: [SavedDevice] = []
    @Published private(set) var information: DeviceInformation?
    @Published private(set) var status = "Choose an Apple TV to begin."
    @Published private(set) var busy = false
    @Published private(set) var needsPIN = false
    @Published var pin = ""
    @Published private(set) var selectedID: UUID?
    @Published private(set) var installedApps: [String: String] = [:]
    @Published private(set) var transferStatus: String?
    private var lastTransferLog = Date.distantPast
    // Upload rate sampling for the transfer status line (bytes/sec, smoothed).
    private var transferSampleTime = Date.distantPast
    private var transferSampleBytes: Int64 = 0
    private var transferRate: Double = 0
    private var developer: DeveloperConnection?
    private var transport: (any ByteTransport)?
    private var pinContinuation: CheckedContinuation<String, Error>?
    private var pinRequestID: UUID?
    private var operation: Task<Void, Never>?
    private var connecting: Task<DeveloperConnection, Error>?
    private var connectionAttempt: UUID?
    private var inventoryTask: Task<Void, Error>?
    private var inventoryAttempt: UUID?
    private var changingTV = false
    private var leases = 0
    private var staged: [String: String] = [:]
    private var readyAt = Date.distantPast
    let readiness = CurrentValueSubject<Result<Bool, Error>, Never>(.success(false))

    private init() {
        selectedID = UserDefaults.standard.string(forKey: "AppleTV.selected").flatMap(UUID.init(uuidString:))
    }
    func load() async throws { saved = try await vault.load() }
    func importPairing(_ data: Data) async throws {
        await stopIconRefresh()
        guard leases == 0, !busy, connecting == nil else { throw TVInstallationError.busy }
        var record = try PairingRecord.importPlist(data)
        guard record.peerPublicKey != nil, record.peerIdentifier != nil else {
            throw TVPairError.invalidRecord("This file lacks the TV's peer-verification keys. Export a saved pairing from SideTVstore or TVPair, or pair with the TV again.")
        }
        if let product = record.productType, !product.hasPrefix("AppleTV") {
            throw TVPairError.invalidRecord("This pairing belongs to a different device type.")
        }
        // Reimporting our own export preserves the selected TV/library binding.
        for device in saved {
            let existing = try await vault.record(id: device.id)
            if existing.publicKey == record.publicKey, existing.peerPublicKey == record.peerPublicKey,
               existing.peerIdentifier == record.peerIdentifier {
                record.id = existing.id; break
            }
        }
        saved = try await vault.save(record)
        try await selectLibrary(record.id)
        status = "Pairing imported. Connect to verify this Apple TV."
    }
    func exportPairing(_ id: UUID) async throws -> Data {
        return try await vault.record(id: id).exportPlist()
    }
    func startDiscovery() { discovery.start() }
    /// Resolve the saved TV's current LAN address without selecting a different
    /// library or opening developer services. TVContainer authenticates separately.
    func tvContainerHost(for id: UUID) async throws -> String {
        let record = try await vault.record(id: id)
        if !discovery.scanning { discovery.start() }
        let deadline = Date().addingTimeInterval(2)
        repeat {
            try Task.checkCancellation()
            if let host = discovery.devices.first(where: {
                $0.service == .remotePairing && $0.endpoint != nil && AdvertisementIdentity.matches(record: record, identifier: $0.advertisedIdentifier, authTag: $0.authenticationTag)
            })?.endpoint?.host { return host }
            try await Task.sleep(for: .milliseconds(200))
        } while Date() < deadline
        // The transfer listener can remain available without developer services.
        // A saved IP is only a routing hint: the separate TLS pin must still match.
        guard let host = record.lastEndpoint?.host else {
            throw OperationError.notReachable(reason: "No address is available for this paired Apple TV. Connect to it in the Apple TV tab to update its saved address, then retry.")
        }
        return host
    }
    func select(_ id: UUID) throws {
        guard leases == 0, !busy, connecting == nil, !TVOperationCoordinator.shared.hasActiveOperations else { throw TVInstallationError.busy }
        guard saved.contains(where: { $0.id == id }) else { throw OperationError.invalidParameters("Choose a saved Apple TV.") }
        let context = DatabaseManager.shared.viewContext
        try context.performAndWait {
            let unassigned = try InstalledApp.allLibraries(in: context).filter { $0.libraryIdentifier == TVLibrary.unassignedIdentifier }
            for app in unassigned { app.libraryIdentifier = id.uuidString }
            if context.hasChanges { try context.save() }
            if UserDefaults.standard.string(forKey: "AppleTV.legacyLibrary") == TVLibrary.unassignedIdentifier {
                UserDefaults.standard.set(id.uuidString, forKey: "AppleTV.legacyLibrary")
            }
        }
        developer?.cancel(); developer = nil; information = nil; installedApps = [:]; readyAt = .distantPast
        status = "Connecting to the selected Apple TV…"
        UserDefaults.standard.removeObject(forKey: "AppleTV.osVersion")
        selectedID = id
        UserDefaults.standard.set(id.uuidString, forKey: "AppleTV.selected")
        UserDefaults.standard.isDeviceRegistered = false
        readiness.send(.success(false))
        NotificationCenter.default.post(name: TVLibrary.didChange, object: nil)
    }
    func selectLibrary(_ id: UUID) async throws {
        guard saved.contains(where: { $0.id == id }) else { throw OperationError.invalidParameters("Choose a saved Apple TV.") }
        try await startTVChange()
        defer { finishTVChange() }
        await stopTVWork()
        try select(id)
    }
    func delete(_ id: UUID) async throws {
        try await startTVChange()
        defer { finishTVChange() }
        await stopTVWork()
        // Retain tracked records and cached IPAs under their existing library ID.
        // Forgetting credentials never removes an app from the physical TV.
        saved = try await vault.delete(id: id)
        if selectedID == id {
            developer?.cancel(); developer = nil; selectedID = nil; information = nil
            installedApps = [:]; status = "Choose an Apple TV to begin."
            UserDefaults.standard.removeObject(forKey: "AppleTV.selected")
            NotificationCenter.default.post(name: TVLibrary.didChange, object: nil)
            UserDefaults.standard.removeObject(forKey: "AppleTV.osVersion")
            readiness.send(.success(false))
        }
    }
    private func startTVChange() async throws {
        while changingTV { try await Task.sleep(for: .milliseconds(50)) }
        try Task.checkCancellation()
        changingTV = true
        TVOperationCoordinator.shared.beginTransition()
    }
    private func finishTVChange() {
        TVOperationCoordinator.shared.endTransition()
        changingTV = false
    }
    private func stopTVWork() async {
        let setupTask = operation, icons = iconRefresh, inspection = inventoryTask, pendingConnection = connecting
        setupTask?.cancel(); icons?.cancel(); inspection?.cancel(); pendingConnection?.cancel()
        transport?.cancel(); developer?.cancel(); finishPIN(.failure(CancellationError()))
        await setupTask?.value
        await icons?.value
        _ = await inspection?.result
        _ = await pendingConnection?.result
        // Admission stays closed until pipeline cleanup (including endOperations)
        // has finished. No old pipeline may resume against the newly selected TV.
        await TVOperationCoordinator.shared.drain()
        operation = nil; iconRefresh = nil; inventoryTask = nil; inventoryAttempt = nil
        connecting = nil; connectionAttempt = nil; transport = nil; developer = nil
        staged.removeAll(); leases = 0; busy = false; readyAt = .distantPast
        information = nil; installedApps = [:]; transferStatus = nil
        readiness.send(.success(false))
    }
    func setup(host: String) {
        guard !changingTV, !busy, leases == 0, connecting == nil else { return }
        busy = true; status = "Finding the TV's developer pairing service…"
        discovery.start()
        operation = Task {
            defer { busy = false; operation = nil; transport?.cancel(); transport = nil }
            do {
                // POC's computer-host bootstrap procedure is automatic in setup.
                let endpoint = try await DirectPairingProbe(host: host).resolve(.manualPairing)
                let tcp = TCPTransport(endpoint: endpoint); transport = tcp
                let client = RemotePairingClient(transport: tcp)
                let record = try await client.authenticate(endpoint: endpoint, requestPIN: { [weak self] in
                    guard let self else { throw CancellationError() }
                    return try await self.requestPIN()
                }, report: reporter)
                // Persist before the handoff so a service timeout never loses trust.
                saved = try await vault.save(record)
                try Task.checkCancellation()
                tcp.cancel(); transport = nil
                busy = false
                try select(record.id)
                busy = true
                _ = try await ready(force: true)
            } catch {
                status = error.localizedDescription
                readiness.send(.failure(error))
            }
        }
    }
    private var reporter: PairingReporter {
        { [weak self] _, _, _, message in await self?.setStatus(message) }
    }
    private func setStatus(_ value: String) { status = value }
    private func requestPIN() async throws -> String {
        needsPIN = true; pin = ""
        let requestID = UUID()
        defer { needsPIN = false; pin = "" }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                pinRequestID = requestID
                pinContinuation = continuation
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(90))
                    guard self?.pinRequestID == requestID else { return }
                    self?.finishPIN(.failure(TVPairError.timeout))
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                guard self?.pinRequestID == requestID else { return }
                self?.finishPIN(.failure(CancellationError()))
            }
        }
    }
    private func finishPIN(_ result: Result<String, Error>) {
        let continuation = pinContinuation; pinContinuation = nil; pinRequestID = nil
        continuation?.resume(with: result)
    }
    func submitPIN() {
        guard pin.count == 6, pin.allSatisfy({ $0.isASCII && $0.isNumber }) else { return }
        finishPIN(.success(pin))
    }
    func cancelSetup() {
        operation?.cancel(); connecting?.cancel(); transport?.cancel(); finishPIN(.failure(CancellationError()))
    }
    private func endpoint(for record: PairingRecord) async throws -> ConnectionEndpoint {
        if !discovery.scanning { discovery.start() }
        let deadline = Date().addingTimeInterval(20)
        repeat {
            try Task.checkCancellation()
            if let match = discovery.devices.first(where: {
                $0.service == .remotePairing && $0.endpoint != nil && AdvertisementIdentity.matches(record: record, identifier: $0.advertisedIdentifier, authTag: $0.authenticationTag)
            })?.endpoint { return match }
            if let host = record.lastEndpoint?.host,
               let result = try? await DirectPairingProbe(host: host).resolve(.remotePairing, timeout: min(4, max(0.01, deadline.timeIntervalSinceNow))) { return result }
            try await Task.sleep(for: .milliseconds(500))
        } while deadline > Date()
        throw OperationError.notReachable(reason: "The paired TV's trusted endpoint was not discovered. Keep it awake on the same Wi-Fi and retry with the saved pairing.")
    }
    func ready(force: Bool = false) async throws -> DeveloperConnection {
        try Task.checkCancellation()
        guard !changingTV else { throw CancellationError() }
        if let connecting {
            let generation = TVOperationCoordinator.shared.generation, id = selectedID
            let value = try await connecting.value
            try Task.checkCancellation()
            guard generation == TVOperationCoordinator.shared.generation, id == selectedID else { throw CancellationError() }
            return value
        }
        if !force, let developer, leases > 0 || Date().timeIntervalSince(readyAt) < 15 {
            // Heal a stale red dot: a live verified connection is
            // connected, whatever an earlier false said (0.7.30).
            readiness.send(.success(true))
            return developer
        }
        guard let id = selectedID else { throw OperationError.noDevice(reason: "Pair and select an Apple TV in Settings.") }
        let generation = TVOperationCoordinator.shared.generation
        let attempt = UUID()
        let task = Task<DeveloperConnection, Error> {
            let record = try await vault.record(id: id)
            try Task.checkCancellation()
            developer?.cancel(); developer = nil; information = nil
            let resolved = try await endpoint(for: record)
            let tcp = TCPTransport(endpoint: resolved)
            let client = RemotePairingClient(transport: tcp)
            do {
                let verified = try await client.authenticate(endpoint: resolved, service: .remotePairing, existingRecord: record, requestPIN: { throw TVPairError.authentication }, report: reporter)
                saved = try await vault.save(verified)
                let tunnel = try await TrustedTunnel.establish(endpoint: resolved, session: client, report: reporter)
                let connection = DeveloperConnection(tunnel: tunnel, hostIdentifier: verified.hostIdentifier, savedName: verified.deviceName)
                var committed = false
                defer { if !committed { connection.cancel() } }
                let info = try await connection.inspect(report: reporter)
                guard info.productType?.hasPrefix("AppleTV") == true, let udid = info.identifier, !udid.isEmpty,
                      info.osVersion != nil else {
                    connection.cancel()
                    throw OperationError.invalidParameters("Authenticated RSD must identify an Apple TV, its UDID, and tvOS version before provisioning.")
                }
                guard info.instrumentsServiceResponded || info.deviceInfoServiceResponded else {
                    connection.cancel(); throw TVInstallationError.missingService("a responding developer service")
                }
                try await connection.verifyInstallationServices()
                try Task.checkCancellation()
                guard selectedID == id, generation == TVOperationCoordinator.shared.generation else { throw CancellationError() }
                information = info
                UserDefaults.standard.set(info.osVersion, forKey: "AppleTV.osVersion")
                developer = connection; readyAt = Date()
                committed = true
                status = "Developer access and installation services verified."
                readiness.send(.success(true))
                return connection
            } catch { tcp.cancel(); throw error }
        }
        connecting = task
        connectionAttempt = attempt
        defer { if connectionAttempt == attempt { connecting = nil; connectionAttempt = nil } }
        do {
            let value = try await task.value
            try Task.checkCancellation()
            guard generation == TVOperationCoordinator.shared.generation, selectedID == id else { throw CancellationError() }
            return value
        }
        catch {
            guard generation == TVOperationCoordinator.shared.generation else { throw CancellationError() }
            readiness.send(.failure(error)); status = error.localizedDescription
            throw error
        }
    }
    func beginOperations() async throws {
        // App mutations take priority over optional, read-only icon retrieval.
        await stopIconRefresh()
        try Task.checkCancellation()
        // Wait out a finishing operation/cleanup instead of failing
        // busy on an immediate retry after a failed upload.
        let deadline = Date().addingTimeInterval(90)
        while leases > 0 || busy {
            try Task.checkCancellation()
            guard Date() < deadline else { throw TVInstallationError.busy }
            try await Task.sleep(for: .milliseconds(200))
        }
        leases = 1
        do { _ = try await ready(force: true) }
        catch { leases = 0; throw error }
    }
    func endOperations() async {
        if let developer {
            for path in staged.values { try? await developer.removeStagedIPA(path) }
            developer.cancel()
        }
        staged.removeAll(); developer = nil; readyAt = .distantPast; leases = 0
        // Do NOT send readiness false here (0.7.30): ending an
        // operation releases the tunnel, it does not disconnect
        // the TV. The status dot only turned green while an
        // install/refresh was running and went red right after,
        // though the TV stayed connected (user 2026-12-26).
        // Red is reserved for a failed verification / no TV.
        NotificationCenter.default.post(name: Self.operationsDidFinish, object: nil)
    }
    private func stopIconRefresh() async {
        if let iconRefresh {
            iconRefresh.cancel(); connecting?.cancel(); developer?.cancel()
            await iconRefresh.value
        }
    }
    func refreshIcons(_ requests: [AppleTVIconRequest]) {
        guard !changingTV, !requests.isEmpty else { return }
        // Merge into a pending queue instead of dropping the request.
        // The readiness notification fires while `connecting` is still
        // set (it is cleared in ready()'s defer after the send), so the
        // old guard silently discarded exactly the retry that was
        // supposed to recover icons after launch / cache clear, and
        // nothing ever asked again.
        for request in requests where !pendingIconRequests.contains(where: { $0.destination == request.destination }) {
            pendingIconRequests.append(request)
        }
        guard iconRefresh == nil else { return }
        iconRefresh = Task {
            var changed = false
            defer {
                leases = 0; iconRefresh = nil
                if changed { NotificationCenter.default.post(name: Self.iconsDidChange, object: nil) }
            }
            // Wait for any in-flight connection / operation to finish
            // rather than giving up; ready() below joins `connecting`.
            let deadline = Date().addingTimeInterval(120)
            while leases > 0 || busy {
                if Task.isCancelled || changingTV || Date() > deadline { pendingIconRequests.removeAll(); return }
                try? await Task.sleep(for: .milliseconds(300))
            }
            guard !Task.isCancelled, !changingTV else { pendingIconRequests.removeAll(); return }
            leases = 1
            do {
                let connection = try await ready()
                guard await connection.supportsAppIcons else {
                    debugLog("[AppleTVIcons] TV does not expose springboardservices; icons not fetched.")
                    pendingIconRequests.removeAll(); return
                }
                while !pendingIconRequests.isEmpty {
                    let request = pendingIconRequests.removeFirst()
                    if Task.isCancelled { break }
                    // One app failing must not abort the rest.
                    do {
                        // Records may carry a resigned/profile ID while the
                        // TV app kept its original ID (0.7.23+); try every
                        // known ID until one returns real artwork.
                        var png: Data?
                        for candidate in [request.bundleIdentifier] + request.candidateBundleIdentifiers {
                            if let data = try? await connection.appIconPNG(bundleIdentifier: candidate),
                               let image = UIImage(data: data), !TVAppIcon.isBlank(image) { png = data; break }
                        }
                        guard let png else {
                            debugLog("[AppleTVIcons] No usable icon from TV for \(request.bundleIdentifier); skipped.")
                            if (try? FileManager.default.removeItem(at: request.destination)) != nil { changed = true }
                            continue
                        }
                        try FileManager.default.createDirectory(at: request.destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try png.write(to: request.destination, options: .atomic)
                        changed = true
                        debugLog("[AppleTVIcons] Recovered icon for \(request.bundleIdentifier).")
                    } catch {
                        debugLog("[AppleTVIcons] Fetch failed for \(request.bundleIdentifier): \(error.localizedDescription)")
                    }
                }
            } catch {
                pendingIconRequests.removeAll()
                if !Task.isCancelled { debugLog("[AppleTVIcons] Icon retrieval unavailable: \(error.localizedDescription)") }
            }
        }
    }
    func deviceUDID() async throws -> String {
        _ = try await ready()
        guard let value = information?.identifier else { throw OperationError.unknownUDID(reason: "Apple TV did not return its UDID.") }
        return value
    }
    func validate(_ app: ALTApplication) async throws {
        _ = try await ready()
        let platforms = app.infoPlist["CFBundleSupportedPlatforms"] as? [String] ?? []
        guard app.supportedDeviceTypes.contains(.appleTV), platforms == ["AppleTVOS"] else {
            throw OperationError.invalidApp(reason: "Choose a physical-device tvOS IPA (AppleTVOS, device family 3). iPhone and simulator apps cannot run on Apple TV.")
        }
        try validateExecutable(app)
        guard let os = information?.osVersion else { throw OperationError.invalidParameters("tvOS version is unavailable.") }
        let parts = os.split(separator: ".").map { Int($0) ?? 0 }
        guard !parts.isEmpty else { throw OperationError.invalidParameters("Invalid tvOS version.") }
        let actual = OperatingSystemVersion(majorVersion: parts[0], minorVersion: parts.count > 1 ? parts[1] : 0, patchVersion: parts.count > 2 ? parts[2] : 0)
        let required = app.minimumiOSVersion
        guard actual >= required else { throw OperationError.invalidApp(reason: "This IPA requires a newer tvOS version than the selected Apple TV.") }
        for ext in app.appExtensions {
            let platforms = ext.infoPlist["CFBundleSupportedPlatforms"] as? [String] ?? []
            guard platforms == ["AppleTVOS"] else { throw OperationError.invalidApp(reason: "The IPA contains a non-tvOS extension.") }
            try validateExecutable(ext)
        }
    }
    private func validateExecutable(_ app: ALTApplication) throws {
        guard let name = app.infoPlist["CFBundleExecutable"] as? String, !name.isEmpty,
              !name.contains("/"), !name.contains("\\"), name != ".", name != ".." else {
            throw OperationError.invalidApp(reason: "The IPA executable name is invalid.")
        }
        try TVOSExecutable.validate(url: app.fileURL.appendingPathComponent(name))
    }
    func validateProfile(_ profile: ALTProvisioningProfile) async throws {
        let udid = try await deviceUDID()
        // SideSign decodes the profile. Inspect its platform before signing;
        // the TV separately enforces the Apple CMS signature during installation.
        guard let start = profile.data.range(of: Data("<?xml".utf8)),
              let end = profile.data.range(of: Data("</plist>".utf8), in: start.lowerBound..<profile.data.endIndex),
              let dictionary = try PropertyListSerialization.propertyList(from: profile.data.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any] else {
            throw OperationError.invalidParameters("Cannot inspect the provisioning profile's platform.")
        }
        // Enterprise in-house profiles may provision all devices instead of
        // listing UDIDs; either form is acceptable for the selected TV.
        let provisionsAllDevices = (dictionary["ProvisionsAllDevices"] as? Bool) == true
        guard (dictionary["Platform"] as? [String])?.contains("tvOS") == true,
              provisionsAllDevices || profile.deviceIDs.contains(where: { $0.caseInsensitiveCompare(udid) == .orderedSame }),
              profile.expirationDate > Date() else {
            throw OperationError.invalidParameters("A valid tvOS provisioning profile containing the selected Apple TV's UDID (or an enterprise all-devices profile) is required.")
        }
    }
    func stage(bundleID: String, url: URL, progress: @escaping @Sendable (TVUploadProgress) async throws -> Void = { _ in }) async throws {
        transferStatus = "正在连接 Apple TV 上传…"
        debugLog("[AppleTVUpload] Preparing the signed IPA for transfer.")
        lastTransferLog = .distantPast
        // The staged signed IPA must still exist; tmp staging used to
        // vanish mid-install on large packages (NSCocoa 260).
        guard FileManager.default.fileExists(atPath: url.path) else {
            let error = OperationError.invalidParameters("暂存的签名 IPA 已不存在（\(url.lastPathComponent)），请重新选择 IPA 安装。")
            status = error.localizedDescription; transferStatus = "上传到 Apple TV 失败。"
            throw error
        }
        // One reconnect-and-restage retry: a large upload that dies
        // mid-transfer invalidates the tunnel, and the old code
        // surfaced that as a hard failure (then busy on retry).
        for attempt in 0...1 {
            do {
                let connection = try await ready(force: attempt > 0)
                staged[bundleID] = try await connection.stageIPA(url) { event in
                    await self.reportTransfer(event)
                    try await progress(event)
                }
                return
            } catch {
                developer?.cancel(); developer = nil; readyAt = .distantPast
                let isUploadFailure: Bool = {
                    if let tvError = error as? TVInstallationError, case .uploadFailed = tvError { return true }
                    return false
                }()
                guard attempt == 0, isUploadFailure, !Task.isCancelled,
                      FileManager.default.fileExists(atPath: url.path) else {
                    readiness.send(.failure(error))
                    status = error.localizedDescription; transferStatus = "上传到 Apple TV 失败。"
                    debugLog("[AppleTVUpload] FAILED: \(error.localizedDescription)")
                    throw error
                }
                debugLog("[AppleTVUpload] Upload failed, reconnecting and retrying once: \(error.localizedDescription)")
                transferStatus = "上传中断，正在重新连接重试…"
            }
        }
    }
    private func reportTransfer(_ event: TVUploadProgress) {
        let message: String
        var logNow = true
        switch event {
        case .openingService: message = "正在打开 Apple TV 文件服务…"
        case .preparingDirectory: message = "正在准备 Apple TV 上传目录…"
        case .openingFile: message = "正在 Apple TV 上打开 IPA…"
        case let .uploading(completed, total):
            let sent = ByteCountFormatter.string(fromByteCount: completed, countStyle: .file)
            let size = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
            if completed == 0 {
                transferSampleTime = Date(); transferSampleBytes = 0; transferRate = 0
            } else {
                // Sample at most twice a second and smooth, so the rate
                // readout does not flicker between acknowledgement events.
                let now = Date()
                let elapsed = now.timeIntervalSince(transferSampleTime)
                if elapsed >= 0.5 {
                    let instant = Double(completed - transferSampleBytes) / elapsed
                    transferRate = transferRate == 0 ? instant : transferRate * 0.6 + instant * 0.4
                    transferSampleTime = now; transferSampleBytes = completed
                }
            }
            if transferRate > 0 && completed < total {
                let rate = ByteCountFormatter.string(fromByteCount: Int64(transferRate), countStyle: .file)
                message = "正在上传 \(sent) / \(size)…（\(rate)/s）"
            } else {
                message = "正在上传 \(sent) / \(size)…"
            }
            logNow = completed == 0 || completed == total || Date().timeIntervalSince(lastTransferLog) >= 2
        case .closingFile: message = "正在完成 Apple TV 上传…"
        case .complete: message = "上传完成，正在准备安装…"
        }
        transferStatus = message
        if logNow { debugLog("[AppleTVUpload] \(message)"); lastTransferLog = Date() }
    }
    func install(bundleID: String, expectedBundleID: String? = nil, version: String? = nil, build: String? = nil) async throws {
        guard let path = staged.removeValue(forKey: bundleID), let developer else { throw OperationError.invalidParameters("No package has been staged on the selected Apple TV.") }
        transferStatus = "正在 Apple TV 上安装…"
        do {
            try await developer.install(stagedPath: path, bundleIdentifier: expectedBundleID ?? bundleID, version: version, build: build)
            let icon = InstalledApp.appsDirectoryURL.appendingPathComponent(expectedBundleID ?? bundleID).appendingPathComponent("AppleTVIcon.png")
            try? FileManager.default.removeItem(at: icon)
            try? await developer.removeStagedIPA(path)
            transferStatus = nil
        } catch {
            transferStatus = "Apple TV 安装失败。"
            try? await developer.removeStagedIPA(path)
            throw error
        }
    }
    func inventory() async throws {
        guard !changingTV, leases == 0, !busy, inventoryTask == nil else { throw TVInstallationError.busy }
        let attempt = UUID()
        let task = Task<Void, Error> {
            leases = 1
            defer { leases = 0 }
            let apps = try await ready(force: true).lookupApps()
            try Task.checkCancellation()
            installedApps = apps
        }
        inventoryTask = task; inventoryAttempt = attempt
        defer { if inventoryAttempt == attempt { inventoryTask = nil; inventoryAttempt = nil } }
        try await task.value
    }
}
