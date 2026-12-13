//
//  CreateIpaOperation.swift
//  SideStore
//
//  Created by Magesh K on 9/9/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import SideSign

final class CreateIpaOperation: BasePipelineOperation<InstallAppOperationContext, URL?>, @unchecked Sendable {

    override func execute(parentProgress: Progress?) async throws -> URL? {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[CreateIpaOperation] execute() started")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[CreateIpaOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await super.executePreconditionCheck(parentProgress: parentProgress)
        self.setProgress(10)

        guard UserDefaults.standard.preferResignedIPA || UserDefaults.standard.isExportResignedAppEnabled else {
            debugLog("[CreateIpaOperation] Skipping: preferResignedIPA and isExportResignedAppEnabled are disabled")
            self.setProgress(100)
            return nil
        }

        guard let resignedAppBundle = self.context.resignedAppBundle else {
            throw OperationError.invalidParameters("CreateIpaOperation: context.resignedAppBundle is nil")
        }

        let appURL = resignedAppBundle.fileURL
        debugLog("[CreateIpaOperation] Packaging app bundle at \(appURL.path)...")
        self.setProgress(30)

        // Deflate level 3, not fastest (1) or standard (6): measured on a
        // 163 MB bundle, level 3 shrinks the IPA ~2% vs level 1 for ~1/3
        // more pack time, while level 6 gains only ~3% more for ~2x the
        // pack time. Every saved byte is paid again uploading to the TV,
        // but past level 3 the phone-side pack time eats the saving.
        let ipaURL = try FileManager.default.zipAppBundle(at: appURL, compressionLevel: 3)
        self.context.ipaURL = ipaURL
        self.setProgress(100)
        debugLog("[CreateIpaOperation] Packaged IPA created at \(ipaURL.path)")
        return ipaURL
    }
}
