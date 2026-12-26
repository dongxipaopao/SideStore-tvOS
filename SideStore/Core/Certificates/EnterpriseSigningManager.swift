//
//  EnterpriseSigningManager.swift
//  SideStore
//
//  Enterprise / in-house signing mode: sign with an imported .p12 +
//  .mobileprovision pair instead of a personal Apple ID. The UDID lives in
//  the provisioning profile, not in the certificate, so both files are
//  required. Personal Apple ID signing stays available when this is off.
//

import Foundation
import SideSign

public final class EnterpriseSigningManager: @unchecked Sendable {
    public static let shared = EnterpriseSigningManager()

    private let enabledKey = "enterpriseSigningEnabled"
    private let profileUUIDKey = "enterpriseSigningProfileUUID"
    private let enterpriseBundleIDsKey = "enterpriseSigningBundleIDs"
    private let lock = NSLock()
    /// Per-pipeline signing decision: true = enterprise/developer
    /// certificate, false = personal account (suppresses the global
    /// toggle for this pipeline), nil = no pipeline running.
    private var pipelineOverride: Bool?
    private var pipelineProfileUUID: UUID?
    /// One-shot signing choice from the install dialog, keyed by bundle
    /// ID ("" = bundle ID not known yet, e.g. remote-URL install).
    /// Consumed by the install pipeline; refresh never consumes it.
    private var pendingInstallChoices: [String: Bool] = [:]

    private init() {}

    public struct Configuration {
        public let profile: ALTProvisioningProfile
        public let certificate: ALTCertificate
        public let team: ALTTeam
    }

    /// Effective enterprise state for the current pipeline. The global
    /// toggle alone must never decide how an existing app is signed:
    /// every pipeline pins its own decision (see PipelineRunner), and a
    /// personal pipeline suppresses enterprise even when the toggle is
    /// on. Outside a pipeline this reflects the settings toggle.
    public var isEnabled: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            return pipelineOverride ?? UserDefaults.standard.bool(forKey: enabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: enabledKey)
            debugLog("[EnterpriseSigning] Mode \(newValue ? "enabled" : "disabled").")
        }
    }

    public func beginPipeline(enterprise: Bool, profileUUID: UUID? = nil) {
        lock.lock(); pipelineOverride = enterprise; pipelineProfileUUID = profileUUID; lock.unlock()
    }

    public func endPipeline() {
        lock.lock(); pipelineOverride = nil; pipelineProfileUUID = nil; lock.unlock()
    }

    // MARK: - One-shot install choice

    /// Records the signing choice made in the install dialog for the
    /// next install/update/reinstall of this bundle ID. Refresh never
    /// consumes it, so a stale choice cannot convert apps later.
    public func requestInstallChoice(enterprise: Bool, bundleIdentifier: String?) {
        lock.lock(); defer { lock.unlock() }
        pendingInstallChoices[(bundleIdentifier ?? "").lowercased()] = enterprise
    }

    public func peekInstallChoice(bundleIdentifiers: [String]) -> Bool? {
        lock.lock(); defer { lock.unlock() }
        for id in bundleIdentifiers {
            if let choice = pendingInstallChoices[id.lowercased()] { return choice }
        }
        return pendingInstallChoices[""]
    }

    @discardableResult
    public func consumeInstallChoice(bundleIdentifiers: [String]) -> Bool? {
        lock.lock(); defer { lock.unlock() }
        for id in bundleIdentifiers {
            if let choice = pendingInstallChoices.removeValue(forKey: id.lowercased()) { return choice }
        }
        return pendingInstallChoices.removeValue(forKey: "")
    }

    /// Drops any unconsumed one-shot install choices. A choice is
    /// recorded in the install dialog for the install that follows
    /// immediately; if that install fails before the signing
    /// decision (e.g. preflight), the leftover choice — especially
    /// the empty-key one recorded when the bundle ID was still a
    /// placeholder — must not be consumed by a later install of a
    /// different app and flip its signing mode.
    public func clearPendingInstallChoices() {
        lock.lock(); defer { lock.unlock() }
        if !pendingInstallChoices.isEmpty {
            debugLog("[EnterpriseSigning] Clearing \(pendingInstallChoices.count) unconsumed install choice(s).")
            pendingInstallChoices.removeAll()
        }
    }

    // MARK: - Per-app enterprise binding

    public var enterpriseBundleIDs: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: enterpriseBundleIDsKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: enterpriseBundleIDsKey) }
    }

    public func markEnterpriseInstalled(bundleIdentifier: String) {
        guard !bundleIdentifier.isEmpty else { return }
        var ids = enterpriseBundleIDs; ids.insert(bundleIdentifier); enterpriseBundleIDs = ids
    }

    public func unmarkEnterpriseInstalled(bundleIdentifier: String) {
        var ids = enterpriseBundleIDs; ids.remove(bundleIdentifier); enterpriseBundleIDs = ids
    }

    /// True only for apps recorded as installed with the enterprise /
    /// developer certificate (.p12 + .mobileprovision). The global
    /// toggle does not count: turning enterprise mode on must not
    /// reclassify personal-account apps. Developer-certificate apps
    /// need no refresh; they live until the profile expires.
    public func isEnterpriseInstalled(bundleIdentifiers: [String]) -> Bool {
        let marked = enterpriseBundleIDs
        return bundleIdentifiers.contains { marked.contains($0) }
    }

    /// Profile used to convert/sign with the developer certificate
    /// while keeping the app's own bundle ID. An exact profile only
    /// authorizes its own ID on paper; whether tvOS accepts the
    /// kept-ID signature is decided by the TV at install time, and
    /// a rejection surfaces as an install error instead of silently
    /// renaming the app onto another app's ID/container.
    public func conversionProfile(forBundleIdentifier bundleIdentifier: String) -> ALTProvisioningProfile? {
        readyProfiles().first
    }

    public func canConvertToDeveloperCertificate(bundleIdentifier: String) -> Bool {
        conversionProfile(forBundleIdentifier: bundleIdentifier) != nil
    }

    /// Developer-signing evidence, any one of which is enough
    /// (0.7.30: the old serial-AND-expiry conjunction missed
    /// developer-installed apps whose record expiry had been
    /// rewritten by a personal refresh, so Refresh kept touching
    /// them -- user screenshot 2026-12-26, XiMPlayer/Odyssey/
    /// Mario Tennis spinning while 349-day apps were skipped):
    /// - binding record mark;
    /// - recorded certificate serial equals an imported
    ///   developer certificate's serial (personal certs never
    ///   match the imported .p12), regardless of recorded expiry;
    /// - no recorded serial and expiry more than 30 days out
    ///   (a personal free-account profile lives 7 days; a
    ///   long expiry with no serial is a pre-marking developer
    ///   install). A recorded non-developer serial vetoes the
    ///   expiry evidence, so a personal-signed app is never
    ///   adopted on expiry alone.
    /// Adopted apps are written into the binding record.
    public func adoptIfDeveloperSigned(bundleIdentifiers: [String],
                                       certificateSerialNumber: String?,
                                       expirationDate: Date) -> Bool {
        if isEnterpriseInstalled(bundleIdentifiers: bundleIdentifiers) { return true }
        let cleanSerial = { (value: String) in
            value.uppercased().filter { $0.isHexDigit }
        }
        let serial = certificateSerialNumber.map(cleanSerial) ?? ""
        var developerSigned = false
        if !serial.isEmpty {
            developerSigned = ProfileManager.shared.getAllLocalProfiles().contains { profile in
                guard let certificate = ProfileManager.shared.getMatchingCertificate(for: profile)
                else { return false }
                return cleanSerial(certificate.serialNumber) == serial
            }
        } else if expirationDate > Date().addingTimeInterval(30 * 24 * 60 * 60) {
            developerSigned = true
        }
        guard developerSigned else { return false }
        if let primary = bundleIdentifiers.first {
            markEnterpriseInstalled(bundleIdentifier: primary)
        }
        debugLog("[EnterpriseSigning] Adopted already developer-signed app \(bundleIdentifiers.first ?? "?") into binding record.")
        return true
    }

    /// Expiry of the imported profile that signed one of these bundle IDs
    /// (selected profile first), or nil when no imported profile matches.
    public func profileExpirationDate(bundleIdentifiers: [String]) -> Date? {
        let profiles = ProfileManager.shared.getAllLocalProfiles()
        let selected = selectedProfileUUID
        let matching = profiles.filter { profile in
            bundleIdentifiers.contains {
                Self.bundleIdentifier($0, matches: profile)
                    || $0.caseInsensitiveCompare(profile.bundleIdentifier) == .orderedSame
            }
        }
        return matching.sorted { ($0.uuid == selected ? 0 : 1) < ($1.uuid == selected ? 0 : 1) }
            .first?.expirationDate
    }

    /// Imported profiles that can sign right now (unexpired + matching .p12
    /// with private key), selected profile first.
    public func readyProfiles() -> [ALTProvisioningProfile] {
        let ready = ProfileManager.shared.getAllLocalProfiles()
            .filter { ProfileManager.shared.isProfileReadyToSign($0) }
        guard let selected = selectedProfileUUID else { return ready }
        return ready.sorted { ($0.uuid == selected ? 0 : 1) < ($1.uuid == selected ? 0 : 1) }
    }

    public var selectedProfileUUID: UUID? {
        get {
            guard let string = UserDefaults.standard.string(forKey: profileUUIDKey) else { return nil }
            return UUID(uuidString: string)
        }
        set {
            UserDefaults.standard.set(newValue?.uuidString, forKey: profileUUIDKey)
        }
    }

    public var selectedProfile: ALTProvisioningProfile? {
        guard let uuid = selectedProfileUUID else { return nil }
        return ProfileManager.shared.getProfile(uuid: uuid)
    }

    /// Validates the pair and turns enterprise mode on with this profile.
    public func select(profile: ALTProvisioningProfile) throws {
        try Self.validate(profile: profile)
        selectedProfileUUID = profile.uuid
        isEnabled = true
        debugLog("[EnterpriseSigning] Selected profile '\(profile.name)' team \(profile.teamIdentifier) bundle \(profile.bundleIdentifier).")
    }

    public func disable() {
        isEnabled = false
    }

    /// Non-nil only when enterprise mode is on. Throws a user-readable error
    /// when it is on but the pair is missing, expired, or has no private key,
    /// so installs fail loudly instead of silently falling back to Apple ID.
    public func configuration() throws -> Configuration? {
        guard isEnabled else { return nil }
        lock.lock(); let pipelineUUID = pipelineProfileUUID; lock.unlock()
        guard let profile = pipelineUUID.flatMap({ ProfileManager.shared.getProfile(uuid: $0) }) ?? selectedProfile else {
            throw OperationError.invalidParameters(
                "Enterprise signing is on but no provisioning profile is selected. " +
                "Import the .mobileprovision in Settings -> Advanced -> Profile Management and select it under Enterprise Signing."
            )
        }
        let certificate = try Self.validate(profile: profile)
        let team = ALTTeam(identifier: profile.teamIdentifier, name: profile.teamName, type: .organization)
        return Configuration(profile: profile, certificate: certificate, team: team)
    }

    /// Configuration for a per-app developer-signing decision,
    /// independent of the global enterprise toggle: an app that is
    /// already developer-signed (or converting) must never fall
    /// back to personal signing just because the toggle is off.
    /// Throws when no ready profile/certificate pair exists so the
    /// operation fails loudly instead of silently downgrading.
    public func configurationForDeveloperSigning(preferredProfile: ALTProvisioningProfile?) throws -> Configuration {
        guard let profile = preferredProfile ?? readyProfiles().first else {
            throw OperationError.invalidParameters(
                "该应用已用开发者证书签名，但现在没有可用的描述文件+证书，已中止以免回退个人账号签名（7 天）。" +
                "请在设置里导入 .p12 和 .mobileprovision 后重试。"
            )
        }
        let certificate = try Self.validate(profile: profile)
        let team = ALTTeam(identifier: profile.teamIdentifier, name: profile.teamName, type: .organization)
        return Configuration(profile: profile, certificate: certificate, team: team)
    }

    public func teamIfEnabled() throws -> ALTTeam? {
        try configuration()?.team
    }

    @discardableResult
    private static func validate(profile: ALTProvisioningProfile) throws -> ALTCertificate {
        guard profile.expirationDate > Date() else {
            throw OperationError.invalidParameters(
                "Enterprise provisioning profile '\(profile.name)' expired on \(profile.expirationDate). Import a current .mobileprovision."
            )
        }
        guard let certificate = ProfileManager.shared.getMatchingCertificate(for: profile) else {
            throw OperationError.invalidParameters(
                "No imported .p12 with private key matches enterprise profile '\(profile.name)'. " +
                "Import the matching certificate in Settings -> Advanced -> Certificate Management first."
            )
        }
        return certificate
    }

    // MARK: - Bundle ID matching

    public static func isWildcard(_ profileBundleIdentifier: String) -> Bool {
        profileBundleIdentifier == "*" || profileBundleIdentifier.hasSuffix(".*") || profileBundleIdentifier.hasSuffix("*")
    }

    public static func bundleIdentifier(_ bundleIdentifier: String, matches profile: ALTProvisioningProfile) -> Bool {
        let pattern = profile.bundleIdentifier
        if pattern == "*" { return true }
        if pattern.hasSuffix(".*") {
            let prefix = String(pattern.dropLast(2))
            return bundleIdentifier.caseInsensitiveCompare(prefix) == .orderedSame
                || bundleIdentifier.lowercased().hasPrefix(prefix.lowercased() + ".")
        }
        if pattern.hasSuffix("*") {
            return bundleIdentifier.lowercased().hasPrefix(String(pattern.dropLast()).lowercased())
        }
        return bundleIdentifier.caseInsensitiveCompare(pattern) == .orderedSame
    }

    /// Bundle ID the app carries after signing: always the app's
    /// own target ID, for wildcard and exact profiles alike.
    /// Renaming to an exact profile's ID made every game signed
    /// with the single exact profile overwrite the same TV
    /// container; keeping the ID lets apps coexist if tvOS
    /// accepts the signature, and fail loudly if it does not.
    public static func resolvedBundleIdentifier(for profile: ALTProvisioningProfile, target: String) -> String {
        target
    }
}

extension InstalledApp {
    /// Signed with an imported enterprise / developer certificate
    /// (.p12 + .mobileprovision): no refresh, valid until the profile
    /// expires. Personal free-account apps keep the 7-day refresh cycle.
    var isDeveloperCertificateSigned: Bool {
        EnterpriseSigningManager.shared.adoptIfDeveloperSigned(
            bundleIdentifiers: [bundleIdentifier, resignedBundleIdentifier, customBundleIdentifier].compactMap { $0 },
            certificateSerialNumber: certificateSerialNumber,
            expirationDate: expirationDate
        )
    }

    /// When the signing profile expires. Falls back to the recorded
    /// expiration date if the profile is no longer imported.
    var developerCertificateExpirationDate: Date {
        EnterpriseSigningManager.shared.profileExpirationDate(
            bundleIdentifiers: [bundleIdentifier, resignedBundleIdentifier, customBundleIdentifier].compactMap { $0 }
        ) ?? expirationDate
    }

    var developerCertificateDaysRemaining: Int {
        max(0, Calendar.current.dateComponents([.day], from: Date(), to: developerCertificateExpirationDate).day ?? 0)
    }
}
