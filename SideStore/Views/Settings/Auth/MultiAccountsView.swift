//
//  MultiAccountsView.swift
//  SideStore
//
//  Apple ID 账号管理（多账号）：列表、切换当前签名账号、添加、删除。
//

import SwiftUI
import SideSign

struct MultiAccountsView: View
{
    @State private var accounts: [MultiAccountInfo] = []
    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var accountToDelete: MultiAccountInfo?

    var body: some View
    {
        List {
            self.accountsSection
            self.addAccountSection
        }
        .navigationTitle("账号管理")
        .overlay { self.workingOverlay }
        .alert("提示", isPresented: self.errorAlertBinding) {
            SwiftUI.Button("好", role: .cancel) { self.errorMessage = nil }
        } message: {
            Text(self.errorMessage ?? "")
        }
        .alert("删除账号？", isPresented: self.deleteAlertBinding) {
            SwiftUI.Button("取消", role: .cancel) { self.accountToDelete = nil }
            SwiftUI.Button("删除", role: .destructive) {
                if let account = self.accountToDelete {
                    self.delete(account)
                }
                self.accountToDelete = nil
            }
        } message: {
            Text(self.deleteAlertMessage)
        }
        .onAppear {
            self.reload()
        }
    }

    private var errorAlertBinding: Binding<Bool>
    {
        Binding(
            get: { self.errorMessage != nil },
            set: { if !$0 { self.errorMessage = nil } }
        )
    }

    private var deleteAlertBinding: Binding<Bool>
    {
        Binding(
            get: { self.accountToDelete != nil },
            set: { if !$0 { self.accountToDelete = nil } }
        )
    }

    private var deleteAlertMessage: String
    {
        let appleID: String = self.accountToDelete?.appleID ?? ""
        return "将删除 \(appleID) 的登录信息。该账号已装的 App 还在，但无法再刷新，需要用其他账号重新安装。"
    }

    @ViewBuilder
    private var workingOverlay: some View
    {
        if self.isWorking {
            ProgressView()
                .padding()
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var accountsSection: some View
    {
        Section {
            ForEach(self.accounts) { account in
                MultiAccountRow(
                    account: account,
                    detail: self.detailText(for: account),
                    isWorking: self.isWorking,
                    onTap: { self.switchTo(account) },
                    onDelete: { self.accountToDelete = account }
                )
            }
        } header: {
            Text("Apple ID 账号")
        } footer: {
            Text("点选账号即可切换为当前签名账号，之后安装的新 App 会绑到该账号。每个 App 刷新时会自动使用它自己绑定的账号，「Refresh All」会跨账号全部刷新。")
        }
    }

    private var addAccountSection: some View
    {
        Section {
            SwiftUI.Button {
                self.addAccount()
            } label: {
                HStack {
                    Image(systemName: "plus.circle.fill")
                        .foregroundColor(.accentColor)
                    Text("添加 Apple ID 账号")
                        .font(.body.weight(.semibold))
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .disabled(self.isWorking)
        }
    }

    private func detailText(for account: MultiAccountInfo) -> String
    {
        var parts: [String] = []
        if let teamName = account.teamName {
            parts.append(teamName)
        }
        if let teamType = account.teamType {
            parts.append(teamType.localizedDescription)
        }
        if let remaining = account.remainingAppIDs {
            parts.append("剩余 App ID \(remaining) 个")
        }
        if account.installedAppCount > 0 {
            parts.append("已装 \(account.installedAppCount) 个 App")
        }
        return parts.joined(separator: " · ")
    }

    @MainActor
    private func reload()
    {
        self.accounts = MultiAccountManager.shared.listAccounts()
    }

    private func switchTo(_ account: MultiAccountInfo)
    {
        guard !account.isActive else { return }
        self.isWorking = true
        Task { @MainActor in
            do {
                try await MultiAccountManager.shared.switchToAccount(identifier: account.identifier)
            } catch {
                self.errorMessage = error.localizedDescription
            }
            self.isWorking = false
            self.reload()
        }
    }

    private func addAccount()
    {
        self.isWorking = true
        Task { @MainActor in
            let previousIdentifier = MultiAccountManager.shared.prepareForAddingAccount()
            do {
                _ = try await AuthManager.shared.signIn(
                    presentingViewController: UIApplication.shared.topViewController()
                )
                MultiAccountManager.shared.finishAddingAccount()
            } catch is CancellationError {
                await MultiAccountManager.shared.restoreAfterFailedAdd(previousIdentifier: previousIdentifier)
            } catch {
                await MultiAccountManager.shared.restoreAfterFailedAdd(previousIdentifier: previousIdentifier)
                self.errorMessage = error.localizedDescription
            }
            self.isWorking = false
            self.reload()
        }
    }

    private func delete(_ account: MultiAccountInfo)
    {
        self.isWorking = true
        Task { @MainActor in
            do {
                try await MultiAccountManager.shared.deleteAccount(identifier: account.identifier)
            } catch {
                self.errorMessage = error.localizedDescription
            }
            self.isWorking = false
            self.reload()
        }
    }
}

private struct MultiAccountRow: View
{
    let account: MultiAccountInfo
    let detail: String
    let isWorking: Bool
    let onTap: () -> Void
    let onDelete: () -> Void

    var body: some View
    {
        SwiftUI.Button(action: self.onTap) {
            HStack(spacing: 12) {
                self.statusIcon
                self.accountTexts
                Spacer()
                self.trailingLabel
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(self.isWorking || self.account.isActive)
        .swipeActions(edge: .trailing) {
            if !self.account.isActive {
                SwiftUI.Button(role: .destructive, action: self.onDelete) {
                    Label("删除", systemImage: "trash")
                }
            }
        }
    }

    private var statusIcon: some View
    {
        let name: String = self.account.isActive ? "checkmark.circle.fill" : "circle"
        let color: Color = self.account.isActive ? .green : .secondary
        return Image(systemName: name)
            .font(.title3)
            .foregroundColor(color)
    }

    private var accountTexts: some View
    {
        let weight: Font.Weight = self.account.isActive ? .semibold : .regular
        return VStack(alignment: .leading, spacing: 3) {
            Text(self.account.appleID)
                .font(.body.weight(weight))
                .foregroundColor(.primary)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .fixedSize(horizontal: false, vertical: true)
            Text(self.detail)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var trailingLabel: some View
    {
        if self.account.isActive {
            Text("当前账号")
                .font(.caption.weight(.semibold))
                .foregroundColor(.green)
        } else if !self.account.hasCredentials {
            Text("需重新登录")
                .font(.caption)
                .foregroundColor(.orange)
        }
    }
}
