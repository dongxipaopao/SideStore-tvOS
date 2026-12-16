//
//  MaintenanceManager.swift
//  SideStore
//
//  Created by Magesh K on 22/08/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import CoreData
import SideSign

public final class MaintenanceManager {
    public static let shared = MaintenanceManager()

    // Increment this counter whenever you want to trigger another maintenance pass in future updates
    public static let currentMaintenanceCounter = 7

    public static let maintenanceCounterFileName = ".maintenance_counter"

    private var maintenanceCounterFileURL: URL? {
        FileManager.default.altstoreSharedDirectory?.appendingPathComponent(Self.maintenanceCounterFileName)
    }

    private var completedCounter: Int {
        get {
            guard let url = maintenanceCounterFileURL,
                  let str = try? String(contentsOf: url, encoding: .utf8),
                  let val = Int(str.trimmingCharacters(in: .whitespacesAndNewlines)) else { return 0 }
            return val
        }
        set {
            guard let url = maintenanceCounterFileURL else { return }
            try? "\(newValue)".write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private init() {}

    public func performDatabaseMigrationIfNeeded() async {
        let current = completedCounter
        guard current < Self.currentMaintenanceCounter else { return }

        for pass in (current + 1)...Self.currentMaintenanceCounter {
            switch pass {
            case 4:
                await migrateDatabaseFiles()
            default:
                break
            }
        }
    }

    public func performMaintenanceIfNeeded() async {
        // Runs every launch, not just once: duplicate records can be
        // left behind by a past bundle-ID mix-up and by the recovery
        // reinstall that follows it.
        await healDuplicateResignedRecords()

        let current = completedCounter
        guard current < Self.currentMaintenanceCounter else { return }

        for pass in (current + 1)...Self.currentMaintenanceCounter {
            debugLog("[MaintenanceManager] Running maintenance pass \(pass)...")
            switch pass {
            case 1:
                Keychain.shared.clearAll()
                await AuthManager.shared.signOut(keepCertificate: false, keepAnisetteData: false)
            case 2:
                AnisetteDataManager.shared.clearCache()
                await AuthManager.shared.signOut(keepCertificate: true, keepAnisetteData: false)
            case 3:
                UserDefaults.standard.removeObject(forKey: "tunnelOverridePeerIp")
            case 4:
                await migrateLegacyCachedAppBundles()
            case 5:
                await migrateLegacyCachedSigningCertificates()
            case 6:
                AnisetteConfigManager.shared.resetToDefaults()
                SideSignConfigManager.shared.resetToDefaults()
            case 7:
                await migratePairingFiles()
            default:
                break
            }
        }

        completedCounter = Self.currentMaintenanceCounter
        debugLog("[MaintenanceManager] Maintenance up to counter \(Self.currentMaintenanceCounter) complete.")
    }

}

private extension MaintenanceManager {
    func migrateDatabaseFiles() async {
        let fileManager = FileManager.default
        let dbDir = PersistentContainer.defaultDirectoryURL()

        let extensions = ["", "-wal", "-shm"]
        let legacyName = AppConstants.Database.legacyFileName
        let targetName = AppConstants.Database.fileName

        let legacyTargetURL = dbDir.appendingPathComponent(legacyName)
        let newTargetURL = dbDir.appendingPathComponent(targetName)

        if fileManager.fileExists(atPath: legacyTargetURL.path) && !fileManager.fileExists(atPath: newTargetURL.path) {
            for ext in extensions {
                let src = dbDir.appendingPathComponent("\(legacyName)\(ext)")
                let dst = dbDir.appendingPathComponent("\(targetName)\(ext)")
                if fileManager.fileExists(atPath: src.path) {
                    do {
                        try fileManager.moveItem(at: src, to: dst)
                        debugLog("[MaintenanceManager] Migrated database file '\(src.lastPathComponent)' -> '\(dst.lastPathComponent)'")
                    } catch {
                        debugLog("[MaintenanceManager] Failed to move database file '\(src.lastPathComponent)': \(error)")
                    }
                }
            }
        }
    }

    // added in v0.7.0
    func migrateLegacyCachedAppBundles() async {
        let context = DatabaseManager.shared.viewContext
        await context.perform {
            let installedApps = ((try? InstalledApp.allLibraries(in: context)) ?? []).filter(\.usesLegacyStorage)
            let appsByBundleID = Dictionary(installedApps.map { ($0.resignedBundleIdentifier, $0) }, uniquingKeysWith: { first, _ in first })

            var didMutate = false
            let appsDir = InstalledApp.appsDirectoryURL
            guard let subdirectories = try? FileManager.default.contentsOfDirectory(
                at: appsDir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else {
                return
            }

            for directory in subdirectories {
                guard directory.lastPathComponent != "Payloads" else { continue }
                let legacyAppURL = directory.appendingPathComponent("App.app")
                guard FileManager.default.fileExists(atPath: legacyAppURL.path) else { continue }

                guard let signature = AppBundleFingerprint.compute(for: legacyAppURL) else {
                    debugLog("[MaintenanceManager] Failed to compute fingerprint for legacy app at '\(legacyAppURL.path)'")
                    continue
                }

                let targetFileURL = InstalledApp.payloadURL(forSignature: signature)
                let targetParentDir = targetFileURL.deletingLastPathComponent()

                do {
                    if !FileManager.default.fileExists(atPath: targetFileURL.path) {
                        try FileManager.default.createDirectory(at: targetParentDir, withIntermediateDirectories: true, attributes: nil)
                        try FileManager.default.moveItem(at: legacyAppURL, to: targetFileURL)
                    } else {
                        try FileManager.default.removeItem(at: legacyAppURL)
                    }

                    let bundleID = directory.lastPathComponent
                    if let app = appsByBundleID[bundleID] {
                        app.appBundleFingerprint = signature
                        didMutate = true
                    }
                    debugLog("[MaintenanceManager] Migrated legacy app bundle '\(bundleID)' to payload '\(signature)'.")
                } catch {
                    debugLog("[MaintenanceManager] Failed to move legacy app bundle at '\(legacyAppURL.path)': \(error)")
                }
            }

            if didMutate {
                try? context.save()
            }
        }
    }

    func migrateLegacyCachedSigningCertificates() async {
        let context = DatabaseManager.shared.viewContext
        await context.perform {
            guard let allApps = try? InstalledApp.allLibraries(in: context) else { return }
            let installedApps = allApps.filter(\.usesLegacyStorage)
            let fileManager = FileManager.default
            let appsDir = InstalledApp.appsDirectoryURL

            for app in installedApps {
                guard app.bundleIdentifier != app.resignedBundleIdentifier else { continue }

                let legacyCertURL = appsDir.appendingPathComponent(app.bundleIdentifier).appendingPathComponent("signing_certificate.der")
                let targetCertURL = app.signingCertificateURL

                guard fileManager.fileExists(atPath: legacyCertURL.path) else { continue }

                do {
                    if !fileManager.fileExists(atPath: targetCertURL.path) {
                        let targetDir = targetCertURL.deletingLastPathComponent()
                        try fileManager.createDirectory(at: targetDir, withIntermediateDirectories: true, attributes: nil)
                        try fileManager.moveItem(at: legacyCertURL, to: targetCertURL)
                    } else {
                        try fileManager.removeItem(at: legacyCertURL)
                    }
                    debugLog("[MaintenanceManager] Migrated signing cert for '\(app.bundleIdentifier)' -> '\(app.resignedBundleIdentifier)'")
                } catch {
                    debugLog("[MaintenanceManager] Failed to migrate signing cert from '\(legacyCertURL.path)': \(error)")
                }
            }
        }
    }

    func migratePairingFiles() async {
        // Old iPhone lockdown records are not Apple TV developer credentials.
    }

    /// Self-heal for duplicate records sharing one resigned bundle ID
    /// (the My Apps symptom of a past bundle-ID mix-up: two entries,
    /// one of them renamed). Data-safety rules:
    /// - Only the duplicate CoreData record is deleted. The TV app is
    ///   never uninstalled and no container/cache directory is touched,
    ///   so saves under that bundle ID survive.
    /// - The keeper is the record whose original/custom ID actually
    ///   corresponds to the resigned ID; if several/no records
    ///   correspond, the most recently refreshed one with a cached
    ///   payload is kept.
    func healDuplicateResignedRecords() async {
        let context = DatabaseManager.shared.viewContext
        await context.perform {
            guard let allApps = try? InstalledApp.allLibraries(in: context) else { return }
            let groups = Dictionary(grouping: allApps) {
                "\($0.libraryIdentifier ?? "")|\($0.resignedBundleIdentifier.lowercased())"
            }
            var didDelete = false
            for (_, records) in groups where records.count > 1 {
                func corresponds(_ record: InstalledApp) -> Bool {
                    let resigned = record.resignedBundleIdentifier.lowercased()
                    let bases = [record.bundleIdentifier, record.customBundleIdentifier].compactMap { $0?.lowercased() }
                    return bases.contains { resigned == $0 || resigned.hasPrefix($0 + ".") }
                }
                let corresponding = records.filter(corresponds)
                let pool = corresponding.isEmpty ? records : corresponding
                let keeper = pool.sorted {
                    let lhsScore = ($0.appBundleFingerprint != nil ? 1 : 0)
                    let rhsScore = ($1.appBundleFingerprint != nil ? 1 : 0)
                    if lhsScore != rhsScore { return lhsScore > rhsScore }
                    return $0.refreshedDate > $1.refreshedDate
                }.first
                for record in records where record.objectID != keeper?.objectID {
                    debugLog("[MaintenanceManager] Removing duplicate record '\(record.name)' (\(record.bundleIdentifier), resigned '\(record.resignedBundleIdentifier)'); keeping '\(keeper?.name ?? "?")' (\(keeper?.bundleIdentifier ?? "?")). Record only: TV app and container untouched.")
                    context.delete(record)
                    didDelete = true
                }
            }
            if didDelete {
                do {
                    try context.save()
                } catch {
                    debugLog("[MaintenanceManager] Failed to save duplicate-record cleanup: \(error)")
                    context.rollback()
                }
            }
        }
    }
}
