//
//  SendAppOperation.swift
//  AltStore
//
//  Created by Riley Testut on 6/7/19.
//  Copyright © 2019 Riley Testut. All rights reserved.
//

@preconcurrency import UIKit
import Foundation
import Network
import SideSign
import TVPairCore

final class SendAppOperation: BasePipelineOperation<InstallAppOperationContext, ALTApplication>, @unchecked Sendable {
    
    override func execute(parentProgress: Progress?) async throws -> ALTApplication {
        let startTime = CFAbsoluteTimeGetCurrent()
        debugLog("[SendAppOperation] execute() started")
        defer {
            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            debugLog("[SendAppOperation] execute() took: \(String(format: "%.3fs", elapsed))")
        }
        try await super.executePreconditionCheck(parentProgress: parentProgress)
        self.setProgress(10)

        guard let resignedAppBundle = self.context.resignedAppBundle else {
            throw OperationError.invalidParameters("SendAppOperation.main: self.resignedAppBundle is nil")
        }

        let bundleIdentifier = self.context.targetBundleIdentifier
        guard let ipaURL = self.context.ipaURL else {
            throw OperationError.invalidParameters("签名后的 tvOS IPA 还没有打包。")
        }
        guard FileManager.default.fileExists(atPath: ipaURL.path) else {
            throw OperationError.invalidParameters("暂存的签名 IPA 已不存在（\(ipaURL.lastPathComponent)），请重新选择 IPA 安装。")
        }
        try await AppleTVManager.shared.stage(bundleID: bundleIdentifier, url: ipaURL) { event in
            if self.isCancelled || Task.isCancelled { throw CancellationError() }
            switch event {
            case let .uploading(completed, total):
                let percent = 10 + Int64(Double(completed) / Double(max(total, 1)) * 80)
                guard percent != self.progress.completedUnitCount else { return }
                self.setProgress(percent)
            case .closingFile: self.setProgress(95)
            default: break
            }
        }
        self.setProgress(100)
        return resignedAppBundle
    }
}
