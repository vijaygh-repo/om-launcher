import SwiftUI
import AppKit
import OMLauncherCore

@MainActor
private final class MainWindowState: ObservableObject {
    @Published var searchText: String = ""
    @Published var selectedFilter: FleetFilter = .all
    @Published var regionScope: String = ""
    @Published var showKeyVaultSheet: Bool = false
    @Published var showCleanupSheet: Bool = false
    @Published var showOwnershipInfoPopover: Bool = false
    @Published var pendingTerminateInstance: OwnedEC2Instance?
}

struct MainWindowView: View {
    @ObservedObject var store: AppStore
    @StateObject private var ui = MainWindowState()

    private var visibleInstances: [OwnedEC2Instance] {
        store.filteredInstances(
            searchText: ui.searchText,
            filter: ui.selectedFilter,
            regionFilter: ui.regionScope
        )
    }

    private var hasActiveFilter: Bool {
        ui.selectedFilter != .all || !ui.regionScope.isEmpty
    }

    var body: some View {
        NavigationSplitView {
            sidebarContent
                .navigationSplitViewColumnWidth(min: 255, ideal: 285, max: 360)
        } detail: {
            detailContent
        }
        .toolbar {
            toolbarContent
        }
        .onChange(of: store.callerIdentity) { _, identity in
            if identity != nil {
                Task { await store.prewarmSelectedRegionInfrastructure() }
            }
        }
        .onChange(of: store.preferences.selectedRegion) { _, _ in
            Task { await store.prewarmSelectedRegionInfrastructure() }
        }
        .sheet(isPresented: $store.isProvisioningSheetPresented) {
            ProvisionWizardView(store: store)
        }
        .sheet(isPresented: $ui.showKeyVaultSheet) {
            NavigationStack {
                SettingsKeyVaultView(store: store)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { ui.showKeyVaultSheet = false }
                        }
                    }
            }
            .frame(width: 680, height: 600)
        }
        .sheet(isPresented: $ui.showCleanupSheet) {
            FleetCleanupSheetView(store: store)
        }
        .sheet(isPresented: $store.isBootstrapSheetPresented) {
            BootstrapProgressSheetView(store: store) {
                store.isBootstrapSheetPresented = false
            }
        }
        .confirmationDialog(
            ui.pendingTerminateInstance.map { "Terminate \($0.name) (\($0.instanceId))?" } ?? "Terminate Instance?",
            isPresented: Binding(
                get: { ui.pendingTerminateInstance != nil },
                set: { if !$0 { ui.pendingTerminateInstance = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let inst = ui.pendingTerminateInstance {
                Button("Permanently Terminate \(inst.instanceId)", role: .destructive) {
                    ui.pendingTerminateInstance = nil
                    Task { await store.terminateEC2Instance(inst) }
                }
            }
            Button("Cancel", role: .cancel) {
                ui.pendingTerminateInstance = nil
            }
        } message: {
            Text("This permanently destroys the EC2 instance and its colocated AppDB EBS volume.")
        }
        .alert(
            store.alertTitle ?? "Notice",
            isPresented: Binding(
                get: { store.alertMessage != nil },
                set: { if !$0 { store.alertMessage = nil; store.alertTitle = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                store.alertMessage = nil
                store.alertTitle = nil
            }
        } message: {
            Text(store.alertMessage ?? "")
        }
    }

    // MARK: - Decluttered Left Sidebar

    private var sidebarContent: some View {
        VStack(spacing: 0) {
            // Only show an auth banner when SSO is actually expired / signed out
            if store.callerIdentity == nil && !store.isCheckingAuth {
                ssoSignInPromptBanner
                Divider()
            }

            // Single minimal sidebar header row
            HStack(spacing: 8) {
                Text("Instances")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)

                Text("\(visibleInstances.count)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.14))
                    .foregroundStyle(.secondary)
                    .clipShape(Capsule())

                if store.isLoadingInstances && !store.ownedInstances.isEmpty {
                    ProgressView().controlSize(.mini)
                }

                Spacer()

                if hasActiveFilter {
                    Button("Clear") {
                        ui.selectedFilter = .all
                        ui.regionScope = ""
                    }
                    .font(.caption2)
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                }

                Menu {
                    Section("Filter Status") {
                        ForEach(FleetFilter.allCases) { filter in
                            Button {
                                ui.selectedFilter = filter
                            } label: {
                                HStack {
                                    Text("\(filter.rawValue) (\(store.count(for: filter)))")
                                    if ui.selectedFilter == filter {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }

                    if store.distinctInstanceRegions.count > 1 {
                        Section("Filter Region") {
                            Button {
                                ui.regionScope = ""
                            } label: {
                                HStack {
                                    Text("All Regions")
                                    if ui.regionScope.isEmpty { Image(systemName: "checkmark") }
                                }
                            }
                            ForEach(store.distinctInstanceRegions, id: \.self) { reg in
                                Button {
                                    ui.regionScope = reg
                                } label: {
                                    HStack {
                                        Text(reg)
                                        if ui.regionScope == reg { Image(systemName: "checkmark") }
                                    }
                                }
                            }
                        }
                    }

                    Divider()

                    Button {
                        ui.showCleanupSheet = true
                    } label: {
                        Label("Batch Clean Up Instances...", systemImage: "checklist.checked")
                    }
                    .disabled(store.ownedInstances.isEmpty)

                    Button {
                        ui.showOwnershipInfoPopover = true
                    } label: {
                        Label("How Ownership Is Matched...", systemImage: "info.circle")
                    }
                } label: {
                    Image(systemName: hasActiveFilter ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                        .foregroundStyle(hasActiveFilter ? Color.accentColor : Color.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Filter instances or batch clean up")
                .popover(isPresented: $ui.showOwnershipInfoPopover, arrowEdge: .bottom) {
                    ownershipExplanationPopover
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            Divider()

            if store.isLoadingInstances && store.ownedInstances.isEmpty {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading instances...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if visibleInstances.isEmpty {
                emptySidebarPlaceholder
            } else {
                List(selection: $store.selectedInstanceID) {
                    ForEach(visibleInstances) { instance in
                        InstanceSidebarRow(
                            instance: instance,
                            hasTunnel: store.activeTunnels[instance.instanceId] != nil
                        )
                        .tag(instance.id)
                        .contextMenu {
                            instanceContextMenu(for: instance)
                        }
                    }
                }
                .listStyle(.sidebar)
            }

            if store.isBootstrapRunning || store.activeBootstrapInstanceId != nil {
                Divider()
                activeBootstrapFooter
            }
        }
        .searchable(text: $ui.searchText, placement: .sidebar, prompt: "Search instances")
    }

    private var ssoSignInPromptBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle().fill(.orange).frame(width: 7, height: 7)
                Text("AWS SSO Sign-In Needed")
                    .font(.caption.weight(.semibold))
            }
            if let err = store.authErrorMessage {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Button {
                Task { await store.performSSOLogin() }
            } label: {
                if store.isLoggingInSSO {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Waiting for Browser...")
                    }
                } else {
                    Text("Sign In with AWS SSO")
                }
            }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
            .disabled(store.isLoggingInSSO || store.preferences.selectedProfile.isEmpty)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08))
    }

    @ViewBuilder
    private func instanceContextMenu(for instance: OwnedEC2Instance) -> some View {
        if instance.state == .running, instance.publicIPv4 != nil {
            Button {
                store.openOpsManagerDirect(instance)
            } label: {
                Label("Open Ops Manager (:8080)", systemImage: "safari")
            }

            Button {
                Task { await store.openOpsManagerViaSSHTunnel(instance) }
            } label: {
                Label("Connect via SSH Tunnel", systemImage: "lock.shield")
            }

            Button {
                Task { await store.openSSHTerminal(instance) }
            } label: {
                Label("Open SSH Terminal", systemImage: "terminal")
            }
        }

        if instance.state == .running || instance.state == .stopped {
            Button {
                Task { await store.resumeBootstrapOnExistingInstance(instance) }
            } label: {
                Label("Install / Resume OM Bootstrap", systemImage: "shippingbox.and.arrow.backward")
            }
        }

        if let ip = instance.publicIPv4 {
            Divider()
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(ip, forType: .string)
            } label: {
                Label("Copy Public IP (\(ip))", systemImage: "doc.on.doc")
            }
        }

        Divider()

        Button {
            Task { await store.authorizeMyPublicIPForInstance(instance) }
        } label: {
            Label("Allow My Public IP (:22 & :8080)", systemImage: "shield.lefthalf.filled.badge.checkmark")
        }

        Button {
            Task {
                await store.updateInstanceOwnershipAndRetentionTags(
                    instance,
                    owner: instance.ownerTagValue ?? store.preferences.defaultOwnerTag,
                    keepUntil: AppPreferences.defaultKeepUntilString(daysFromNow: 7),
                    name: instance.name
                )
            }
        } label: {
            Label("Extend keep_until (+7 Days)", systemImage: "calendar.badge.plus")
        }

        Divider()

        if instance.state == .stopped {
            Button {
                Task { await store.startEC2Instance(instance) }
            } label: {
                Label("Start Instance", systemImage: "play.fill")
            }
        } else if instance.state == .running {
            Button {
                Task { await store.stopEC2Instance(instance, gracefulServiceStop: true) }
            } label: {
                Label("Stop Instance (Graceful Drain)", systemImage: "stop.fill")
            }
        }

        Button(role: .destructive) {
            ui.pendingTerminateInstance = instance
        } label: {
            Label("Terminate Instance...", systemImage: "trash")
        }
    }

    private var emptySidebarPlaceholder: some View {
        VStack(spacing: 10) {
            Image(systemName: store.ownedInstances.isEmpty ? "server.rack" : "line.3.horizontal.decrease.circle")
                .font(.system(size: 24))
                .foregroundStyle(.tertiary)

            if !store.ownedInstances.isEmpty {
                Text("No matching instances")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button("Reset Filter") {
                    ui.selectedFilter = .all
                    ui.regionScope = ""
                    ui.searchText = ""
                }
                .controlSize(.small)
            } else if let msg = store.fleetStatusMessage {
                Text(msg)
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            } else {
                Text("No instances yet")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var activeBootstrapFooter: some View {
        Button {
            store.isBootstrapSheetPresented = true
        } label: {
            HStack(spacing: 8) {
                if store.isBootstrapRunning {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: store.bootstrapError == nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(store.bootstrapError == nil ? .green : .orange)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(store.isBootstrapRunning ? "Provisioning in Progress..." : "Last Provisioning Run")
                        .font(.caption.weight(.semibold))
                    if let stage = store.activeBootstrapStage {
                        let sub = store.isBootstrapRunning
                            ? BootstrapTelemetryTracker.latestSubstatus(from: store.bootstrapLogLines)
                            : nil
                        Text(sub ?? "Stage \(stage.rawValue)/\(BootstrapStage.allCases.count): \(stage.title)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                Image(systemName: "chevron.up.circle.fill")
                    .foregroundStyle(Color.accentColor)
            }
            .padding(10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(Color.accentColor.opacity(0.08))
    }

    private var ownershipExplanationPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("How Instance Ownership Is Matched")
                .font(.headline)
            Text("OM Launcher discovers your instances across tracked regions using 3 tiers:")
                .font(.caption)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                Label("1. Tag Match: `owner` matches `\(store.preferences.defaultOwnerTag)` or your SSO principal.", systemImage: "tag.fill")
                Label("2. CloudTrail (Optional in Settings): `RunInstances` events you created.", systemImage: "clock.arrow.circlepath")
                Label("3. Local Registry: Every instance & region launched from this Mac.", systemImage: "internaldrive")
            }
            .font(.caption)
        }
        .padding(14)
        .frame(width: 380)
    }

    // MARK: - Detail & Clean Welcome Empty State

    @ViewBuilder
    private var detailContent: some View {
        if let selected = store.selectedInstance {
            InstanceDetailView(store: store, instance: selected)
        } else {
            welcomeOnboardingView
        }
    }

    private var welcomeOnboardingView: some View {
        let ssoReady = store.callerIdentity != nil
        let keyReady = !store.storedKeys.isEmpty || !(ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] ?? "").isEmpty

        return VStack(spacing: 22) {
            VStack(spacing: 8) {
                Image(systemName: "server.rack")
                    .font(.system(size: 42))
                    .foregroundStyle(.green)
                Text("Ops Manager Launcher")
                    .font(.title2.weight(.bold))
                Text("Provision MongoDB Ops Manager 9, 8, or 7 with a colocated 3-node AppDB Replica Set on AWS EC2.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
            }

            if !ssoReady || !keyReady {
                VStack(alignment: .leading, spacing: 8) {
                    if !ssoReady {
                        onboardingRow(
                            title: "Sign in to AWS SSO",
                            subtitle: "Connect using your `~/.aws/config` SSO profile",
                            actionTitle: "Sign In",
                            action: { Task { await store.performSSOLogin() } }
                        )
                    }
                    if !keyReady {
                        onboardingRow(
                            title: "Add SSH Private Key (.pem)",
                            subtitle: "Stored once in macOS Keychain for passwordless EC2 setup",
                            actionTitle: "Import Key",
                            action: { ui.showKeyVaultSheet = true }
                        )
                    }
                }
                .padding(12)
                .frame(maxWidth: 460)
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }

            Button {
                store.isProvisioningSheetPresented = true
            } label: {
                Label("New Ops Manager Instance", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func onboardingRow(
        title: String,
        subtitle: String,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.semibold))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(actionTitle, action: action)
                .controlSize(.small)
                .buttonStyle(.bordered)
        }
        .padding(8)
    }

    // MARK: - Slimmed-Down Top Window Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Menu {
                if let identity = store.callerIdentity {
                    Section("AWS Session Active") {
                        Text("Account: \(identity.account) (\(identity.inferredOwnerHandle))")
                    }
                } else {
                    Button {
                        Task { await store.performSSOLogin() }
                    } label: {
                        Label("Sign In with AWS SSO...", systemImage: "person.badge.key.fill")
                    }
                }

                Section("AWS Profile") {
                    Picker("Profile", selection: Binding(
                        get: { store.preferences.selectedProfile },
                        set: { prof in Task { await store.selectProfile(prof) } }
                    )) {
                        ForEach(store.profiles) { prof in
                            Text(prof.isSSO ? "\(prof.name) (SSO)" : prof.name).tag(prof.name)
                        }
                    }
                }

                Section("Default Region") {
                    Picker("Default Region", selection: Binding(
                        get: { store.preferences.selectedRegion },
                        set: { reg in Task { await store.selectRegion(reg) } }
                    )) {
                        ForEach(store.availableRegions, id: \.self) { region in
                            Text(region).tag(region)
                        }
                    }
                }

                Divider()

                Button {
                    Task { await store.performSSOLogin() }
                } label: {
                    Label("Re-authenticate AWS SSO...", systemImage: "arrow.triangle.2.circlepath")
                }

                Button {
                    ui.showKeyVaultSheet = true
                } label: {
                    Label("Keys & Defaults...", systemImage: "gearshape")
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "circle.fill")
                        .font(.system(size: 7))
                        .foregroundStyle(store.callerIdentity != nil ? Color.green : Color.orange)
                    Text(store.preferences.selectedProfile.isEmpty ? "AWS Profile" : store.preferences.selectedProfile)
                        .font(.callout.weight(.medium))
                }
            }
            .help("AWS SSO Profile & Default Region")
        }

        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                Task { await store.refreshOwnedInstances() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("Refresh Instances (⌘R)")

            Button {
                ui.showKeyVaultSheet = true
            } label: {
                Image(systemName: "gearshape")
            }
            .help("Keys & Defaults")

            Button {
                store.isProvisioningSheetPresented = true
            } label: {
                Label("New Instance", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .help("Provision a new Ops Manager EC2 instance (⌘N)")
        }
    }
}

// MARK: - Clean 2-Line Sidebar Row

private struct InstanceSidebarRow: View {
    let instance: OwnedEC2Instance
    let hasTunnel: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 7) {
                Circle()
                    .fill(stateColor)
                    .frame(width: 8, height: 8)
                Text(instance.name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let ver = instance.omVersion, !ver.isEmpty {
                    Text(ver)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.green.opacity(0.14))
                        .foregroundStyle(.green)
                        .clipShape(Capsule())
                } else if instance.state == .running {
                    Text("Setup")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.orange.opacity(0.14))
                        .foregroundStyle(.orange)
                        .clipShape(Capsule())
                }
            }

            HStack(spacing: 5) {
                Text("\(instance.region) · \(instance.compactRetentionLabel())")
                    .font(.caption)
                    .foregroundStyle(isRetentionWarning ? Color.orange : Color.secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if hasTunnel {
                    Image(systemName: "lock.shield.fill")
                        .font(.caption2)
                        .foregroundStyle(.blue)
                        .help("SSH Tunnel Active")
                }
                if instance.ownershipSource.needsTagReconciliation {
                    Image(systemName: "tag.slash.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .help("Missing owner tag")
                }
            }
            .padding(.leading, 15)
        }
        .padding(.vertical, 3)
    }

    private var stateColor: Color {
        switch instance.state {
        case .running: return .green
        case .pending, .stopping, .shuttingDown: return .orange
        case .stopped: return .secondary
        case .terminated, .unknown: return .red
        }
    }

    private var isRetentionWarning: Bool {
        switch instance.keepUntilStatus() {
        case .valid: return false
        case .expiringSoon, .expired, .missing, .invalidFormat: return true
        }
    }
}
