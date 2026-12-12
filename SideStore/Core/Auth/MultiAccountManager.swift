//
//  MultiAccountManager.swift
//  SideStore
//
//  Multiple Apple ID accounts for signing/installing.
//
//  Design: the existing pipeline keeps using the single "active slot"
//  (legacy Keychain keys + CoreData isActiveAccount/isActiveTeam +
//  CertificateManager.activeCertificate). Every known account additionally
//  stores a credential/certificate snapshot in the Keychain under its own
//  identifier (see Keychain.AccountField). Switching accounts snapshots the
//  current slot, then loads the target account's snapshot into the slot.
//  Installed apps already record their bound Team (InstalledApp.team), so
//  Refresh All can group apps by account and switch per group.
//
//  Needs proper testing on device with two real Apple IDs.
//

import Foundation
import CoreData
import SideSign

public struct MultiAccountInfo: Identifiable, Sendable
{
    public let identifier: String
    public let appleID: String
    public let teamName: String?
    public let teamIdentifier: String?
    public let teamType: ALTTeamType?
    public let isActive: Bool
    public let hasCredentials: Bool
    /// Remaining free App IDs from the last sync for this account's team.
    /// nil for paid teams / unknown.
    public let remainingAppIDs: Int?
    public let installedAppCount: Int

    public var id: String { self.identifier }
}

public enum MultiAccountError: LocalizedError
{
    case accountNotFound
    case needsRelogin(appleID: String)
    case cannotDeleteActiveAccount
    case boundAccountMissing(appName: String)
    case boundAccountNeedsRelogin(appName: String, appleID: String)

    public var errorDescription: String? {
        switch self
        {
        case .accountNotFound:
            return "找不到该账号记录。"
        case .needsRelogin(let appleID):
            return "账号 \(appleID) 需要重新登录后才能使用。"
        case .cannotDeleteActiveAccount:
            return "当前正在使用的账号不能删除，请先切换到其他账号。"
        case .boundAccountMissing(let appName):
            return "「\(appName)」已安装过，但它原来绑定的账号已被删除，无法自动用原账号覆盖安装。请先在设置 → Apple ID 账号管理里重新添加原账号，或卸载该 App 后再用其他账号安装（卸载会丢失数据）。"
        case .boundAccountNeedsRelogin(let appName, let appleID):
            return "「\(appName)」已安装过，原账号 \(appleID) 需要重新登录后才能覆盖安装。请先在设置 → Apple ID 账号管理里重新登录该账号。"
        }
    }
}

/// The account an already-installed app is bound to, for overwrite installs.
public struct BoundInstallAccountInfo: Sendable
{
    public let appName: String
    public let bundleIdentifier: String
    /// nil when the bound account/team was deleted.
    public let accountIdentifier: String?
    public let appleID: String?
    public let teamIdentifier: String?
    public let hasCredentials: Bool
    public let isActiveAccount: Bool
}

public final class MultiAccountManager: @unchecked Sendable
{
    public static let shared = MultiAccountManager()

    private init() {}

    // MARK: - Listing

    @MainActor
    public func listAccounts() -> [MultiAccountInfo]
    {
        self.migrateActiveAccountSnapshotIfNeeded()

        let context = DatabaseManager.shared.viewContext
        let request = Account.fetchRequest() as NSFetchRequest<Account>
        let accounts = (try? context.fetch(request)) ?? []

        let infos = accounts.map { account -> MultiAccountInfo in
            let team = account.teams.first(where: { $0.isActiveTeam })
                ?? account.teams.sorted(by: { $0.name < $1.name }).first
            let remaining: Int?
            if let team = team, team.type == .free {
                remaining = max(0, Team.maximumFreeAppIDs - team.appIDs.count)
            } else {
                remaining = nil
            }
            return MultiAccountInfo(
                identifier: account.identifier,
                appleID: account.appleID,
                teamName: team?.name,
                teamIdentifier: team?.identifier,
                teamType: team?.type,
                isActive: account.isActiveAccount,
                hasCredentials: Keychain.shared.hasAccountCredentials(identifier: account.identifier)
                    || (account.isActiveAccount && AuthManager.shared.isAuthenticated),
                remainingAppIDs: remaining,
                installedAppCount: team?.installedApps.count ?? 0
            )
        }

        return infos.sorted {
            if $0.isActive != $1.isActive { return $0.isActive }
            return $0.appleID.lowercased() < $1.appleID.lowercased()
        }
    }

    @MainActor
    public func activeAccountInfo() -> MultiAccountInfo?
    {
        return self.listAccounts().first(where: { $0.isActive })
    }

    // MARK: - Snapshot / migration

    /// Copies the legacy single-slot credentials into the active account's
    /// per-account snapshot. This is also the one-time migration for users
    /// upgrading from single-account versions: no re-login needed.
    @MainActor
    @discardableResult
    public func snapshotActiveAccount() -> String?
    {
        let context = DatabaseManager.shared.viewContext
        guard let account = DatabaseManager.shared.activeAccount(in: context) else {
            return nil
        }
        // Only snapshot when the slot actually holds this account's login,
        // otherwise we'd overwrite a good snapshot with an empty/foreign slot.
        guard let slotEmail = Keychain.shared.appleIDEmailAddress,
              slotEmail.caseInsensitiveCompare(account.appleID) == .orderedSame else {
            return account.identifier
        }

        let identifier = account.identifier
        Keychain.shared.setAccountString(slotEmail, field: .email, identifier: identifier)
        Keychain.shared.setAccountString(Keychain.shared.appleIDPassword, field: .password, identifier: identifier)
        Keychain.shared.setAccountString(Keychain.shared.appleIDAdsid, field: .adsid, identifier: identifier)
        Keychain.shared.setAccountString(Keychain.shared.appleIDXcodeToken, field: .xcodeToken, identifier: identifier)
        if let certData = Keychain.shared.signingCertificate {
            Keychain.shared.setAccountData(certData, field: .signingCertificate, identifier: identifier)
            Keychain.shared.setAccountString(Keychain.shared.signingCertificatePassword, field: .signingCertificatePassword, identifier: identifier)
        }
        if let team = DatabaseManager.shared.activeTeam(in: context) {
            Keychain.shared.setAccountString(team.identifier, field: .teamIdentifier, identifier: identifier)
        }
        return identifier
    }

    @MainActor
    public func migrateActiveAccountSnapshotIfNeeded()
    {
        let context = DatabaseManager.shared.viewContext
        guard let account = DatabaseManager.shared.activeAccount(in: context),
              !Keychain.shared.hasAccountCredentials(identifier: account.identifier),
              AuthManager.shared.isAuthenticated else {
            return
        }
        self.snapshotActiveAccount()
    }

    // MARK: - Switching

    /// Makes the given account the active signing account: swaps the active
    /// Keychain slot, CoreData active flags and the active certificate.
    @MainActor
    public func switchToAccount(identifier: String) async throws
    {
        let context = DatabaseManager.shared.viewContext
        guard let account = Account.first(
            satisfying: NSPredicate(format: "%K == %@", #keyPath(Account.identifier), identifier),
            in: context
        ) else {
            throw MultiAccountError.accountNotFound
        }

        if account.isActiveAccount && AuthManager.shared.isAuthenticated {
            self.snapshotActiveAccount()
            return
        }

        guard Keychain.shared.hasAccountCredentials(identifier: identifier) else {
            throw MultiAccountError.needsRelogin(appleID: account.appleID)
        }

        // Preserve whoever is currently in the slot first.
        self.snapshotActiveAccount()

        // Load target snapshot into the active slot.
        Keychain.shared.appleIDEmailAddress = Keychain.shared.accountString(.email, identifier: identifier)
        Keychain.shared.appleIDPassword = Keychain.shared.accountString(.password, identifier: identifier)
        Keychain.shared.appleIDAdsid = Keychain.shared.accountString(.adsid, identifier: identifier)
        Keychain.shared.appleIDXcodeToken = Keychain.shared.accountString(.xcodeToken, identifier: identifier)
        if let certData = Keychain.shared.accountData(.signingCertificate, identifier: identifier) {
            Keychain.shared.signingCertificate = certData
            Keychain.shared.signingCertificatePassword = Keychain.shared.accountString(.signingCertificatePassword, identifier: identifier)
        } else {
            Keychain.shared.clearCertificates()
        }

        let preferredTeamIdentifier = Keychain.shared.accountString(.teamIdentifier, identifier: identifier)

        // Flip CoreData active flags (background context, like sign-in does).
        let bgContext = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        try await bgContext.perform {
            let accounts = try bgContext.fetch(Account.fetchRequest() as NSFetchRequest<Account>)
            var targetTeam: Team?
            for other in accounts {
                other.isActiveAccount = (other.identifier == identifier)
                if other.identifier == identifier {
                    targetTeam = other.teams.first(where: { $0.identifier == preferredTeamIdentifier })
                        ?? other.teams.sorted(by: { $0.name < $1.name }).first
                }
            }
            let teams = try bgContext.fetch(Team.fetchRequest() as NSFetchRequest<Team>)
            for team in teams {
                team.isActiveTeam = (team.identifier == targetTeam?.identifier)
            }
            try bgContext.save()

            // Mirror the free-account active-apps limit logic from sign-in.
            UserDefaults.standard.activeAppsLimit = nil
            if let targetTeam = targetTeam, targetTeam.type == .free {
                let isSparseRestorePatched = ProcessInfo().sparseRestorePatched
                let isAppLimitDisabled = UserDefaults.standard.isAppLimitDisabled
                if !isAppLimitDisabled && isSparseRestorePatched
                    || isAppLimitDisabled && !isSparseRestorePatched
                {
                    UserDefaults.standard.activeAppsLimit = InstalledApp.freeAccountActiveAppsLimit
                }
            }
        }

        AuthManager.shared.resetCachedSessionAndTeam()
        _ = try? CertificateManager.shared.loadActiveCertificate()
        debugLog("[MultiAccount] Switched active signing account.")
    }

    // MARK: - Adding an account

    /// Call before running the existing sign-in flow to add another account.
    /// Snapshots the current account and clears the active certificate slot,
    /// otherwise certificate provisioning would mistake the previous
    /// account's certificate for a custom certificate and skip fetching one
    /// for the new team. Returns the previous account identifier (if any)
    /// so a cancelled/failed sign-in can be rolled back.
    @MainActor
    @discardableResult
    public func prepareForAddingAccount() -> String?
    {
        let previous = self.snapshotActiveAccount()
        CertificateManager.shared.clearActiveCertificate()
        AuthManager.shared.resetCachedSessionAndTeam()
        return previous
    }

    /// Call after a successful add-account sign-in.
    @MainActor
    public func finishAddingAccount()
    {
        self.snapshotActiveAccount()
    }

    /// Rolls back to the previous account after a cancelled/failed add.
    @MainActor
    public func restoreAfterFailedAdd(previousIdentifier: String?) async
    {
        guard let previousIdentifier = previousIdentifier else { return }
        // If sign-in partially overwrote the slot, switching back reloads the
        // previous snapshot. Force the swap even if flags still say active:
        // the slot email check in switchToAccount handles the clean case.
        let context = DatabaseManager.shared.viewContext
        let active = DatabaseManager.shared.activeAccount(in: context)
        let slotEmail = Keychain.shared.appleIDEmailAddress
        let slotMatchesPrevious = active?.identifier == previousIdentifier
            && slotEmail != nil
            && slotEmail!.caseInsensitiveCompare(active!.appleID) == .orderedSame
            && Keychain.shared.signingCertificate != nil
        if slotMatchesPrevious {
            _ = try? CertificateManager.shared.loadActiveCertificate()
            return
        }
        // Temporarily deactivate so switchToAccount performs the full swap.
        if active?.identifier == previousIdentifier {
            let bgContext = DatabaseManager.shared.persistentContainer.newBackgroundContext()
            try? await bgContext.perform {
                if let account = DatabaseManager.shared.activeAccount(in: bgContext) {
                    account.isActiveAccount = false
                }
                if let team = DatabaseManager.shared.activeTeam(in: bgContext) {
                    team.isActiveTeam = false
                }
                try bgContext.save()
            }
        }
        try? await self.switchToAccount(identifier: previousIdentifier)
    }

    // MARK: - Overwrite installs (already-installed apps)

    /// Finds the account an already-installed app with this bundle ID is
    /// bound to. Matches the original bundle ID, the resigned (team-suffixed)
    /// ID, a custom ID, or an incoming ID carrying a 10-character team suffix.
    /// Returns nil when the app was never installed (current TV library).
    @MainActor
    public func boundInstallAccount(forBundleIdentifier bundleIdentifier: String) -> BoundInstallAccountInfo?
    {
        let context = DatabaseManager.shared.viewContext
        let request = InstalledApp.fetchRequest() as NSFetchRequest<InstalledApp>
        guard let installedApps = try? context.fetch(request) else { return nil }

        let match = installedApps.first { app in
            if app.bundleIdentifier == bundleIdentifier
                || app.resignedBundleIdentifier == bundleIdentifier
                || app.customBundleIdentifier == bundleIdentifier {
                return true
            }
            // Incoming IPA already resigned elsewhere: <original>.<TEAMID>
            let prefix = app.bundleIdentifier + "."
            guard bundleIdentifier.hasPrefix(prefix) else { return false }
            let suffix = String(bundleIdentifier.dropFirst(prefix.count))
            if let teamIdentifier = app.team?.identifier, suffix == teamIdentifier {
                return true
            }
            return suffix.count == 10 && suffix.allSatisfy { $0.isLetter || $0.isNumber }
                && suffix == suffix.uppercased()
        }
        guard let app = match else { return nil }

        let account = app.team?.account
        let hasCredentials: Bool
        if let account = account {
            hasCredentials = Keychain.shared.hasAccountCredentials(identifier: account.identifier)
                || (account.isActiveAccount && AuthManager.shared.isAuthenticated)
        } else {
            hasCredentials = false
        }
        return BoundInstallAccountInfo(
            appName: app.name,
            bundleIdentifier: app.bundleIdentifier,
            accountIdentifier: account?.identifier,
            appleID: account?.appleID,
            teamIdentifier: app.team?.identifier,
            hasCredentials: hasCredentials,
            isActiveAccount: account?.isActiveAccount ?? false
        )
    }

    // One-shot explicit override: the user was warned in the install dialog
    // and still chose a different account for an already-installed app.
    // The pipeline consumes it instead of switching back to the bound account.
    private static let overrideBundleIDKey = "multiAccount.installOverride.bundleID"
    private static let overrideAccountIDKey = "multiAccount.installOverride.accountID"
    private static let overrideExpiryKey = "multiAccount.installOverride.expiry"

    @MainActor
    public func recordInstallAccountOverride(bundleIdentifier: String, accountIdentifier: String)
    {
        let defaults = UserDefaults.standard
        defaults.set(bundleIdentifier, forKey: Self.overrideBundleIDKey)
        defaults.set(accountIdentifier, forKey: Self.overrideAccountIDKey)
        defaults.set(Date().addingTimeInterval(10 * 60), forKey: Self.overrideExpiryKey)
    }

    /// Clears the one-shot override once the install operation finishes.
    /// Validation itself does not consume it: the pipeline checks before
    /// signing and again after download (remote-URL installs).
    @MainActor
    public func clearInstallAccountOverride()
    {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: Self.overrideBundleIDKey)
        defaults.removeObject(forKey: Self.overrideAccountIDKey)
        defaults.removeObject(forKey: Self.overrideExpiryKey)
    }

    @MainActor
    private func validateInstallAccountOverride(bundleIdentifier: String) -> Bool
    {
        let defaults = UserDefaults.standard
        guard let recordedBundleID = defaults.string(forKey: Self.overrideBundleIDKey),
              let recordedAccountID = defaults.string(forKey: Self.overrideAccountIDKey),
              let expiry = defaults.object(forKey: Self.overrideExpiryKey) as? Date else {
            return false
        }
        guard expiry > Date() else {
            self.clearInstallAccountOverride()
            return false
        }
        let bundleMatches = recordedBundleID == bundleIdentifier
            || self.boundInstallAccount(forBundleIdentifier: bundleIdentifier)?.bundleIdentifier == recordedBundleID
            || self.boundInstallAccount(forBundleIdentifier: recordedBundleID)?.bundleIdentifier == bundleIdentifier
        guard bundleMatches else { return false }
        return self.activeAccountInfo()?.identifier == recordedAccountID
    }

    /// Before signing an install/update/reinstall: if the app is already
    /// installed, switch to its bound account so the overwrite keeps the
    /// same team/certificate and preserves data. Throws (never silently
    /// installs under another account) when the bound account is deleted
    /// or needs re-login. Returns true when a switch happened.
    /// Needs proper testing on device with two real Apple IDs.
    @MainActor
    @discardableResult
    public func ensureBoundAccountForInstall(bundleIdentifier: String) async throws -> Bool
    {
        guard let bound = self.boundInstallAccount(forBundleIdentifier: bundleIdentifier) else {
            return false
        }
        if self.validateInstallAccountOverride(bundleIdentifier: bundleIdentifier) {
            debugLog("[MultiAccount] Explicit account override for overwrite install; keeping chosen account.")
            return false
        }
        guard let accountIdentifier = bound.accountIdentifier, let appleID = bound.appleID else {
            throw MultiAccountError.boundAccountMissing(appName: bound.appName)
        }
        guard bound.hasCredentials else {
            throw MultiAccountError.boundAccountNeedsRelogin(appName: bound.appName, appleID: appleID)
        }
        if bound.isActiveAccount && AuthManager.shared.isAuthenticated {
            self.snapshotActiveAccount()
            return false
        }
        try await self.switchToAccount(identifier: accountIdentifier)
        debugLog("[MultiAccount] Switched to bound account for overwrite install.")
        return true
    }

    // MARK: - Deleting

    /// Removes one account's stored credentials and records. Its installed
    /// apps keep existing but lose their team binding, so they can no longer
    /// be refreshed until reinstalled under another account.
    @MainActor
    public func deleteAccount(identifier: String) async throws
    {
        let context = DatabaseManager.shared.viewContext
        guard let account = Account.first(
            satisfying: NSPredicate(format: "%K == %@", #keyPath(Account.identifier), identifier),
            in: context
        ) else {
            throw MultiAccountError.accountNotFound
        }
        guard !account.isActiveAccount else {
            throw MultiAccountError.cannotDeleteActiveAccount
        }

        Keychain.shared.clearAccountCredentials(identifier: identifier)

        let bgContext = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        try await bgContext.perform {
            if let target = Account.first(
                satisfying: NSPredicate(format: "%K == %@", #keyPath(Account.identifier), identifier),
                in: bgContext
            ) {
                // Account.teams cascades; InstalledApp.team nullifies.
                bgContext.delete(target)
                try bgContext.save()
            }
        }
        debugLog("[MultiAccount] Deleted one stored account.")
    }
}
