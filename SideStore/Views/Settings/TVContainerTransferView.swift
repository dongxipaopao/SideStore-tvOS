#if !os(tvOS)
import SwiftUI
import UniformTypeIdentifiers
import TVPairCore

struct TVContainerTransferView: View {
    var initialIPA: URL? = nil
    @StateObject private var model = TVContainerTransferModel()
    @ObservedObject private var appleTV = AppleTVManager.shared
    @ObservedObject private var theme = ThemeManager.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var pickingIPA = false
    @State private var initialized = false
    @State private var certificateConsent = false
    @State private var forgetting: TVContainerIdentityStore.Pin?
    @State private var manualPort = ""
    @State private var pairedTVID: UUID?
    @State private var target: TVContainerDevice?
    @State private var manualError: String?
    @State private var hideTLSFingerprints = true
    @State private var exportShareURL: URL?
    @State private var exportError: String?

    private var selected: TVContainerDevice? {
        guard let target, target.id == model.selectedID,
              appleTV.saved.contains(where: { $0.id == target.pairingID }) else { return nil }
        return target
    }

    var body: some View {
        menu
        .navigationTitle("TVContainer").navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) { fingerprintToggle }
        }
        .task {
            // A full-screen Files picker can make this view appear again.
            // Do not restore another TV/port over the in-progress selection.
            guard !initialized else { return }
            initialized = true
            model.open(initialIPA: initialIPA)
            do {
                try await appleTV.load()
                pairedTVID = appleTV.selectedID
                restorePort()
            }
            catch { manualError = error.localizedDescription }
        }
        .onDisappear {
            // Presenting Files or the fingerprint sheet is not leaving this flow.
            if !pickingIPA && model.pairingPrompt == nil { model.close() }
        }
        .onChange(of: scenePhase) { _, phase in if phase == .background { model.cancel() } }
        .onChange(of: pairedTVID) { _, _ in
            target = nil; manualError = nil; model.resetDestination(); restorePort()
        }
        .onChange(of: manualPort) { _, _ in target = nil; model.resetDestination() }
        .sheet(isPresented: $pickingIPA) {
            TVContainerIPAPicker { url in
                // Consume the delegate result directly rather than depending on
                // a second onDismiss callback to retrieve transient picker state.
                if let url { model.stage(url) }
                pickingIPA = false
            }
        }
        .sheet(isPresented: Binding(get: { exportShareURL != nil }, set: { if !$0 { exportShareURL = nil } })) {
            if let exportShareURL { ActivityViewController(activityItems: [exportShareURL]) }
        }
        .sheet(item: Binding(get: { model.pairingPrompt }, set: { if $0 == nil { model.answerPairing(false) } })) { prompt in
            pairingSheet(prompt)
        }
        .confirmationDialog("Send the current signing certificate?", isPresented: $certificateConsent, titleVisibility: .visible) {
            SwiftUI.Button("Send certificate and private key") { if let selected { model.sendCertificate(to: selected) } }
            SwiftUI.Button("Cancel", role: .cancel) {}
        } message: {
            Text("This shares your current signing identity with the selected, paired TVContainer. A protected temporary P12 is exported without a password and sent only over mutual TLS. Confirm Import on Apple TV and leave its password empty. An existing TVContainer certificate cannot be replaced.")
        }
        .confirmationDialog("Forget this TVContainer?", isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }), titleVisibility: .visible) {
            SwiftUI.Button("Forget TV", role: .destructive) { if let forgetting { model.forget(forgetting) }; forgetting = nil }
        } message: { Text("This removes the phone's saved TV fingerprint. Pair again only after comparing both fingerprints. Standalone Apple TV pairing is unaffected.") }
    }

    private var menu: some View {
        List {
            introduction
            pairedConnection
            connectionSection
            sendingSection
            phoneSection
            pinsSection
        }
        .listStyle(.insetGrouped).scrollContentBackground(.hidden)
        .background(Color(uiColor: .settingsBackground).ignoresSafeArea())
        .foregroundStyle(.white).tint(.white)
    }

    private var introduction: some View {
        Section {
            Text("Open TVContainer's launcher on Apple TV and enable Settings → SideTVStore TCP Server. Keep the launcher open and both devices on the same local network.")
                .font(.subheadline).foregroundStyle(.white.opacity(0.8))
        } header: { heading("TVCONTAINER") }
        .listRowBackground(Color.white.opacity(0.15))
    }

    private var pairedConnection: some View {
        Section {
            if appleTV.saved.isEmpty {
                Text("Pair an Apple TV in the Apple TV tab first, then return here.")
                    .font(.subheadline).foregroundStyle(.white.opacity(0.7))
            } else {
                Menu {
                    Section("Choose a paired TV") {
                        ForEach(appleTV.saved) { tv in
                            SwiftUI.Button { pairedTVID = tv.id } label: {
                                if pairedTVID == tv.id { Label(tv.name, systemImage: "checkmark") }
                                else { Text(tv.name) }
                            }
                        }
                    }
                } label: {
                    HStack {
                        Text(appleTV.saved.first(where: { $0.id == pairedTVID })?.name ?? "Choose a paired TV").bold()
                        Spacer()
                        Image(systemName: "chevron.down").font(.caption.bold())
                    }
                }.disabled(model.busy)
                .accessibilityLabel("Choose a paired TV")
                TextField("Current TVContainer TCP port", text: $manualPort)
                    .keyboardType(.numberPad).disabled(model.busy)
                    .accessibilityLabel("Current TVContainer port")
                SwiftUI.Button(action: connectPairedTV) {
                    HStack(spacing: 8) {
                        Image(systemName: "appletv.fill")
                        Text("Connect to TVContainer").bold()
                        if model.connectionActive {
                            Image(systemName: "checkmark.circle.fill")
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(connectEnabled ? Color(uiColor: theme.primaryColor) : Color(uiColor: theme.primaryColor).opacity(0.25))
                    .foregroundStyle(connectEnabled ? Color.white : Color.white.opacity(0.55))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .shadow(color: connectEnabled ? Color(uiColor: theme.primaryColor).opacity(0.35) : .clear, radius: 8, x: 0, y: 3)
                }.buttonStyle(.plain)
                .disabled(!connectEnabled)
                .accessibilityValue(model.connectionActive ? "Connected" : "Disconnected")
            }
            if let manualError { Text(manualError).font(.caption).foregroundStyle(.orange) }
        } header: { heading("PAIRED APPLE TV") } footer: {
            Text("The address comes from your saved Apple TV pairing. The last port used for this TV is pre-filled; update it if TVContainer shows a different port. Connect keeps the secure connection open while this screen is in the foreground. TVContainer must support waiting for uploads without its old 30-second idle timeout. Keep Local Network access enabled for LiveContainer.")
                .foregroundStyle(.white.opacity(0.7))
        }.listRowBackground(Color.white.opacity(0.15))
    }

    private func restorePort() {
        guard let id = pairedTVID else { manualPort = ""; return }
        manualPort = UserDefaults.standard.string(forKey: "TVContainer.lastPort.\(id.uuidString)") ?? ""
    }

    private func exportCertificateFile() {
        do {
            guard let active = try CertificateManager.shared.loadActiveCertificate() else {
                exportError = "No active signing certificate is available. Sign in or import a certificate in Settings first."
                return
            }
            // Same payload the TVContainer transfer sends: a P12 without a
            // password, so TVContainer's importer accepts it with an empty
            // password. Needs proper testing on device via TVContainer's
            // manual file import.
            let data = try CertificateManager.convert(active.certificate, password: nil)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("SideTVStore-Signing.p12")
            try data.write(to: url, options: [.atomic])
            exportError = nil
            exportShareURL = url
        } catch {
            exportError = error.localizedDescription
        }
    }

    private func connectPairedTV() {
        guard let id = pairedTVID, let tv = appleTV.saved.first(where: { $0.id == id }) else {
            manualError = "Choose an already paired Apple TV."; return
        }
        guard let port = UInt16(manualPort.trimmingCharacters(in: .whitespacesAndNewlines)), port > 0 else {
            manualError = "Enter TVContainer's current TCP port (1–65535), not the Apple TV pairing port."; return
        }
        // Routing preference only, scoped to the saved TV rather than its name/IP.
        // Remember valid attempts even if the TV is offline or pairing is declined.
        UserDefaults.standard.set(String(port), forKey: "TVContainer.lastPort.\(id.uuidString)")
        let device = TVContainerDevice(pairingID: id, name: tv.name, port: port)
        manualError = nil; target = device
        model.connect(device)
    }

    private var connectionSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                Text(model.status).font(.system(size: 17, weight: .semibold))
                if let selected { Text(selected.name).font(.subheadline).foregroundStyle(.white.opacity(0.7)) }
                if model.selectedID != nil && selected == nil && !model.busy {
                    Text("Choose a paired TV and connect using its current TVContainer port.").font(.caption)
                }
                if model.total > 0 {
                    ProgressView(value: Double(model.completed), total: Double(model.total)).tint(.white)
                    Text("\(bytes(model.completed)) / \(bytes(model.total))")
                        .font(.system(.subheadline, design: .monospaced)).monospacedDigit()
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if model.busy {
                    SwiftUI.Button(role: .cancel) { model.cancel() } label: { secondaryButtonLabel("Cancel") }.buttonStyle(.plain)
                } else if model.connectionActive {
                    SwiftUI.Button { model.cancel() } label: { secondaryButtonLabel("Disconnect") }.buttonStyle(.plain)
                }
                if let result = model.result {
                    Label(result.message, systemImage: result.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(result.ok ? Color.green : Color.orange).font(.subheadline)
                }
                if let error = model.error { Text(error).font(.subheadline).foregroundStyle(.orange).textSelection(.enabled) }
            }.padding(.vertical, 4)
        } header: { heading("Transfer").textCase(nil) } footer: {
            Text("After uploading, confirm Install or Import on Apple TV. TVContainer sends its final result after the operation finishes. Upload progress alone does not confirm installation.")
                .foregroundStyle(.white.opacity(0.7))
        }.listRowBackground(Color.white.opacity(0.15))
    }

    private var sendingSection: some View {
        Section {
            SwiftUI.Button {
                if model.staged != nil, let selected { model.sendIPA(to: selected) }
                else { pickingIPA = true }
            } label: {
                VStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(sendIPAEnabled ? Color(uiColor: theme.primaryColor) : Color.white.opacity(0.15))
                            .frame(width: 84, height: 84)
                        Image(systemName: "arrow.up.document.fill")
                            .font(.system(size: 38))
                            .foregroundStyle(.white)
                    }
                    Text("Send and install IPA").font(.system(size: 19, weight: .bold))
                    if let file = model.staged { Text(file.name).font(.subheadline).lineLimit(2).foregroundStyle(.white.opacity(0.75)) }
                }.frame(maxWidth: .infinity).padding(.vertical, 24)
                    .background(Color.white.opacity(0.08))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(sendIPAEnabled ? Color(uiColor: theme.primaryColor).opacity(0.55) : Color.white.opacity(0.15), lineWidth: 1.5))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .opacity(sendIPAEnabled ? 1 : 0.55)
            }.buttonStyle(.plain)
            .disabled(!sendIPAEnabled)
            if model.staged != nil {
                SwiftUI.Button { pickingIPA = true } label: { secondaryButtonLabel("Choose Another IPA", systemImage: "folder") }
                    .buttonStyle(.plain)
                    .disabled(model.busy)
            }
            SwiftUI.Button { certificateConsent = true } label: {
                primaryButtonLabel("Send SideTVStore certificate", systemImage: "signature", enabled: !model.busy && selected != nil && !model.certificateAlreadySent)
            }.buttonStyle(.plain)
            .disabled(model.busy || selected == nil || model.certificateAlreadySent)
            if model.certificateAlreadySent {
                Text("Certificate import was confirmed on this TV during this session.").font(.caption).foregroundStyle(.white.opacity(0.7))
            }
            SwiftUI.Button { exportCertificateFile() } label: {
                primaryButtonLabel("Export Certificate File (.p12)", systemImage: "square.and.arrow.up", enabled: !model.busy)
            }.buttonStyle(.plain)
            .disabled(model.busy)
            if let exportError {
                Text(exportError).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
        } footer: {
            Text("IPAs are sent unchanged. TVContainer requires a signing certificate before installing. Protocol 1 has no certificate-status query; it rejects an existing certificate without replacing it. Export Certificate File saves the same P12 so it can be imported into TVContainer manually; leave its password empty.")
                .foregroundStyle(.white.opacity(0.7))
        }.listRowBackground(Color.white.opacity(0.15))
    }

    @ViewBuilder
    private var phoneSection: some View {
        if let fingerprint = model.phoneFingerprint {
            Section {
                fingerprintText(fingerprint)
            } header: { heading("THIS IPHONE'S TLS FINGERPRINT") } footer: {
                Text("Compare this phone fingerprint with the Apple TV Pair popup. Transfer pairing is separate from developer-device pairing.")
                    .foregroundStyle(.white.opacity(0.7))
            }.listRowBackground(Color.white.opacity(0.15))
        }
    }

    @ViewBuilder
    private var pinsSection: some View {
        if !model.pins.isEmpty {
            Section {
                ForEach(model.pins) { pin in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(pin.name).bold()
                        fingerprintText(pin.fingerprint, style: .caption2)
                        SwiftUI.Button(role: .destructive) { forgetting = pin } label: {
                            Text("Forget TV / Pair again").bold()
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .background(Color.red.opacity(0.20))
                                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.red.opacity(0.45), lineWidth: 1))
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }.buttonStyle(.plain)
                            .disabled(model.busy)
                    }.padding(.vertical, 4)
                }
            } header: { heading("APPROVED TVCONTAINERS") }.listRowBackground(Color.white.opacity(0.15))
        }
    }

    private func pairingSheet(_ prompt: TVContainerTransferModel.PairingPrompt) -> some View {
        NavigationStack {
            List {
                Section("Compare the TV fingerprint") {
                    Text("Keep TVContainer Settings visible on Apple TV. Confirm that its TLS fingerprint exactly matches this one before continuing.")
                    fingerprintText(prompt.tvFingerprint, style: .body)
                }.listRowBackground(Color.white.opacity(0.15))
                Section("Then approve this iPhone on TV") {
                    Text("After approving here, Apple TV can show Pair / Cancel. Compare this phone fingerprint with that popup and approve on the TV.")
                    fingerprintText(prompt.phoneFingerprint, style: .body)
                }.listRowBackground(Color.white.opacity(0.15))
                Section {
                    SwiftUI.Button {
                        guard !hideTLSFingerprints else { return }
                        model.answerPairing(true)
                    } label: {
                        Text("TV fingerprint matches")
                            .bold()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(hideTLSFingerprints ? Color(uiColor: theme.primaryColor).opacity(0.25) : Color(uiColor: theme.primaryColor))
                            .foregroundStyle(hideTLSFingerprints ? Color.white.opacity(0.55) : Color.white)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .shadow(color: hideTLSFingerprints ? .clear : Color(uiColor: theme.primaryColor).opacity(0.35), radius: 8, x: 0, y: 3)
                    }.buttonStyle(.plain).disabled(hideTLSFingerprints)
                    if hideTLSFingerprints { Text("Tap the eye button to reveal and compare both fingerprints before approving.").font(.caption) }
                    SwiftUI.Button(role: .cancel) { model.answerPairing(false) } label: {
                        secondaryButtonLabel("Cancel pairing")
                    }.buttonStyle(.plain)
                }.listRowBackground(Color.white.opacity(0.15))
                Text("Pairing expires after about 90 seconds. Restart the connection if it expires.")
                    .font(.caption).foregroundStyle(.white.opacity(0.7))
                    .listRowBackground(Color.white.opacity(0.15))
            }.scrollContentBackground(.hidden).foregroundStyle(.white).tint(.white)
                .background(Color(uiColor: .settingsBackground).ignoresSafeArea()).navigationTitle("Verify fingerprints")
                .toolbar { ToolbarItem(placement: .navigationBarTrailing) { fingerprintToggle } }
        }
    }

    private var fingerprintToggle: some View {
        SwiftUI.Button { hideTLSFingerprints.toggle() } label: {
            Image(systemName: hideTLSFingerprints ? "eye.slash" : "eye")
        }
        .accessibilityLabel(hideTLSFingerprints ? "Show TLS fingerprints" : "Hide TLS fingerprints")
    }

    @ViewBuilder
    private func fingerprintText(_ value: String, style: Font.TextStyle = .caption) -> some View {
        let displayed = TVContainerIdentityStore.displayFingerprint(value)
        if hideTLSFingerprints {
            Text(String(displayed.map { $0 == " " ? Character(" ") : Character("•") }))
                .font(.system(style, design: .monospaced))
                .accessibilityLabel("TLS fingerprint hidden")
        } else {
            Text(displayed).font(.system(style, design: .monospaced)).textSelection(.enabled)
        }
    }

    private var connectEnabled: Bool { !model.busy && pairedTVID != nil && !manualPort.isEmpty }
    private var sendIPAEnabled: Bool { !model.busy && selected != nil }

    private func primaryButtonLabel(_ text: String, systemImage: String? = nil, enabled: Bool = true) -> some View {
        HStack(spacing: 8) {
            if let systemImage { Image(systemName: systemImage) }
            Text(text).bold()
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 13)
        .background(enabled ? Color(uiColor: theme.primaryColor) : Color(uiColor: theme.primaryColor).opacity(0.25))
        .foregroundStyle(enabled ? Color.white : Color.white.opacity(0.55))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: enabled ? Color(uiColor: theme.primaryColor).opacity(0.35) : .clear, radius: 8, x: 0, y: 3)
    }

    private func secondaryButtonLabel(_ text: String, systemImage: String? = nil) -> some View {
        HStack(spacing: 8) {
            if let systemImage { Image(systemName: systemImage) }
            Text(text).bold()
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 13)
        .background(Color.white.opacity(0.10))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.25), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func heading(_ text: String) -> some View { Text(text).foregroundStyle(.white.opacity(0.65)) }
    private func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .file)
    }
}

private struct TVContainerIPAPicker: UIViewControllerRepresentable {
    let selected: (URL?) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(selected) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        // .item keeps third-party IPA UTIs selectable in Files and LiveContainer.
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let selected: (URL?) -> Void
        private var completed = false
        init(_ selected: @escaping (URL?) -> Void) { self.selected = selected }
        private func finish(_ url: URL?) {
            guard !completed else { return }
            completed = true; selected(url)
        }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { finish(urls.first) }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish(nil) }
    }
}

@MainActor
enum TVContainerPresentation {
    static func open(from controller: UIViewController, ipa: URL? = nil) {
        let host = UIHostingController(rootView: TVContainerTransferView(initialIPA: ipa))
        host.view.backgroundColor = .settingsBackground
        if let navigation = controller.navigationController { navigation.pushViewController(host, animated: true) }
        else { controller.present(UINavigationController(rootViewController: host), animated: true) }
    }
}
#endif
