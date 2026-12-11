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
            Section {
                ForEach(self.accounts) { account in
                    Button {
                        self.switchTo(account)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: account.isActive ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundColor(account.isActive ? .green : .secondary)

                            VStack(alignment: .leading, spacing: 3) {
                                Text(account.appleID)
                                    .font(.body.weight(account.isActive ? .semibold : .regular))
                                    .foregroundColor(.primary)
                                Text(self.detailText(for: account))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }

                            Spacer()

                            if account.isActive {
                                Text("当前账号")
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(.green)
                            } else if !account.hasCredentials {
                                Text("需重新登录")
                                    .font(.caption)
                                    .foregroundColor(.orange)
                            }
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(self.isWorking || account.isActive)
                    .swipeActions(edge: .trailing) {
                        if !account.isActive {
                            Button(role: .destructive) {
                                self.accountToDelete = account
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
            } header: {
                Text("Apple ID 账号")
            } footer: {
                Text("点选账号即可切换为当前签名账号，之后安装的新 App 会绑到该账号。每个 App 刷新时会自动使用它自己绑定的账号，「Refresh All」会跨账号全部刷新。")
            }

            Section {
                Button {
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
        .navigationTitle("账号管理")
        .overlay {
            if self.isWorking {
                ProgressView()
                    .padding()
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .alert("提示", isPresented: Binding(
            get: { self.errorMessage != nil },
            set: { if !$0 { self.errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { self.errorMessage = nil }
        } message: {
            Text(self.errorMessage ?? "")
        }
        .alert("删除账号？", isPresented: Binding(
            get: { self.accountToDelete != nil },
            set: { if !$0 { self.accountToDelete = nil } }
        )) {
            Button("取消", role: .cancel) { self.accountToDelete = nil }
            Button("删除", role: .destructive) {
                if let account = self.accountToDelete {
                    self.delete(account)
                }
                self.accountToDelete = nil
            }
        } message: {
            Text("将删除 \(self.accountToDelete?.appleID ?? "") 的登录信息。该账号已装的 App 还在，但无法再刷新，需要用其他账号重新安装。")
        }
        .onAppear {
            self.reload()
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
