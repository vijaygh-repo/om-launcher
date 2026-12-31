import SwiftUI
import AppKit
import UniformTypeIdentifiers
import OMLauncherCore

@MainActor
final class ProvisionWizardViewModel: ObservableObject {
    enum Phase {
        case configure
        case runningBootstrap
    }

    @Published var phase: Phase = .configure
    @Published var isAdvancedExpanded: Bool = false
    var userToggledAdvanced: Bool = false

    // Ops Manager & AppDB Selection
    @Published var selectedMajor: OMMajorVersion = .v9
    @Published var releaseSearch: String = ""
    @Published var selectedReleaseID: String = ""
    @Published var appDBSeries: String = "8.0"
    @Published var appDBEdition: AppDBEdition = .community

    // Step 2: AWS Region, Network, AMI & SSH Key
    @Published var selectedRegion: String = ""
    @Published var vpcs: [AWSVPC] = []
    @Published var selectedVPCId: String = ""
    @Published var subnets: [AWSSubnet] = []
    @Published var selectedSubnetId: String = ""
    @Published var associatePublicIP: Bool = true
    @Published var securityGroups: [AWSSecurityGroup] = []
    @Published var selectedSecurityGroupIds: Set<String> = []
    @Published var amis: [AWSAMI] = []
    @Published var selectedAMIId: String = ""
    @Published var customAMIInput: String = ""
    @Published var keyPairs: [AWSKeyPairInfo] = []
    @Published var selectedKeyPairName: String = ""

    // Step 3: Sizing, Connection, Ownership Tags & Live Cost Estimate
    @Published var instanceType: String = "m6i.xlarge"
    @Published var customInstanceType: String = ""
    @Published var useCustomInstanceType: Bool = false
    @Published var storageGiB: Int = 100
    @Published var volumeType: EBSVolumeType = .gp3
    @Published var sshUser: String = "ec2-user"
    @Published var instanceName: String = ""
    @Published var ownerTag: String = "vijay.kaushik"
    @Published var keepUntilDate: String = "2027-01-03"
    @Published var connectionMode: OMConnectionMode = .directPublicIP
    @Published var localTunnelPort: Int = 18080

    // Async Loading, PEM Paste & Cost State
    @Published var isLoadingRegionInfra: Bool = false
    @Published var isLoadingVPCChildren: Bool = false
    @Published var usedPrewarmedCache: Bool = false
    @Published var infraErrorMessage: String?
    @Published var isCreatingRestrictedSG: Bool = false
    @Published var isEstimatingCost: Bool = false
    @Published var costEstimate: AWSCostEstimate?
    @Published var showPastePEMSheet: Bool = false
    @Published var pastedPEMText: String = ""
    @Published var isSavingPEM: Bool = false

    private var didInitialize: Bool = false
    private var activeLoadingRegion: String?
    private var regionLoadTask: Task<Void, Never>?
    private var activeLoadingVPCId: String?
    private var vpcLoadTask: Task<Void, Never>?
    private var costEstimateTask: Task<Void, Never>?
    private var lastEstimatedSignature: String = ""

    func cancelTasks() {
        regionLoadTask?.cancel()
        vpcLoadTask?.cancel()
        costEstimateTask?.cancel()
    }

    func filteredReleases(from store: AppStore) -> [OMRelease] {
        OMReleaseCatalogService.filter(
            releases: store.allReleases,
            major: selectedMajor,
            searchQuery: releaseSearch
        )
    }

    func selectedRelease(from store: AppStore) -> OMRelease? {
        store.allReleases.first(where: { $0.id == selectedReleaseID })
            ?? filteredReleases(from: store).first
    }

    var effectiveInstanceType: String {
        useCustomInstanceType
            ? customInstanceType.trimmingCharacters(in: .whitespacesAndNewlines)
            : instanceType
    }

    var selectedAMI: AWSAMI? {
        amis.first(where: { $0.imageId == selectedAMIId })
    }

    var selectedVPC: AWSVPC? {
        vpcs.first(where: { $0.vpcId == selectedVPCId })
    }

    var selectedSubnet: AWSSubnet? {
        subnets.first(where: { $0.subnetId == selectedSubnetId })
    }

    var memoryPlan: AppDBMemoryPlan {
        AppDBMemoryPlan.calculate(instanceMemoryGiB: EC2InstanceTypeOption.memoryGiB(for: effectiveInstanceType))
    }

    func hasKeyMaterialAvailable(store: AppStore) -> Bool {
        store.hasStoredKey(forKeyPair: selectedKeyPairName)
            || !(ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] ?? "").isEmpty
    }

    func quickSummary(store: AppStore) -> ProvisionQuickSummary {
        let chosenSGs = securityGroups.filter { selectedSecurityGroupIds.contains($0.groupId) }
        return ProvisionQuickSummary.evaluate(
            isSignedIn: store.callerIdentity != nil,
            isLoadingInfra: isLoadingRegionInfra || isLoadingVPCChildren,
            infraError: infraErrorMessage,
            vpc: selectedVPC,
            subnet: selectedSubnet,
            selectedSGs: chosenSGs,
            ami: selectedAMI,
            keyPairName: selectedKeyPairName,
            hasKeyMaterial: hasKeyMaterialAvailable(store: store),
            storageGiB: storageGiB,
            volumeType: volumeType,
            appDBSeries: appDBSeries,
            connectionMode: connectionMode,
            costEstimate: costEstimate
        )
    }

    func syncAutoAdvancedExpansion(store: AppStore) {
        guard !userToggledAdvanced else { return }
        if quickSummary(store: store).shouldAutoExpandAdvanced {
            isAdvancedExpanded = true
        }
    }

    // MARK: - Validation

    func allValidationIssues(store: AppStore) -> [String] {
        var errs: [String] = []
        if store.callerIdentity == nil {
            errs.append("Sign in to AWS SSO first.")
        }
        if selectedRelease(from: store) == nil {
            errs.append("Select an Ops Manager release.")
        }
        if selectedRegion.isEmpty {
            errs.append("Select an AWS Region.")
        }
        if selectedVPCId.isEmpty {
            errs.append("Select a VPC.")
        }
        if selectedSubnetId.isEmpty {
            errs.append("Select a Subnet.")
        }
        if selectedSecurityGroupIds.isEmpty {
            errs.append("Create or select a Security Group allowing SSH (:22).")
        }
        if selectedAMI == nil {
            errs.append("Select an Amazon Linux 2023 x86_64 AMI.")
        }
        if effectiveInstanceType.isEmpty {
            errs.append("Specify an EC2 instance type.")
        }
        if storageGiB < 50 {
            errs.append("Storage size must be at least 50 GB.")
        }
        if selectedKeyPairName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errs.append("Select an EC2 SSH Key Pair.")
        } else if !hasKeyMaterialAvailable(store: store) {
            errs.append("Import or paste the .pem private key for '\(selectedKeyPairName)'.")
        }
        if ownerTag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errs.append("Provide an `owner` tag value.")
        }
        if keepUntilDate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errs.append("Provide a `keep_until` date (YYYY-MM-DD).")
        }
        return errs
    }

    // MARK: - Initialization & Pre-Warmed Smart Auto-Selection

    func initializeIfNeeded(store: AppStore) {
        guard !didInitialize else { return }
        didInitialize = true

        selectedRegion = store.preferences.selectedRegion.isEmpty
            ? (store.availableRegions.first ?? "us-east-1")
            : store.preferences.selectedRegion
        instanceType = store.preferences.defaultInstanceType
        storageGiB = store.preferences.defaultStorageGiB
        ownerTag = store.preferences.defaultOwnerTag
        keepUntilDate = store.preferences.defaultKeepUntilDate
        connectionMode = store.preferences.defaultConnectionMode
        selectedKeyPairName = store.preferences.defaultKeyPairName

        if let firstRel = filteredReleases(from: store).first {
            selectedReleaseID = firstRel.id
            appDBSeries = firstRel.recommendedAppDBSeries
            updateSuggestedInstanceName(for: firstRel)
        }

        if !selectedRegion.isEmpty && store.callerIdentity != nil {
            scheduleRegionLoad(store: store, region: selectedRegion, force: false)
            refreshCostEstimateIfNeeded(store: store)
        }
    }

    func updateSuggestedInstanceName(for release: OMRelease) {
        let verSlug = release.semanticVersion.replacingOccurrences(of: ".", with: "-")
        let ownerSlug = ownerTag.split(separator: ".").first.map(String.init) ?? "om"
        instanceName = "om-\(verSlug)-\(ownerSlug)"
    }

    func scheduleRegionLoad(store: AppStore, region: String, force: Bool) {
        guard !region.isEmpty, !store.preferences.selectedProfile.isEmpty else { return }
        let profile = store.preferences.selectedProfile

        // Fast-path: consume pre-warmed infrastructure snapshot synchronously in 0ms!
        if !force, let cached = store.awsService.cachedRegionSnapshot(profile: profile, region: region) {
            usedPrewarmedCache = true
            applyRegionSnapshot(cached, store: store, forceVPCChildren: false)
            refreshCostEstimateIfNeeded(store: store)
            return
        }

        if !force, isLoadingRegionInfra, activeLoadingRegion == region {
            return
        }

        usedPrewarmedCache = false
        regionLoadTask?.cancel()
        vpcLoadTask?.cancel()
        activeLoadingRegion = region
        refreshCostEstimateIfNeeded(store: store)

        regionLoadTask = Task {
            await loadRegionInfrastructure(store: store, region: region, force: force)
        }
    }

    private func loadRegionInfrastructure(store: AppStore, region: String, force: Bool) async {
        let profile = store.preferences.selectedProfile
        guard !profile.isEmpty else { return }

        isLoadingRegionInfra = true
        infraErrorMessage = nil
        vpcs = []
        subnets = []
        securityGroups = []
        selectedVPCId = ""
        selectedSubnetId = ""
        selectedSecurityGroupIds = []
        amis = []
        selectedAMIId = ""

        let (snapshot, errors) = await store.awsService.loadRegionSnapshot(
            profile: profile,
            region: region,
            forceRefresh: force
        )
        guard !Task.isCancelled, selectedRegion == region else { return }

        applyRegionSnapshot(snapshot, store: store, forceVPCChildren: force)
        if !errors.isEmpty {
            infraErrorMessage = errors.joined(separator: " • ")
        }
        isLoadingRegionInfra = false
        if activeLoadingRegion == region {
            activeLoadingRegion = nil
        }
        syncAutoAdvancedExpansion(store: store)
    }

    private func applyRegionSnapshot(
        _ snapshot: RegionInfrastructureSnapshot,
        store: AppStore,
        forceVPCChildren: Bool
    ) {
        vpcs = snapshot.vpcs
        amis = snapshot.amis
        keyPairs = snapshot.keyPairs

        if let recAMI = snapshot.recommendedAMI {
            selectedAMIId = recAMI.imageId
            sshUser = recAMI.defaultSSHUser
        }

        let storedKeyNames = Set(store.storedKeys.map(\.keyPairName))
        let recKP = snapshot.recommendedKeyPairName(
            preferredKeyName: selectedKeyPairName.isEmpty ? store.preferences.defaultKeyPairName : selectedKeyPairName,
            storedKeyNames: storedKeyNames
        )
        if !recKP.isEmpty {
            selectedKeyPairName = recKP
        }

        if let recVPC = snapshot.recommendedVPC {
            selectedVPCId = recVPC.vpcId
            scheduleVPCChildrenLoad(store: store, vpcId: recVPC.vpcId, force: forceVPCChildren)
        }
    }

    func scheduleVPCChildrenLoad(store: AppStore, vpcId: String, force: Bool) {
        guard !vpcId.isEmpty, !selectedRegion.isEmpty else { return }
        let profile = store.preferences.selectedProfile

        if !force, let cachedVPC = store.awsService.cachedVPCChildren(profile: profile, region: selectedRegion, vpcId: vpcId) {
            applyVPCChildrenSnapshot(cachedVPC)
            syncAutoAdvancedExpansion(store: store)
            return
        }

        if !force, isLoadingVPCChildren, activeLoadingVPCId == vpcId {
            return
        }
        vpcLoadTask?.cancel()
        activeLoadingVPCId = vpcId
        vpcLoadTask = Task {
            await loadVPCChildren(store: store, vpcId: vpcId, force: force)
        }
    }

    private func loadVPCChildren(store: AppStore, vpcId: String, force: Bool) async {
        let region = selectedRegion
        let profile = store.preferences.selectedProfile
        guard !region.isEmpty, !profile.isEmpty else { return }

        isLoadingVPCChildren = true
        subnets = []
        securityGroups = []
        selectedSubnetId = ""
        selectedSecurityGroupIds = []

        let (snapshot, errors) = await store.awsService.loadVPCChildren(
            profile: profile,
            region: region,
            vpcId: vpcId,
            forceRefresh: force
        )
        guard !Task.isCancelled, selectedVPCId == vpcId else { return }

        applyVPCChildrenSnapshot(snapshot)
        if !errors.isEmpty {
            infraErrorMessage = errors.joined(separator: " • ")
        }
        isLoadingVPCChildren = false
        if activeLoadingVPCId == vpcId {
            activeLoadingVPCId = nil
        }
        syncAutoAdvancedExpansion(store: store)
    }

    private func applyVPCChildrenSnapshot(_ snapshot: VPCChildrenSnapshot) {
        subnets = snapshot.subnets
        securityGroups = snapshot.securityGroups

        if let recSubnet = snapshot.recommendedSubnet {
            selectedSubnetId = recSubnet.subnetId
            volumeType = recSubnet.isLocalOrWavelengthZone ? .gp2 : .gp3
        }
        selectedSecurityGroupIds = snapshot.recommendedSecurityGroupIds(connectionMode: connectionMode)
    }

    func lookupCustomAMI(store: AppStore) async {
        let id = customAMIInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !selectedRegion.isEmpty else { return }
        do {
            let ami = try await store.awsService.lookupAMI(
                profile: store.preferences.selectedProfile,
                region: selectedRegion,
                imageId: id
            )
            if !amis.contains(where: { $0.imageId == ami.imageId }) {
                amis.insert(ami, at: 0)
            }
            selectedAMIId = ami.imageId
            sshUser = ami.defaultSSHUser
        } catch {
            infraErrorMessage = LogRedactor.redact(error.localizedDescription)
        }
    }

    func createRestrictedSecurityGroupForMyIP(store: AppStore) async {
        guard !selectedRegion.isEmpty, !selectedVPCId.isEmpty else { return }
        isCreatingRestrictedSG = true
        defer { isCreatingRestrictedSG = false }
        do {
            let myIP = try await store.awsService.detectCallerPublicIPv4()
            let cidr = "\(myIP)/32"
            let sgName = "om-launcher-\(ownerTag.replacingOccurrences(of: ".", with: "-"))-\(Int(Date().timeIntervalSince1970) % 10000)"
            let newSGId = try await store.awsService.createRestrictedSecurityGroup(
                profile: store.preferences.selectedProfile,
                region: selectedRegion,
                vpcId: selectedVPCId,
                groupName: sgName,
                allowedCIDR: cidr,
                allowPort8080: true,
                ownerTag: ownerTag,
                keepUntil: keepUntilDate
            )
            await loadVPCChildren(store: store, vpcId: selectedVPCId, force: true)
            selectedSecurityGroupIds.insert(newSGId)
        } catch {
            infraErrorMessage = LogRedactor.redact(error.localizedDescription)
        }
    }

    func importPEMFileForSelectedKeyPair(store: AppStore) {
        let panel = NSOpenPanel()
        panel.title = "Select PEM Private Key for '\(selectedKeyPairName)'"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.allowedContentTypes = [.data, .plainText, .item]
        if panel.runModal() == .OK, let url = panel.url {
            let keyName = selectedKeyPairName
            Task {
                await store.importKeyFromFile(url: url, keyPairName: keyName)
            }
        }
    }

    // MARK: - Live Parallel Cost Estimation & Configuration Builder

    func refreshCostEstimateIfNeeded(store: AppStore, force: Bool = false) {
        let instType = effectiveInstanceType
        guard !selectedRegion.isEmpty, !instType.isEmpty else { return }
        let sig = "\(store.preferences.selectedProfile)|\(selectedRegion)|\(instType)|\(storageGiB)|\(volumeType.rawValue)|\(associatePublicIP)"
        if !force, sig == lastEstimatedSignature, costEstimate != nil {
            return
        }
        lastEstimatedSignature = sig
        costEstimateTask?.cancel()
        isEstimatingCost = true
        let profile = store.preferences.selectedProfile
        let region = selectedRegion
        let storage = storageGiB
        let volType = volumeType
        let pubIP = associatePublicIP

        costEstimateTask = Task {
            let est = await store.awsService.estimateCost(
                profile: profile,
                region: region,
                instanceType: instType,
                storageGiB: storage,
                volumeType: volType,
                associatePublicIP: pubIP
            )
            guard !Task.isCancelled else { return }
            self.costEstimate = est
            self.isEstimatingCost = false
        }
    }

    func buildConfiguration(store: AppStore) -> ProvisionConfiguration? {
        guard let release = selectedRelease(from: store),
              let ami = selectedAMI,
              allValidationIssues(store: store).isEmpty
        else {
            return nil
        }

        return ProvisionConfiguration(
            profileName: store.preferences.selectedProfile,
            region: selectedRegion,
            vpcId: selectedVPCId,
            subnetId: selectedSubnetId,
            associatePublicIP: associatePublicIP,
            securityGroupIds: Array(selectedSecurityGroupIds).sorted(),
            ami: ami,
            instanceType: effectiveInstanceType,
            storageGiB: storageGiB,
            volumeType: volumeType,
            keyPairName: selectedKeyPairName.trimmingCharacters(in: .whitespacesAndNewlines),
            sshUser: sshUser.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "ec2-user" : sshUser,
            instanceName: instanceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "om-\(release.semanticVersion)" : instanceName,
            ownerTagValue: ownerTag.trimmingCharacters(in: .whitespacesAndNewlines),
            keepUntilDateString: keepUntilDate.trimmingCharacters(in: .whitespacesAndNewlines),
            omRelease: release,
            appDBSeries: appDBSeries,
            appDBEdition: appDBEdition,
            connectionMode: connectionMode,
            localTunnelPort: localTunnelPort
        )
    }
}
