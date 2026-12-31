import Foundation
import AppKit

@MainActor
public final class AppStore: ObservableObject {
    // Services
    public let releaseService: OMReleaseCatalogService
    public let awsService: AWSCLIService
    public let keyVault: KeyVaultService
    public let sshService: SSHOperationsService
    public let registry: LocalInstanceRegistry

    // Preferences & Auth State
    @Published public var preferences: AppPreferences
    @Published public var profiles: [AWSProfile] = []
    @Published public var callerIdentity: AWSCallerIdentity?
    @Published public var authErrorMessage: String?
    @Published public var isCheckingAuth: Bool = false
    @Published public var isLoggingInSSO: Bool = false

    // Regions & Fleet State
    @Published public var availableRegions: [String] = AWSCLIService.commonAWSRegions
    @Published public var ownedInstances: [OwnedEC2Instance] = []
    @Published public var selectedInstanceID: String?
    @Published public var isLoadingInstances: Bool = false
    @Published public var fleetStatusMessage: String?

    // Per-instance runtime status, tunnels, and logs
    @Published public var runtimeStatuses: [String: OMHostRuntimeStatus] = [:]
    @Published public var activeTunnels: [String: ActiveSSHTunnelInfo] = [:]
    @Published public var instanceLogs: [String: String] = [:]
    @Published public var busyInstanceIDs: Set<String> = []

    // Ops Manager Release Catalog
    @Published public var allReleases: [OMRelease] = []
    @Published public var isRefreshingReleases: Bool = false

    // Stored SSH Keys
    @Published public var storedKeys: [StoredSSHKeyRecord] = []

    // Active Provisioning / Bootstrap Job State
    @Published public var isProvisioningSheetPresented: Bool = false
    @Published public var isBootstrapSheetPresented: Bool = false
    @Published public var activeBootstrapStage: BootstrapStage?
    @Published public var activeBootstrapInstanceId: String?
    @Published public var bootstrapLogLines: [String] = []
    @Published public var isBootstrapRunning: Bool = false
    @Published public var bootstrapError: String?
    @Published public var bootstrapCompletedURL: URL?

    // Global Alert Banner
    @Published public var alertTitle: String?
    @Published public var alertMessage: String?

    public init(
        releaseService: OMReleaseCatalogService = OMReleaseCatalogService(),
        awsService: AWSCLIService = AWSCLIService(),
        keyVault: KeyVaultService = KeyVaultService(),
        registry: LocalInstanceRegistry = LocalInstanceRegistry()
    ) {
        self.releaseService = releaseService
        self.awsService = awsService
        self.keyVault = keyVault
        self.sshService = SSHOperationsService(keyVault: keyVault)
        self.registry = registry

        let loadedPrefs = registry.loadPreferences()
        self.preferences = loadedPrefs
        self.allReleases = releaseService.bundledReleases()
        self.storedKeys = keyVault.listStoredKeyRecords()
        self.profiles = awsService.discoverProfiles()

        if self.preferences.selectedProfile.isEmpty, let first = self.profiles.first {
            self.preferences.selectedProfile = first.name
            if self.preferences.selectedRegion.isEmpty, let r = first.region {
                self.preferences.selectedRegion = r
            }
        }
    }

    public var selectedInstance: OwnedEC2Instance? {
        guard let id = selectedInstanceID else { return ownedInstances.first }
        return ownedInstances.first(where: { $0.id == id })
    }

    public var effectiveOwnerIdentifiers: [String] {
        var ids: [String] = []
        let configured = preferences.defaultOwnerTag.trimmingCharacters(in: .whitespacesAndNewlines)
        if !configured.isEmpty { ids.append(configured) }
        if let caller = callerIdentity {
            ids.append(caller.inferredOwnerHandle)
            ids.append(caller.sessionPrincipal)
        }
        return Array(Set(ids))
    }

    public func savePreferences() {
        registry.savePreferences(preferences)
    }

    public func presentError(_ title: String, _ error: Error) {
        alertTitle = title
        alertMessage = LogRedactor.redact(error.localizedDescription)
    }

    // MARK: - Startup & SSO Session Management

    public func bootstrapInitialLoad() async {
        profiles = awsService.discoverProfiles()
        storedKeys = keyVault.listStoredKeyRecords()
        if preferences.selectedProfile.isEmpty, let first = profiles.first {
            preferences.selectedProfile = first.name
            if preferences.selectedRegion.isEmpty, let r = first.region {
                preferences.selectedRegion = r
            }
            savePreferences()
        }
        await verifyAWSSessionAndRefreshFleet()
    }

    public func selectProfile(_ profileName: String) async {
        preferences.selectedProfile = profileName
        if let prof = profiles.first(where: { $0.name == profileName }),
           let profRegion = prof.region,
           preferences.selectedRegion.isEmpty {
            preferences.selectedRegion = profRegion
        }
        savePreferences()
        await verifyAWSSessionAndRefreshFleet()
    }

    public func selectRegion(_ region: String) async {
        preferences.selectedRegion = region
        savePreferences()
        await refreshOwnedInstances()
    }

    public func verifyAWSSessionAndRefreshFleet() async {
        guard !preferences.selectedProfile.isEmpty else { return }
        isCheckingAuth = true
        authErrorMessage = nil
        do {
            let identity = try await awsService.getCallerIdentity(profile: preferences.selectedProfile)
            callerIdentity = identity
            isCheckingAuth = false

            let bootstrapReg = preferences.selectedRegion.isEmpty
                ? (registry.listRecords().last?.region ?? "us-east-1")
                : preferences.selectedRegion
            if let regions = try? await awsService.listEnabledRegions(
                profile: preferences.selectedProfile,
                bootstrapRegion: bootstrapReg
            ), !regions.isEmpty {
                availableRegions = regions
            }

            if preferences.selectedRegion.isEmpty, let lastLaunchRegion = registry.listRecords().last?.region {
                preferences.selectedRegion = lastLaunchRegion
                savePreferences()
            }

            if !preferences.selectedRegion.isEmpty || !registry.listRecords().isEmpty {
                await refreshOwnedInstances()
            }
        } catch {
            callerIdentity = nil
            isCheckingAuth = false
            authErrorMessage = LogRedactor.redact(error.localizedDescription)
        }
    }

    public func performSSOLogin() async {
        guard !preferences.selectedProfile.isEmpty else { return }
        isLoggingInSSO = true
        authErrorMessage = nil
        do {
            try await awsService.loginSSO(profile: preferences.selectedProfile)
            isLoggingInSSO = false
            await verifyAWSSessionAndRefreshFleet()
        } catch {
            isLoggingInSSO = false
            authErrorMessage = LogRedactor.redact(error.localizedDescription)
        }
    }

    // MARK: - Release Catalog Refresh

    public func refreshReleasesFromMongoDB() async {
        isRefreshingReleases = true
        defer { isRefreshingReleases = false }
        do {
            let updated = try await releaseService.fetchLiveReleases()
            if !updated.isEmpty {
                allReleases = updated
            }
        } catch {
            presentError("Release Catalog Refresh Failed", error)
        }
    }

    // MARK: - Key Vault Operations

    public func hasStoredKey(forKeyPair keyPairName: String) -> Bool {
        let trimmed = keyPairName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if storedKeys.contains(where: { $0.keyPairName == trimmed }) {
            return true
        }
        return keyVault.hasKeyInVault(forKeyPair: trimmed)
    }

    public func importKeyFromFile(url: URL, keyPairName: String) async {
        do {
            _ = try await keyVault.importPEMFile(at: url, forKeyPair: keyPairName)
            storedKeys = keyVault.listStoredKeyRecords()
        } catch {
            presentError("SSH Private Key Import Failed", error)
        }
    }

    public func importKeyFromPEMString(_ pem: String, keyPairName: String) async -> Bool {
        do {
            _ = try await keyVault.importPEMString(pem, forKeyPair: keyPairName, sourceLabel: "Pasted PEM")
            storedKeys = keyVault.listStoredKeyRecords()
            return true
        } catch {
            presentError("SSH Private Key Import Failed", error)
            return false
        }
    }

    public func deleteStoredKey(keyPairName: String) {
        do {
            try keyVault.removeKey(forKeyPair: keyPairName)
            storedKeys = keyVault.listStoredKeyRecords()
        } catch {
            presentError("Remove Key Failed", error)
        }
    }

    // MARK: - Fleet Inventory & Live Probing

    public var trackedRegions: [String] {
        var seen = Set<String>()
        var result: [String] = []
        let candidates = [preferences.selectedRegion] + registry.listRecords().reversed().map(\.region)
        for reg in candidates {
            let trimmed = reg.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && seen.insert(trimmed).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    public func refreshOwnedInstances() async {
        guard !preferences.selectedProfile.isEmpty else { return }
        let regionsToQuery = trackedRegions
        guard !regionsToQuery.isEmpty else {
            fleetStatusMessage = "Select an AWS Region in the toolbar to view your EC2 instances."
            return
        }

        let profile = preferences.selectedProfile
        let owners = effectiveOwnerIdentifiers
        let includeCT = preferences.includeCloudTrailDiscovery
        let allRecords = registry.listRecords()
        let aws = awsService
        let preferredRegion = preferences.selectedRegion

        isLoadingInstances = true
        fleetStatusMessage = nil

        var merged: [OwnedEC2Instance] = []
        var regionErrors: [String] = []

        await withTaskGroup(of: (String, Result<[OwnedEC2Instance], Error>).self) { group in
            for reg in regionsToQuery {
                let localIDs = Set(allRecords.filter { $0.region == reg }.map(\.instanceId))
                group.addTask {
                    do {
                        let list = try await aws.listOwnedInstances(
                            profile: profile,
                            region: reg,
                            ownerIdentifiers: owners,
                            includeCloudTrailFallback: includeCT,
                            localInstanceIDs: localIDs
                        )
                        return (reg, .success(list))
                    } catch {
                        return (reg, .failure(error))
                    }
                }
            }

            for await (_, outcome) in group {
                switch outcome {
                case .success(let list):
                    merged.append(contentsOf: list)
                case .failure(let err):
                    regionErrors.append(LogRedactor.redact(err.localizedDescription))
                }
            }
        }

        merged.sort { lhs, rhs in
            if (lhs.state == .running) != (rhs.state == .running) {
                return lhs.state == .running
            }
            if (lhs.region == preferredRegion) != (rhs.region == preferredRegion) {
                return lhs.region == preferredRegion
            }
            return (lhs.launchTime ?? .distantPast) > (rhs.launchTime ?? .distantPast)
        }

        ownedInstances = merged
        activeTunnels = sshService.activeTunnelsSnapshot()
        if selectedInstanceID == nil || !merged.contains(where: { $0.id == selectedInstanceID }) {
            selectedInstanceID = merged.first?.id
        }
        if merged.isEmpty, !regionErrors.isEmpty {
            fleetStatusMessage = regionErrors.joined(separator: " • ")
        }
        isLoadingInstances = false

        // Probe live HTTP Ops Manager version concurrently without blocking sidebar rendering
        let ssh = sshService
        let runningCandidates = merged.filter { $0.state == .running && $0.publicIPv4 != nil }
        guard !runningCandidates.isEmpty else { return }

        await withTaskGroup(of: (OwnedEC2Instance, String?).self) { group in
            for inst in runningCandidates {
                guard let pubIP = inst.publicIPv4 else { continue }
                group.addTask {
                    let ver = await ssh.probeOMVersionHTTP(host: pubIP, port: 8080, timeout: 3)
                    return (inst, ver)
                }
            }
            for await (inst, liveVer) in group {
                guard let liveVer else { continue }
                if let idx = ownedInstances.firstIndex(where: { $0.id == inst.id }) {
                    ownedInstances[idx].omVersion = liveVer
                }
                if inst.tags["om-launcher:om-version"] != liveVer {
                    try? await aws.updateInstanceTags(
                        profile: profile,
                        region: inst.region,
                        instanceId: inst.instanceId,
                        tags: ["om-launcher:om-version": liveVer]
                    )
                }
            }
        }
    }

    // MARK: - Provisioning & Full Bootstrap Pipeline

    public func executeConfirmedProvisioning(_ config: ProvisionConfiguration) async {
        isBootstrapRunning = true
        bootstrapError = nil
        bootstrapCompletedURL = nil
        bootstrapLogLines = []
        activeBootstrapStage = .launchingInstance
        activeBootstrapInstanceId = nil

        func appendLog(_ line: String) {
            let clean = LogRedactor.redact(line)
            bootstrapLogLines.append(clean)
            if bootstrapLogLines.count > 600 {
                bootstrapLogLines.removeFirst(bootstrapLogLines.count - 600)
            }
        }

        do {
            appendLog("Provisioning EC2 \(config.instanceType) (\(config.storageGiB) GiB \(config.volumeType.rawValue)) in \(config.region) for Ops Manager \(config.omRelease.semanticVersion)...")
            let instanceId = try await awsService.provisionInstance(
                config: config,
                onFallbackNotice: { notice in
                    Task { @MainActor in
                        appendLog("NOTICE: \(notice)")
                    }
                }
            )
            activeBootstrapInstanceId = instanceId
            appendLog("Created EC2 instance \(instanceId) with tags owner=\(config.ownerTagValue), keep_until=\(config.keepUntilDateString).")

            registry.recordLaunch(
                LocalLaunchedInstanceRecord(
                    instanceId: instanceId,
                    region: config.region,
                    omVersion: config.omRelease.semanticVersion,
                    localTunnelPort: config.localTunnelPort
                )
            )
            if preferences.selectedRegion != config.region {
                preferences.selectedRegion = config.region
                savePreferences()
            }
            Task { await refreshOwnedInstances() }

            activeBootstrapStage = .waitingForSSH
            appendLog("Waiting for EC2 instance \(instanceId) to reach running state and assign Public IPv4...")
            let runningInst = try await awsService.waitForInstanceRunning(
                profile: config.profileName,
                region: config.region,
                instanceId: instanceId,
                ownerIdentifiers: Array(Set([config.ownerTagValue] + effectiveOwnerIdentifiers)),
                requirePublicIP: config.associatePublicIP
            )

            guard let publicIP = runningInst.publicIPv4, !publicIP.isEmpty else {
                throw AWSServiceError.cliError("Instance \(instanceId) did not receive a Public IPv4 address. Ensure Public IP association and an Internet Gateway exist on subnet \(config.subnetId).")
            }
            appendLog("Instance \(instanceId) is running at Public IP \(publicIP). Waiting for SSH daemon on :22...")

            try await sshService.waitForSSHReady(
                host: publicIP,
                sshUser: config.sshUser,
                keyPairName: config.keyPairName,
                maxAttempts: 35,
                onAttempt: { attempt, total in
                    Task { @MainActor in
                        if attempt == 1 || attempt % 5 == 0 {
                            appendLog("SSH handshake probe \(attempt)/\(total) to \(config.sshUser)@\(publicIP)...")
                        }
                    }
                },
                onDiagnostic: { diag in
                    Task { @MainActor in
                        appendLog("  ↳ \(diag)")
                    }
                }
            )
            appendLog("SSH connection established. Starting colocated AppDB RS + Ops Manager \(config.omRelease.semanticVersion) installation...")

            let centralURL = config.connectionMode.centralURL(
                publicHost: publicIP,
                localPort: config.localTunnelPort
            )
            let memoryGiB = EC2InstanceTypeOption.memoryGiB(for: config.instanceType)
            let script = BootstrapScriptBuilder.buildScript(
                omRelease: config.omRelease,
                appDBSeries: config.appDBSeries,
                appDBEdition: config.appDBEdition,
                centralURL: centralURL,
                instanceMemoryGiB: memoryGiB
            )

            _ = try await sshService.executeBootstrapScript(
                host: publicIP,
                sshUser: config.sshUser,
                keyPairName: config.keyPairName,
                scriptContent: script,
                onStageDetected: { stage in
                    Task { @MainActor in
                        self.activeBootstrapStage = stage
                    }
                },
                onLogLine: { line in
                    Task { @MainActor in
                        appendLog(line)
                    }
                }
            )

            await refreshOwnedInstances()
            selectedInstanceID = "\(config.region):\(instanceId)"

            switch config.connectionMode {
            case .directPublicIP:
                bootstrapCompletedURL = URL(string: "http://\(publicIP):8080")
            case .sshTunnel:
                let tunnel = try await sshService.startTunnel(
                    instanceId: instanceId,
                    host: publicIP,
                    sshUser: config.sshUser,
                    keyPairName: config.keyPairName,
                    preferredLocalPort: config.localTunnelPort
                )
                activeTunnels = sshService.activeTunnelsSnapshot()
                bootstrapCompletedURL = tunnel.localURL
            }

            appendLog("Provisioning complete! Ops Manager is ready at First-Time Registration.")
            isBootstrapRunning = false
        } catch {
            let msg = LogRedactor.redact(error.localizedDescription)
            bootstrapError = msg
            appendLog("ERROR: \(msg)")
            isBootstrapRunning = false
            await refreshOwnedInstances()
        }
    }

    public func resumeBootstrapOnExistingInstance(_ instance: OwnedEC2Instance) async {
        isBootstrapSheetPresented = true
        isBootstrapRunning = true
        bootstrapError = nil
        bootstrapCompletedURL = nil
        bootstrapLogLines = []
        activeBootstrapStage = .waitingForSSH
        activeBootstrapInstanceId = instance.instanceId

        func appendLog(_ line: String) {
            let clean = LogRedactor.redact(line)
            bootstrapLogLines.append(clean)
            if bootstrapLogLines.count > 600 {
                bootstrapLogLines.removeFirst(bootstrapLogLines.count - 600)
            }
        }

        do {
            let keyPairName = (instance.keyName ?? preferences.defaultKeyPairName).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !keyPairName.isEmpty else {
                throw AWSServiceError.cliError("Instance \(instance.instanceId) has no EC2 Key Pair name recorded.")
            }

            let release: OMRelease = {
                if let build = instance.omBuildVersion,
                   let match = allReleases.first(where: { $0.fullBuildString == build }) {
                    return match
                }
                if let ver = instance.omVersion,
                   let match = allReleases.first(where: { $0.semanticVersion == ver }) {
                    return match
                }
                return allReleases.first!
            }()

            let appDBSeries = instance.appDBVersion ?? release.recommendedAppDBSeries
            let appDBEdition = instance.tags["om-launcher:appdb-edition"].flatMap(AppDBEdition.init(rawValue:)) ?? .community
            let localPort = registry.tunnelPort(for: instance.instanceId)

            if instance.state == .stopped {
                appendLog("Starting stopped EC2 instance \(instance.instanceId) in \(instance.region)...")
                try await awsService.startInstance(
                    profile: preferences.selectedProfile,
                    region: instance.region,
                    instanceId: instance.instanceId
                )
            }

            let publicIP: String
            if instance.state == .running, let existingIP = instance.publicIPv4, !existingIP.isEmpty {
                publicIP = existingIP
            } else {
                appendLog("Waiting for EC2 instance \(instance.instanceId) to reach running state and report Public IPv4...")
                let refreshed = try await awsService.waitForInstanceRunning(
                    profile: preferences.selectedProfile,
                    region: instance.region,
                    instanceId: instance.instanceId,
                    ownerIdentifiers: effectiveOwnerIdentifiers,
                    requirePublicIP: true
                )
                guard let ip = refreshed.publicIPv4, !ip.isEmpty else {
                    throw AWSServiceError.cliError("Instance \(instance.instanceId) has no Public IPv4 address.")
                }
                publicIP = ip
            }

            appendLog("Resuming bootstrap on \(instance.instanceId) (\(publicIP)) for Ops Manager \(release.semanticVersion) + AppDB \(appDBSeries)...")
            try await sshService.waitForSSHReady(
                host: publicIP,
                sshUser: instance.sshUser,
                keyPairName: keyPairName,
                maxAttempts: 35,
                onAttempt: { attempt, total in
                    Task { @MainActor in
                        if attempt == 1 || attempt % 5 == 0 {
                            appendLog("SSH handshake probe \(attempt)/\(total) to \(instance.sshUser)@\(publicIP)...")
                        }
                    }
                },
                onDiagnostic: { diag in
                    Task { @MainActor in
                        appendLog("  ↳ \(diag)")
                    }
                }
            )
            appendLog("SSH connection established. Starting colocated AppDB RS + Ops Manager \(release.semanticVersion) installation...")

            let centralURL = instance.connectionMode.centralURL(
                publicHost: publicIP,
                localPort: localPort
            )
            let memoryGiB = EC2InstanceTypeOption.memoryGiB(for: instance.instanceType)
            let script = BootstrapScriptBuilder.buildScript(
                omRelease: release,
                appDBSeries: appDBSeries,
                appDBEdition: appDBEdition,
                centralURL: centralURL,
                instanceMemoryGiB: memoryGiB
            )

            _ = try await sshService.executeBootstrapScript(
                host: publicIP,
                sshUser: instance.sshUser,
                keyPairName: keyPairName,
                scriptContent: script,
                onStageDetected: { stage in
                    Task { @MainActor in
                        self.activeBootstrapStage = stage
                    }
                },
                onLogLine: { line in
                    Task { @MainActor in
                        appendLog(line)
                    }
                }
            )

            await refreshOwnedInstances()
            selectedInstanceID = instance.id

            switch instance.connectionMode {
            case .directPublicIP:
                bootstrapCompletedURL = URL(string: "http://\(publicIP):8080")
            case .sshTunnel:
                let tunnel = try await sshService.startTunnel(
                    instanceId: instance.instanceId,
                    host: publicIP,
                    sshUser: instance.sshUser,
                    keyPairName: keyPairName,
                    preferredLocalPort: localPort
                )
                activeTunnels = sshService.activeTunnelsSnapshot()
                bootstrapCompletedURL = tunnel.localURL
            }

            appendLog("Bootstrap complete! Ops Manager is ready at First-Time Registration.")
            isBootstrapRunning = false
        } catch {
            let msg = LogRedactor.redact(error.localizedDescription)
            bootstrapError = msg
            appendLog("ERROR: \(msg)")
            isBootstrapRunning = false
            await refreshOwnedInstances()
        }
    }

    public func retryActiveBootstrapInstance() async {
        guard let instanceId = activeBootstrapInstanceId else { return }
        if ownedInstances.first(where: { $0.instanceId == instanceId }) == nil {
            await refreshOwnedInstances()
        }
        guard let inst = ownedInstances.first(where: { $0.instanceId == instanceId }) else { return }
        await resumeBootstrapOnExistingInstance(inst)
    }

    public func allowMyIPAndRetryActiveBootstrap() async {
        guard let instanceId = activeBootstrapInstanceId else { return }
        if ownedInstances.first(where: { $0.instanceId == instanceId }) == nil {
            await refreshOwnedInstances()
        }
        guard let inst = ownedInstances.first(where: { $0.instanceId == instanceId }) else { return }
        do {
            let myIP = try await awsService.detectCallerPublicIPv4()
            let cidr = "\(myIP)/32"
            let sgId = try await awsService.authorizeIngressForInstance(
                profile: preferences.selectedProfile,
                region: inst.region,
                instanceId: inst.instanceId,
                allowedCIDR: cidr,
                allowPort8080: true
            )
            bootstrapLogLines.append("Authorized \(cidr) for TCP :22 & :8080 on Security Group \(sgId). Retrying bootstrap...")
        } catch {
            presentError("Security Group Update Failed", error)
            return
        }
        await resumeBootstrapOnExistingInstance(inst)
    }

    public func authorizeMyPublicIPForInstance(_ instance: OwnedEC2Instance) async {
        busyInstanceIDs.insert(instance.instanceId)
        defer { busyInstanceIDs.remove(instance.instanceId) }

        do {
            let myIP = try await awsService.detectCallerPublicIPv4()
            let cidr = "\(myIP)/32"
            let sgId = try await awsService.authorizeIngressForInstance(
                profile: preferences.selectedProfile,
                region: instance.region,
                instanceId: instance.instanceId,
                allowedCIDR: cidr,
                allowPort8080: true
            )
            alertTitle = "Security Group Updated"
            alertMessage = "Allowed inbound TCP 22 (SSH) and TCP 8080 (Ops Manager) from your current public IP (\(cidr)) on \(sgId)."
        } catch {
            presentError("Failed to Authorize My Public IP", error)
        }
    }

    // MARK: - Instance & Service Lifecycle Actions

    public func startEC2Instance(_ instance: OwnedEC2Instance) async {
        busyInstanceIDs.insert(instance.instanceId)
        defer { busyInstanceIDs.remove(instance.instanceId) }

        do {
            try await awsService.startInstance(
                profile: preferences.selectedProfile,
                region: instance.region,
                instanceId: instance.instanceId
            )
            let updated = try await awsService.waitForInstanceRunning(
                profile: preferences.selectedProfile,
                region: instance.region,
                instanceId: instance.instanceId,
                ownerIdentifiers: effectiveOwnerIdentifiers,
                requirePublicIP: instance.connectionMode == .directPublicIP
            )
            // If Direct Public IP mode is used and AWS assigned a new Public IP after stop/start, sync mms.centralUrl automatically
            if instance.connectionMode == .directPublicIP,
               let newPubIP = updated.publicIPv4,
               let keyName = updated.keyName {
                try? await sshService.waitForSSHReady(
                    host: newPubIP,
                    sshUser: updated.sshUser,
                    keyPairName: keyName,
                    maxAttempts: 20
                )
                if let status = try? await sshService.inspectHostStatus(
                    host: newPubIP,
                    sshUser: updated.sshUser,
                    keyPairName: keyName
                ) {
                    let expectedCentral = "http://\(newPubIP):8080"
                    if let currentCentral = status.configuredCentralURL, currentCentral != expectedCentral {
                        try? await sshService.syncCentralURL(
                            host: newPubIP,
                            sshUser: updated.sshUser,
                            keyPairName: keyName,
                            newCentralURL: expectedCentral
                        )
                    }
                }
            }
            await refreshOwnedInstances()
            await refreshInstanceRuntimeStatus(updated)
        } catch {
            presentError("Failed to Start Instance", error)
        }
    }

    public func stopEC2Instance(_ instance: OwnedEC2Instance, gracefulServiceStop: Bool = true) async {
        busyInstanceIDs.insert(instance.instanceId)
        defer { busyInstanceIDs.remove(instance.instanceId) }

        do {
            await sshService.stopTunnel(instanceId: instance.instanceId)
            activeTunnels = sshService.activeTunnelsSnapshot()

            if gracefulServiceStop,
               instance.state == .running,
               let pubIP = instance.publicIPv4,
               let keyName = instance.keyName {
                try? await sshService.controlOMService(
                    host: pubIP,
                    sshUser: instance.sshUser,
                    keyPairName: keyName,
                    action: .gracefulDrainAll
                )
            }

            try await awsService.stopInstance(
                profile: preferences.selectedProfile,
                region: instance.region,
                instanceId: instance.instanceId
            )
            runtimeStatuses.removeValue(forKey: instance.instanceId)
            await refreshOwnedInstances()
        } catch {
            presentError("Failed to Stop Instance", error)
        }
    }

    public func terminateEC2Instance(_ instance: OwnedEC2Instance) async {
        busyInstanceIDs.insert(instance.instanceId)
        defer { busyInstanceIDs.remove(instance.instanceId) }

        do {
            await sshService.stopTunnel(instanceId: instance.instanceId)
            activeTunnels = sshService.activeTunnelsSnapshot()
            try await awsService.terminateInstance(
                profile: preferences.selectedProfile,
                region: instance.region,
                instanceId: instance.instanceId
            )
            registry.removeRecord(instanceId: instance.instanceId, region: instance.region)
            await refreshOwnedInstances()
        } catch {
            presentError("Failed to Terminate Instance", error)
        }
    }

    public func refreshInstanceRuntimeStatus(_ instance: OwnedEC2Instance) async {
        guard instance.state == .running,
              let pubIP = instance.publicIPv4,
              let keyName = instance.keyName
        else { return }

        busyInstanceIDs.insert(instance.instanceId)
        defer { busyInstanceIDs.remove(instance.instanceId) }

        do {
            let status = try await sshService.inspectHostStatus(
                host: pubIP,
                sshUser: instance.sshUser,
                keyPairName: keyName
            )
            runtimeStatuses[instance.instanceId] = status
            if let liveVer = status.installedOMVersion, liveVer != instance.omVersion {
                try? await awsService.updateInstanceTags(
                    profile: preferences.selectedProfile,
                    region: instance.region,
                    instanceId: instance.instanceId,
                    tags: ["om-launcher:om-version": liveVer]
                )
                await refreshOwnedInstances()
            }
        } catch {
            presentError("Host Inspection Failed", error)
        }
    }

    public func controlOpsManagerService(_ instance: OwnedEC2Instance, action: OMServiceAction) async {
        guard let pubIP = instance.publicIPv4, let keyName = instance.keyName else { return }
        busyInstanceIDs.insert(instance.instanceId)
        defer { busyInstanceIDs.remove(instance.instanceId) }

        do {
            try await sshService.controlOMService(
                host: pubIP,
                sshUser: instance.sshUser,
                keyPairName: keyName,
                action: action
            )
            await refreshInstanceRuntimeStatus(instance)
        } catch {
            presentError("Ops Manager Service Control Failed", error)
        }
    }

    public func loadRecentOMLogs(_ instance: OwnedEC2Instance) async {
        guard let pubIP = instance.publicIPv4, let keyName = instance.keyName else { return }
        busyInstanceIDs.insert(instance.instanceId)
        defer { busyInstanceIDs.remove(instance.instanceId) }

        do {
            let logs = try await sshService.fetchRecentOMLogs(
                host: pubIP,
                sshUser: instance.sshUser,
                keyPairName: keyName
            )
            instanceLogs[instance.instanceId] = logs
        } catch {
            presentError("Failed to Fetch Ops Manager Logs", error)
        }
    }

    // MARK: - Connecting to Ops Manager (Direct Public IP, SSH Tunnel, Terminal)

    public func openOpsManagerDirect(_ instance: OwnedEC2Instance) {
        guard let pubIP = instance.publicIPv4,
              let url = URL(string: "http://\(pubIP):8080")
        else { return }
        NSWorkspace.shared.open(url)
    }

    public func openOpsManagerViaSSHTunnel(_ instance: OwnedEC2Instance) async {
        guard let pubIP = instance.publicIPv4, let keyName = instance.keyName else { return }
        busyInstanceIDs.insert(instance.instanceId)
        defer { busyInstanceIDs.remove(instance.instanceId) }

        do {
            let preferredPort = registry.tunnelPort(for: instance.instanceId)
            let tunnel = try await sshService.startTunnel(
                instanceId: instance.instanceId,
                host: pubIP,
                sshUser: instance.sshUser,
                keyPairName: keyName,
                preferredLocalPort: preferredPort
            )
            activeTunnels = sshService.activeTunnelsSnapshot()
            NSWorkspace.shared.open(tunnel.localURL)
        } catch {
            presentError("SSH Tunnel Failed", error)
        }
    }

    public func closeSSHTunnel(_ instance: OwnedEC2Instance) async {
        await sshService.stopTunnel(instanceId: instance.instanceId)
        activeTunnels = sshService.activeTunnelsSnapshot()
    }

    public func openSSHTerminal(_ instance: OwnedEC2Instance) async {
        guard let pubIP = instance.publicIPv4, let keyName = instance.keyName else { return }
        do {
            try await sshService.openInteractiveSSHTerminal(
                host: pubIP,
                sshUser: instance.sshUser,
                keyPairName: keyName
            )
        } catch {
            presentError("Open SSH Terminal Failed", error)
        }
    }

    public func updateInstanceOwnershipAndRetentionTags(
        _ instance: OwnedEC2Instance,
        owner: String,
        keepUntil: String,
        name: String
    ) async {
        busyInstanceIDs.insert(instance.instanceId)
        defer { busyInstanceIDs.remove(instance.instanceId) }

        do {
            try await awsService.updateInstanceTags(
                profile: preferences.selectedProfile,
                region: instance.region,
                instanceId: instance.instanceId,
                tags: [
                    "Name": name,
                    "owner": owner,
                    "keep_until": keepUntil
                ]
            )
            await refreshOwnedInstances()
        } catch {
            presentError("Failed to Update Tags", error)
        }
    }
}
