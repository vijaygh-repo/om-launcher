import Foundation

public enum AWSServiceError: LocalizedError, Sendable {
    case ssoSessionExpired(profile: String, details: String)
    case cliError(String)
    case unexpectedResponse(String)

    public var errorDescription: String? {
        switch self {
        case .ssoSessionExpired(let profile, let details):
            return "AWS SSO session for profile '\(profile)' is expired or not logged in. Click 'Sign In with AWS SSO' to refresh credentials. (\(LogRedactor.redact(details)))"
        case .cliError(let msg):
            return LogRedactor.redact(msg)
        case .unexpectedResponse(let detail):
            return "Unexpected AWS CLI response: \(LogRedactor.redact(detail))"
        }
    }
}

public final class AWSCLIService: @unchecked Sendable {
    private let runner: CommandRunning
    private let publicIPProvider: (@Sendable () async throws -> String)?
    private let cacheLock = NSLock()
    private var regionCache: [String: RegionInfrastructureSnapshot] = [:]
    private var vpcCache: [String: VPCChildrenSnapshot] = [:]
    private var cachedCallerIP: (ip: String, fetchedAt: Date)?
    private let cacheTTLSeconds: TimeInterval

    public init(
        runner: CommandRunning = SystemCommandRunner.shared,
        cacheTTLSeconds: TimeInterval = 300,
        publicIPProvider: (@Sendable () async throws -> String)? = nil
    ) {
        self.runner = runner
        self.cacheTTLSeconds = cacheTTLSeconds
        if let publicIPProvider {
            self.publicIPProvider = publicIPProvider
        } else if runner is SystemCommandRunner {
            self.publicIPProvider = Self.liveCheckIPFetch
        } else {
            self.publicIPProvider = nil
        }
    }

    private static func liveCheckIPFetch() async throws -> String {
        var req = URLRequest(url: URL(string: "https://checkip.amazonaws.com")!, timeoutInterval: 4)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, _) = try await URLSession.shared.data(for: req)
        let ip = (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard IPv4CIDRMatcher.parseIPv4(ip) != nil else {
            throw AWSServiceError.cliError("Could not detect current Mac public IPv4 address.")
        }
        return ip
    }

    public func detectCallerPublicIPv4Cached(forceRefresh: Bool = false) async -> String? {
        if !forceRefresh {
            let validCached: String? = cacheLock.withLock {
                guard let entry = cachedCallerIP,
                      Date().timeIntervalSince(entry.fetchedAt) <= 120
                else { return nil }
                return entry.ip
            }
            if let validCached { return validCached }
        }
        guard let provider = publicIPProvider,
              let ip = try? await provider(),
              IPv4CIDRMatcher.parseIPv4(ip) != nil
        else {
            return nil
        }
        cacheLock.withLock {
            cachedCallerIP = (ip, Date())
        }
        return ip
    }

    // MARK: - Fast Region & VPC Infrastructure Cache

    private func regionCacheKey(profile: String, region: String) -> String {
        "\(profile)::\(region)"
    }

    private func vpcCacheKey(profile: String, region: String, vpcId: String) -> String {
        "\(profile)::\(region)::\(vpcId)"
    }

    public func cachedRegionSnapshot(profile: String, region: String, now: Date = Date()) -> RegionInfrastructureSnapshot? {
        let key = regionCacheKey(profile: profile, region: region)
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let snap = regionCache[key],
              now.timeIntervalSince(snap.fetchedAt) <= cacheTTLSeconds
        else {
            return nil
        }
        return snap
    }

    public func cachedVPCChildren(profile: String, region: String, vpcId: String, now: Date = Date()) -> VPCChildrenSnapshot? {
        let key = vpcCacheKey(profile: profile, region: region, vpcId: vpcId)
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let snap = vpcCache[key],
              now.timeIntervalSince(snap.fetchedAt) <= cacheTTLSeconds
        else {
            return nil
        }
        return snap
    }

    public func invalidateInfrastructureCache(profile: String? = nil, region: String? = nil) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let profile, let region else {
            regionCache.removeAll()
            vpcCache.removeAll()
            return
        }
        let prefix = "\(profile)::\(region)"
        regionCache = regionCache.filter { !$0.key.hasPrefix(prefix) }
        vpcCache = vpcCache.filter { !$0.key.hasPrefix(prefix) }
    }

    public func loadRegionSnapshot(
        profile: String,
        region: String,
        forceRefresh: Bool = false
    ) async -> (snapshot: RegionInfrastructureSnapshot, errors: [String]) {
        if !forceRefresh, let cached = cachedRegionSnapshot(profile: profile, region: region) {
            return (cached, [])
        }

        async let vpcsOutcome: Result<[AWSVPC], Error> = {
            do { return .success(try await self.listVPCs(profile: profile, region: region)) }
            catch { return .failure(error) }
        }()
        async let amisOutcome: Result<[AWSAMI], Error> = {
            do { return .success(try await self.listAmazonLinux2023AMIs(profile: profile, region: region)) }
            catch { return .failure(error) }
        }()
        async let kpsOutcome: Result<[AWSKeyPairInfo], Error> = {
            do { return .success(try await self.listKeyPairs(profile: profile, region: region)) }
            catch { return .failure(error) }
        }()

        let (vRes, aRes, kRes) = await (vpcsOutcome, amisOutcome, kpsOutcome)
        var errors: [String] = []
        var vpcs: [AWSVPC] = []
        var amis: [AWSAMI] = []
        var kps: [AWSKeyPairInfo] = []

        switch vRes {
        case .success(let list): vpcs = list
        case .failure(let err) where !(err is CancellationError):
            errors.append(LogRedactor.redact(err.localizedDescription))
        case .failure: break
        }

        switch aRes {
        case .success(let list): amis = list
        case .failure(let err) where !(err is CancellationError):
            errors.append(LogRedactor.redact(err.localizedDescription))
        case .failure: break
        }

        switch kRes {
        case .success(let list): kps = list
        case .failure(let err) where !(err is CancellationError):
            errors.append(LogRedactor.redact(err.localizedDescription))
        case .failure: break
        }

        let snapshot = RegionInfrastructureSnapshot(
            region: region,
            vpcs: vpcs,
            amis: amis,
            keyPairs: kps,
            fetchedAt: Date()
        )
        if errors.isEmpty && !Task.isCancelled {
            let key = regionCacheKey(profile: profile, region: region)
            cacheLock.withLock {
                regionCache[key] = snapshot
            }
        }
        return (snapshot, errors)
    }

    public func loadVPCChildren(
        profile: String,
        region: String,
        vpcId: String,
        forceRefresh: Bool = false
    ) async -> (snapshot: VPCChildrenSnapshot, errors: [String]) {
        if !forceRefresh, let cached = cachedVPCChildren(profile: profile, region: region, vpcId: vpcId) {
            return (cached, [])
        }

        async let callerIPTask = self.detectCallerPublicIPv4Cached(forceRefresh: forceRefresh)
        async let subOutcome: Result<[AWSSubnet], Error> = {
            do { return .success(try await self.listSubnets(profile: profile, region: region, vpcId: vpcId)) }
            catch { return .failure(error) }
        }()
        let callerIP = await callerIPTask
        async let sgOutcome: Result<[AWSSecurityGroup], Error> = {
            do {
                return .success(
                    try await self.listSecurityGroups(
                        profile: profile,
                        region: region,
                        vpcId: vpcId,
                        callerPublicIP: callerIP
                    )
                )
            } catch {
                return .failure(error)
            }
        }()

        let (subRes, sgRes) = await (subOutcome, sgOutcome)
        var errors: [String] = []
        var subnets: [AWSSubnet] = []
        var sgs: [AWSSecurityGroup] = []

        switch subRes {
        case .success(let list): subnets = list
        case .failure(let err) where !(err is CancellationError):
            errors.append(LogRedactor.redact(err.localizedDescription))
        case .failure: break
        }

        switch sgRes {
        case .success(let list): sgs = list
        case .failure(let err) where !(err is CancellationError):
            errors.append(LogRedactor.redact(err.localizedDescription))
        case .failure: break
        }

        let snapshot = VPCChildrenSnapshot(
            region: region,
            vpcId: vpcId,
            subnets: subnets,
            securityGroups: sgs,
            fetchedAt: Date()
        )
        if errors.isEmpty && !Task.isCancelled {
            let key = vpcCacheKey(profile: profile, region: region, vpcId: vpcId)
            cacheLock.withLock {
                vpcCache[key] = snapshot
            }
        }
        return (snapshot, errors)
    }

    // MARK: - Profile & SSO Discovery

    public func discoverProfiles(configFileURL: URL? = nil) -> [AWSProfile] {
        let url = configFileURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".aws/config")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return [AWSProfile(name: "default")]
        }
        let parsed = Self.parseAWSConfig(contents: text)
        return parsed.isEmpty ? [AWSProfile(name: "default")] : parsed
    }

    public static func parseAWSConfig(contents: String) -> [AWSProfile] {
        struct RawSection {
            var name: String
            var values: [String: String] = [:]
        }

        var profileSections: [RawSection] = []
        var ssoSessions: [String: [String: String]] = [:]
        var currentKind: String?
        var currentName: String?
        var currentValues: [String: String] = [:]

        func flush() {
            guard let kind = currentKind, let name = currentName else { return }
            if kind == "profile" {
                profileSections.append(RawSection(name: name, values: currentValues))
            } else if kind == "sso-session" {
                ssoSessions[name] = currentValues
            }
            currentKind = nil
            currentName = nil
            currentValues = [:]
        }

        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") {
                continue
            }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                flush()
                let header = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                if header == "default" {
                    currentKind = "profile"
                    currentName = "default"
                } else if header.hasPrefix("profile ") {
                    currentKind = "profile"
                    currentName = String(header.dropFirst("profile ".count)).trimmingCharacters(in: .whitespaces)
                } else if header.hasPrefix("sso-session ") {
                    currentKind = "sso-session"
                    currentName = String(header.dropFirst("sso-session ".count)).trimmingCharacters(in: .whitespaces)
                } else {
                    currentKind = "other"
                    currentName = header
                }
                continue
            }
            if let eqIdx = line.firstIndex(of: "=") {
                let key = String(line[..<eqIdx]).trimmingCharacters(in: .whitespaces)
                let val = String(line[line.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
                currentValues[key] = val
            }
        }
        flush()

        let profiles = profileSections.map { sec -> AWSProfile in
            let ssoSessionName = sec.values["sso_session"]
            let sessionMap = ssoSessionName.flatMap { ssoSessions[$0] } ?? [:]
            let startURL = sec.values["sso_start_url"] ?? sessionMap["sso_start_url"]
            let region = sec.values["region"] ?? sec.values["sso_region"] ?? sessionMap["sso_region"]
            return AWSProfile(
                name: sec.name,
                ssoSession: ssoSessionName,
                ssoStartURL: startURL,
                ssoAccountId: sec.values["sso_account_id"],
                ssoRoleName: sec.values["sso_role_name"],
                region: region
            )
        }

        return profiles.sorted { lhs, rhs in
            if lhs.isSSO != rhs.isSSO { return lhs.isSSO && !rhs.isSSO }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    public func getCallerIdentity(profile: String) async throws -> AWSCallerIdentity {
        let data = try await runAWSJSON(
            profile: profile,
            region: nil,
            args: ["sts", "get-caller-identity"],
            timeout: 30
        )
        return try JSONDecoder().decode(AWSCallerIdentity.self, from: data)
    }

    public func loginSSO(profile: String) async throws {
        var args = ["sso", "login"]
        if !profile.isEmpty {
            args += ["--profile", profile]
        }
        let res = try await runner.run(executable: "aws", arguments: args, timeout: 180)
        guard res.isSuccess else {
            throw AWSServiceError.cliError(res.stderr.isEmpty ? res.stdout : res.stderr)
        }
    }

    // MARK: - Infrastructure Discovery (Regions, VPCs, Subnets, SGs, AMIs, KeyPairs)

    public static let commonAWSRegions: [String] = [
        "us-east-1", "us-east-2", "us-west-1", "us-west-2",
        "eu-west-1", "eu-west-2", "eu-central-1", "eu-north-1",
        "ap-south-1", "ap-southeast-1", "ap-southeast-2", "ap-northeast-1",
        "ca-central-1", "sa-east-1"
    ]

    public func listEnabledRegions(profile: String, bootstrapRegion: String = "us-east-1") async throws -> [String] {
        struct Resp: Decodable {
            struct RegionItem: Decodable { let RegionName: String }
            let Regions: [RegionItem]
        }
        let data = try await runAWSJSON(
            profile: profile,
            region: bootstrapRegion,
            args: ["ec2", "describe-regions", "--no-all-regions"],
            timeout: 45
        )
        let decoded = try JSONDecoder().decode(Resp.self, from: data)
        return decoded.Regions.map(\.RegionName).sorted()
    }

    public func listVPCs(profile: String, region: String) async throws -> [AWSVPC] {
        struct Resp: Decodable {
            struct RawVPC: Decodable {
                let VpcId: String
                let CidrBlock: String?
                let IsDefault: Bool?
                let Tags: [RawTag]?
            }
            let Vpcs: [RawVPC]
        }
        let data = try await runAWSJSON(
            profile: profile,
            region: region,
            args: [
                "ec2", "describe-vpcs",
                "--query", "{Vpcs: Vpcs[].{VpcId:VpcId,CidrBlock:CidrBlock,IsDefault:IsDefault,Tags:Tags}}"
            ],
            timeout: 60
        )
        let decoded = try JSONDecoder().decode(Resp.self, from: data)
        return decoded.Vpcs.map { v in
            let tags = Self.tagsDictionary(v.Tags)
            return AWSVPC(
                vpcId: v.VpcId,
                name: tags["Name"],
                cidrBlock: v.CidrBlock ?? "",
                isDefault: v.IsDefault ?? false
            )
        }.sorted { lhs, rhs in
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            return (lhs.name ?? lhs.vpcId) < (rhs.name ?? rhs.vpcId)
        }
    }

    public func listSubnets(profile: String, region: String, vpcId: String) async throws -> [AWSSubnet] {
        struct Resp: Decodable {
            struct RawSubnet: Decodable {
                let SubnetId: String
                let VpcId: String
                let CidrBlock: String?
                let AvailabilityZone: String?
                let MapPublicIpOnLaunch: Bool?
                let AvailableIpAddressCount: Int?
                let Tags: [RawTag]?
            }
            let Subnets: [RawSubnet]
        }

        async let subnetsDataTask = runAWSJSON(
            profile: profile,
            region: region,
            args: [
                "ec2", "describe-subnets",
                "--filters", "Name=vpc-id,Values=\(vpcId)",
                "--query", "{Subnets: Subnets[].{SubnetId:SubnetId,VpcId:VpcId,CidrBlock:CidrBlock,AvailabilityZone:AvailabilityZone,MapPublicIpOnLaunch:MapPublicIpOnLaunch,AvailableIpAddressCount:AvailableIpAddressCount,Tags:Tags}}"
            ],
            timeout: 60
        )
        async let igwMapTask = fetchSubnetIGWEligibility(profile: profile, region: region, vpcId: vpcId)

        let data = try await subnetsDataTask
        let igwInfo = await igwMapTask
        let decoded = try JSONDecoder().decode(Resp.self, from: data)
        return decoded.Subnets.map { s in
            let tags = Self.tagsDictionary(s.Tags)
            let hasIGW: Bool? = {
                guard let igwInfo else { return nil }
                return igwInfo.explicitSubnetIGW[s.SubnetId] ?? igwInfo.mainRouteTableHasIGW
            }()
            return AWSSubnet(
                subnetId: s.SubnetId,
                vpcId: s.VpcId,
                name: tags["Name"],
                cidrBlock: s.CidrBlock ?? "",
                availabilityZone: s.AvailabilityZone ?? "",
                mapPublicIpOnLaunch: s.MapPublicIpOnLaunch ?? false,
                availableIpAddressCount: s.AvailableIpAddressCount ?? 0,
                region: region,
                hasInternetGatewayRoute: hasIGW
            )
        }.sorted { lhs, rhs in
            if lhs.isLocalOrWavelengthZone != rhs.isLocalOrWavelengthZone {
                return !lhs.isLocalOrWavelengthZone && rhs.isLocalOrWavelengthZone
            }
            if lhs.isConfirmedPrivateNoIGW != rhs.isConfirmedPrivateNoIGW {
                return !lhs.isConfirmedPrivateNoIGW && rhs.isConfirmedPrivateNoIGW
            }
            if lhs.mapPublicIpOnLaunch != rhs.mapPublicIpOnLaunch {
                return lhs.mapPublicIpOnLaunch && !rhs.mapPublicIpOnLaunch
            }
            return lhs.availabilityZone < rhs.availabilityZone
        }
    }

    private struct VPCRouteIGWInfo: Sendable {
        let mainRouteTableHasIGW: Bool
        let explicitSubnetIGW: [String: Bool]
    }

    private func fetchSubnetIGWEligibility(profile: String, region: String, vpcId: String) async -> VPCRouteIGWInfo? {
        struct RTResp: Decodable {
            struct Assoc: Decodable {
                let Main: Bool?
                let SubnetId: String?
            }
            struct RouteItem: Decodable {
                let DestinationCidrBlock: String?
                let GatewayId: String?
            }
            struct RT: Decodable {
                let Associations: [Assoc]?
                let Routes: [RouteItem]?
            }
            let RouteTables: [RT]?
        }
        guard let data = try? await runAWSJSON(
            profile: profile,
            region: region,
            args: [
                "ec2", "describe-route-tables",
                "--filters", "Name=vpc-id,Values=\(vpcId)",
                "--query", "{RouteTables: RouteTables[].{Associations:Associations[].{Main:Main,SubnetId:SubnetId},Routes:Routes[].{DestinationCidrBlock:DestinationCidrBlock,GatewayId:GatewayId}}}"
            ],
            timeout: 30
        ),
        let decoded = try? JSONDecoder().decode(RTResp.self, from: data),
        let tables = decoded.RouteTables,
        !tables.isEmpty
        else {
            return nil
        }

        var mainHasIGW = false
        var subnetMap: [String: Bool] = [:]
        for rt in tables {
            let hasIGW = (rt.Routes ?? []).contains { r in
                r.DestinationCidrBlock == "0.0.0.0/0" && (r.GatewayId ?? "").lowercased().hasPrefix("igw-")
            }
            for assoc in rt.Associations ?? [] {
                if assoc.Main == true {
                    mainHasIGW = hasIGW
                }
                if let subId = assoc.SubnetId, !subId.isEmpty {
                    subnetMap[subId] = hasIGW
                }
            }
        }
        return VPCRouteIGWInfo(mainRouteTableHasIGW: mainHasIGW, explicitSubnetIGW: subnetMap)
    }

    public func listSecurityGroups(
        profile: String,
        region: String,
        vpcId: String,
        callerPublicIP: String? = nil
    ) async throws -> [AWSSecurityGroup] {
        struct Resp: Decodable {
            struct IpRangeItem: Decodable {
                let CidrIp: String?
            }
            struct IpPerm: Decodable {
                let IpProtocol: String?
                let FromPort: Int?
                let ToPort: Int?
                let IpRanges: [IpRangeItem]?
            }
            struct RawSG: Decodable {
                let GroupId: String
                let GroupName: String?
                let Description: String?
                let VpcId: String?
                let IpPermissions: [IpPerm]?
            }
            let SecurityGroups: [RawSG]
        }
        let data = try await runAWSJSON(
            profile: profile,
            region: region,
            args: [
                "ec2", "describe-security-groups",
                "--filters", "Name=vpc-id,Values=\(vpcId)",
                "--query", "{SecurityGroups: SecurityGroups[].{GroupId:GroupId,GroupName:GroupName,Description:Description,VpcId:VpcId,IpPermissions:IpPermissions[].{IpProtocol:IpProtocol,FromPort:FromPort,ToPort:ToPort,IpRanges:IpRanges[].{CidrIp:CidrIp}}}}"
            ],
            timeout: 90
        )
        let decoded = try JSONDecoder().decode(Resp.self, from: data)
        return decoded.SecurityGroups.map { sg in
            let perms = sg.IpPermissions ?? []

            func externalCIDRs(forPort target: Int) -> [String] {
                var cidrs: [String] = []
                for p in perms {
                    let portMatches: Bool = {
                        if p.IpProtocol == "-1" { return true }
                        guard p.IpProtocol?.lowercased() == "tcp",
                              let from = p.FromPort,
                              let to = p.ToPort
                        else { return false }
                        return from <= target && target <= to
                    }()
                    guard portMatches else { continue }
                    for range in p.IpRanges ?? [] {
                        if let cidr = range.CidrIp?.trimmingCharacters(in: .whitespacesAndNewlines), !cidr.isEmpty {
                            cidrs.append(cidr)
                        }
                    }
                }
                return cidrs
            }

            let sshCIDRs = externalCIDRs(forPort: 22)
            let omCIDRs = externalCIDRs(forPort: 8080)

            let sshOpen: Bool
            let omOpen: Bool
            if let callerIP = callerPublicIP, IPv4CIDRMatcher.parseIPv4(callerIP) != nil {
                sshOpen = sshCIDRs.contains { IPv4CIDRMatcher.contains(cidr: $0, ip: callerIP) }
                omOpen = omCIDRs.contains { IPv4CIDRMatcher.contains(cidr: $0, ip: callerIP) }
            } else {
                sshOpen = !sshCIDRs.isEmpty
                omOpen = !omCIDRs.isEmpty
            }

            let summary: String = {
                var badges: [String] = []
                if sshOpen { badges.append("SSH:22") }
                if omOpen { badges.append("OM:8080") }
                if !badges.isEmpty {
                    let suffix = callerPublicIP != nil ? " (matches your IP)" : ""
                    return "Allows " + badges.joined(separator: ", ") + suffix
                }
                if !sshCIDRs.isEmpty, let callerIP = callerPublicIP {
                    return "SSH:22 locked to \(sshCIDRs[0]) (not \(callerIP))"
                }
                return "No external :22/:8080 inbound"
            }()

            return AWSSecurityGroup(
                groupId: sg.GroupId,
                groupName: sg.GroupName ?? sg.GroupId,
                description: sg.Description ?? "",
                vpcId: sg.VpcId,
                allowsSSH: sshOpen,
                allowsOMHTTP: omOpen,
                openPortsSummary: summary
            )
        }.sorted { lhs, rhs in
            if (lhs.allowsSSH && lhs.allowsOMHTTP) != (rhs.allowsSSH && rhs.allowsOMHTTP) {
                return lhs.allowsSSH && lhs.allowsOMHTTP
            }
            if lhs.allowsSSH != rhs.allowsSSH {
                return lhs.allowsSSH && !rhs.allowsSSH
            }
            return lhs.groupName.localizedCaseInsensitiveCompare(rhs.groupName) == .orderedAscending
        }
    }

    public func listAmazonLinux2023AMIs(profile: String, region: String) async throws -> [AWSAMI] {
        struct Resp: Decodable {
            struct RawImage: Decodable {
                let ImageId: String
                let Name: String?
                let Description: String?
                let CreationDate: String?
                let Architecture: String?
                let RootDeviceName: String?
            }
            let Images: [RawImage]
        }
        let data = try await runAWSJSON(
            profile: profile,
            region: region,
            args: [
                "ec2", "describe-images",
                "--owners", "amazon",
                "--filters",
                "Name=name,Values=al2023-ami-2023.*-kernel-*-x86_64",
                "Name=state,Values=available",
                "Name=architecture,Values=x86_64",
                "Name=image-type,Values=machine",
                "--query",
                "{Images: Images[].{ImageId:ImageId,Name:Name,Description:Description,CreationDate:CreationDate,Architecture:Architecture,RootDeviceName:RootDeviceName}}"
            ],
            timeout: 90
        )
        let decoded = try JSONDecoder().decode(Resp.self, from: data)
        let filtered = decoded.Images.filter { img in
            let lower = (img.Name ?? "").lowercased()
            return !lower.contains("minimal") && !lower.contains("ecs") && !lower.contains("eks")
        }
        let source = filtered.isEmpty ? decoded.Images : filtered
        return source
            .sorted { ($0.CreationDate ?? "") > ($1.CreationDate ?? "") }
            .prefix(15)
            .map { img in
                AWSAMI(
                    imageId: img.ImageId,
                    name: img.Name ?? img.ImageId,
                    description: img.Description ?? "Amazon Linux 2023 x86_64",
                    creationDate: img.CreationDate ?? "",
                    architecture: img.Architecture ?? "x86_64",
                    rootDeviceName: img.RootDeviceName ?? "/dev/xvda"
                )
            }
    }

    public func lookupAMI(profile: String, region: String, imageId: String) async throws -> AWSAMI {
        struct Resp: Decodable {
            struct RawImage: Decodable {
                let ImageId: String
                let Name: String?
                let Description: String?
                let CreationDate: String?
                let Architecture: String?
                let RootDeviceName: String?
            }
            let Images: [RawImage]
        }
        let data = try await runAWSJSON(
            profile: profile,
            region: region,
            args: ["ec2", "describe-images", "--image-ids", imageId]
        )
        let decoded = try JSONDecoder().decode(Resp.self, from: data)
        guard let img = decoded.Images.first else {
            throw AWSServiceError.cliError("AMI '\(imageId)' was not found in region \(region).")
        }
        return AWSAMI(
            imageId: img.ImageId,
            name: img.Name ?? img.ImageId,
            description: img.Description ?? "",
            creationDate: img.CreationDate ?? "",
            architecture: img.Architecture ?? "x86_64",
            rootDeviceName: img.RootDeviceName ?? "/dev/xvda"
        )
    }

    public func listKeyPairs(profile: String, region: String) async throws -> [AWSKeyPairInfo] {
        struct Resp: Decodable {
            struct RawKP: Decodable {
                let KeyName: String?
                let KeyPairId: String?
                let KeyFingerprint: String?
                let KeyType: String?
            }
            let KeyPairs: [RawKP]
        }
        let data = try await runAWSJSON(
            profile: profile,
            region: region,
            args: [
                "ec2", "describe-key-pairs",
                "--query", "{KeyPairs: KeyPairs[].{KeyName:KeyName,KeyPairId:KeyPairId,KeyFingerprint:KeyFingerprint,KeyType:KeyType}}"
            ],
            timeout: 60
        )
        let decoded = try JSONDecoder().decode(Resp.self, from: data)
        return decoded.KeyPairs.compactMap { kp in
            guard let name = kp.KeyName, !name.isEmpty else { return nil }
            return AWSKeyPairInfo(
                keyName: name,
                keyPairId: kp.KeyPairId,
                keyFingerprint: kp.KeyFingerprint,
                keyType: kp.KeyType
            )
        }.sorted { lhs, rhs in
            if lhs.keyName == "gen" { return true }
            if rhs.keyName == "gen" { return false }
            return lhs.keyName.localizedCaseInsensitiveCompare(rhs.keyName) == .orderedAscending
        }
    }

    public func detectCallerPublicIPv4() async throws -> String {
        if let provider = publicIPProvider {
            let ip = try await provider()
            cacheLock.withLock { cachedCallerIP = (ip, Date()) }
            return ip
        }
        let ip = try await Self.liveCheckIPFetch()
        cacheLock.withLock { cachedCallerIP = (ip, Date()) }
        return ip
    }

    public func createRestrictedSecurityGroup(
        profile: String,
        region: String,
        vpcId: String,
        groupName: String,
        allowedCIDR: String,
        allowPort8080: Bool,
        ownerTag: String,
        keepUntil: String
    ) async throws -> String {
        struct CreateResp: Decodable { let GroupId: String }
        let tagSpec = Self.formatTagSpecification(
            resourceType: "security-group",
            tags: ["Name": groupName, "owner": ownerTag, "keep_until": keepUntil]
        )
        let createData = try await runAWSJSON(
            profile: profile,
            region: region,
            args: [
                "ec2", "create-security-group",
                "--group-name", groupName,
                "--description", "Ops Manager Launcher restricted access (\(allowedCIDR))",
                "--vpc-id", vpcId,
                "--tag-specifications", tagSpec
            ]
        )
        let groupId = try JSONDecoder().decode(CreateResp.self, from: createData).GroupId

        _ = try await runAWSJSON(
            profile: profile,
            region: region,
            args: [
                "ec2", "authorize-security-group-ingress",
                "--group-id", groupId,
                "--protocol", "tcp",
                "--port", "22",
                "--cidr", allowedCIDR
            ]
        )
        if allowPort8080 {
            _ = try await runAWSJSON(
                profile: profile,
                region: region,
                args: [
                    "ec2", "authorize-security-group-ingress",
                    "--group-id", groupId,
                    "--protocol", "tcp",
                    "--port", "8080",
                    "--cidr", allowedCIDR
                ]
            )
        }
        let vpcKey = vpcCacheKey(profile: profile, region: region, vpcId: vpcId)
        cacheLock.withLock {
            _ = vpcCache.removeValue(forKey: vpcKey)
        }
        return groupId
    }

    public func authorizeIngressForInstance(
        profile: String,
        region: String,
        instanceId: String,
        allowedCIDR: String,
        allowPort8080: Bool
    ) async throws -> String {
        struct SGQueryResp: Decodable {
            struct SGItem: Decodable { let GroupId: String }
            struct InstItem: Decodable { let SecurityGroups: [SGItem]? }
            struct ResItem: Decodable { let Instances: [InstItem]? }
            let Reservations: [ResItem]?
        }

        let descData = try await runAWSJSON(
            profile: profile,
            region: region,
            args: [
                "ec2", "describe-instances",
                "--instance-ids", instanceId,
                "--query", "{Reservations: Reservations[].{Instances: Instances[].{SecurityGroups: SecurityGroups[].{GroupId:GroupId}}}}"
            ]
        )
        let decoded = try JSONDecoder().decode(SGQueryResp.self, from: descData)
        guard let groupId = decoded.Reservations?.first?.Instances?.first?.SecurityGroups?.first?.GroupId,
              !groupId.isEmpty
        else {
            throw AWSServiceError.cliError("Could not find an attached Security Group on instance \(instanceId).")
        }

        try await authorizeIngressRuleIdempotent(
            profile: profile,
            region: region,
            groupId: groupId,
            port: 22,
            allowedCIDR: allowedCIDR
        )
        if allowPort8080 {
            try await authorizeIngressRuleIdempotent(
                profile: profile,
                region: region,
                groupId: groupId,
                port: 8080,
                allowedCIDR: allowedCIDR
            )
        }
        return groupId
    }

    private func authorizeIngressRuleIdempotent(
        profile: String,
        region: String,
        groupId: String,
        port: Int,
        allowedCIDR: String
    ) async throws {
        do {
            _ = try await runAWSJSON(
                profile: profile,
                region: region,
                args: [
                    "ec2", "authorize-security-group-ingress",
                    "--group-id", groupId,
                    "--protocol", "tcp",
                    "--port", String(port),
                    "--cidr", allowedCIDR
                ]
            )
        } catch {
            if error.localizedDescription.lowercased().contains("invalidpermission.duplicate") {
                return
            }
            throw error
        }
    }

    // MARK: - Live AWS Price List Estimation

    public func estimateCost(
        profile: String,
        region: String,
        instanceType: String,
        storageGiB: Int,
        volumeType: EBSVolumeType = .gp3,
        associatePublicIP: Bool
    ) async -> AWSCostEstimate {
        async let computeOutcome: Result<Double?, Error> = {
            do {
                let computeData = try await self.runAWSJSON(
                    profile: profile,
                    region: "us-east-1",
                    args: [
                        "pricing", "get-products",
                        "--service-code", "AmazonEC2",
                        "--max-results", "5",
                        "--filters",
                        "Type=TERM_MATCH,Field=regionCode,Value=\(region)",
                        "Type=TERM_MATCH,Field=instanceType,Value=\(instanceType)",
                        "Type=TERM_MATCH,Field=operatingSystem,Value=Linux",
                        "Type=TERM_MATCH,Field=tenancy,Value=Shared",
                        "Type=TERM_MATCH,Field=preInstalledSw,Value=NA",
                        "Type=TERM_MATCH,Field=capacitystatus,Value=Used"
                    ],
                    timeout: 25
                )
                return .success(Self.extractFirstUSDPriceFromPricingJSON(computeData))
            } catch {
                return .failure(error)
            }
        }()

        async let ebsOutcome: Result<Double?, Error> = {
            do {
                let ebsData = try await self.runAWSJSON(
                    profile: profile,
                    region: "us-east-1",
                    args: [
                        "pricing", "get-products",
                        "--service-code", "AmazonEC2",
                        "--max-results", "5",
                        "--filters",
                        "Type=TERM_MATCH,Field=regionCode,Value=\(region)",
                        "Type=TERM_MATCH,Field=productFamily,Value=Storage",
                        "Type=TERM_MATCH,Field=volumeApiName,Value=\(volumeType.rawValue)"
                    ],
                    timeout: 25
                )
                return .success(Self.extractFirstUSDPriceFromPricingJSON(ebsData))
            } catch {
                return .failure(error)
            }
        }()

        let (computeRes, ebsRes) = await (computeOutcome, ebsOutcome)
        var notes: [String] = []
        var computeRate: Double?
        var ebsRate: Double?

        switch computeRes {
        case .success(let rate):
            computeRate = rate
        case .failure(let error):
            notes.append("Live EC2 compute pricing lookup unavailable (\(error.localizedDescription)).")
        }

        switch ebsRes {
        case .success(let rate):
            ebsRate = rate
        case .failure:
            notes.append("Live EBS \(volumeType.rawValue) pricing lookup unavailable; check IAM pricing:GetProducts permission.")
        }

        if associatePublicIP {
            notes.append("Includes AWS Public IPv4 charge ($0.005/hr while allocated).")
        }

        let source = (computeRate != nil)
            ? "AWS Price List API (On-Demand Linux, \(region))"
            : "AWS Price List API unavailable for current role"

        return AWSCostEstimate(
            region: region,
            instanceType: instanceType,
            storageGiB: storageGiB,
            volumeType: volumeType,
            includesPublicIPv4: associatePublicIP,
            computeHourlyUSD: computeRate,
            ebsGP3PerGBMonthUSD: ebsRate,
            pricingSource: source,
            notes: notes
        )
    }

    public static func extractFirstUSDPriceFromPricingJSON(_ data: Data) -> Double? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let priceList = root["PriceList"] as? [Any]
        else {
            return nil
        }

        for item in priceList {
            let itemObj: [String: Any]?
            if let str = item as? String, let d = str.data(using: .utf8) {
                itemObj = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
            } else {
                itemObj = item as? [String: Any]
            }
            guard let terms = itemObj?["terms"] as? [String: Any],
                  let onDemand = terms["OnDemand"] as? [String: Any]
            else { continue }

            for (_, offerVal) in onDemand {
                guard let offer = offerVal as? [String: Any],
                      let dimensions = offer["priceDimensions"] as? [String: Any]
                else { continue }
                for (_, dimVal) in dimensions {
                    guard let dim = dimVal as? [String: Any],
                          let pricePerUnit = dim["pricePerUnit"] as? [String: Any],
                          let usdStr = pricePerUnit["USD"] as? String,
                          let usd = Double(usdStr),
                          usd > 0
                    else { continue }
                    return usd
                }
            }
        }
        return nil
    }

    // MARK: - Instance Inventory & 3-Tier Ownership Resolution

    public func listOwnedInstances(
        profile: String,
        region: String,
        ownerIdentifiers: [String],
        includeCloudTrailFallback: Bool,
        localInstanceIDs: Set<String>
    ) async throws -> [OwnedEC2Instance] {
        let data = try await runAWSJSON(
            profile: profile,
            region: region,
            args: [
                "ec2", "describe-instances",
                "--filters", "Name=instance-state-name,Values=pending,running,stopping,stopped,shutting-down",
                "--query",
                "{Reservations: Reservations[].{Instances: Instances[].{InstanceId:InstanceId,InstanceType:InstanceType,State:State,Placement:Placement,PublicIpAddress:PublicIpAddress,PublicDnsName:PublicDnsName,PrivateIpAddress:PrivateIpAddress,KeyName:KeyName,LaunchTime:LaunchTime,Tags:Tags}}}"
            ],
            timeout: 90
        )

        var cloudTrailCreators: [String: String] = [:]
        if includeCloudTrailFallback {
            cloudTrailCreators = (try? await fetchCloudTrailInstanceCreators(profile: profile, region: region)) ?? [:]
        }

        return try Self.resolveOwnedInstances(
            describeInstancesJSON: data,
            region: region,
            ownerIdentifiers: ownerIdentifiers,
            cloudTrailInstanceCreators: cloudTrailCreators,
            localInstanceIDs: localInstanceIDs
        )
    }

    public static func resolveOwnedInstances(
        describeInstancesJSON: Data,
        region: String,
        ownerIdentifiers: [String],
        cloudTrailInstanceCreators: [String: String],
        localInstanceIDs: Set<String>
    ) throws -> [OwnedEC2Instance] {
        struct Resp: Decodable {
            struct Placement: Decodable { let AvailabilityZone: String? }
            struct StateObj: Decodable { let Name: String }
            struct RawInstance: Decodable {
                let InstanceId: String
                let InstanceType: String?
                let State: StateObj
                let Placement: Placement?
                let PublicIpAddress: String?
                let PublicDnsName: String?
                let PrivateIpAddress: String?
                let KeyName: String?
                let LaunchTime: String?
                let Tags: [RawTag]?
            }
            struct Reservation: Decodable {
                let Instances: [RawInstance]
            }
            let Reservations: [Reservation]
        }

        let decoded = try JSONDecoder().decode(Resp.self, from: describeInstancesJSON)
        let normalizedOwners = Set(
            ownerIdentifiers
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fallbackISO = ISO8601DateFormatter()

        var results: [OwnedEC2Instance] = []

        for res in decoded.Reservations {
            for inst in res.Instances {
                let tags = tagsDictionary(inst.Tags)
                let ownerTagEntry = inst.Tags?.first { tag in
                    let k = tag.Key.lowercased()
                    return k == "owner" || k == "created-by" || k == "created_by"
                }

                var matchedSource: OwnershipSource?
                if let entry = ownerTagEntry {
                    let valLower = entry.Value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let valPrefix = valLower.split(separator: "@").first.map(String.init) ?? valLower
                    if normalizedOwners.contains(valLower) || normalizedOwners.contains(valPrefix) {
                        matchedSource = .ownerTag(key: entry.Key, value: entry.Value)
                    } else {
                        // Explicitly tagged with someone else's owner tag -> not owned by this user
                        continue
                    }
                } else if let creator = cloudTrailInstanceCreators[inst.InstanceId] {
                    let creatorLower = creator.lowercased()
                    let creatorPrefix = creatorLower.split(separator: "@").first.map(String.init) ?? creatorLower
                    if normalizedOwners.contains(creatorLower) || normalizedOwners.contains(creatorPrefix) {
                        matchedSource = .cloudTrailRunInstances(username: creator)
                    }
                } else if localInstanceIDs.contains(inst.InstanceId) {
                    matchedSource = .localLaunchRegistry
                }

                guard let ownershipSource = matchedSource else { continue }

                let keepUntil = tags["keep_until"] ?? tags["expire-on"] ?? tags["expire_on"]
                let omVer = tags["om-launcher:om-version"] ?? tags["ops-manager:version"] ?? tags["om_version"]
                let omBuild = tags["om-launcher:om-build"]
                let appDBVer = tags["om-launcher:appdb-version"]
                let connMode = tags["om-launcher:connection-mode"].flatMap(OMConnectionMode.init(rawValue:)) ?? .directPublicIP
                let sshUser = tags["om-launcher:ssh-user"] ?? "ec2-user"
                let launchDate = inst.LaunchTime.flatMap { isoFormatter.date(from: $0) ?? fallbackISO.date(from: $0) }

                results.append(
                    OwnedEC2Instance(
                        instanceId: inst.InstanceId,
                        name: tags["Name"] ?? inst.InstanceId,
                        state: EC2InstanceState(rawAWSState: inst.State.Name),
                        instanceType: inst.InstanceType ?? "unknown",
                        region: region,
                        availabilityZone: inst.Placement?.AvailabilityZone,
                        publicIPv4: inst.PublicIpAddress,
                        publicDNS: inst.PublicDnsName,
                        privateIPv4: inst.PrivateIpAddress,
                        keyName: inst.KeyName,
                        sshUser: sshUser,
                        launchTime: launchDate,
                        ownerTagValue: ownerTagEntry?.Value,
                        keepUntilTagValue: keepUntil,
                        omVersion: omVer,
                        omBuildVersion: omBuild,
                        appDBVersion: appDBVer,
                        connectionMode: connMode,
                        ownershipSource: ownershipSource,
                        tags: tags
                    )
                )
            }
        }

        return results.sorted { lhs, rhs in
            if (lhs.state == .running) != (rhs.state == .running) {
                return lhs.state == .running
            }
            return (lhs.launchTime ?? .distantPast) > (rhs.launchTime ?? .distantPast)
        }
    }

    private func fetchCloudTrailInstanceCreators(profile: String, region: String) async throws -> [String: String] {
        struct CTResp: Decodable {
            struct CTResource: Decodable {
                let ResourceType: String?
                let ResourceName: String?
            }
            struct CTEvent: Decodable {
                let Username: String?
                let Resources: [CTResource]?
            }
            let Events: [CTEvent]?
        }
        let data = try await runAWSJSON(
            profile: profile,
            region: region,
            args: [
                "cloudtrail", "lookup-events",
                "--lookup-attributes", "AttributeKey=EventName,AttributeValue=RunInstances",
                "--max-results", "50"
            ],
            timeout: 20
        )
        let decoded = try JSONDecoder().decode(CTResp.self, from: data)
        var map: [String: String] = [:]
        for ev in decoded.Events ?? [] {
            guard let user = ev.Username, !user.isEmpty else { continue }
            for res in ev.Resources ?? [] {
                if let name = res.ResourceName, name.hasPrefix("i-") {
                    map[name] = user
                }
            }
        }
        return map
    }

    // MARK: - Provisioning & Lifecycle Mutations

    public func provisionInstance(
        config: ProvisionConfiguration,
        onFallbackNotice: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        struct RunResp: Decodable {
            struct Inst: Decodable { let InstanceId: String }
            let Instances: [Inst]
        }

        func makeBlockDeviceJSON(volumeType: EBSVolumeType) -> String {
            let payload: [[String: Any]] = [[
                "DeviceName": config.ami.rootDeviceName,
                "Ebs": [
                    "VolumeSize": config.storageGiB,
                    "VolumeType": volumeType.rawValue,
                    "DeleteOnTermination": true,
                    "Encrypted": true
                ]
            ]]
            let data = try! JSONSerialization.data(withJSONObject: payload)
            return String(data: data, encoding: .utf8)!
        }

        let netInterfaceJSON: String = {
            let payload: [[String: Any]] = [[
                "DeviceIndex": 0,
                "SubnetId": config.subnetId,
                "Groups": config.securityGroupIds,
                "AssociatePublicIpAddress": config.associatePublicIP
            ]]
            let data = try! JSONSerialization.data(withJSONObject: payload)
            return String(data: data, encoding: .utf8)!
        }()

        let tags = config.resourceTags
        let instanceTagSpec = Self.formatTagSpecification(resourceType: "instance", tags: tags)
        let volumeTagSpec = Self.formatTagSpecification(resourceType: "volume", tags: tags)
        let eniTagSpec = Self.formatTagSpecification(resourceType: "network-interface", tags: tags)

        func makeArgs(volumeType: EBSVolumeType) -> [String] {
            [
                "ec2", "run-instances",
                "--image-id", config.ami.imageId,
                "--instance-type", config.instanceType,
                "--key-name", config.keyPairName,
                "--count", "1",
                "--block-device-mappings", makeBlockDeviceJSON(volumeType: volumeType),
                "--network-interfaces", netInterfaceJSON,
                "--tag-specifications", instanceTagSpec, volumeTagSpec, eniTagSpec
            ]
        }

        let data: Data
        do {
            data = try await runAWSJSON(
                profile: config.profileName,
                region: config.region,
                args: makeArgs(volumeType: config.volumeType),
                timeout: 45
            )
        } catch {
            let msg = error.localizedDescription
            if config.volumeType == .gp3 && Self.isVolumeTypeNotAvailableInZoneError(msg) {
                onFallbackNotice?(
                    "EBS volume type 'gp3' is not supported in the selected Availability Zone; automatically retrying launch with 'gp2'..."
                )
                do {
                    data = try await runAWSJSON(
                        profile: config.profileName,
                        region: config.region,
                        args: makeArgs(volumeType: .gp2),
                        timeout: 45
                    )
                } catch {
                    throw Self.enrichZoneCompatibilityError(error, region: config.region, instanceType: config.instanceType)
                }
            } else {
                throw Self.enrichZoneCompatibilityError(error, region: config.region, instanceType: config.instanceType)
            }
        }

        let decoded = try JSONDecoder().decode(RunResp.self, from: data)
        guard let instanceId = decoded.Instances.first?.InstanceId else {
            throw AWSServiceError.unexpectedResponse("RunInstances returned no InstanceId.")
        }
        return instanceId
    }

    public static func isVolumeTypeNotAvailableInZoneError(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("volumetypenotavailableinzone")
            || (lower.contains("gp3") && lower.contains("not supported in this zone"))
    }

    private static func enrichZoneCompatibilityError(
        _ error: Error,
        region: String,
        instanceType: String
    ) -> Error {
        let msg = error.localizedDescription
        let lower = msg.lowercased()
        if lower.contains("unsupported") && lower.contains("availability zone") && lower.contains("instance type") {
            return AWSServiceError.cliError(
                "\(msg) Tip: If you selected an AWS Local/Wavelength Zone subnet, choose a standard AZ subnet (e.g. \(region)a / \(region)b) or pick an instance type offered in that zone."
            )
        }
        return error
    }

    public func waitForInstanceRunning(
        profile: String,
        region: String,
        instanceId: String,
        ownerIdentifiers: [String],
        requirePublicIP: Bool = false,
        maxPolls: Int = 80,
        pollIntervalNanoseconds: UInt64 = 1_500_000_000
    ) async throws -> OwnedEC2Instance {
        var lastSeen: OwnedEC2Instance?
        let totalPolls = max(2, maxPolls)

        for attempt in 1...totalPolls {
            do {
                let data = try await runAWSJSON(
                    profile: profile,
                    region: region,
                    args: [
                        "ec2", "describe-instances",
                        "--instance-ids", instanceId,
                        "--query",
                        "{Reservations: Reservations[].{Instances: Instances[].{InstanceId:InstanceId,InstanceType:InstanceType,State:State,Placement:Placement,PublicIpAddress:PublicIpAddress,PublicDnsName:PublicDnsName,PrivateIpAddress:PrivateIpAddress,KeyName:KeyName,LaunchTime:LaunchTime,Tags:Tags}}}"
                    ],
                    timeout: 25
                )
                let resolved = try Self.resolveOwnedInstances(
                    describeInstancesJSON: data,
                    region: region,
                    ownerIdentifiers: ownerIdentifiers,
                    cloudTrailInstanceCreators: [:],
                    localInstanceIDs: [instanceId]
                )
                if let inst = resolved.first {
                    lastSeen = inst
                    if inst.state == .terminated || inst.state == .shuttingDown {
                        throw AWSServiceError.cliError("Instance \(instanceId) entered \(inst.state.rawValue) state unexpectedly.")
                    }
                    if inst.state == .running {
                        if let pub = inst.publicIPv4, !pub.isEmpty {
                            return inst
                        }
                        if !requirePublicIP, let priv = inst.privateIPv4, !priv.isEmpty {
                            return inst
                        }
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Immediately after RunInstances, EC2 control plane may briefly return InvalidInstanceID.NotFound.
                if attempt > 6 || !error.localizedDescription.lowercased().contains("notfound") {
                    throw error
                }
            }

            if attempt < totalPolls {
                let sleepNs = attempt <= 15 ? pollIntervalNanoseconds : (pollIntervalNanoseconds * 5) / 3
                try await Task.sleep(nanoseconds: sleepNs)
            }
        }

        if let lastSeen, lastSeen.state == .running, (lastSeen.publicIPv4 != nil || lastSeen.privateIPv4 != nil) {
            return lastSeen
        }

        throw AWSServiceError.cliError("Instance \(instanceId) entered running state, but no IPv4 address was reported.")
    }

    public func startInstance(profile: String, region: String, instanceId: String) async throws {
        _ = try await runAWSJSON(
            profile: profile,
            region: region,
            args: ["ec2", "start-instances", "--instance-ids", instanceId]
        )
    }

    public func stopInstance(profile: String, region: String, instanceId: String) async throws {
        try await stopInstances(profile: profile, region: region, instanceIds: [instanceId])
    }

    public func stopInstances(profile: String, region: String, instanceIds: [String]) async throws {
        guard !instanceIds.isEmpty else { return }
        _ = try await runAWSJSON(
            profile: profile,
            region: region,
            args: ["ec2", "stop-instances", "--instance-ids"] + instanceIds
        )
    }

    public func rebootInstance(profile: String, region: String, instanceId: String) async throws {
        _ = try await runAWSRaw(
            profile: profile,
            region: region,
            args: ["ec2", "reboot-instances", "--instance-ids", instanceId]
        )
    }

    public func terminateInstance(profile: String, region: String, instanceId: String) async throws {
        try await terminateInstances(profile: profile, region: region, instanceIds: [instanceId])
    }

    public func terminateInstances(profile: String, region: String, instanceIds: [String]) async throws {
        guard !instanceIds.isEmpty else { return }
        _ = try await runAWSJSON(
            profile: profile,
            region: region,
            args: ["ec2", "terminate-instances", "--instance-ids"] + instanceIds
        )
    }

    public func updateInstanceTags(
        profile: String,
        region: String,
        instanceId: String,
        tags: [String: String]
    ) async throws {
        guard !tags.isEmpty else { return }
        var tagArgs: [String] = []
        for (k, v) in tags.sorted(by: { $0.key < $1.key }) {
            tagArgs.append("Key=\(k),Value=\(v)")
        }
        _ = try await runAWSRaw(
            profile: profile,
            region: region,
            args: ["ec2", "create-tags", "--resources", instanceId, "--tags"] + tagArgs
        )
    }

    // MARK: - Helpers

    private struct RawTag: Decodable {
        let Key: String
        let Value: String
    }

    private static func tagsDictionary(_ raw: [RawTag]?) -> [String: String] {
        var dict: [String: String] = [:]
        for t in raw ?? [] {
            dict[t.Key] = t.Value
        }
        return dict
    }

    public static func formatTagSpecification(resourceType: String, tags: [String: String]) -> String {
        let tagList = tags.sorted(by: { $0.key < $1.key }).map { ["Key": $0.key, "Value": $0.value] }
        let obj: [String: Any] = [
            "ResourceType": resourceType,
            "Tags": tagList
        ]
        let data = try! JSONSerialization.data(withJSONObject: obj)
        return String(data: data, encoding: .utf8)!
    }

    private func runAWSJSON(
        profile: String,
        region: String?,
        args: [String],
        timeout: TimeInterval = 30
    ) async throws -> Data {
        let stdout = try await runAWSRaw(profile: profile, region: region, args: args + ["--output", "json"], timeout: timeout)
        guard let data = stdout.data(using: .utf8) else {
            throw AWSServiceError.unexpectedResponse("Non-UTF8 output from aws CLI.")
        }
        return data
    }

    private func runAWSRaw(
        profile: String,
        region: String?,
        args: [String],
        timeout: TimeInterval = 30
    ) async throws -> String {
        var fullArgs = args + ["--no-cli-pager"]
        if !profile.isEmpty {
            fullArgs += ["--profile", profile]
        }
        if let region, !region.isEmpty {
            fullArgs += ["--region", region]
        }

        let opParts = args.prefix(2)
        let opSummary: String = {
            let sub = opParts.isEmpty ? "aws" : "aws " + opParts.joined(separator: " ")
            if let region, !region.isEmpty {
                return "\(sub) (\(region))"
            }
            return sub
        }()

        let res: CommandResult
        do {
            res = try await runner.run(executable: "aws", arguments: fullArgs, timeout: timeout)
        } catch CommandError.timedOut(_, let seconds) {
            throw CommandError.timedOut(command: opSummary, seconds: seconds)
        }
        guard res.isSuccess else {
            let errText = res.stderr.isEmpty ? res.stdout : res.stderr
            let lower = errText.lowercased()
            if lower.contains("sso") && (lower.contains("expired") || lower.contains("login") || lower.contains("token")) {
                throw AWSServiceError.ssoSessionExpired(profile: profile, details: errText)
            }
            throw AWSServiceError.cliError(errText)
        }
        return res.stdout
    }
}
