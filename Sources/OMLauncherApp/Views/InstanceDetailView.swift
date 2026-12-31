import SwiftUI
import AppKit
import OMLauncherCore

@MainActor
private final class InstanceDetailState: ObservableObject {
    enum Tab: String, CaseIterable, Identifiable {
        case overview = "Overview"
        case logs = "Logs"

        var id: String { rawValue }
    }

    @Published var activeTab: Tab = .overview
    @Published var showEditTagsPopover: Bool = false
    @Published var editedName: String = ""
    @Published var editedOwner: String = ""
    @Published var editedKeepUntil: String = ""
    @Published var showTerminateConfirmation: Bool = false
    @Published var logLineLimit: Int = 150
    @Published var logSearchQuery: String = ""
    @Published var didCopyLogs: Bool = false
}

struct InstanceDetailView: View {
    @ObservedObject var store: AppStore
    let instance: OwnedEC2Instance
    @StateObject private var ui = InstanceDetailState()

    private var isBusy: Bool {
        store.busyInstanceIDs.contains(instance.instanceId)
    }

    private var runtimeStatus: OMHostRuntimeStatus? {
        store.runtimeStatuses[instance.instanceId]
    }

    private var activeTunnel: ActiveSSHTunnelInfo? {
        store.activeTunnels[instance.instanceId]
    }

    private var needsBootstrapInstall: Bool {
        instance.state == .running && (instance.omVersion ?? "").isEmpty && runtimeStatus?.installedOMVersion == nil
    }

    var body: some View {
        VStack(spacing: 0) {
            consolidatedHeaderBar
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
                .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            HStack {
                Picker("", selection: $ui.activeTab) {
                    ForEach(InstanceDetailState.Tab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 210)

                Spacer()

                if isBusy {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Working...")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 10)
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch ui.activeTab {
                    case .overview:
                        overviewContent
                    case .logs:
                        logsContent
                    }
                }
                .padding(24)
            }
        }
        .onAppear {
            syncTagFields()
            Task { await store.autoProbeRuntimeStatusIfNeeded(instance) }
        }
        .onChange(of: instance.id) { _, _ in
            syncTagFields()
            Task { await store.autoProbeRuntimeStatusIfNeeded(instance) }
        }
        .confirmationDialog(
            "Terminate EC2 Instance \(instance.name) (\(instance.instanceId))?",
            isPresented: $ui.showTerminateConfirmation,
            titleVisibility: .visible
        ) {
            Button("Permanently Terminate \(instance.instanceId)", role: .destructive) {
                Task { await store.terminateEC2Instance(instance) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently destroys the EC2 instance and its colocated AppDB EBS storage volume.")
        }
    }

    private func syncTagFields() {
        ui.editedName = instance.name
        ui.editedOwner = instance.ownerTagValue ?? store.preferences.defaultOwnerTag
        ui.editedKeepUntil = instance.keepUntilTagValue ?? store.preferences.defaultKeepUntilDate
    }

    // MARK: - Consolidated Header (1 Primary CTA + SSH Terminal + Actions ⋯ Menu)

    private var consolidatedHeaderBar: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(instance.name)
                        .font(.title2.weight(.bold))
                        .lineLimit(1)
                    InstanceStatePill(state: instance.state)
                    OMVersionPill(
                        version: runtimeStatus?.installedOMVersion ?? instance.omVersion,
                        state: instance.state
                    )
                }

                Text("\(instance.availabilityZone ?? instance.region) · \(instance.instanceType) · \(instance.instanceId)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            Spacer(minLength: 12)

            // 1. Context-Aware Primary Action
            if instance.state == .stopped {
                Button {
                    Task { await store.startEC2Instance(instance) }
                } label: {
                    Label("Start Instance", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(isBusy)
            } else if needsBootstrapInstall {
                Button {
                    Task { await store.resumeBootstrapOnExistingInstance(instance) }
                } label: {
                    Label("Resume Setup", systemImage: "bolt.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(isBusy || store.isBootstrapRunning)
            } else {
                Button {
                    if let tunnel = activeTunnel {
                        NSWorkspace.shared.open(tunnel.localURL)
                    } else {
                        store.openOpsManagerDirect(instance)
                    }
                } label: {
                    Label("Open Ops Manager", systemImage: "safari.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(instance.state != .running || instance.publicIPv4 == nil)
            }

            // 2. Direct SSH Terminal
            Button {
                Task { await store.openSSHTerminal(instance) }
            } label: {
                Label("SSH Terminal", systemImage: "terminal")
            }
            .controlSize(.large)
            .disabled(instance.state != .running || instance.publicIPv4 == nil)

            // 3. Single Unified Actions Menu
            Menu {
                Section("Access & Firewall") {
                    if let pubIP = instance.publicIPv4 {
                        Button {
                            store.openOpsManagerDirect(instance)
                        } label: {
                            Label("Open Direct (http://\(pubIP):8080)", systemImage: "globe")
                        }
                        .disabled(instance.state != .running)
                    }

                    if let tunnel = activeTunnel {
                        Button {
                            NSWorkspace.shared.open(tunnel.localURL)
                        } label: {
                            Label("Open Active Tunnel (localhost:\(tunnel.localPort))", systemImage: "lock.shield.fill")
                        }
                        Button {
                            Task { await store.closeSSHTunnel(instance) }
                        } label: {
                            Label("Disconnect SSH Tunnel", systemImage: "xmark.shield")
                        }
                    } else {
                        Button {
                            Task { await store.openOpsManagerViaSSHTunnel(instance) }
                        } label: {
                            Label("Connect via SSH Tunnel (localhost)", systemImage: "lock.shield")
                        }
                        .disabled(instance.state != .running || instance.publicIPv4 == nil || isBusy)
                    }

                    Button {
                        Task { await store.authorizeMyPublicIPForInstance(instance) }
                    } label: {
                        Label("Allow My Public IP (:22 & :8080)", systemImage: "shield.lefthalf.filled.badge.checkmark")
                    }
                    .disabled(instance.state == .terminated || isBusy)

                    if instance.publicIPv4 != nil {
                        Button {
                            Task { await store.syncInstanceCentralURLToPublicIP(instance) }
                        } label: {
                            Label("Sync mms.centralUrl to Public IP", systemImage: "link.badge.plus")
                        }
                        .disabled(instance.state != .running || isBusy)
                    }
                }

                Section("Ops Manager Service") {
                    Button {
                        Task { await store.refreshInstanceRuntimeStatus(instance) }
                    } label: {
                        Label("Refresh Host Health", systemImage: "stethoscope")
                    }
                    .disabled(instance.state != .running || instance.publicIPv4 == nil || isBusy)

                    Button {
                        Task { await store.controlOpsManagerService(instance, action: .restart) }
                    } label: {
                        Label("Restart Ops Manager", systemImage: "arrow.clockwise")
                    }
                    .disabled(instance.state != .running || instance.publicIPv4 == nil || isBusy)

                    Button {
                        Task { await store.controlOpsManagerService(instance, action: .start) }
                    } label: {
                        Label("Start AppDB + Ops Manager", systemImage: "play")
                    }
                    .disabled(instance.state != .running || instance.publicIPv4 == nil || isBusy)

                    Button {
                        Task { await store.controlOpsManagerService(instance, action: .stop) }
                    } label: {
                        Label("Stop Ops Manager", systemImage: "pause")
                    }
                    .disabled(instance.state != .running || instance.publicIPv4 == nil || isBusy)

                    Button {
                        Task { await store.resumeBootstrapOnExistingInstance(instance) }
                    } label: {
                        Label("Re-run / Resume Bootstrap...", systemImage: "shippingbox.and.arrow.backward")
                    }
                    .disabled((instance.state != .running && instance.state != .stopped) || isBusy || store.isBootstrapRunning)
                }

                Section("EC2 Instance Power") {
                    if instance.state == .stopped {
                        Button {
                            Task { await store.startEC2Instance(instance) }
                        } label: {
                            Label("Start EC2 Instance", systemImage: "play.fill")
                        }
                        .disabled(isBusy)
                    } else if instance.state == .running {
                        Button {
                            Task { await store.stopEC2Instance(instance, gracefulServiceStop: true) }
                        } label: {
                            Label("Stop EC2 Instance (Graceful Drain)", systemImage: "stop.fill")
                        }
                        .disabled(isBusy)

                        Button {
                            Task { await store.rebootEC2Instance(instance) }
                        } label: {
                            Label("Reboot EC2 Instance", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .disabled(isBusy)
                    }

                    Divider()

                    Button(role: .destructive) {
                        ui.showTerminateConfirmation = true
                    } label: {
                        Label("Terminate Instance...", systemImage: "trash")
                    }
                    .disabled(instance.state == .terminated || isBusy)
                }
            } label: {
                Label("Actions", systemImage: "ellipsis.circle")
            }
            .controlSize(.large)
            .fixedSize()
        }
    }

    // MARK: - Tab 1: Clean Overview (Health + Endpoints + Inline Tags)

    private var overviewContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let tunnel = activeTunnel {
                NoticeBannerView(
                    tone: .info,
                    title: "SSH Tunnel Active on localhost:\(tunnel.localPort)",
                    message: "Forwarding \(tunnel.localURL.absoluteString) → 127.0.0.1:8080 on \(instance.instanceId).",
                    actionTitle: "Disconnect",
                    action: { Task { await store.closeSSHTunnel(instance) } }
                )
            }

            if instance.ownershipSource.needsTagReconciliation {
                NoticeBannerView(
                    tone: .warning,
                    title: "Missing `owner` Tag on EC2",
                    message: "Matched via \(instance.ownershipSource.badgeText). Apply `owner=\(store.preferences.defaultOwnerTag)` so cleanup policies recognize your ownership.",
                    actionTitle: "Apply Tags",
                    action: {
                        Task {
                            await store.updateInstanceOwnershipAndRetentionTags(
                                instance,
                                owner: store.preferences.defaultOwnerTag,
                                keepUntil: ui.editedKeepUntil,
                                name: ui.editedName
                            )
                        }
                    }
                )
            }

            if let status = runtimeStatus,
               let pubIP = instance.publicIPv4,
               instance.connectionMode == .directPublicIP,
               let currentCentral = status.configuredCentralURL,
               currentCentral != "http://\(pubIP):8080" {
                NoticeBannerView(
                    tone: .warning,
                    title: "Public IP Changed Since Last Boot",
                    message: "Configured `mms.centralUrl` is `\(currentCentral)`, while current Public IP is `http://\(pubIP):8080`.",
                    actionTitle: "Sync URL",
                    action: { Task { await store.syncInstanceCentralURLToPublicIP(instance) } }
                )
            }

            // Health Strip
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Health")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        Task { await store.refreshInstanceRuntimeStatus(instance) }
                    } label: {
                        Label(runtimeStatus == nil ? "Check Health" : "Refresh", systemImage: "arrow.clockwise")
                            .font(.caption)
                    }
                    .controlSize(.mini)
                    .disabled(instance.state != .running || instance.publicIPv4 == nil || isBusy)
                }

                if let status = runtimeStatus {
                    HStack(spacing: 12) {
                        healthTile(
                            title: "Ops Manager",
                            value: status.isOMActive ? "Running (HTTP \(status.webEndpointHTTPCode))" : status.omServiceState.capitalized,
                            subtitle: status.configuredCentralURL ?? "Port :8080",
                            isHealthy: status.isOMActive && status.isWebReady,
                            icon: "globe"
                        )
                        healthTile(
                            title: "AppDB Replica Set",
                            value: "\(status.appDBHealthyCount) of 3 Healthy",
                            subtitle: "Primary: \(status.appDBPrimary ?? "none")",
                            isHealthy: status.appDBHealthyCount == 3,
                            icon: "cylinder.split.1x2.fill"
                        )
                        healthTile(
                            title: "Root Disk",
                            value: status.rootDiskSummary.isEmpty ? "—" : status.rootDiskSummary,
                            subtitle: "Encrypted EBS XFS",
                            isHealthy: true,
                            icon: "internaldrive"
                        )
                    }
                } else {
                    HStack {
                        Text(instance.state == .running ? "Click 'Check Health' to inspect systemd, 3-node AppDB RS, and disk usage over SSH." : "Start the instance to inspect live Ops Manager and AppDB health.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(12)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }

            // Endpoints & Connection Details
            VStack(alignment: .leading, spacing: 8) {
                Text("Connection")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)

                Grid(alignment: .leading, horizontalSpacing: 32, verticalSpacing: 14) {
                    GridRow {
                        CopyableValueView(
                            label: "Web URL",
                            value: instance.publicIPv4.map { "http://\($0):8080" } ?? "—",
                            copyValue: instance.publicIPv4.map { "http://\($0):8080" }
                        )
                        CopyableValueView(
                            label: "Public IPv4",
                            value: instance.publicIPv4 ?? "None",
                            copyValue: instance.publicIPv4
                        )
                    }
                    GridRow {
                        CopyableValueView(
                            label: "SSH Command",
                            value: instance.publicIPv4.map { "ssh \(instance.sshUser)@\($0)" } ?? "—",
                            copyValue: instance.publicIPv4.map { "ssh \(instance.sshUser)@\($0)" }
                        )
                        CopyableValueView(
                            label: "Private IPv4 & Key Pair",
                            value: "\(instance.privateIPv4 ?? "—") · Key '\(instance.keyName ?? "—")'",
                            copyValue: instance.privateIPv4
                        )
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }

            // Inline Ownership & Retention Strip (Replaces Separate Tags Tab)
            VStack(alignment: .leading, spacing: 8) {
                Text("Ownership & Retention")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)

                HStack(spacing: 14) {
                    Label("Owner: \(instance.ownerTagValue ?? "Untagged")", systemImage: "person")
                        .font(.callout)

                    Text("·")
                        .foregroundStyle(.tertiary)

                    KeepUntilPill(instance: instance)

                    Spacer()

                    Button("+7d") {
                        let extended = AppPreferences.defaultKeepUntilString(daysFromNow: 7)
                        ui.editedKeepUntil = extended
                        Task {
                            await store.updateInstanceOwnershipAndRetentionTags(
                                instance,
                                owner: instance.ownerTagValue ?? store.preferences.defaultOwnerTag,
                                keepUntil: extended,
                                name: instance.name
                            )
                        }
                    }
                    .controlSize(.small)
                    .disabled(isBusy)
                    .help("Extend keep_until to 7 days from today")

                    Button("Edit Tags…") {
                        syncTagFields()
                        ui.showEditTagsPopover = true
                    }
                    .controlSize(.small)
                    .popover(isPresented: $ui.showEditTagsPopover, arrowEdge: .bottom) {
                        tagsEditorPopover
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private var tagsEditorPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit EC2 Tags")
                .font(.headline)

            VStack(alignment: .leading, spacing: 4) {
                Text("Name")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Instance Name", text: $ui.editedName)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Owner")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("vijay.kaushik", text: $ui.editedOwner)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Keep Until (YYYY-MM-DD)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    TextField("YYYY-MM-DD", text: $ui.editedKeepUntil)
                        .textFieldStyle(.roundedBorder)
                    ForEach([7, 14, 30], id: \.self) { days in
                        Button("+\(days)d") {
                            ui.editedKeepUntil = AppPreferences.defaultKeepUntilString(daysFromNow: days)
                        }
                        .controlSize(.mini)
                    }
                }
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    ui.showEditTagsPopover = false
                }
                Button("Save") {
                    ui.showEditTagsPopover = false
                    Task {
                        await store.updateInstanceOwnershipAndRetentionTags(
                            instance,
                            owner: ui.editedOwner,
                            keepUntil: ui.editedKeepUntil,
                            name: ui.editedName
                        )
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
        .frame(width: 320)
    }

    private func healthTile(title: String, value: String, subtitle: String, isHealthy: Bool, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .foregroundStyle(isHealthy ? Color.green : Color.orange)
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            Text(value)
                .font(.callout.weight(.semibold))
                .foregroundStyle(isHealthy ? Color.primary : Color.orange)
                .lineLimit(1)
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Tab 2: Diagnostic Logs

    private var logsContent: some View {
        let rawLogs = store.instanceLogs[instance.instanceId] ?? ""
        let filteredLogText: String = {
            let q = ui.logSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !q.isEmpty, !rawLogs.isEmpty else { return rawLogs }
            return rawLogs
                .split(separator: "\n", omittingEmptySubsequences: false)
                .filter { $0.lowercased().contains(q) }
                .joined(separator: "\n")
        }()

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                TextField("Filter logs...", text: $ui.logSearchQuery)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(width: 200)

                Picker("", selection: $ui.logLineLimit) {
                    Text("100 lines").tag(100)
                    Text("250 lines").tag(250)
                    Text("500 lines").tag(500)
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 100)

                Spacer()

                if !rawLogs.isEmpty {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(rawLogs, forType: .string)
                        ui.didCopyLogs = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                            ui.didCopyLogs = false
                        }
                    } label: {
                        Label(ui.didCopyLogs ? "Copied" : "Copy", systemImage: ui.didCopyLogs ? "checkmark" : "doc.on.doc")
                    }
                    .controlSize(.small)
                }

                Button {
                    Task { await store.loadRecentOMLogs(instance, lineLimit: ui.logLineLimit) }
                } label: {
                    Label("Fetch Logs", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(instance.state != .running || instance.publicIPv4 == nil || isBusy)
            }

            if !rawLogs.isEmpty {
                ScrollView {
                    Text(filteredLogText.isEmpty ? "No log lines matched '\(ui.logSearchQuery)'." : filteredLogText)
                        .font(.system(.caption2, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(12)
                }
                .frame(minHeight: 380, maxHeight: 500)
                .background(Color.black.opacity(0.9))
                .foregroundStyle(.white)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.title2)
                        .foregroundStyle(.tertiary)
                    Text("Click 'Fetch Logs' to tail mms0.log, mms0-startup.log, and mms-migration.log.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 60)
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
        }
    }
}
