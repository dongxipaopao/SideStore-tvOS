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
    private var pipelineOverride = false

    private init() {}

    public struct Configuration {
        public let profile: ALTProvisioningProfile
        public let certificate: ALTCertificate
        public let team: ALTTeam
    }

    /// True when the user turned enterprise mode on, or while a pipeline for
    /// an enterprise-installed app is running (refresh must stay enterprise
    /// even if a later personal install turned the global toggle off).
    public var isEnabled: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            return pipelineOverride || UserDefaults.standard.bool(forKey: enabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: enabledKey)
            debugLog("[EnterpriseSigning] Mode \(newValue ? "enabled" : "disabled").")
        }
    }

    public func beginPipelineEnterprise() {
        lock.lock(); pipelineOverride = true; lock.unlock()
    }

    public func endPipelineEnterprise() {
        lock.lock(); pipelineOverride = false; lock.unlock()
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

    public func shouldUseEnterprise(bundleIdentifiers: [String]) -> Bool {
        if UserDefaults.standard.bool(forKey: enabledKey) { return true }
        let marked = enterpriseBundleIDs
        return bundleIdentifiers.contains { marked.contains($0) }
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
        guard let profile = selectedProfile else {
            throw OperationError.invalidParameters(
                "Enterprise signing is on but no provisioning profile is selected. " +
                "Import the .mobileprovision in Settings -> Advanced -> Profile Management and select it under Enterprise Signing."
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

    /// Bundle ID the app must carry after signing: wildcard profiles keep the
    /// app's own ID, exact profiles force the profile's ID.
    public static func resolvedBundleIdentifier(for profile: ALTProvisioningProfile, target: String) -> String {
        isWildcard(profile.bundleIdentifier) ? target : profile.bundleIdentifier
    }
}
