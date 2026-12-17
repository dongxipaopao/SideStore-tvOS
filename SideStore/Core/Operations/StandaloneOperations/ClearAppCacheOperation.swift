//
//  ClearAppCacheOperation.swift
//  AltStore
//
//  Created by Riley Testut on 9/27/22.
//  Copyright © 2022 Riley Testut. All rights reserved.
//

import Foundation

import Nuke

struct BatchError: ALTLocalizedError {

    enum Code: Int, ALTErrorCode {
        typealias Error = BatchError
        
        case batchError
    }
    var code: Code = .batchError
    var underlyingErrors: [Error]
    
    var errorTitle: String?
    var errorFailure: String?
    
    init(errors: [Error]) {
        self.underlyingErrors = errors
    }
    
    var errorFailureReason: String {
        guard !self.underlyingErrors.isEmpty else { return NSLocalizedString("An unknown error occured.", comment: "") }
        
        let errorMessages = self.underlyingErrors.map { $0.localizedDescription }
        
        let message = errorMessages.joined(separator: "\n\n")
        return message
    }
}

class ClearAppCacheOperation: BaseStandaloneOperation<StandaloneOperationContext, Bool>, @unchecked Sendable {

    override func execute(parentProgress: Progress?) async throws -> Bool {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[ClearAppCacheOperation] execute() started")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[ClearAppCacheOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await super.executePreconditionCheck(parentProgress: parentProgress)
        self.setProgress(5)

        // Delete exactly what the settings dialog accounted for:
        // developer-certificate / unreferenced whole-app payloads,
        // resigned IPA exports, uninstalled-app backups, temporary
        // files and logs. Personal-account payloads (needed for
        // refresh), installed-app backups, certificates, profiles,
        // accounts and app records are retained. See CacheManager.
        // Icons are read from the cached payload; save them into the
        // per-app directory first so clearing never blanks My Apps.
        CacheManager.shared.preserveInstalledAppIcons()
        let (breakdown, items) = CacheManager.shared.clearableItems()
        debugLog("[ClearAppCacheOperation] Clearing \(items.count) item(s), "
            + "\(CacheManager.format(bytes: breakdown.clearableTotal)) total "
            + "(payloads \(CacheManager.format(bytes: breakdown.appPayloads)), "
            + "resigned \(CacheManager.format(bytes: breakdown.resignedApps)), "
            + "backups \(CacheManager.format(bytes: breakdown.uninstalledBackups)), "
            + "temporary \(CacheManager.format(bytes: breakdown.temporaryFiles)), "
            + "logs \(CacheManager.format(bytes: breakdown.logs)), "
            + "images \(CacheManager.format(bytes: breakdown.imageCache))); "
            + "retaining personal payloads \(CacheManager.format(bytes: breakdown.retainedPayloads)) "
            + "and installed backups \(CacheManager.format(bytes: breakdown.retainedBackups)).")

        var allErrors = [Error]()
        for (index, item) in items.enumerated() {
            if !items.isEmpty {
                self.setProgress(5 + Int64(Double(index + 1) / Double(items.count) * 85))
            }
            do {
                self.verboseLog("[ClearAppCacheOperation] Removing: \(item.path)")
                try FileManager.default.removeItem(at: item)
            } catch {
                // Already gone (e.g. system purged tmp) is not a failure.
                if FileManager.default.fileExists(atPath: item.path) {
                    self.debugLog("[ClearAppCacheOperation] Failed to remove \(item.path). \(error.localizedDescription)")
                    allErrors.append(error)
                }
            }
        }

        self.setProgress(95)
        self.clearNukeCache()

        if !allErrors.isEmpty {
            throw OperationError.cacheClearError(errors: allErrors.map { $0.localizedDescription })
        }
        self.setProgress(100)
        return true
    }

    private func clearNukeCache() {
        guard let dataCache = ImagePipeline.shared.configuration.dataCache as? DataCache else { return }
        dataCache.removeAll()
    }
}

extension NSFileCoordinator {
    func coordinate(with intents: [NSFileAccessIntent], queue: OperationQueue) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.coordinate(with: intents, queue: queue) { error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }
}
