import SwiftUI
import AppKit
import UniformTypeIdentifiers
import OMLauncherCore

@MainActor
private final class SettingsKeyVaultState: ObservableObject {
    @Published var newKeyPairName: String = "gen"
    @Published var showPasteSheet: Bool = false
    @Published var pastedPEMBuffer: String = ""
    @Published var isImportingKey: Bool = false
}

struct SettingsKeyVaultView: View {
    @ObservedObject var store: AppStore
    @StateObject private var ui = SettingsKeyVaultState()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                GroupBox {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("AWS Profile:")
                                .frame(width: 150, alignment: .trailing)
                            Picker("", selection: Binding(
                                get: { store.preferences.selectedProfile },
                                set: { p in Task { await store.selectProfile(p) } }
                            )) {
                                ForEach(store.profiles) { prof in
                                    Text(prof.isSSO ? "\(prof.name) (AWS SSO)" : prof.name).tag(prof.name)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 260)

                            Button("Sign In / Refresh SSO") {
                                Task { await store.performSSOLogin() }
                            }
                            .disabled(store.isLoggingInSSO)
                        }

                        HStack {
                            Text("Default Region:")
                                .frame(width: 150, alignment: .trailing)
                            Picker("", selection: Binding(
                                get: { store.preferences.selectedRegion },
                                set: { r in Task { await store.selectRegion(r) } }
                            )) {
                                Text("Select Region...").tag("")
                                ForEach(store.availableRegions, id: \.self) { reg in
                                    Text(reg).tag(reg)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 200)
                        }

                        HStack {
                            Text("Default `owner` Tag:")
                                .frame(width: 150, alignment: .trailing)
                            TextField("vijay.kaushik", text: $store.preferences.defaultOwnerTag)
                                .textFieldStyle(.roundedBorder)
                                .frame(maxWidth: 260)
                                .onSubmit { store.savePreferences() }
                        }

                        HStack {
                            Text("Default `keep_until`:")
                                .frame(width: 150, alignment: .trailing)
                            TextField("YYYY-MM-DD", text: $store.preferences.defaultKeepUntilDate)
                                .textFieldStyle(.roundedBorder)
                                .frame(maxWidth: 140)
                            ForEach([8, 14, 30], id: \.self) { days in
                                Button("+\(days)d") {
                                    store.preferences.defaultKeepUntilDate = AppPreferences.defaultKeepUntilString(daysFromNow: days)
                                    store.savePreferences()
                                }
                                .controlSize(.small)
                            }
                        }

                        HStack {
                            Text("Default Key Pair:")
                                .frame(width: 150, alignment: .trailing)
                            TextField("gen", text: $store.preferences.defaultKeyPairName)
                                .textFieldStyle(.roundedBorder)
                                .frame(maxWidth: 200)
                            Button("Save Defaults") {
                                store.savePreferences()
                                Task { await store.refreshOwnedInstances() }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }

                        Divider()

                        HStack(alignment: .top) {
                            Text("Discovery:")
                                .frame(width: 150, alignment: .trailing)
                            VStack(alignment: .leading, spacing: 3) {
                                Toggle(
                                    "Include untagged CloudTrail `RunInstances` matches",
                                    isOn: Binding(
                                        get: { store.preferences.includeCloudTrailDiscovery },
                                        set: { newVal in
                                            store.preferences.includeCloudTrailDiscovery = newVal
                                            store.savePreferences()
                                            Task { await store.refreshOwnedInstances() }
                                        }
                                    )
                                )
                                Text("Inspects CloudTrail (last 90 days) to surface untagged EC2 instances you launched alongside `owner`-tagged and locally launched instances.")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(8)
                } label: {
                    Label("AWS SSO & Ownership Defaults", systemImage: "person.text.rectangle")
                        .font(.headline)
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Private keys are stored exclusively in macOS Keychain (`WhenUnlockedThisDeviceOnly`) and loaded into memory via an isolated ephemeral `ssh-agent` over stdin. Private key contents are never written to temp files, logs, or the UI.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        HStack(spacing: 10) {
                            Text("EC2 Key Pair Name:")
                                .font(.callout.weight(.medium))
                            TextField("e.g. gen", text: $ui.newKeyPairName)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 160)

                            Button {
                                pickPEMFileFromDisk()
                            } label: {
                                Label("Import .pem File...", systemImage: "doc.badge.plus")
                            }
                            .disabled(ui.newKeyPairName.trimmingCharacters(in: .whitespaces).isEmpty || ui.isImportingKey)

                            Button {
                                ui.pastedPEMBuffer = ""
                                ui.showPasteSheet = true
                            } label: {
                                Label("Paste PEM Key...", systemImage: "lock.doc")
                            }
                            .disabled(ui.newKeyPairName.trimmingCharacters(in: .whitespaces).isEmpty || ui.isImportingKey)
                        }

                        Divider()

                        if store.storedKeys.isEmpty {
                            HStack {
                                Image(systemName: "key.slash")
                                    .foregroundStyle(.secondary)
                                Text("No PEM keys imported into Keychain yet. Import the local `.pem` for your EC2 key pair (such as `gen`) above, or load it into your macOS `ssh-agent` via `ssh-add`.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 8)
                        } else {
                            VStack(spacing: 8) {
                                ForEach(store.storedKeys) { rec in
                                    HStack {
                                        Image(systemName: "checkmark.shield.fill")
                                            .foregroundStyle(.green)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text("EC2 Key Pair: \(rec.keyPairName)")
                                                .font(.callout.weight(.semibold))
                                            Text("Fingerprint: \(rec.fingerprint) • Source: \(rec.sourceLabel)")
                                                .font(.caption.monospaced())
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Button(role: .destructive) {
                                            store.deleteStoredKey(keyPairName: rec.keyPairName)
                                        } label: {
                                            Label("Remove", systemImage: "trash")
                                        }
                                        .controlSize(.small)
                                    }
                                    .padding(8)
                                    .background(Color(nsColor: .controlBackgroundColor))
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                }
                            }
                        }
                    }
                    .padding(8)
                } label: {
                    Label("SSH Private Key Vault (macOS Keychain)", systemImage: "lock.laptopcomputer")
                        .font(.headline)
                }
            }
            .padding(20)
        }
        .sheet(isPresented: $ui.showPasteSheet) {
            PastePEMKeyModalView(
                keyPairName: ui.newKeyPairName,
                pemText: $ui.pastedPEMBuffer,
                isSaving: $ui.isImportingKey,
                onSave: {
                    ui.isImportingKey = true
                    let pemCopy = ui.pastedPEMBuffer
                    ui.pastedPEMBuffer = ""
                    let ok = await store.importKeyFromPEMString(pemCopy, keyPairName: ui.newKeyPairName)
                    ui.isImportingKey = false
                    if ok {
                        ui.showPasteSheet = false
                    }
                },
                onCancel: {
                    ui.pastedPEMBuffer = ""
                    ui.showPasteSheet = false
                }
            )
        }
    }

    private func pickPEMFileFromDisk() {
        let panel = NSOpenPanel()
        panel.title = "Select SSH Private Key (.pem) for '\(ui.newKeyPairName)'"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.allowedContentTypes = [.data, .plainText, .item]
        if panel.runModal() == .OK, let url = panel.url {
            let keyName = ui.newKeyPairName
            ui.isImportingKey = true
            Task {
                await store.importKeyFromFile(url: url, keyPairName: keyName)
                ui.isImportingKey = false
            }
        }
    }
}
