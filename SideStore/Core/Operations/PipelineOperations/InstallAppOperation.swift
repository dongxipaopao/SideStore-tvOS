//
//  InstallAppOperation.swift
//  AltStore
//
//  Created by Riley Testut on 6/19/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

import UserNotifications
import UIKit
import Foundation
import Network
import CoreData
import SideSign

final class InstallAppOperation: BasePipelineOperation<InstallAppOperationContext, InstalledApp>, @unchecked Sendable {
    let storeApp: StoreApp?
    
    init(context: InstallAppOperationContext, app: any AppProtocol) throws {
        self.storeApp = app as? StoreApp
        try super.init(context: context)
        self.progress.totalUnitCount = 100
    }
    
    override func execute(parentProgress: Progress?) async throws -> InstalledApp {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[InstallAppOperation] execute() started")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[InstallAppOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await super.executePreconditionCheck(parentProgress: parentProgress)
        
        defer {
            self.removeRefreshedIPA()
        }
        
        guard
            let certificate = context.targetSigningCertificate,
            let resignedAppBundle = context.resignedAppBundle,
            let provisioningProfiles = context.provisioningProfiles
        else {
            throw OperationError.invalidParameters(
                "InstallAppOperation.execute: self.context.targetSigningCertificate or self.context.resignedAppBundle or self.context.provisioningProfiles is nil"
            )
        }

        #if !targetEnvironment(simulator)
        guard resignedAppBundle.provisioningProfile != nil else {
            throw OperationError.missingProvisioningProfile(reason: "Resigned app bundle '\(resignedAppBundle.bundleIdentifier)' is missing its embedded provisioning profile.")
        }
        #endif

        @Managed var appVersion = context.appVersion
        let storeBuildVersion = $appVersion.buildVersion
        
        let backgroundContext = self.context.dbBackgroundContext
        
        self.setProgress(10)
        let authTeam = try await AuthManager.shared.getAuthenticatedTeam()
        do {
            let installedApp = try await installApp(
                in: backgroundContext,
                certificate: certificate,
                resignedAppBundle: resignedAppBundle,
                provisioningProfiles: provisioningProfiles,
                storeBuildVersion: storeBuildVersion,
                authTeam: authTeam
            )
            self.context.installedApp = installedApp

            return installedApp
        } catch {

            throw error
        }
    }
    
    private func removeRefreshedIPA() {
        guard let fileURL = self.context.installedApp?.refreshedIPAURL else { return }
        
        if FileManager.default.fileExists(atPath: fileURL.path) {
            do {
                try FileManager.default.removeItem(at: fileURL)
                debugLog("[InstallAppOperation] Removed refreshed IPA")
            } catch {
                debugLog("[InstallAppOperation] Failed to remove refreshed .ipa: \(error)")
            }
        }
    }
    
    private func installApp(in backgroundContext: NSManagedObjectContext,
                            certificate: ALTCertificate,
                            resignedAppBundle: ALTApplication,
                            provisioningProfiles: [String: ALTProvisioningProfile],
                            storeBuildVersion: String?,
                            authTeam: ALTTeam) async throws -> InstalledApp
    {
        let (installedApp, isDifferentSideStore, bundleID, isSelfReinstall, isSideBackup) = try await backgroundContext.perform {
            let utis = resignedAppBundle.infoPlist[Bundle.Info.exportedUTIs] as? [[String: Any]]
            let isSideBackup = utis?.first?["UTTypeDescription"] as? String == "SideStore Backup App"
            
            if isSideBackup {
                let installedApp = try self.context.installedApp.flatMap { app in
                    backgroundContext.object(with: app.objectID) as? InstalledApp
                } ?? self.fetchOrCreateApp(
                    in: backgroundContext,
                    certificate: certificate,
                    resignedAppBundle: resignedAppBundle,
                    storeBuildVersion: storeBuildVersion,
                    authTeam: authTeam
                )
                return (installedApp, false, self.context.targetBundleIdentifier, false, true)
            }

            /* App */
            let installedApp = try self.fetchOrCreateApp(
                in: backgroundContext,
                certificate: certificate,
                resignedAppBundle: resignedAppBundle,
                storeBuildVersion: storeBuildVersion,
                authTeam: authTeam
            )
            
            let isDifferentSideStore = Self.isDifferentSideStoreContainer(installedApp, resignedAppBundle)
            if isDifferentSideStore {
                self.debugLog("""
                [WARN] Skipped inserting/updating into InstalledApp table for SideStore:
                    - Resigned Bundle ID: '\(resignedAppBundle.bundleIdentifier)'
                    - Active Container Bundle ID: '\(installedApp.resignedBundleIdentifier)'
                    Reason: A different bundle ID installs SideStore as a new app container which initializes its own database upon launch.
                            Hence we do not perist current change to prevent corruption of current sidestore's database entry.
                    
                """)
            } else {
                /* App Extensions */
                let installedExtensions = try self.fetchOrCreateExtensions(
                    for: resignedAppBundle,
                    installedApp: installedApp,
                    in: backgroundContext
                )
                installedApp.appExtensions = installedExtensions
                self.context.beginInstallationHandler?(installedApp)
                self.updateActiveAppsStatus(
                    for: installedApp,
                    provisioningProfiles: provisioningProfiles,
                    in: backgroundContext
                )
            }
            
            // This preserves our data in a serilized format that will be restored at boot onyl if installtion actually completed indicated by embedded provision uuid being different.
            let isSelfReinstall = !isDifferentSideStore &&
                                   installedApp.storeApp?.bundleIdentifier.range(of: Bundle.Info.appbundleIdentifier) != nil
            if isSelfReinstall {
                if let _ = provisioningProfiles[self.context.targetBundleIdentifier],
                   let appGroup = Bundle.main.altstoreAppGroup,
                   let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) 
                {
                    let jsonURL = containerURL.appendingPathComponent("StagedSelfReinstall.json")
                    
                    // Update refreshedDate inside the transient model context
                    installedApp.refreshedDate = Date()
                    
                    // Serialize the entire InstalledApp entity with all its composition relations
                    if let stagedData = installedApp.serialize(format: .json),
                       var dict = (try? JSONSerialization.jsonObject(with: stagedData, options: [])) as? [String: Any] {
                        dict["lastBundlePath"] = Bundle.main.bundlePath
                        
                        if let finalData = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]) {
                            try? finalData.write(to: jsonURL)
                            self.debugLog("[InstallAppOperation] Wrote recursively serialized staged self-reinstall metadata to JSON: \(jsonURL.path)")
                        }
                    }
                }
            }
            
            return (installedApp, isDifferentSideStore, self.context.targetBundleIdentifier, isSelfReinstall, false)
        }
        
        self.setProgress(30)
        
        // Self-reinstall background suspension
        if isSelfReinstall {
            self.handleSelfReinstallation(for: installedApp)
        }
        
        // Phase 2: App installation
        try await AppleTVManager.shared.install(bundleID: bundleID,
                                               expectedBundleID: resignedAppBundle.bundleIdentifier,
                                               version: resignedAppBundle.version,
                                               build: resignedAppBundle.buildVersion.isEmpty ? nil : resignedAppBundle.buildVersion)
        
        self.setProgress(90)
        
        // Phase 3: Post-install CoreData write — update refreshedDate
        if !isDifferentSideStore && !isSelfReinstall && !isSideBackup {
            await backgroundContext.perform {
                installedApp.refreshedDate = Date()
            }
        }
        
        self.setProgress(100)
        return installedApp
    }
    
    private static func isDifferentSideStoreContainer(_ installedApp: InstalledApp, _ resignedAppBundle: ALTApplication) -> Bool {
        return ((installedApp.bundleIdentifier == StoreApp.altstoreAppID) || resignedAppBundle.isAltStoreApp) &&
                (resignedAppBundle.bundleIdentifier != installedApp.resignedBundleIdentifier)
    }

    private func fetchOrCreateApp(in backgroundContext: NSManagedObjectContext,
                                  certificate: ALTCertificate,
                                  resignedAppBundle: ALTApplication,
                                  storeBuildVersion: String?,
                                  authTeam: ALTTeam) throws -> InstalledApp
    {
        guard let appBundleFingerprint = self.context.appBundleFingerprint else {
            throw OperationError.invalidParameters("InstallAppOperation: context.appBundleFingerprint is nil. CacheAppOperation must guarantee a fingerprint reference.")
        }
        
        let target = self.context.targetBundleIdentifier
        // Match by original ID as well as custom/resigned ID: an
        // overwrite that changes signing (personal <-> developer
        // certificate) changes the resigned ID, and matching only
        // custom/resigned created a second record for the same app.
        let predicate = NSPredicate(
            format: "(%K ==[c] %@) OR (%K ==[c] %@) OR (%K ==[c] %@)",
            #keyPath(InstalledApp.bundleIdentifier), self.context.bundleIdentifier,
            #keyPath(InstalledApp.customBundleIdentifier), target,
            #keyPath(InstalledApp.resignedBundleIdentifier), resignedAppBundle.bundleIdentifier
        )
        let candidates = InstalledApp.all(satisfying: predicate, in: backgroundContext)
        let corresponding = candidates.filter { self.context.recordCorrespondsToThisApp($0) }
        let foreignOwners = candidates.filter { !self.context.recordCorrespondsToThisApp($0) }

        // A record of a *different* app owning the resigned/custom ID
        // must never be renamed/updated into this app. (If a record
        // of this app also exists, the foreign one is a leftover
        // duplicate from a past mix-up: proceed with this app's own
        // record so recovery reinstalls work, and let maintenance
        // remove the duplicate record.)
        if corresponding.isEmpty, let foreign = foreignOwners.first {
            throw OperationError.invalidApp(reason:
                "已中止安装，防止覆盖错应用：重签后 bundle ID '\(resignedAppBundle.bundleIdentifier)' 已属于已安装的 '\(foreign.name)'（\(foreign.bundleIdentifier)），" +
                "与本次应用 '\(self.context.bundleIdentifier)' 不是同一个应用。请改选覆盖本应用 ID 的描述文件/证书，或先卸载 '\(foreign.name)' 再安装。")
        }
        for foreign in foreignOwners {
            self.debugLog("[InstallAppOperation] Ignoring duplicate record '\(foreign.name)' (\(foreign.bundleIdentifier), resigned '\(foreign.resignedBundleIdentifier)') while installing '\(self.context.bundleIdentifier)'; maintenance will remove the duplicate record only.")
        }

        func matchRank(_ record: InstalledApp) -> Int {
            var rank = 0
            if let installedApp = self.context.installedApp, record.objectID == installedApp.objectID { rank += 8 }
            if InstallAppOperationContext.bundleIDsEqual(record.resignedBundleIdentifier, resignedAppBundle.bundleIdentifier) { rank += 4 }
            if InstallAppOperationContext.bundleIDsEqual(record.customBundleIdentifier, target) { rank += 2 }
            if InstallAppOperationContext.bundleIDsEqual(record.bundleIdentifier, self.context.bundleIdentifier) { rank += 1 }
            return rank
        }
        let existingApp = corresponding.sorted {
            let lhsRank = matchRank($0), rhsRank = matchRank($1)
            if lhsRank != rhsRank { return lhsRank > rhsRank }
            return $0.installedDate < $1.installedDate
        }.first

        // Record the certificate that actually signed (developer
        // .p12 or personal account cert), not only overrides:
        // serial evidence is how Refresh tells developer apps
        // from personal ones (0.7.30).
        let customCertSerial = certificate.serialNumber
        let installedApp = try existingApp ?? InstalledApp(
                                resignedAppBundle: resignedAppBundle,
                                originalBundleIdentifier: self.context.bundleIdentifier,
                                certificateSerialNumber: customCertSerial,
                                storeBuildVersion: storeBuildVersion,
                                context: backgroundContext
                            )
        if !Self.isDifferentSideStoreContainer(installedApp, resignedAppBundle) {
            installedApp.update(
                resignedAppBundle: resignedAppBundle,
                certificateSerialNumber: customCertSerial,
                storeBuildVersion: storeBuildVersion
            )
            installedApp.certificateStatus = self.context.targetCertStatus ?? installedApp.certificateStatus
            installedApp.customBundleIdentifier = context.customBundleIdentifier
            installedApp.useMainProfile = context.useMainProfile
            installedApp.appBundleFingerprint = appBundleFingerprint
            let teamPredicate = NSPredicate(format: "%K == %@", #keyPath(Team.identifier), authTeam.identifier)
            if let team = Team.first(satisfying: teamPredicate, in: backgroundContext) {
                installedApp.team = team
            }
            if let storeApp {
                let storeAppInContext = backgroundContext.object(with: storeApp.objectID) as? StoreApp
                installedApp.storeApp = storeAppInContext
                
                if let contextTrack = self.context.releaseTrack {
                    // 1. If we downloaded a version with a known release track, overwrite the track record
                    installedApp.releaseTrack = contextTrack
                } else if installedApp.releaseTrack == nil {
                    // 2. Backward compatibility: if track was empty, initialize it with the store's active track
                    if let trackEntity = storeAppInContext?.latestSupportedVersion?.releaseTrack {
                        installedApp.releaseTrack = trackEntity
                    }
                }
            }
            // update alternate icon
            switch context.alternateIconMode {
                case .set(let alternateIconURL):
                    guard FileManager.default.fileExists(atPath: alternateIconURL.path) else { break }
                    installedApp.hasAlternateIcon = true
                    guard alternateIconURL != installedApp.alternateIconURL else { break }
                    do {
                        try FileManager.default.createDirectory(at: installedApp.alternateIconURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try FileManager.default.copyItem(
                            at: alternateIconURL,
                            to: installedApp.alternateIconURL,
                            shouldReplace: true
                        )
                        self.debugLog("[InstallAppOperation] Copied alternate icon at: \(alternateIconURL) to: \(installedApp.alternateIconURL)")
                    } catch {
                        self.debugLog("[InstallAppOperation] Failed to copy alternate icon: \(error)")
                    }
                case .remove:
                    try? FileManager.default.removeItem(at: installedApp.alternateIconURL)
                    installedApp.hasAlternateIcon = false
                case .preserve:
                    break
            }

            if let overrideProfile = self.context.overrideProvisioningProfile {
                ProfileManager.shared.assignProfile(uuid: overrideProfile.uuid, for: installedApp.bundleIdentifier)
                self.debugLog("[InstallAppOperation] Assigned profile '\(overrideProfile.name)' to installed app '\(installedApp.bundleIdentifier)'")
            }
        }

        return installedApp
    }

    private func fetchOrCreateExtensions(for resignedAppBundle: ALTApplication,
                                         installedApp: InstalledApp,
                                         in backgroundContext: NSManagedObjectContext) throws -> Set<InstalledExtension>
    {
        guard let targetAppBundle = self.context.targetAppBundle else {
            throw OperationError.invalidParameters("InstallAppOperation: targetAppBundle is missing in context.")
        }

        let originalExtensionsByFilename = Dictionary(
            targetAppBundle.appExtensions.map { ($0.fileURL.lastPathComponent, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var installedExtensions = Set<InstalledExtension>()
        
        for resignedAppExtensionBundle in resignedAppBundle.appExtensions {
            let filename = resignedAppExtensionBundle.fileURL.lastPathComponent
            guard let originalExtension = originalExtensionsByFilename[filename] else {
                throw OperationError.invalidParameters("InstallAppOperation: extension '\(filename)' not found in targetAppBundle.")
            }
            
            let targetParentBundleID = context.targetBundleIdentifier
            let resignedParentBundleID = resignedAppBundle.bundleIdentifier
            
            let originalAppExBundleID = originalExtension.bundleIdentifier
            let resignedBundleID = resignedAppExtensionBundle.bundleIdentifier
            var customAppExBundleID: String? = nil
            if context.customBundleIdentifier != nil {
                customAppExBundleID = resignedBundleID.replacingOccurrences(of: resignedParentBundleID, with: targetParentBundleID)
            }
            
            self.debugLog("""
            [InstallAppOperation] Extension Bundle Mapping:
              • targetParentBundleID   : \(targetParentBundleID)
              • resignedParentBundleID : \(resignedParentBundleID)
              • originalAppExBundleID  : \(originalAppExBundleID)
              • customAppExBundleID    : \(customAppExBundleID ?? "nil")
              • resignedAppExBundleID  : \(resignedBundleID)
            """)
            
            let installedExtension = try installedApp.appExtensions
                                            .first(where: { $0.resignedBundleIdentifier == resignedBundleID })
                                        ?? InstalledExtension(
                                            resignedAppExtensionBundle: resignedAppExtensionBundle,
                                            originalBundleIdentifier: originalAppExBundleID,
                                            context: backgroundContext
                                        )
            installedExtension.customBundleIdentifier = customAppExBundleID
            installedExtension.update(resignedAppExtensionBundle: resignedAppExtensionBundle)
            installedExtensions.insert(installedExtension)
        }

        return installedExtensions
    }

    private func updateActiveAppsStatus(for installedApp: InstalledApp,
                                        provisioningProfiles: [String: ALTProvisioningProfile],
                                        in backgroundContext: NSManagedObjectContext
    ){
        // The TV enforces its own provisioning limits. Do not apply iPhone
        // slot/deactivation rules to a remote tvOS installation.
        installedApp.isActive = true
    }
        
    private func suspendToHomeScreen() async {
        let handler = self.context.handler.installAppHandler
        await handler.suspendToHomeScreen()
    }

    private func handleSelfReinstallation(for installedApp: InstalledApp) {
        // Stop keepalive background services unconditionally so the process can suspend cleanly
        BackgroundServiceManager.stop()

        // Reinstalling ourself will hang until we leave the app, so we need to exit it without force closing
        Task.detached {
            let bgTaskID = await MainActor.run {
                UIApplication.shared.beginBackgroundTask(withName: "SelfReinstall", expirationHandler: nil)
            }
            defer {
                if bgTaskID != .invalid {
                    Task { @MainActor in UIApplication.shared.endBackgroundTask(bgTaskID) }
                }
            }

            try? await Task.sleep(nanoseconds: AppConstants.Installation.selfInstallSuspendDelayNs)

            let handler = self.context.handler.installAppHandler
            guard await handler.isAppInForeground() else {
                self.debugLog("[InstallAppOperation] We are not in the foreground, let's not do anything")
                return
            }
            
            let delaySeconds = AppConstants.Installation.selfInstallSuspendDelayNs / 1_000_000_000
            self.debugLog("[InstallAppOperation] We are still installing after \(delaySeconds) seconds")
            
            await self.suspendToHomeScreen()

            // #if !os(tvOS)
            // let settings = await UNUserNotificationCenter.current().notificationSettings()
            // switch settings.authorizationStatus {
            //     case .authorized, .ephemeral, .provisional:
            //         self.verboseLog("[InstallAppOperation] Notifications are enabled")
            //
            //         let content = UNMutableNotificationContent()
            //         content.title = "Refreshing..."
            //         content.body = "SideStore will automatically move to the homescreen to finish refreshing!"
            //         let notification = UNNotificationRequest(identifier: Bundle.Info.appbundleIdentifier + ".FinishRefreshNotification", content: content, trigger: UNTimeIntervalNotificationTrigger(timeInterval: 2, repeats: false))
            //         try? await UNUserNotificationCenter.current().add(notification)
            //         
            //         await self.suspendToHomeScreen()
            //
            //     default:
            //         self.verboseLog("[InstallAppOperation] Notifications are not enabled")
            //
            //         await withTaskGroup(of: Void.self) { group in
            //             group.addTask { await handler.requestBackgroundSuspension() }
            //             group.addTask { try? await Task.sleep(nanoseconds: 5_000_000_000) }
            //             _ = await group.next()
            //             group.cancelAll()
            //         }
            //         await self.suspendToHomeScreen()
            //     }
            // #else
            // NotificationCenter.default.post(name: NSNotification.Name("TVTopShelfItemsDidChangeNotification"), object: nil)
            // await handler.requestBackgroundSuspension()
            // await self.suspendToHomeScreen()
            // #endif
        }
    }
    

}
