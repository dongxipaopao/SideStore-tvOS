//
//  InstallAppDialog.swift
//  SideStore
//
//  Created by Magesh K on 8/2/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import UIKit

public enum AppImportSourceMode: String, CaseIterable, Identifiable, Sendable {
    case prompt = "prompt"
    case files  = "files"
    case url    = "url"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .prompt:
            return "Prompt User"
        case .files:
            #if !os(tvOS)
            return "Files App"
            #else
            return "Web Upload"
            #endif
        case .url:
            return "URL"
        }
    }
}

@MainActor
public enum InstallAppDialog {
    
    public static func presentSourceSelection(
        from presentingVC: UIViewController,
        barButtonItem: UIBarButtonItem? = nil,
        mode: AppImportSourceMode = UserDefaults.standard.appImportSourceMode,
        onChooseFiles: @escaping () -> Void,
        onConfirm: @escaping (URL) -> Void
    ) {
        switch mode {
        case .prompt:
            #if !os(tvOS)
            let alertController = UIAlertController(
                title: NSLocalizedString("Install App", comment: ""),
                message: nil,
                preferredStyle: .actionSheet
            )
            if let popover = alertController.popoverPresentationController {
                popover.barButtonItem = barButtonItem
            }
            alertController.addAction(UIAlertAction(title: NSLocalizedString("Choose from Files", comment: ""), style: .default) { _ in
                onChooseFiles()
            })
            alertController.addAction(UIAlertAction(title: "Send to TVContainer", style: .default) { _ in
                TVContainerPresentation.open(from: presentingVC)
            })
            #else
            let alertController = UIAlertController(
                title: NSLocalizedString("Install App", comment: ""),
                message: NSLocalizedString("Choose an installation method:", comment: ""),
                preferredStyle: .alert
            )
            alertController.addAction(UIAlertAction(title: NSLocalizedString("Upload via Web", comment: ""), style: .default) { _ in
                onChooseFiles()
            })
            #endif
            
            alertController.addAction(UIAlertAction(title: NSLocalizedString("Install from URL", comment: ""), style: .default) { _ in
                self.presentURLInputDialog(from: presentingVC, onConfirm: onConfirm)
            })
            alertController.addAction(UIAlertAction(title: NSLocalizedString("Cancel", comment: ""), style: .cancel))
            
            presentingVC.present(alertController, animated: true)

        case .files:
            onChooseFiles()

        case .url:
            self.presentURLInputDialog(from: presentingVC, onConfirm: onConfirm)
        }
    }
    
    private static func presentURLInputDialog(
        from presentingVC: UIViewController,
        onConfirm: @escaping (URL) -> Void
    ) {
        let alert = UIAlertController(
            title: NSLocalizedString("Install from URL", comment: ""),
            message: NSLocalizedString("Enter the URL of the .ipa file to install.", comment: ""),
            preferredStyle: .alert
        )
        
        alert.addTextField { textField in
            textField.placeholder = "https://example.com/app.ipa"
            textField.keyboardType = .URL
            textField.autocapitalizationType = .none
            textField.autocorrectionType = .no
            textField.clearButtonMode = .whileEditing
        }
        
        alert.addAction(UIAlertAction(title: NSLocalizedString("Cancel", comment: ""), style: .cancel))
        alert.addAction(UIAlertAction(title: NSLocalizedString("Continue", comment: ""), style: .default) { _ in
            guard let text = alert.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let url = URL(string: text),
                  let scheme = url.scheme?.lowercased(),
                  (scheme == "http" || scheme == "https") else {
                let errorAlert = UIAlertController(
                    title: NSLocalizedString("Invalid URL", comment: ""),
                    message: NSLocalizedString("Please enter a valid HTTP or HTTPS URL.", comment: ""),
                    preferredStyle: .alert
                )
                errorAlert.addAction(UIAlertAction(title: NSLocalizedString("OK", comment: ""), style: .default))
                presentingVC.present(errorAlert, animated: true)
                return
            }
            
            self.present(ipaURL: url, from: presentingVC) {
                onConfirm(url)
            }
        })
        
        presentingVC.present(alert, animated: true)
    }
    
    public static func present(
        ipaURL: URL,
        from presentingViewController: UIViewController? = nil,
        onConfirm: @escaping () -> Void,
        onCancel: @escaping () -> Void = {}
    ) {
        let message: String
        if ipaURL.isFileURL {
            let appName = ipaURL.deletingPathExtension().lastPathComponent
            message = String(format: NSLocalizedString("Do you want to continue? This will install \"%@\".", comment: ""), appName)
        } else {
            message = String(format: NSLocalizedString("Do you want to continue? This will download and install from:\n%@", comment: ""), ipaURL.absoluteString)
        }
        
        if ipaURL.isFileURL, let packageType = PackageType(url: ipaURL) {
            // Read the real bundle ID off the main thread so an
            // already-installed app can be matched to its bound account.
            DispatchQueue.global(qos: .userInitiated).async {
                let bundleID = (try? AppManager.readAppMetadata(from: ipaURL, packageType: packageType))?.bundleIdentifier
                DispatchQueue.main.async {
                    self.presentConfirmation(
                        message: message,
                        bundleIdentifier: bundleID,
                        from: presentingViewController,
                        onConfirm: onConfirm,
                        onCancel: onCancel
                    )
                }
            }
        } else {
            // Remote URL: bundle ID unknown until download; the pipeline
            // re-checks the bound account after downloading.
            self.presentConfirmation(
                message: message,
                bundleIdentifier: nil,
                from: presentingViewController,
                onConfirm: onConfirm,
                onCancel: onCancel
            )
        }
    }

    public static func present(
        storeApp: StoreApp,
        from presentingViewController: UIViewController? = nil,
        onConfirm: @escaping () -> Void,
        onCancel: @escaping () -> Void = {}
    ) {
        let message = String(format: NSLocalizedString("Do you want to continue? This will install \"%@\".", comment: ""), storeApp.name)
        self.presentConfirmation(
            message: message,
            bundleIdentifier: storeApp.bundleIdentifier,
            from: presentingViewController,
            onConfirm: onConfirm,
            onCancel: onCancel
        )
    }

    public static func present(
        installedApp: InstalledApp,
        from presentingViewController: UIViewController? = nil,
        onConfirm: @escaping () -> Void,
        onCancel: @escaping () -> Void = {}
    ) {
        let message = String(format: NSLocalizedString("Do you want to continue? This will reinstall \"%@\".", comment: ""), installedApp.name)
        self.presentConfirmation(
            message: message,
            bundleIdentifier: installedApp.bundleIdentifier,
            from: presentingViewController,
            onConfirm: onConfirm,
            onCancel: onCancel
        )
    }
    
    private static func presentConfirmation(
        message: String,
        bundleIdentifier: String?,
        from presentingViewController: UIViewController?,
        onConfirm: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        guard UserDefaults.standard.isInstallConfirmationEnabled else {
            // No dialog: the pipeline still switches to the bound account
            // for already-installed apps before signing.
            onConfirm()
            return
        }

        let rootVC = presentingViewController ?? UIApplication.shared.topViewController()
        guard let presentingVC = rootVC else {
            onCancel()
            return
        }

        let accounts = MultiAccountManager.shared.listAccounts().filter { $0.hasCredentials }
        let activeAccount = accounts.first(where: { $0.isActive })
        // Already-installed app? It must overwrite under its bound account.
        let bound = bundleIdentifier.flatMap {
            MultiAccountManager.shared.boundInstallAccount(forBundleIdentifier: $0)
        }

        // Default signing choice:
        // - enterprise-installed app -> enterprise certificate again
        // - personal-installed app -> its original account (never auto-switch)
        // - brand-new app -> enterprise/developer certificate when ready
        let readyProfiles = EnterpriseSigningManager.shared.readyProfiles()
        let wasEnterprise = bundleIdentifier.map {
            EnterpriseSigningManager.shared.enterpriseBundleIDs.contains($0)
            || (bound.map { EnterpriseSigningManager.shared.enterpriseBundleIDs.contains($0.bundleIdentifier) } ?? false)
        } ?? false
        let defaultEnterprise = wasEnterprise || (bound == nil && !readyProfiles.isEmpty)
        let defaultProfile = readyProfiles.first

        var fullMessage = message
        if defaultEnterprise, let profile = defaultProfile {
            fullMessage += "\n\n默认使用企业/开发者证书签名：\(profile.name)（不占 App ID，不绑个人账号）。点「选证书」可改选。"
        } else if defaultEnterprise {
            fullMessage += "\n\n该 App 原来用企业/开发者证书安装，但现在没有可用的描述文件+证书。先在设置里导入，或点「选证书」改选个人账号。"
        } else if let bound = bound {
            if let appleID = bound.appleID, bound.hasCredentials {
                fullMessage += "\n\n已安装过，将使用原账号 \(appleID) 覆盖安装（保留数据）。"
            } else if let appleID = bound.appleID {
                fullMessage += "\n\n已安装过，原账号 \(appleID) 需要重新登录。请先在设置 → Apple ID 账号管理里重新登录该账号，再覆盖安装。"
            } else {
                fullMessage += "\n\n已安装过，但原账号已被删除。请先在设置 → Apple ID 账号管理里重新添加原账号，或卸载该 App 后再用其他账号安装（卸载会丢失数据）。"
            }
            fullMessage += "\n点「选证书」可改选其他证书。"
        } else if let activeAccount = activeAccount {
            fullMessage += "\n\n将使用账号：\(activeAccount.appleID)"
            if let remaining = activeAccount.remainingAppIDs {
                fullMessage += "（剩余 App ID \(remaining) 个）"
            }
        }

        let alert = UIAlertController(
            title: NSLocalizedString("Install App", comment: ""),
            message: fullMessage,
            preferredStyle: .alert
        )

        let boundUsable = bound != nil && bound!.accountIdentifier != nil && bound!.hasCredentials
        if defaultEnterprise ? defaultProfile != nil : (bound == nil || boundUsable) {
            alert.addAction(UIAlertAction(title: "安装", style: .default) { _ in
                Task { @MainActor in
                    do {
                        if defaultEnterprise, let profile = defaultProfile {
                            try EnterpriseSigningManager.shared.select(profile: profile)
                            EnterpriseSigningManager.shared.requestInstallChoice(enterprise: true, bundleIdentifier: bundleIdentifier)
                        } else {
                            EnterpriseSigningManager.shared.requestInstallChoice(enterprise: false, bundleIdentifier: bundleIdentifier)
                            if let bundleIdentifier = bundleIdentifier {
                                _ = try await MultiAccountManager.shared.ensureBoundAccountForInstall(bundleIdentifier: bundleIdentifier)
                            }
                        }
                        onConfirm()
                    } catch {
                        self.presentSwitchError(error, from: presentingVC, onCancel: onCancel)
                    }
                }
            })
        }

        do {
            let pickerTitle = "选证书"
            alert.addAction(UIAlertAction(title: pickerTitle, style: .default) { _ in
                if let bound = bound {
                    // Warn before letting another team overwrite this app.
                    let warning = UIAlertController(
                        title: "改选其他证书覆盖？",
                        message: "「\(bound.appName)」原来用的证书与改选的可能不是同一个 team，覆盖安装可能失败或丢失数据。仍要改选吗？",
                        preferredStyle: .alert
                    )
                    warning.addAction(UIAlertAction(title: "仍要改选", style: .destructive) { _ in
                        self.presentAccountPicker(
                            accounts: accounts,
                            bound: bound,
                            defaultEnterprise: defaultEnterprise,
                            bundleIdentifier: bundleIdentifier,
                            from: presentingVC,
                            onConfirm: onConfirm,
                            onCancel: onCancel
                        )
                    })
                    warning.addAction(UIAlertAction(title: NSLocalizedString("Cancel", comment: ""), style: .cancel) { _ in
                        onCancel()
                    })
                    presentingVC.present(warning, animated: true)
                } else {
                    self.presentAccountPicker(
                        accounts: accounts,
                        bound: nil,
                        defaultEnterprise: defaultEnterprise,
                        bundleIdentifier: bundleIdentifier,
                        from: presentingVC,
                        onConfirm: onConfirm,
                        onCancel: onCancel
                    )
                }
            })
        }

        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
            onCancel()
        })

        presentingVC.present(alert, animated: true)
    }

    private static func presentAccountPicker(
        accounts: [MultiAccountInfo],
        bound: BoundInstallAccountInfo?,
        defaultEnterprise: Bool,
        bundleIdentifier: String?,
        from presentingVC: UIViewController,
        onConfirm: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        let picker = UIAlertController(
            title: "选择签名账号",
            message: "个人账号：App 绑到所选账号，刷新自动用该账号。企业/开发者证书：不占 App ID、不绑个人账号，不需要刷新，只看描述文件剩余天数。注意：精确描述文件只能签它自己的 bundle ID，装其他应用会被改名成该 ID（与已装应用撞 ID 时会中止防覆盖）；多个游戏共存请用通配描述文件或个人账号。",
            preferredStyle: .actionSheet
        )
        if let popover = picker.popoverPresentationController {
            popover.sourceView = presentingVC.view
            popover.sourceRect = CGRect(
                x: presentingVC.view.bounds.midX,
                y: presentingVC.view.bounds.midY,
                width: 0, height: 0
            )
        }
        for account in accounts {
            var title = account.appleID
            if account.isActive { title += "（当前）" }
            if let bound = bound, bound.accountIdentifier == account.identifier {
                title += "（原账号）"
                if !defaultEnterprise { title += "（默认）" }
            }
            if let remaining = account.remainingAppIDs {
                title += " · 剩余 App ID \(remaining)"
            }
            picker.addAction(UIAlertAction(title: title, style: .default) { _ in
                Task { @MainActor in
                    do {
                        // One-shot personal choice for this install; the
                        // binding record updates only after it succeeds.
                        EnterpriseSigningManager.shared.requestInstallChoice(
                            enterprise: false,
                            bundleIdentifier: bundleIdentifier ?? bound?.bundleIdentifier)
                        try await MultiAccountManager.shared.switchToAccount(identifier: account.identifier)
                        // Explicit override for an already-installed app:
                        // stop the pipeline switching back to the bound account.
                        if let bound = bound, bound.accountIdentifier != account.identifier {
                            MultiAccountManager.shared.recordInstallAccountOverride(
                                bundleIdentifier: bundleIdentifier ?? bound.bundleIdentifier,
                                accountIdentifier: account.identifier
                            )
                        }
                        onConfirm()
                    } catch {
                        self.presentSwitchError(error, from: presentingVC, onCancel: onCancel)
                    }
                }
            })
        }
        let readyProfiles = EnterpriseSigningManager.shared.readyProfiles()
        if readyProfiles.isEmpty {
            picker.addAction(UIAlertAction(title: "企业/开发者证书（未导入描述文件）", style: .default) { _ in
                let prompt = UIAlertController(
                    title: "先导入证书和描述文件",
                    message: "设置 → Advanced → Certificate Management 导入 .p12 并输入密码，再到 Profile Management 导入 .mobileprovision，然后重新安装并选择企业/开发者证书。",
                    preferredStyle: .alert
                )
                prompt.addAction(UIAlertAction(title: "好", style: .cancel) { _ in onCancel() })
                presentingVC.present(prompt, animated: true)
            })
        } else {
            for profile in readyProfiles {
                var title = "企业/开发者证书 · \(profile.name)（\(profile.bundleIdentifier)）"
                if !EnterpriseSigningManager.isWildcard(profile.bundleIdentifier),
                   let bundleIdentifier,
                   bundleIdentifier.caseInsensitiveCompare(profile.bundleIdentifier) != .orderedSame {
                    title += " · 精确ID，将改名"
                }
                if defaultEnterprise, profile.uuid == readyProfiles.first?.uuid {
                    title += "（默认）"
                }
                picker.addAction(UIAlertAction(title: title, style: .default) { _ in
                    do {
                        try EnterpriseSigningManager.shared.select(profile: profile)
                        EnterpriseSigningManager.shared.requestInstallChoice(enterprise: true, bundleIdentifier: bundleIdentifier ?? bound?.bundleIdentifier)
                        onConfirm()
                    } catch {
                        self.presentSwitchError(error, from: presentingVC, onCancel: onCancel)
                    }
                })
            }
        }
        picker.addAction(UIAlertAction(title: NSLocalizedString("Cancel", comment: ""), style: .cancel) { _ in
            onCancel()
        })
        presentingVC.present(picker, animated: true)
    }

    private static func presentSwitchError(
        _ error: Error,
        from presentingVC: UIViewController,
        onCancel: @escaping () -> Void
    ) {
        let errorAlert = UIAlertController(
            title: "切换账号失败",
            message: error.localizedDescription,
            preferredStyle: .alert
        )
        errorAlert.addAction(UIAlertAction(title: "好", style: .cancel) { _ in
            onCancel()
        })
        presentingVC.present(errorAlert, animated: true)
    }
}
