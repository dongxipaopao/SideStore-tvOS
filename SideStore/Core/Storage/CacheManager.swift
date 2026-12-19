//
//  CacheManager.swift
//  SideStore
//
//  Created by Magesh K on 28/06/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import UIKit

public final class CacheManager {
    public static let shared = CacheManager()
    private init() {}

    // MARK: - Directory Locations

    public var internalAppsDirectory: URL {
        InstalledApp.appsDirectoryURL.appendingPathComponent("Payloads")
    }

    public var resignedAppsDirectory: URL {
        FileManager.default.documentsDirectory.appendingPathComponent("ResignedApps")
    }

    public var consoleLogsDirectory: URL {
        FileManager.default.documentsDirectory.appendingPathComponent("ConsoleLogs")
    }

    private var nukeCacheDirectory: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("io.sidestore.Nuke")
    }

    // MARK: - Storage breakdown

    /// What "Clear Cache" can actually reclaim, by category, plus what
    /// is deliberately retained. The settings dialog shows this and
    /// ClearAppCacheOperation deletes exactly `clearableItems`
    /// (plus the Nuke image cache), so the displayed size matches
    /// what clearing frees.
    ///
    /// Retained on purpose, never deleted here:
    /// - whole-app payloads of personal free-account apps (refresh
    ///   re-signs from the cached payload; deleting it would force
    ///   re-importing the IPA before the next refresh),
    /// - backups of installed apps,
    /// - certificates, provisioning profiles, accounts and the
    ///   installed-app records themselves (not counted at all).
    ///
    /// Clearable whole-app payloads are those of developer-
    /// certificate apps (no refresh cycle; the app already on the TV
    /// keeps running, only a later reinstall/overwrite needs the IPA
    /// re-imported) and payloads no installed-app record references.
    public struct StorageBreakdown {
        public var appPayloads: Int64 = 0
        public var resignedApps: Int64 = 0
        public var uninstalledBackups: Int64 = 0
        public var temporaryFiles: Int64 = 0
        public var logs: Int64 = 0
        public var imageCache: Int64 = 0
        public var retainedPayloads: Int64 = 0
        public var retainedBackups: Int64 = 0

        public var clearableTotal: Int64 {
            appPayloads + resignedApps + uninstalledBackups
                + temporaryFiles + logs + imageCache
        }
    }

    private struct AppRecord {
        let signature: String?
        let bundleIDs: Set<String>
        let directoryPath: String
        let directoryURL: URL
        let bundleURL: URL
        let isDeveloperCertificateSigned: Bool
    }

    private func installedAppRecords() -> [AppRecord] {
        let context = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        var records: [AppRecord] = []
        context.performAndWait {
            let apps = (try? InstalledApp.allLibraries(in: context)) ?? []
            records = apps.filter { !$0.isDeleted }.map { app in
                AppRecord(
                    signature: app.appBundleFingerprint,
                    bundleIDs: Set([app.bundleIdentifier, app.resignedBundleIdentifier, app.customBundleIdentifier]
                        .compactMap { $0 }),
                    directoryPath: app.directoryURL.standardizedFileURL.path,
                    directoryURL: app.directoryURL,
                    bundleURL: app.fileURL,
                    isDeveloperCertificateSigned: app.isDeveloperCertificateSigned
                )
            }
        }
        return records
    }

    /// URLs Clear Cache may delete, with per-category sizes.
    /// Recomputed at clear time, never cached.
    public func clearableItems() -> (breakdown: StorageBreakdown, items: [URL]) {
        var breakdown = StorageBreakdown()
        var items: [URL] = []
        let fileManager = FileManager.default
        let records = installedAppRecords()
        let anyOperationActive = AppManager.shared.isActivelyManagingAnyApp

        func isActivelyManaging(_ record: AppRecord) -> Bool {
            record.bundleIDs.contains { AppManager.shared.isActivelyManagingApp(withBundleID: $0) }
        }
        func add(_ url: URL, to keyPath: WritableKeyPath<StorageBreakdown, Int64>) {
            breakdown[keyPath: keyPath] += calculateSize(of: url)
            items.append(url)
        }
        func subdirectories(of directory: URL) -> [URL] {
            let contents = (try? fileManager.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles])) ?? []
            return contents.filter {
                (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }
        }

        // 1. Whole-app payload cache: Apps/Payloads/<signature>/App.app
        for payloadDir in subdirectories(of: internalAppsDirectory) {
            let referencing = records.filter { $0.signature == payloadDir.lastPathComponent }
            let clearable = referencing.allSatisfy { $0.isDeveloperCertificateSigned }
                && !referencing.contains(where: isActivelyManaging)
            if clearable {
                add(payloadDir, to: \.appPayloads)
            } else {
                breakdown.retainedPayloads += calculateSize(of: payloadDir)
            }
        }

        // 2. Big files in per-app directories (Apps/<bundleID>/ and
        //    Apps/Libraries/<uuid>/<bundleID>/): legacy App.app copy
        //    and Refreshed.ipa. Small metadata there (certificate,
        //    profiles, Info.plist/entitlements, icon) is never touched.
        var appDirectories: [URL] = []
        for entry in subdirectories(of: InstalledApp.appsDirectoryURL) {
            if entry.lastPathComponent == "Payloads" { continue }
            if entry.lastPathComponent == "Libraries" {
                for library in subdirectories(of: entry) {
                    appDirectories.append(contentsOf: subdirectories(of: library))
                }
            } else {
                appDirectories.append(entry)
            }
        }
        for appDirectory in appDirectories {
            let record = records.first { $0.directoryPath == appDirectory.standardizedFileURL.path }
            let clearable = (record?.isDeveloperCertificateSigned ?? true)
                && !(record.map(isActivelyManaging) ?? false)
            for name in ["App.app", "Refreshed.ipa"] {
                let bigFile = appDirectory.appendingPathComponent(name)
                guard fileManager.fileExists(atPath: bigFile.path) else { continue }
                if clearable {
                    add(bigFile, to: \.appPayloads)
                } else {
                    breakdown.retainedPayloads += calculateSize(of: bigFile)
                }
            }
        }

        // 3. Resigned IPA exports: Documents/ResignedApps/*
        for url in fetchResignedApps() {
            add(url, to: \.resignedApps)
        }

        // 4. Backups: only those of apps no longer installed.
        if let backupsDirectory = fileManager.appBackupsDirectory {
            let installedIDs = Set(records.flatMap { $0.bundleIDs }.map { $0.lowercased() })
            for backupDir in subdirectories(of: backupsDirectory) {
                let bundleID = backupDir.lastPathComponent
                if installedIDs.contains(bundleID.lowercased())
                    || AppManager.shared.isActivelyManagingApp(withBundleID: bundleID) {
                    breakdown.retainedBackups += calculateSize(of: backupDir)
                } else {
                    add(backupDir, to: \.uninstalledBackups)
                }
            }
        }

        // 5. Temporary directory contents (install/refresh staging,
        //    imported IPA copies). Skipped while an operation runs.
        if !anyOperationActive {
            for root in [fileManager.temporaryDirectory, fileManager.stagingDirectory] {
                let tempItems = (try? fileManager.contentsOfDirectory(
                    at: root, includingPropertiesForKeys: [],
                    options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles])) ?? []
                for url in tempItems {
                    add(url, to: \.temporaryFiles)
                }
            }
        }

        // 6. Logs: Documents/ConsoleLogs/*, shared Logs/*, widget logs.
        //    The active console log recreates itself on next write.
        var logItems: [URL] = []
        let logDirectories = [consoleLogsDirectory,
                              fileManager.altstoreSharedDirectory?.appendingPathComponent("Logs")]
            .compactMap { $0 }
        for directory in logDirectories {
            logItems.append(contentsOf: (try? fileManager.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [],
                options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles])) ?? [])
        }
        if let shared = fileManager.altstoreSharedDirectory,
           let contents = try? fileManager.contentsOfDirectory(
               at: shared, includingPropertiesForKeys: [],
               options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]) {
            logItems.append(contentsOf: contents.filter {
                $0.lastPathComponent.hasPrefix("widget") && $0.pathExtension == "log"
            })
        }
        for url in logItems {
            add(url, to: \.logs)
        }

        // 7. Nuke image cache: sized here, emptied via Nuke itself in
        //    ClearAppCacheOperation (not by deleting files directly).
        if let nukeCacheDirectory {
            breakdown.imageCache = getDirectorySize(at: nukeCacheDirectory)
        }

        return (breakdown, items)
    }

    /// Persist each installed app's icon into its app directory
    /// (AppleTVIcon.png, never cleared) before Clear Cache deletes
    /// the whole-app payload the icon is normally read from.
    /// Without this, developer-certificate apps lose their My Apps
    /// icon when their payload is reclaimed.
    public func preserveInstalledAppIcons() {
        for record in installedAppRecords() {
            let destination = record.directoryURL.appendingPathComponent("AppleTVIcon.png")
            if let cached = UIImage(contentsOfFile: destination.path), !TVAppIcon.isBlank(cached) {
                continue
            }
            guard let icon = TVAppIcon.load(bundleURL: record.bundleURL),
                  !TVAppIcon.isBlank(icon),
                  let png = icon.pngData() else { continue }
            try? FileManager.default.createDirectory(at: record.directoryURL,
                                                     withIntermediateDirectories: true)
            try? png.write(to: destination, options: .atomic)
        }
    }

    public func storageBreakdown() -> StorageBreakdown {
        clearableItems().breakdown
    }

    public func storageBreakdown(completion: @escaping (StorageBreakdown) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            completion(self.storageBreakdown())
        }
    }

    public static func format(bytes: Int64) -> String {
        guard bytes > 0 else { return "0 KB" }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useAll]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    // MARK: - App Fetching

    public func fetchInternalApps() -> [URL] {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: internalAppsDirectory.path) else { return [] }
        guard let shaDirectories = try? fileManager.contentsOfDirectory(
            at: internalAppsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return shaDirectories.filter { url in
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                return false
            }
            return fileManager.fileExists(atPath: url.appendingPathComponent("App.app").path)
        }
    }

    public func fetchResignedApps() -> [URL] {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: resignedAppsDirectory.path) else { return [] }
        return (try? fileManager.contentsOfDirectory(
            at: resignedAppsDirectory, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles])) ?? []
    }

    // MARK: - Size Calculations & Formatting

    public func calculateSize(of url: URL) -> Int64 {
        guard let resourceValues = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]) else { return 0 }
        if resourceValues.isDirectory == true {
            return getDirectorySize(at: url)
        }
        return Int64(resourceValues.fileSize ?? 0)
    }

    /// Size Clear Cache will actually free (all categories above).
    public func calculateCacheSize() -> Int64 {
        storageBreakdown().clearableTotal
    }

    public func formattedCacheSize() -> String {
        Self.format(bytes: calculateCacheSize())
    }

    public func formattedCacheSize(completion: @escaping (String) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            completion(Self.format(bytes: self.calculateCacheSize()))
        }
    }

    public func delete(at url: URL) throws {
        try FileManager.default.removeItem(at: url)
    }

    private func getDirectorySize(at url: URL) -> Int64 {
        var size: Int64 = 0
        guard let enumerator = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.fileSizeKey], options: []) else { return 0 }
        for case let fileURL as URL in enumerator {
            autoreleasepool {
                if let fileSize = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    size += Int64(fileSize)
                }
            }
        }
        return size
    }
}
