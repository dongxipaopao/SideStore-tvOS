//
//  ResignAppOperation.swift
//  AltStore
//
//  Created by Riley Testut on 6/7/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

@preconcurrency import UIKit
import Foundation
import SideSign

final class ResignAppOperation: BasePipelineOperation<InstallAppOperationContext, ALTApplication>, @unchecked Sendable {
    
    override func execute(parentProgress: Progress?) async throws -> ALTApplication {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[ResignAppOperation] execute() started")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[ResignAppOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await super.executePreconditionCheck(parentProgress: parentProgress)
        
        let team = try await AuthManager.shared.getAuthenticatedTeam()
        guard
            let appBundle = self.context.targetAppBundle,
            let profiles = self.context.provisioningProfiles,
            let certificate = self.context.targetSigningCertificate
        else {
            throw OperationError.invalidParameters("ResignAppOperation.main: " +
                                                   "self.context.targetAppBundle or " +
                                                   "self.context.provisioningProfiles or " +
                                                   "self.context.targetSigningCertificate is nil")
        }
        
        try await AppleTVManager.shared.validate(appBundle)
        for profile in profiles.values { try await AppleTVManager.shared.validateProfile(profile) }
        debugLog("[ResignAppOperation] Resigning app \(self.context.bundleIdentifier)...")

        // The bundle about to be rewritten must belong to this app:
        // its original ID, the explicit target/custom ID, the record's
        // resigned ID, or a personal-account team-suffixed variant.
        // Anything else means a wrong/cached package, and rewriting it
        // to the target ID would install it over a different app.
        try self.validateSourceBundleIdentity(appBundle)

        self.setProgress(5)

        let effectiveBundleId = self.context.targetBundleIdentifier
        let appBundleURL = try await self.prepareAppBundle(for: appBundle, profiles: profiles, appexBundleIds: context.appexBundleIds ?? [:])

        self.setProgress(40)

        let resignedAppURL = try await self.resignAppBundle(at: appBundleURL, team: team, certificate: certificate, profiles: Array(profiles.values))
        guard let resignedAppBundle = ALTApplication(fileURL: resignedAppURL) else {
            throw OperationError.invalidApp(reason: "Could not load resigned app bundle at '\(resignedAppURL.lastPathComponent)'")
        }
        // Final identity must be exactly the ID prepare() validated.
        let expectedFinalID = self.expectedFinalBundleIdentifier(profiles: profiles)
        guard InstallAppOperationContext.bundleIDsEqual(resignedAppBundle.bundleIdentifier, expectedFinalID) else {
            throw OperationError.invalidApp(reason:
                "已中止安装，防止覆盖错应用：重签后 bundle ID 是 '\(resignedAppBundle.bundleIdentifier)'，与预期 '\(expectedFinalID)' 不一致。")
        }
        
        self.debugLog("[ResignAppOperation] Resigned app \(self.context.bundleIdentifier) to \(resignedAppBundle.bundleIdentifier).")
        self.setProgress(100)
        
        return resignedAppBundle
    }

    
    private func prepareAppBundle(for targetAppBundle: ALTApplication, profiles: [String: ALTProvisioningProfile], appexBundleIds: [String: String]) async throws -> URL {

        let bundleIdentifier = context.targetBundleIdentifier
        let finalBundleIdentifier: String
        if let profile = context.useMainProfile ? profiles.values.first : profiles[bundleIdentifier] {
            finalBundleIdentifier = profile.bundleIdentifier
        } else {
            finalBundleIdentifier = bundleIdentifier
        }
        
        // Use customized bundle ID if applicable
        let fileURL = targetAppBundle.fileURL

        let appBundleURL = self.context.temporaryDirectory.appendingPathComponent("App.app")
        if fileURL.path != appBundleURL.path {
            if FileManager.default.fileExists(atPath: appBundleURL.path) {
                try FileManager.default.removeItem(at: appBundleURL)
            }
            try FileManager.default.copyItem(at: fileURL, to: appBundleURL)
        }
        
        guard let appBundle = ALTApplication(fileURL: appBundleURL) else {
            throw OperationError.missingAppBundle(reason: "Could not load bundle at '\(appBundleURL.lastPathComponent)'")
        }
        // Preserve the tvOS app's URL schemes; no iPhone launch helpers are injected.
        let additionalValues: [String: Any] = [:]

        // Prepare app
        try self.prepare(appBundle, bundleID: bundleIdentifier, additionalInfoDictionaryValues: additionalValues, profiles: profiles, appexBundleIds: appexBundleIds, isMainApp: true)
        try self.removeMissingAppExtensionReferences(from: appBundle)
        
        for appExtension in appBundle.appExtensions {
            let updatedAppExBundleId = appExtension.bundleIdentifier.replacingOccurrences(of: targetAppBundle.bundleIdentifier, with: bundleIdentifier)
            try self.prepare(appExtension, bundleID: updatedAppExBundleId, profiles: profiles, appexBundleIds: appexBundleIds)
        }
        
        return appBundleURL
    }
    
    private func validateSourceBundleIdentity(_ appBundle: ALTApplication) throws {
        let sourceID = appBundle.bundleIdentifier
        var allowedIDs = [context.bundleIdentifier, context.targetBundleIdentifier]
        if let custom = context.customBundleIdentifier { allowedIDs.append(custom) }
        if let installedApp = context.installedApp {
            // Accessing managed-object fields off its context is
            // already done elsewhere in this pipeline for IDs; keep
            // to plain string fields.
            allowedIDs.append(installedApp.bundleIdentifier)
            allowedIDs.append(installedApp.resignedBundleIdentifier)
            if let custom = installedApp.customBundleIdentifier { allowedIDs.append(custom) }
        }
        let isAllowed = allowedIDs.contains { InstallAppOperationContext.bundleIDsEqual(sourceID, $0) }
            || allowedIDs.contains { sourceID.lowercased().hasPrefix($0.lowercased() + ".") }
            || InstallAppOperationContext.isKnownBundleIDAlias(sourceID, context.bundleIdentifier)
            || context.bundleIdentifier == StoreApp.dolphinAppID
            || (sourceID.isAltStoreAppID && context.bundleIdentifier.isAltStoreAppID)
        guard isAllowed else {
            throw OperationError.invalidApp(reason:
                "已中止安装，防止覆盖错应用：待重签的包 bundle ID 是 '\(sourceID)'，与本次应用 '\(context.bundleIdentifier)'（目标 '\(context.targetBundleIdentifier)'）不对应。" +
                "可能是缓存串包，请重新选择正确的 IPA 安装。")
        }
    }

    private func expectedFinalBundleIdentifier(profiles: [String: ALTProvisioningProfile]) -> String {
        let target = context.targetBundleIdentifier
        if let mapped = context.appexBundleIds?[target] { return mapped }
        let profile = context.useMainProfile ? profiles.values.first : profiles[target]
        guard let profile else { return target }
        return EnterpriseSigningManager.resolvedBundleIdentifier(for: profile, target: target)
    }

    private func prepare(_ appBundle: ALTApplication, bundleID identifier: String?, additionalInfoDictionaryValues: [String: Any] = [:], profiles: [String: ALTProvisioningProfile], appexBundleIds: [String: String], isMainApp: Bool = false) throws {
        guard let identifier else {
            throw OperationError.invalidParameters("Bundle is missing bundle identifier.")
        }
        guard let profile = context.useMainProfile ? profiles.values.first : profiles[identifier] else {
            throw OperationError.missingProvisioningProfile(reason: "No provisioning profile found for identifier '\(identifier)'.")
        }
        guard var parser = try? InfoPlistParser(plistURL: appBundle.infoPlistURL) else {
            throw OperationError.missingInfoPlist(reason: "Could not read Info.plist for bundle '\(identifier)'.")
        }
        var infoDictionary = parser.rawDictionary as [String: Any]
        
        // Wildcard (enterprise) profiles keep the app's own bundle ID;
        // exact profiles force the profile's bundle ID.
        let newBundleID = appexBundleIds[identifier]
            ?? EnterpriseSigningManager.resolvedBundleIdentifier(for: profile, target: identifier)

        if isMainApp {
            // The main app may only be renamed for an explicit reason:
            // it already is the target/custom ID, a personal-account
            // team suffix, an exact override profile, or the record's
            // existing resigned ID. Anything else is a silent rename
            // onto some other app's ID and must abort before signing.
            let target = context.targetBundleIdentifier
            let isExactProfileRename = !EnterpriseSigningManager.isWildcard(profile.bundleIdentifier)
                && InstallAppOperationContext.bundleIDsEqual(newBundleID, profile.bundleIdentifier)
                && context.overrideProvisioningProfile?.uuid == profile.uuid
            let isAllowedFinalID = InstallAppOperationContext.bundleIDsEqual(newBundleID, target)
                || InstallAppOperationContext.bundleIDsEqual(newBundleID, context.bundleIdentifier)
                || InstallAppOperationContext.bundleIDsEqual(newBundleID, "\(target).\(profile.teamIdentifier)")
                || InstallAppOperationContext.bundleIDsEqual(newBundleID, context.installedApp?.resignedBundleIdentifier)
                || isExactProfileRename
                || (newBundleID.isAltStoreAppID && context.bundleIdentifier.isAltStoreAppID)
            guard isAllowedFinalID else {
                throw OperationError.invalidApp(reason:
                    "已中止安装，防止覆盖错应用：应用 '\(context.bundleIdentifier)' 将被改名为 bundle ID '\(newBundleID)'，但没有明确的改名理由（目标 '\(target)'）。" +
                    "请改选覆盖本应用 ID 的描述文件/证书后重试。")
            }
            if isExactProfileRename,
               !InstallAppOperationContext.bundleIDsEqual(newBundleID, target) {
                debugLog("[ResignAppOperation] Exact profile '\(profile.name)' explicitly renames '\(target)' to '\(newBundleID)'.")
            }
            if context.customBundleIdentifier != nil,
               !InstallAppOperationContext.bundleIDsEqual(target, context.bundleIdentifier) {
                debugLog("[ResignAppOperation] Custom bundle ID clone: '\(context.bundleIdentifier)' -> '\(target)' (final '\(newBundleID)').")
            }
            // Even an explicit rename must not land on another
            // installed app's ID.
            try context.validateFinalBundleIdentifier(newBundleID, reason: "重签目标 ID")
        }

        infoDictionary[kCFBundleIdentifierKey as String] = newBundleID

        // Fix-up BGTaskScheduler identifiers so they stay under the new bundle ID.
        // Otherwise bg register() and submit() both succeed and the handler is never
        // called, with no error surfaced to the app.
        if identifier != newBundleID, let taskIDs = infoDictionary["BGTaskSchedulerPermittedIdentifiers"] as? [String] {
            let taskIDs = self.rewrittenTaskSchedulerIdentifiers(taskIDs, from: identifier, to: newBundleID)
            infoDictionary["BGTaskSchedulerPermittedIdentifiers"] = taskIDs
        }

        infoDictionary.removeValue(forKey: "DTXcode")
        infoDictionary.removeValue(forKey: "DTXcodeBuild")

        for (key, value) in additionalInfoDictionaryValues {
            infoDictionary[key] = value
        }

        if let customPlist = context.customInfoPlistByBundleID[identifier] {
            for (key, value) in customPlist {
                if key == (kCFBundleIdentifierKey as String) || key == "CFBundleIdentifier" {
                    continue
                }
                infoDictionary[key] = value
            }
        }

        if let appGroups = profile.entitlements[.appGroups] as? [String] {
            // To keep file providers working, remap the NSExtensionFileProviderDocumentGroup, if there is one.
            if var extensionInfo = infoDictionary["NSExtension"] as? [String: Any],
                let appGroup = extensionInfo["NSExtensionFileProviderDocumentGroup"] as? String,
                let localAppGroup = appGroups.filter({ $0.contains(appGroup) }).min(by: { $0.count < $1.count }) {
                extensionInfo["NSExtensionFileProviderDocumentGroup"] = localAppGroup
                infoDictionary["NSExtension"] = extensionInfo
            }
        }
        
        try InfoPlistParser(dictionary: infoDictionary).write(to: appBundle.infoPlistURL)
        
        // Remove _CodeSignature folder (if it exists) because it will be added when resigning and it may have files that aren't overwritten when resigning
        // These files might be the cause of some ApplicationVerificationFailed errors
        let codeSignatureURL = appBundle.fileURL.appendingPathComponent("_CodeSignature")
        if FileManager.default.fileExists(atPath: codeSignatureURL.path) {
            try FileManager.default.removeItem(at: codeSignatureURL)
            self.verboseLog("[ResignAppOperation] Removed _CodeSignature folder at \(codeSignatureURL.path)")
        }
    }
    
    private func resignAppBundle(at fileURL: URL, team: ALTTeam, certificate: ALTCertificate, profiles: [ALTProvisioningProfile]) async throws -> URL {
        let signer = ALTSigner(team: team, certificate: certificate)
        try await signer.signApp(at: fileURL, provisioningProfiles: profiles, progress: nil)
        return fileURL
    }
    
    private func removeMissingAppExtensionReferences(from appBundle: ALTApplication) throws {
        // If app extensions have been removed from an app (either by AltStore or the developer),
        // we must remove all references to them from SC_Info/Manifest.plist (if it exists).
        
        let scInfoURL = appBundle.fileURL.appendingPathComponent("SC_Info")
        let manifestPlistURL = scInfoURL.appendingPathComponent("Manifest.plist")
        
        guard let manifestPlist = try? InfoPlistParser(plistURL: manifestPlistURL),
              let sinfReplicationPaths = manifestPlist.rawDictionary["SinfReplicationPaths"] as? [String] else { return }
        
        // Remove references to missing files.
        let filteredReplicationPaths = sinfReplicationPaths.filter { path in
            guard let fileURL = URL(string: path, relativeTo: appBundle.fileURL) else { return false }
            
            let fileExists = FileManager.default.fileExists(atPath: fileURL.path)
            return fileExists
        }
        
        var updatedManifest = manifestPlist.rawDictionary
        updatedManifest["SinfReplicationPaths"] = filteredReplicationPaths
        
        // Save updated Manifest.plist to disk.
        try InfoPlistParser(dictionary: updatedManifest).write(to: manifestPlistURL)
    }

    private func rewrittenTaskSchedulerIdentifiers(_ taskIDs: [String], from originalBundleID: String, to newBundleID: String) -> [String] {
        var seen = Set<String>()
        var rewrittenTaskIDs = [String]()
        for taskID in taskIDs {
            let rewritten: String
            if taskID == newBundleID || taskID.hasPrefix(newBundleID + ".") {
                rewritten = taskID
            } else if taskID == originalBundleID || taskID.hasPrefix(originalBundleID + ".") {
                rewritten = newBundleID + taskID.dropFirst(originalBundleID.count)
            } else {
                rewritten = taskID
            }
            if seen.insert(rewritten).inserted {
                rewrittenTaskIDs.append(rewritten)
            }
        }
        return rewrittenTaskIDs
    }
}
