import Foundation

public struct AWSProfile: Identifiable, Hashable, Codable, Sendable {
    public var id: String { name }
    public let name: String
    public let ssoSession: String?
    public let ssoStartURL: String?
    public let ssoAccountId: String?
    public let ssoRoleName: String?
    public let region: String?

    public init(
        name: String,
        ssoSession: String? = nil,
        ssoStartURL: String? = nil,
        ssoAccountId: String? = nil,
        ssoRoleName: String? = nil,
        region: String? = nil
    ) {
        self.name = name
        self.ssoSession = ssoSession
        self.ssoStartURL = ssoStartURL
        self.ssoAccountId = ssoAccountId
        self.ssoRoleName = ssoRoleName
        self.region = region
    }

    public var isSSO: Bool {
        ssoSession != nil || ssoStartURL != nil || ssoAccountId != nil
    }
}

public struct AWSCallerIdentity: Equatable, Codable, Sendable {
    public let userId: String
    public let account: String
    public let arn: String

    enum CodingKeys: String, CodingKey {
        case userId = "UserId"
        case account = "Account"
        case arn = "Arn"
    }

    public init(userId: String, account: String, arn: String) {
        self.userId = userId
        self.account = account
        self.arn = arn
    }

    /// Extracts human session owner (e.g. `vijay.kaushik` from `arn:aws:sts::...:assumed-role/AWSReservedSSO_.../vijay.kaushik@mongodb.com`).
    public var inferredOwnerHandle: String {
        let lastComponent = arn.split(separator: "/").last.map(String.init) ?? userId
        if let atIndex = lastComponent.firstIndex(of: "@") {
            return String(lastComponent[..<atIndex])
        }
        return lastComponent
    }

    public var sessionPrincipal: String {
        arn.split(separator: "/").last.map(String.init) ?? arn
    }
}

public struct AWSVPC: Identifiable, Hashable, Sendable {
    public var id: String { vpcId }
    public let vpcId: String
    public let name: String?
    public let cidrBlock: String
    public let isDefault: Bool

    public init(vpcId: String, name: String?, cidrBlock: String, isDefault: Bool) {
        self.vpcId = vpcId
        self.name = name
        self.cidrBlock = cidrBlock
        self.isDefault = isDefault
    }

    public var displayLabel: String {
        let label = name?.isEmpty == false ? "\(name!) (\(vpcId))" : vpcId
        return "\(label) — \(cidrBlock)" + (isDefault ? " [Default]" : "")
    }
}

public enum EBSVolumeType: String, CaseIterable, Codable, Sendable, Identifiable {
    case gp3
    case gp2

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .gp3: return "gp3 (Default)"
        case .gp2: return "gp2 (Broad AZ / Local Zone)"
        }
    }
}

public enum IPv4CIDRMatcher {
    public static func parseIPv4(_ ip: String) -> UInt32? {
        let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard let octet = UInt8(part) else { return nil }
            value = (value << 8) | UInt32(octet)
        }
        return value
    }

    /// Returns true if `cidr` (e.g. `0.0.0.0/0`, `203.0.113.5/32`, `10.20.0.0/16`) contains `ip`.
    public static func contains(cidr: String, ip: String) -> Bool {
        let trimmedCIDR = cidr.trimmingCharacters(in: .whitespacesAndNewlines)
        let segments = trimmedCIDR.split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count == 2,
              let network = parseIPv4(String(segments[0])),
              let prefixLen = Int(segments[1]),
              (0...32).contains(prefixLen),
              let target = parseIPv4(ip)
        else {
            return false
        }
        if prefixLen == 0 {
            return true
        }
        let mask: UInt32 = prefixLen == 32 ? UInt32.max : (~UInt32(0) << (32 - prefixLen))
        return (network & mask) == (target & mask)
    }
}

public struct AWSSubnet: Identifiable, Hashable, Sendable {
    public var id: String { subnetId }
    public let subnetId: String
    public let vpcId: String
    public let name: String?
    public let cidrBlock: String
    public let availabilityZone: String
    public let mapPublicIpOnLaunch: Bool
    public let availableIpAddressCount: Int
    public let isLocalOrWavelengthZone: Bool
    public let hasInternetGatewayRoute: Bool?

    public init(
        subnetId: String,
        vpcId: String,
        name: String?,
        cidrBlock: String,
        availabilityZone: String,
        mapPublicIpOnLaunch: Bool,
        availableIpAddressCount: Int,
        region: String? = nil,
        hasInternetGatewayRoute: Bool? = nil
    ) {
        self.subnetId = subnetId
        self.vpcId = vpcId
        self.name = name
        self.cidrBlock = cidrBlock
        self.availabilityZone = availabilityZone
        self.mapPublicIpOnLaunch = mapPublicIpOnLaunch
        self.availableIpAddressCount = availableIpAddressCount
        self.isLocalOrWavelengthZone = Self.detectExtendedZone(availabilityZone: availabilityZone, region: region)
        self.hasInternetGatewayRoute = hasInternetGatewayRoute
    }

    public static func detectExtendedZone(availabilityZone: String, region: String? = nil) -> Bool {
        let az = availabilityZone.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !az.isEmpty else { return false }
        if let region, !region.isEmpty {
            return az.hasPrefix(region.lowercased() + "-")
        }
        // Standard AWS AZs look like us-east-1a (2 hyphens) or us-gov-west-1a (3 hyphens with -gov-).
        let parts = az.split(separator: "-")
        let expectedParts = az.contains("-gov-") ? 4 : 3
        return parts.count > expectedParts
    }

    public var isConfirmedPrivateNoIGW: Bool {
        hasInternetGatewayRoute == false
    }

    public var displayLabel: String {
        let prefix = name?.isEmpty == false ? "\(name!) (\(subnetId))" : subnetId
        let routeBadge: String = {
            if let igw = hasInternetGatewayRoute {
                if !igw { return "Private (No IGW)" }
                return mapPublicIpOnLaunch ? "Public (IGW + Auto-IP)" : "Public (IGW)"
            }
            return mapPublicIpOnLaunch ? "Auto-Public-IP" : "Private-Default"
        }()
        let zoneBadge = isLocalOrWavelengthZone ? "\(availabilityZone) [Local/Wavelength Zone]" : availabilityZone
        return "\(prefix) • \(zoneBadge) • \(cidrBlock) • \(routeBadge)"
    }
}

public struct AWSSecurityGroup: Identifiable, Hashable, Sendable {
    public var id: String { groupId }
    public let groupId: String
    public let groupName: String
    public let description: String
    public let vpcId: String?
    public let allowsSSH: Bool
    public let allowsOMHTTP: Bool
    public let openPortsSummary: String

    public init(
        groupId: String,
        groupName: String,
        description: String,
        vpcId: String?,
        allowsSSH: Bool,
        allowsOMHTTP: Bool,
        openPortsSummary: String
    ) {
        self.groupId = groupId
        self.groupName = groupName
        self.description = description
        self.vpcId = vpcId
        self.allowsSSH = allowsSSH
        self.allowsOMHTTP = allowsOMHTTP
        self.openPortsSummary = openPortsSummary
    }

    public var displayLabel: String {
        "\(groupName) (\(groupId)) — \(openPortsSummary)"
    }
}

public struct AWSAMI: Identifiable, Hashable, Sendable {
    public var id: String { imageId }
    public let imageId: String
    public let name: String
    public let description: String
    public let creationDate: String
    public let architecture: String
    public let rootDeviceName: String

    public init(
        imageId: String,
        name: String,
        description: String,
        creationDate: String,
        architecture: String,
        rootDeviceName: String
    ) {
        self.imageId = imageId
        self.name = name
        self.description = description
        self.creationDate = creationDate
        self.architecture = architecture
        self.rootDeviceName = rootDeviceName
    }

    public var defaultSSHUser: String {
        let lower = (name + " " + description).lowercased()
        if lower.contains("ubuntu") { return "ubuntu" }
        if lower.contains("debian") { return "admin" }
        if lower.contains("rocky") { return "rocky" }
        if lower.contains("alma") { return "almalinux" }
        return "ec2-user"
    }

    public var displayLabel: String {
        let dateShort = String(creationDate.prefix(10))
        return "\(name) (\(imageId)) — \(dateShort)"
    }
}

public struct AWSKeyPairInfo: Identifiable, Hashable, Sendable {
    public var id: String { keyName }
    public let keyName: String
    public let keyPairId: String?
    public let keyFingerprint: String?
    public let keyType: String?

    public init(keyName: String, keyPairId: String?, keyFingerprint: String?, keyType: String?) {
        self.keyName = keyName
        self.keyPairId = keyPairId
        self.keyFingerprint = keyFingerprint
        self.keyType = keyType
    }
}

public struct EC2InstanceTypeOption: Identifiable, Hashable, Sendable {
    public var id: String { instanceType }
    public let instanceType: String
    public let vCPUs: Int
    public let memoryGiB: Int
    public let architecture: String
    public let notes: String

    public init(instanceType: String, vCPUs: Int, memoryGiB: Int, architecture: String = "x86_64", notes: String) {
        self.instanceType = instanceType
        self.vCPUs = vCPUs
        self.memoryGiB = memoryGiB
        self.architecture = architecture
        self.notes = notes
    }

    public var displayLabel: String {
        "\(instanceType) — \(vCPUs) vCPU, \(memoryGiB) GiB RAM (\(notes))"
    }

    /// Verified x86_64 instance types suited for Ops Manager + colocated 3-node AppDB RS.
    public static let curatedDefaults: [EC2InstanceTypeOption] = [
        EC2InstanceTypeOption(instanceType: "m6i.xlarge", vCPUs: 4, memoryGiB: 16, notes: "Default • Balanced Intel Xeon"),
        EC2InstanceTypeOption(instanceType: "m7i.xlarge", vCPUs: 4, memoryGiB: 16, notes: "Latest Gen Intel Sapphire Rapids"),
        EC2InstanceTypeOption(instanceType: "m6a.xlarge", vCPUs: 4, memoryGiB: 16, notes: "Cost-effective AMD EPYC x86_64"),
        EC2InstanceTypeOption(instanceType: "t3.xlarge", vCPUs: 4, memoryGiB: 16, notes: "Burstable dev/test xlarge"),
        EC2InstanceTypeOption(instanceType: "r6i.xlarge", vCPUs: 4, memoryGiB: 32, notes: "Memory-optimized 32 GiB"),
        EC2InstanceTypeOption(instanceType: "m6i.2xlarge", vCPUs: 8, memoryGiB: 32, notes: "Heavy OM + AppDB workloads"),
        EC2InstanceTypeOption(instanceType: "m7i.2xlarge", vCPUs: 8, memoryGiB: 32, notes: "Latest Gen 8 vCPU / 32 GiB"),
        EC2InstanceTypeOption(instanceType: "t3.2xlarge", vCPUs: 8, memoryGiB: 32, notes: "Burstable 8 vCPU / 32 GiB"),
        EC2InstanceTypeOption(instanceType: "r6i.2xlarge", vCPUs: 8, memoryGiB: 64, notes: "Memory-optimized 64 GiB")
    ]

    public static func memoryGiB(for instanceType: String) -> Int {
        if let match = curatedDefaults.first(where: { $0.instanceType == instanceType }) {
            return match.memoryGiB
        }
        if instanceType.hasSuffix(".xlarge") {
            return instanceType.hasPrefix("r") ? 32 : 16
        }
        if instanceType.hasSuffix(".2xlarge") {
            return instanceType.hasPrefix("r") ? 64 : 32
        }
        if instanceType.hasSuffix(".4xlarge") {
            return instanceType.hasPrefix("r") ? 128 : 64
        }
        return 16
    }
}

public enum OwnershipSource: Equatable, Hashable, Codable, Sendable {
    case ownerTag(key: String, value: String)
    case cloudTrailRunInstances(username: String)
    case localLaunchRegistry

    public var badgeText: String {
        switch self {
        case .ownerTag(let key, let value):
            return "Tag \(key)=\(value)"
        case .cloudTrailRunInstances(let user):
            return "CloudTrail (\(user)) • Untagged"
        case .localLaunchRegistry:
            return "Launched Locally • Tag Missing"
        }
    }

    public var needsTagReconciliation: Bool {
        switch self {
        case .ownerTag:
            return false
        case .cloudTrailRunInstances, .localLaunchRegistry:
            return true
        }
    }
}

public enum EC2InstanceState: String, Codable, Sendable {
    case pending
    case running
    case stopping
    case stopped
    case shuttingDown = "shutting-down"
    case terminated
    case unknown

    public init(rawAWSState: String) {
        self = EC2InstanceState(rawValue: rawAWSState.lowercased()) ?? .unknown
    }
}

public enum KeepUntilStatus: Equatable, Sendable {
    case valid(daysRemaining: Int)
    case expiringSoon(daysRemaining: Int)
    case expired(daysPast: Int)
    case missing
    case invalidFormat(String)
}

public struct OwnedEC2Instance: Identifiable, Hashable, Sendable {
    public var id: String { "\(region):\(instanceId)" }
    public let instanceId: String
    public let name: String
    public let state: EC2InstanceState
    public let instanceType: String
    public let region: String
    public let availabilityZone: String?
    public let publicIPv4: String?
    public let publicDNS: String?
    public let privateIPv4: String?
    public let keyName: String?
    public let sshUser: String
    public let launchTime: Date?
    public let ownerTagValue: String?
    public let keepUntilTagValue: String?
    public var omVersion: String?
    public let omBuildVersion: String?
    public let appDBVersion: String?
    public let connectionMode: OMConnectionMode
    public let ownershipSource: OwnershipSource
    public let tags: [String: String]

    public init(
        instanceId: String,
        name: String,
        state: EC2InstanceState,
        instanceType: String,
        region: String,
        availabilityZone: String?,
        publicIPv4: String?,
        publicDNS: String?,
        privateIPv4: String?,
        keyName: String?,
        sshUser: String,
        launchTime: Date?,
        ownerTagValue: String?,
        keepUntilTagValue: String?,
        omVersion: String?,
        omBuildVersion: String?,
        appDBVersion: String?,
        connectionMode: OMConnectionMode,
        ownershipSource: OwnershipSource,
        tags: [String: String]
    ) {
        self.instanceId = instanceId
        self.name = name
        self.state = state
        self.instanceType = instanceType
        self.region = region
        self.availabilityZone = availabilityZone
        self.publicIPv4 = publicIPv4
        self.publicDNS = publicDNS
        self.privateIPv4 = privateIPv4
        self.keyName = keyName
        self.sshUser = sshUser
        self.launchTime = launchTime
        self.ownerTagValue = ownerTagValue
        self.keepUntilTagValue = keepUntilTagValue
        self.omVersion = omVersion
        self.omBuildVersion = omBuildVersion
        self.appDBVersion = appDBVersion
        self.connectionMode = connectionMode
        self.ownershipSource = ownershipSource
        self.tags = tags
    }

    public func keepUntilStatus(referenceDate: Date = Date()) -> KeepUntilStatus {
        guard let raw = keepUntilTagValue?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return .missing
        }
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        guard let target = formatter.date(from: String(raw.prefix(10))) else {
            return .invalidFormat(raw)
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let startRef = cal.startOfDay(for: referenceDate)
        let startTarget = cal.startOfDay(for: target)
        let diff = cal.dateComponents([.day], from: startRef, to: startTarget).day ?? 0
        if diff < 0 {
            return .expired(daysPast: abs(diff))
        } else if diff <= 2 {
            return .expiringSoon(daysRemaining: diff)
        } else {
            return .valid(daysRemaining: diff)
        }
    }

    public func needsAttention(referenceDate: Date = Date()) -> Bool {
        if ownershipSource.needsTagReconciliation {
            return true
        }
        switch keepUntilStatus(referenceDate: referenceDate) {
        case .missing, .expired, .expiringSoon, .invalidFormat:
            return true
        case .valid:
            break
        }
        if state == .running && (omVersion ?? "").isEmpty {
            return true
        }
        return false
    }

    public func compactRetentionLabel(referenceDate: Date = Date()) -> String {
        switch keepUntilStatus(referenceDate: referenceDate) {
        case .valid(let days):
            return "\(days)d left"
        case .expiringSoon(let days):
            return days == 0 ? "Expires today" : "\(days)d left"
        case .expired(let daysPast):
            return daysPast == 0 ? "Expired" : "Expired \(daysPast)d"
        case .missing:
            return "No keep_until"
        case .invalidFormat:
            return "Invalid date"
        }
    }
}

public enum FleetFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case running = "Running"
    case stopped = "Stopped"
    case needsAttention = "Attention"

    public var id: String { rawValue }

    public func matches(_ instance: OwnedEC2Instance, referenceDate: Date = Date()) -> Bool {
        switch self {
        case .all:
            return true
        case .running:
            return instance.state == .running || instance.state == .pending
        case .stopped:
            return instance.state == .stopped || instance.state == .stopping
        case .needsAttention:
            return instance.needsAttention(referenceDate: referenceDate)
        }
    }
}

public struct RegionInfrastructureSnapshot: Equatable, Sendable {
    public let region: String
    public let vpcs: [AWSVPC]
    public let amis: [AWSAMI]
    public let keyPairs: [AWSKeyPairInfo]
    public let fetchedAt: Date

    public init(
        region: String,
        vpcs: [AWSVPC],
        amis: [AWSAMI],
        keyPairs: [AWSKeyPairInfo],
        fetchedAt: Date = Date()
    ) {
        self.region = region
        self.vpcs = vpcs
        self.amis = amis
        self.keyPairs = keyPairs
        self.fetchedAt = fetchedAt
    }

    public var recommendedVPC: AWSVPC? {
        vpcs.first(where: \.isDefault) ?? vpcs.first
    }

    public var recommendedAMI: AWSAMI? {
        amis.first
    }

    public func recommendedKeyPairName(
        preferredKeyName: String,
        storedKeyNames: Set<String>
    ) -> String {
        let trimmedPref = preferredKeyName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPref.isEmpty,
           storedKeyNames.contains(trimmedPref),
           keyPairs.contains(where: { $0.keyName == trimmedPref }) {
            return trimmedPref
        }
        if let vaultBacked = keyPairs.first(where: { storedKeyNames.contains($0.keyName) }) {
            return vaultBacked.keyName
        }
        if !trimmedPref.isEmpty, keyPairs.contains(where: { $0.keyName == trimmedPref }) {
            return trimmedPref
        }
        if let first = keyPairs.first {
            return first.keyName
        }
        return trimmedPref
    }
}

public struct VPCChildrenSnapshot: Equatable, Sendable {
    public let region: String
    public let vpcId: String
    public let subnets: [AWSSubnet]
    public let securityGroups: [AWSSecurityGroup]
    public let fetchedAt: Date

    public init(
        region: String,
        vpcId: String,
        subnets: [AWSSubnet],
        securityGroups: [AWSSecurityGroup],
        fetchedAt: Date = Date()
    ) {
        self.region = region
        self.vpcId = vpcId
        self.subnets = subnets
        self.securityGroups = securityGroups
        self.fetchedAt = fetchedAt
    }

    /// Prefers a standard Availability Zone (never a Local/Wavelength Zone or confirmed No-IGW Private subnet by default)
    /// with public IP mapping and available IPs.
    public var recommendedSubnet: AWSSubnet? {
        let igwEligible = subnets.filter { !$0.isLocalOrWavelengthZone && !$0.isConfirmedPrivateNoIGW }
        if let publicStandard = igwEligible.first(where: { $0.mapPublicIpOnLaunch && $0.availableIpAddressCount > 4 }) {
            return publicStandard
        }
        if let anyIGWStandard = igwEligible.first(where: { $0.availableIpAddressCount > 0 }) {
            return anyIGWStandard
        }
        let standardSubnets = subnets.filter { !$0.isLocalOrWavelengthZone }
        return standardSubnets.first ?? subnets.first
    }

    /// Automatically selects Security Group(s) that allow required ports (:22 and :8080),
    /// or returns empty if none allows SSH so the UI prompts to create a restricted /32 SG.
    public func recommendedSecurityGroupIds(connectionMode: OMConnectionMode) -> Set<String> {
        if let both = securityGroups.first(where: { $0.allowsSSH && $0.allowsOMHTTP }) {
            return [both.groupId]
        }
        guard let sshSG = securityGroups.first(where: \.allowsSSH) else {
            return []
        }
        if connectionMode == .directPublicIP,
           let omSG = securityGroups.first(where: \.allowsOMHTTP) {
            return [sshSG.groupId, omSG.groupId]
        }
        return [sshSG.groupId]
    }
}

public struct ProvisionQuickSummary: Equatable, Sendable {
    public enum QuickRemediation: Equatable, Sendable {
        case signInSSO
        case createRestrictedSG
        case importPEMKey(keyPairName: String)
        case reviewAdvanced(reason: String)
    }

    public let summaryText: String
    public let costBadgeText: String?
    public let isReady: Bool
    public let remediation: QuickRemediation?
    public let shouldAutoExpandAdvanced: Bool

    public static func evaluate(
        isSignedIn: Bool,
        isLoadingInfra: Bool,
        infraError: String?,
        vpc: AWSVPC?,
        subnet: AWSSubnet?,
        selectedSGs: [AWSSecurityGroup],
        ami: AWSAMI?,
        keyPairName: String,
        hasKeyMaterial: Bool,
        storageGiB: Int,
        volumeType: EBSVolumeType,
        appDBSeries: String,
        connectionMode: OMConnectionMode,
        costEstimate: AWSCostEstimate?
    ) -> ProvisionQuickSummary {
        let costText: String? = costEstimate?.runningDailyUSD.map { daily in
            if let monthly = costEstimate?.runningMonthlyUSD {
                return String(format: "~$%.2f/day ($%.0f/mo)", daily, monthly)
            }
            return String(format: "~$%.2f/day", daily)
        }

        if !isSignedIn {
            return ProvisionQuickSummary(
                summaryText: "AWS SSO sign-in required before discovering region resources.",
                costBadgeText: costText,
                isReady: false,
                remediation: .signInSSO,
                shouldAutoExpandAdvanced: false
            )
        }

        if let err = infraError, !err.isEmpty {
            return ProvisionQuickSummary(
                summaryText: err,
                costBadgeText: costText,
                isReady: false,
                remediation: .reviewAdvanced(reason: "AWS discovery error"),
                shouldAutoExpandAdvanced: true
            )
        }

        if isLoadingInfra {
            return ProvisionQuickSummary(
                summaryText: "Auto-configuring VPC, public subnet, security group & Amazon Linux 2023 AMI...",
                costBadgeText: costText,
                isReady: false,
                remediation: nil,
                shouldAutoExpandAdvanced: false
            )
        }

        var parts: [String] = []
        if let vpc {
            parts.append(vpc.isDefault ? "Default VPC" : (vpc.name ?? vpc.vpcId))
        } else {
            parts.append("No VPC")
        }

        if let subnet {
            let prefix = subnet.isConfirmedPrivateNoIGW ? "Private" : "Public"
            parts.append("\(prefix) \(subnet.availabilityZone)")
        } else {
            parts.append("No Subnet")
        }

        let allowsSSH = selectedSGs.contains(where: \.allowsSSH)
        let allowsOM = selectedSGs.contains(where: \.allowsOMHTTP)
        if allowsSSH && (allowsOM || connectionMode == .sshTunnel) {
            parts.append("SG Ready ✓")
        } else if selectedSGs.isEmpty {
            parts.append("No SG")
        } else {
            parts.append("SG Blocked")
        }

        let trimmedKey = keyPairName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty && hasKeyMaterial {
            parts.append("Key '\(trimmedKey)' ✓")
        } else if !trimmedKey.isEmpty {
            parts.append("Key '\(trimmedKey)' (No PEM)")
        } else {
            parts.append("No SSH Key")
        }

        parts.append("\(storageGiB) GB \(volumeType.rawValue)")
        parts.append("AppDB \(appDBSeries)")

        let summaryLine = parts.joined(separator: " · ")

        // Check quick 1-click remediations before falling back to auto-expanding Advanced Settings
        if vpc != nil, subnet != nil, !allowsSSH {
            return ProvisionQuickSummary(
                summaryText: summaryLine,
                costBadgeText: costText,
                isReady: false,
                remediation: .createRestrictedSG,
                shouldAutoExpandAdvanced: false
            )
        }

        if !trimmedKey.isEmpty && !hasKeyMaterial {
            return ProvisionQuickSummary(
                summaryText: summaryLine,
                costBadgeText: costText,
                isReady: false,
                remediation: .importPEMKey(keyPairName: trimmedKey),
                shouldAutoExpandAdvanced: false
            )
        }

        if vpc == nil || subnet == nil || ami == nil || trimmedKey.isEmpty {
            return ProvisionQuickSummary(
                summaryText: summaryLine,
                costBadgeText: costText,
                isReady: false,
                remediation: .reviewAdvanced(reason: "Missing network or AMI selection"),
                shouldAutoExpandAdvanced: true
            )
        }

        if subnet?.isConfirmedPrivateNoIGW == true || subnet?.isLocalOrWavelengthZone == true {
            return ProvisionQuickSummary(
                summaryText: summaryLine,
                costBadgeText: costText,
                isReady: true,
                remediation: .reviewAdvanced(reason: "Non-standard subnet selected"),
                shouldAutoExpandAdvanced: true
            )
        }

        if connectionMode == .directPublicIP && !allowsOM {
            return ProvisionQuickSummary(
                summaryText: summaryLine,
                costBadgeText: costText,
                isReady: true,
                remediation: .createRestrictedSG,
                shouldAutoExpandAdvanced: false
            )
        }

        return ProvisionQuickSummary(
            summaryText: summaryLine,
            costBadgeText: costText,
            isReady: true,
            remediation: nil,
            shouldAutoExpandAdvanced: false
        )
    }
}

public struct ProvisionConfiguration: Equatable, Sendable {
    public var profileName: String
    public var region: String
    public var vpcId: String
    public var subnetId: String
    public var associatePublicIP: Bool
    public var securityGroupIds: [String]
    public var ami: AWSAMI
    public var instanceType: String
    public var storageGiB: Int
    public var volumeType: EBSVolumeType
    public var keyPairName: String
    public var sshUser: String
    public var instanceName: String
    public var ownerTagValue: String
    public var keepUntilDateString: String
    public var omRelease: OMRelease
    public var appDBSeries: String
    public var appDBEdition: AppDBEdition
    public var connectionMode: OMConnectionMode
    public var localTunnelPort: Int
    public var autoAuthorizeCallerPublicIP: Bool

    public init(
        profileName: String,
        region: String,
        vpcId: String,
        subnetId: String,
        associatePublicIP: Bool = true,
        securityGroupIds: [String],
        ami: AWSAMI,
        instanceType: String = "m6i.xlarge",
        storageGiB: Int = 100,
        volumeType: EBSVolumeType = .gp3,
        keyPairName: String,
        sshUser: String = "ec2-user",
        instanceName: String,
        ownerTagValue: String = "vijay.kaushik",
        keepUntilDateString: String,
        omRelease: OMRelease,
        appDBSeries: String,
        appDBEdition: AppDBEdition = .community,
        connectionMode: OMConnectionMode = .directPublicIP,
        localTunnelPort: Int = 18080,
        autoAuthorizeCallerPublicIP: Bool = true
    ) {
        self.profileName = profileName
        self.region = region
        self.vpcId = vpcId
        self.subnetId = subnetId
        self.associatePublicIP = associatePublicIP
        self.securityGroupIds = securityGroupIds
        self.ami = ami
        self.instanceType = instanceType
        self.storageGiB = storageGiB
        self.volumeType = volumeType
        self.keyPairName = keyPairName
        self.sshUser = sshUser
        self.instanceName = instanceName
        self.ownerTagValue = ownerTagValue
        self.keepUntilDateString = keepUntilDateString
        self.omRelease = omRelease
        self.appDBSeries = appDBSeries
        self.appDBEdition = appDBEdition
        self.connectionMode = connectionMode
        self.localTunnelPort = localTunnelPort
        self.autoAuthorizeCallerPublicIP = autoAuthorizeCallerPublicIP
    }

    public var resourceTags: [String: String] {
        [
            "Name": instanceName,
            "owner": ownerTagValue,
            "keep_until": keepUntilDateString,
            "om-launcher:managed": "true",
            "om-launcher:om-version": omRelease.semanticVersion,
            "om-launcher:om-build": omRelease.fullBuildString,
            "om-launcher:appdb-version": appDBSeries,
            "om-launcher:appdb-edition": appDBEdition.rawValue,
            "om-launcher:connection-mode": connectionMode.rawValue,
            "om-launcher:ssh-user": sshUser
        ]
    }
}

public struct AWSCostEstimate: Equatable, Sendable {
    public let region: String
    public let instanceType: String
    public let storageGiB: Int
    public let volumeType: EBSVolumeType
    public let includesPublicIPv4: Bool
    public let computeHourlyUSD: Double?
    public let ebsGP3PerGBMonthUSD: Double?
    public let publicIPv4HourlyUSD: Double
    public let pricingSource: String
    public let notes: [String]

    public init(
        region: String,
        instanceType: String,
        storageGiB: Int,
        volumeType: EBSVolumeType = .gp3,
        includesPublicIPv4: Bool,
        computeHourlyUSD: Double?,
        ebsGP3PerGBMonthUSD: Double?,
        pricingSource: String,
        notes: [String] = []
    ) {
        self.region = region
        self.instanceType = instanceType
        self.storageGiB = storageGiB
        self.volumeType = volumeType
        self.includesPublicIPv4 = includesPublicIPv4
        self.computeHourlyUSD = computeHourlyUSD
        self.ebsGP3PerGBMonthUSD = ebsGP3PerGBMonthUSD
        self.publicIPv4HourlyUSD = includesPublicIPv4 ? 0.005 : 0.0
        self.pricingSource = pricingSource
        self.notes = notes
    }

    public var storageMonthlyUSD: Double? {
        guard let rate = ebsGP3PerGBMonthUSD else { return nil }
        return rate * Double(storageGiB)
    }

    public var publicIPv4MonthlyUSD: Double {
        publicIPv4HourlyUSD * 730.0
    }

    public var runningHourlyUSD: Double? {
        guard let compute = computeHourlyUSD else { return nil }
        let storageHourly = (storageMonthlyUSD ?? 0.0) / 730.0
        return compute + publicIPv4HourlyUSD + storageHourly
    }

    public var runningDailyUSD: Double? {
        runningHourlyUSD.map { $0 * 24.0 }
    }

    public var runningMonthlyUSD: Double? {
        guard let compute = computeHourlyUSD else { return nil }
        return (compute * 730.0) + publicIPv4MonthlyUSD + (storageMonthlyUSD ?? 0.0)
    }

    public var stoppedMonthlyUSD: Double? {
        storageMonthlyUSD
    }

    public func projectedSpendUntilKeepUntilUSD(days: Int) -> Double? {
        guard let daily = runningDailyUSD else { return nil }
        return daily * Double(max(1, days))
    }
}
