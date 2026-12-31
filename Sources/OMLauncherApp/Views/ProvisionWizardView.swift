import SwiftUI
import AppKit
import OMLauncherCore

struct ProvisionWizardView: View {
    @ObservedObject var store: AppStore
    @StateObject private var vm = ProvisionWizardViewModel()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            switch vm.phase {
            case .configure:
                quickLaunchSheetView
            case .runningBootstrap:
                BootstrapProgressSheetView(
                    store: store,
                    onBackToEdit: {
                        vm.phase = .configure
                    },
                    onClose: {
                        dismiss()
                    }
                )
            }
        }
        .frame(width: 760, height: vm.phase == .runningBootstrap ? 560 : (vm.isAdvancedExpanded ? 660 : 490))
        .animation(.easeInOut(duration: 0.18), value: vm.isAdvancedExpanded)
        .onAppear { vm.initializeIfNeeded(store: store) }
        .onDisappear { vm.cancelTasks() }
        .sheet(isPresented: $vm.showPastePEMSheet) {
            PastePEMKeyModalView(
                keyPairName: vm.selectedKeyPairName,
                pemText: $vm.pastedPEMText,
                isSaving: $vm.isSavingPEM,
                onSave: {
                    vm.isSavingPEM = true
                    let copy = vm.pastedPEMText
                    vm.pastedPEMText = ""
                    let ok = await store.importKeyFromPEMString(copy, keyPairName: vm.selectedKeyPairName)
                    vm.isSavingPEM = false
                    if ok {
                        vm.showPastePEMSheet = false
                    }
                },
                onCancel: {
                    vm.pastedPEMText = ""
                    vm.showPastePEMSheet = false
                }
            )
        }
    }

    // MARK: - 1-Card Quick Launch + Progressive Advanced Disclosure

    private var quickLaunchSheetView: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("New Ops Manager Instance")
                        .font(.title3.weight(.bold))
                    Text("Pick your Ops Manager version, region, and size—network, AMI, and 3-node AppDB are configured automatically.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    quickEssentialsCard
                    autoConfiguredSummaryBanner
                    advancedDisclosureSection
                }
                .padding(20)
            }

            Divider()
            footerBar
        }
    }

    // MARK: - Core Essentials (Only the 4 Choices You Actually Change)

    private var quickEssentialsCard: some View {
        let releases = vm.filteredReleases(from: store)

        return VStack(alignment: .leading, spacing: 14) {
            // Row 1: Ops Manager Series + Exact Patch
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 14) {
                GridRow {
                    Text("Ops Manager")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 105, alignment: .leading)

                    HStack(spacing: 10) {
                        Picker("", selection: $vm.selectedMajor) {
                            ForEach(OMMajorVersion.allCases) { major in
                                Text(major.shortLabel).tag(major)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 175)
                        .onChange(of: vm.selectedMajor) { _, newMajor in
                            if let latest = OMReleaseCatalogService.filter(releases: store.allReleases, major: newMajor).first {
                                vm.selectedReleaseID = latest.id
                                vm.appDBSeries = latest.recommendedAppDBSeries
                                vm.updateSuggestedInstanceName(for: latest)
                            }
                        }

                        Picker("", selection: $vm.selectedReleaseID) {
                            ForEach(releases) { rel in
                                Text(
                                    "\(rel.semanticVersion)"
                                    + (rel.isLatestInMajor ? " (Latest)" : "")
                                    + (rel.formattedReleaseDate.map { " · \($0)" } ?? "")
                                )
                                .tag(rel.id)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: .infinity)
                        .onChange(of: vm.selectedReleaseID) { _, _ in
                            if let rel = vm.selectedRelease(from: store) {
                                if !rel.supportedAppDBSeries.contains(vm.appDBSeries) {
                                    vm.appDBSeries = rel.recommendedAppDBSeries
                                }
                                vm.updateSuggestedInstanceName(for: rel)
                            }
                        }
                    }
                }

                // Row 2: AWS Region + Instance Size
                GridRow {
                    Text("AWS Region")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)

                    HStack(spacing: 12) {
                        Picker("", selection: $vm.selectedRegion) {
                            Text("Choose Region...").tag("")
                            ForEach(store.availableRegions, id: \.self) { r in
                                Text(r).tag(r)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 175)
                        .onChange(of: vm.selectedRegion) { _, newReg in
                            guard !newReg.isEmpty else { return }
                            vm.scheduleRegionLoad(store: store, region: newReg, force: false)
                        }

                        Text("Instance Size")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.secondary)

                        if vm.useCustomInstanceType {
                            TextField("e.g. m6i.xlarge", text: $vm.customInstanceType)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit { vm.refreshCostEstimateIfNeeded(store: store, force: true) }
                        } else {
                            Picker("", selection: $vm.instanceType) {
                                ForEach(EC2InstanceTypeOption.curatedDefaults) { opt in
                                    Text("\(opt.instanceType) (\(opt.vCPUs) vCPU · \(opt.memoryGiB) GB)").tag(opt.instanceType)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: .infinity)
                            .onChange(of: vm.instanceType) { _, _ in
                                vm.refreshCostEstimateIfNeeded(store: store)
                            }
                        }
                    }
                }

                // Row 3: Instance Name + Keep Until Presets
                GridRow {
                    Text("Instance Name")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)

                    HStack(spacing: 12) {
                        TextField("om-9-0-3", text: $vm.instanceName)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 195)

                        Text("Keep Until")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.secondary)

                        TextField("YYYY-MM-DD", text: $vm.keepUntilDate)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 110)

                        HStack(spacing: 4) {
                            ForEach([7, 14, 30], id: \.self) { days in
                                Button("+\(days)d") {
                                    vm.keepUntilDate = AppPreferences.defaultKeepUntilString(daysFromNow: days)
                                }
                                .controlSize(.small)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Auto-Configured Infrastructure & Cost Summary Strip

    private var autoConfiguredSummaryBanner: some View {
        let summary = vm.quickSummary(store: store)
        let isLoading = vm.isLoadingRegionInfra || vm.isLoadingVPCChildren

        return HStack(spacing: 10) {
            if isLoading {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: summary.isReady && summary.remediation == nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(summary.isReady && summary.remediation == nil ? Color.green : Color.orange)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(isLoading ? "Discovering AWS network & AMI defaults..." : "Auto-configured")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(summary.summaryText)
                    .font(.caption)
                    .foregroundStyle(Color.primary)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            if let costBadge = summary.costBadgeText {
                Text(costBadge)
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.secondary.opacity(0.12))
                    .clipShape(Capsule())
            } else if vm.isEstimatingCost {
                ProgressView().controlSize(.mini)
            }

            // 1-Click Inline Action When Attention Is Needed
            if let remediation = summary.remediation {
                switch remediation {
                case .signInSSO:
                    Button("Sign In SSO") {
                        Task { await store.performSSOLogin() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                case .createRestrictedSG:
                    Button {
                        Task { await vm.createRestrictedSecurityGroupForMyIP(store: store) }
                    } label: {
                        if vm.isCreatingRestrictedSG {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Create /32 SG for My IP")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(vm.isCreatingRestrictedSG)

                case .importPEMKey(let keyName):
                    Menu("Add '\(keyName)' Key") {
                        Button("Import .pem File...") {
                            vm.importPEMFileForSelectedKeyPair(store: store)
                        }
                        Button("Paste PEM Key...") {
                            vm.pastedPEMText = ""
                            vm.showPastePEMSheet = true
                        }
                    }
                    .controlSize(.small)

                case .reviewAdvanced:
                    if !vm.isAdvancedExpanded {
                        Button("Review") {
                            vm.userToggledAdvanced = true
                            vm.isAdvancedExpanded = true
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill((summary.isReady && summary.remediation == nil) ? Color.green.opacity(0.08) : Color.secondary.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke((summary.isReady && summary.remediation == nil) ? Color.green.opacity(0.22) : Color.secondary.opacity(0.18), lineWidth: 1)
        )
    }

    // MARK: - Progressive Disclosure: Customize Infrastructure & Advanced Settings

    private var advancedDisclosureSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button {
                    vm.userToggledAdvanced = true
                    vm.isAdvancedExpanded.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: vm.isAdvancedExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.bold))
                            .frame(width: 12)
                        Text("Customize Network, SSH Key, AppDB & Storage")
                            .font(.callout.weight(.medium))
                    }
                    .foregroundStyle(Color.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer()

                if vm.isAdvancedExpanded && !vm.selectedRegion.isEmpty && !vm.isLoadingRegionInfra {
                    Button {
                        vm.scheduleRegionLoad(store: store, region: vm.selectedRegion, force: true)
                    } label: {
                        Label("Reload AWS", systemImage: "arrow.clockwise")
                    }
                    .controlSize(.mini)
                }
            }

            if vm.isAdvancedExpanded {
                VStack(alignment: .leading, spacing: 14) {
                    advancedNetworkAndKeyCard
                    advancedAppDBAndSizingCard
                }
            }
        }
    }

    private var advancedNetworkAndKeyCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let err = vm.infraErrorMessage {
                NoticeBannerView(
                    tone: .error,
                    title: "AWS Discovery Issue",
                    message: err,
                    actionTitle: "Retry",
                    action: { vm.scheduleRegionLoad(store: store, region: vm.selectedRegion, force: true) }
                )
            }

            Picker("VPC:", selection: $vm.selectedVPCId) {
                Text(vm.vpcs.isEmpty ? "Select a Region to load VPCs..." : "Choose VPC...").tag("")
                ForEach(vm.vpcs) { v in
                    Text(v.displayLabel).tag(v.vpcId)
                }
            }
            .onChange(of: vm.selectedVPCId) { _, newVpc in
                guard !newVpc.isEmpty else { return }
                vm.scheduleVPCChildrenLoad(store: store, vpcId: newVpc, force: false)
            }

            HStack(spacing: 12) {
                Picker("Subnet:", selection: $vm.selectedSubnetId) {
                    Text(vm.subnets.isEmpty ? "Select a VPC..." : "Choose Subnet...").tag("")
                    ForEach(vm.subnets) { s in
                        Text(s.displayLabel).tag(s.subnetId)
                    }
                }
                .onChange(of: vm.selectedSubnetId) { _, newSubId in
                    if let sub = vm.subnets.first(where: { $0.subnetId == newSubId }) {
                        vm.volumeType = sub.isLocalOrWavelengthZone ? .gp2 : .gp3
                    }
                }

                Toggle("Public IPv4", isOn: $vm.associatePublicIP)
                    .font(.caption)
                    .onChange(of: vm.associatePublicIP) { _, _ in
                        vm.refreshCostEstimateIfNeeded(store: store)
                    }
            }

            if let sub = vm.selectedSubnet, sub.isLocalOrWavelengthZone {
                NoticeBannerView(
                    tone: .warning,
                    title: "Local / Wavelength Zone (\(sub.availabilityZone))",
                    message: "Switched EBS to gp2. Prefer a standard AZ subnet (e.g. \(vm.selectedRegion)a) unless required."
                )
            }

            if let sub = vm.selectedSubnet, sub.isConfirmedPrivateNoIGW {
                NoticeBannerView(
                    tone: .warning,
                    title: "Private Subnet Without Internet Gateway (\(sub.subnetId))",
                    message: "No 0.0.0.0/0 → igw-* route found; choose a 'Public (IGW)' subnet unless connected via VPN."
                )
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Security Group(s):")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !vm.selectedVPCId.isEmpty {
                        Button {
                            Task { await vm.createRestrictedSecurityGroupForMyIP(store: store) }
                        } label: {
                            Label("Create /32 SG for My IP", systemImage: "shield.lefthalf.filled.badge.checkmark")
                        }
                        .controlSize(.mini)
                        .disabled(vm.isCreatingRestrictedSG)
                    }
                }

                if !vm.securityGroups.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(vm.securityGroups) { sg in
                                Toggle(
                                    isOn: Binding(
                                        get: { vm.selectedSecurityGroupIds.contains(sg.groupId) },
                                        set: { checked in
                                            if checked { vm.selectedSecurityGroupIds.insert(sg.groupId) }
                                            else { vm.selectedSecurityGroupIds.remove(sg.groupId) }
                                        }
                                    )
                                ) {
                                    HStack {
                                        Text("\(sg.groupName) (\(sg.groupId))")
                                            .font(.caption)
                                        Spacer()
                                        Text(sg.openPortsSummary)
                                            .font(.caption2)
                                            .foregroundStyle(sg.allowsSSH ? Color.green : Color.orange)
                                    }
                                }
                            }
                        }
                        .padding(6)
                    }
                    .frame(height: 82)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
            }

            HStack(spacing: 8) {
                Picker("AL2023 AMI:", selection: $vm.selectedAMIId) {
                    Text(vm.amis.isEmpty ? "Load Region..." : "Choose AMI...").tag("")
                    ForEach(vm.amis) { ami in
                        Text(ami.displayLabel).tag(ami.imageId)
                    }
                }
                .onChange(of: vm.selectedAMIId) { _, _ in
                    if let ami = vm.selectedAMI {
                        vm.sshUser = ami.defaultSSHUser
                    }
                }

                TextField("ami-...", text: $vm.customAMIInput)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 120)

                Button("Lookup") {
                    Task { await vm.lookupCustomAMI(store: store) }
                }
                .controlSize(.small)
                .disabled(vm.customAMIInput.trimmingCharacters(in: .whitespaces).isEmpty || vm.selectedRegion.isEmpty)
            }

            Divider()

            HStack(spacing: 10) {
                Picker("SSH Key Pair:", selection: $vm.selectedKeyPairName) {
                    Text("Choose Key...").tag("")
                    ForEach(vm.keyPairs) { kp in
                        let hasKey = store.hasStoredKey(forKeyPair: kp.keyName)
                        Text(hasKey ? "\(kp.keyName) ✓" : kp.keyName).tag(kp.keyName)
                    }
                    if !vm.selectedKeyPairName.isEmpty && !vm.keyPairs.contains(where: { $0.keyName == vm.selectedKeyPairName }) {
                        Text("\(vm.selectedKeyPairName) (custom)").tag(vm.selectedKeyPairName)
                    }
                }
                .frame(width: 230)

                if vm.hasKeyMaterialAvailable(store: store) {
                    Label("Key Ready", systemImage: "checkmark.shield.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                } else {
                    Button("Import .pem...") {
                        vm.importPEMFileForSelectedKeyPair(store: store)
                    }
                    .controlSize(.small)
                    .disabled(vm.selectedKeyPairName.trimmingCharacters(in: .whitespaces).isEmpty)

                    Button("Paste Key...") {
                        vm.pastedPEMText = ""
                        vm.showPastePEMSheet = true
                    }
                    .controlSize(.small)
                    .disabled(vm.selectedKeyPairName.trimmingCharacters(in: .whitespaces).isEmpty)
                }

                Spacer()

                Text("SSH User:")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("ec2-user", text: $vm.sshUser)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var advancedAppDBAndSizingCard: some View {
        let rel = vm.selectedRelease(from: store)
        let plan = vm.memoryPlan

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                if let rel {
                    Picker("AppDB:", selection: $vm.appDBSeries) {
                        ForEach(rel.supportedAppDBSeries, id: \.self) { s in
                            Text("MongoDB \(s) RS").tag(s)
                        }
                    }
                    .frame(width: 205)
                }

                Picker("Repo:", selection: $vm.appDBEdition) {
                    ForEach(AppDBEdition.allCases) { ed in
                        Text(ed == .community ? "Community" : "Enterprise").tag(ed)
                    }
                }
                .frame(width: 165)

                Spacer()

                Button {
                    Task { await store.refreshReleasesFromMongoDB() }
                } label: {
                    Label("Sync OM Catalog", systemImage: "arrow.clockwise")
                }
                .controlSize(.mini)
            }

            HStack(spacing: 14) {
                Stepper(value: $vm.storageGiB, in: 50...2000, step: 25) {
                    HStack(spacing: 4) {
                        Text("Disk:")
                        TextField("100", value: $vm.storageGiB, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 55)
                        Text("GB")
                    }
                }
                .onChange(of: vm.storageGiB) { _, _ in
                    vm.refreshCostEstimateIfNeeded(store: store)
                }

                Picker("EBS:", selection: $vm.volumeType) {
                    ForEach(EBSVolumeType.allCases) { vt in
                        Text(vt.rawValue).tag(vt)
                    }
                }
                .frame(width: 100)
                .onChange(of: vm.volumeType) { _, _ in
                    vm.refreshCostEstimateIfNeeded(store: store)
                }

                Toggle("Custom Instance Type", isOn: $vm.useCustomInstanceType)
                    .font(.caption)

                Spacer()
            }

            HStack(spacing: 14) {
                Picker("Access:", selection: $vm.connectionMode) {
                    ForEach(OMConnectionMode.allCases) { mode in
                        Text(mode == .directPublicIP ? "Direct Public IP (:8080)" : "SSH Tunnel (localhost)").tag(mode)
                    }
                }
                .frame(width: 265)

                if vm.connectionMode == .sshTunnel {
                    Text("Port:")
                        .font(.caption)
                    TextField("18080", value: $vm.localTunnelPort, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 68)
                }

                Spacer()

                Text("Owner Tag:")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("vijay.kaushik", text: $vm.ownerTag)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 145)
            }

            Text("Memory budget (\(plan.instanceMemoryGiB) GB RAM): 3× mongod WiredTiger \(String(format: "%.1f", plan.totalAppDBCacheGB)) GB total + OM Heap \(plan.omJavaHeapMB) MB.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Clean Single-Action Footer

    private var footerBar: some View {
        let issues = vm.allValidationIssues(store: store)

        return HStack(spacing: 12) {
            if let firstIssue = issues.first {
                Label(firstIssue, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            } else {
                Label("Ready to launch EC2 + 3-node AppDB + Ops Manager", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            }

            Spacer()

            Button {
                guard let config = vm.buildConfiguration(store: store) else { return }
                vm.phase = .runningBootstrap
                Task {
                    await store.executeConfirmedProvisioning(config)
                }
            } label: {
                Label("Provision Instance", systemImage: "bolt.fill")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!issues.isEmpty)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(Color(nsColor: .controlBackgroundColor))
    }
}
