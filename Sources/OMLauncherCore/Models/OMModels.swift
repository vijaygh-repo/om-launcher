import Foundation

public enum OMMajorVersion: Int, CaseIterable, Identifiable, Codable, Sendable {
    case v9 = 9
    case v8 = 8
    case v7 = 7

    public var id: Int { rawValue }

    public var displayName: String {
        "Ops Manager \(rawValue)"
    }

    public var shortLabel: String {
        "\(rawValue).x"
    }

    public var recommendedAppDBSeries: String {
        switch self {
        case .v9, .v8:
            return "8.0"
        case .v7:
            return "7.0"
        }
    }

    public var supportedAppDBSeries: [String] {
        switch self {
        case .v9:
            return ["8.0"]
        case .v8:
            return ["8.0", "7.0"]
        case .v7:
            return ["7.0"]
        }
    }
}

public enum AppDBEdition: String, CaseIterable, Identifiable, Codable, Sendable {
    case community = "mongodb-org"
    case enterprise = "mongodb-enterprise"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .community:
            return "MongoDB Community (repo.mongodb.org)"
        case .enterprise:
            return "MongoDB Enterprise (repo.mongodb.com)"
        }
    }

    public func yumBaseURL(series: String) -> String {
        switch self {
        case .community:
            return "https://repo.mongodb.org/yum/amazon/2023/mongodb-org/\(series)/x86_64/"
        case .enterprise:
            return "https://repo.mongodb.com/yum/amazon/2023/mongodb-enterprise/\(series)/x86_64/"
        }
    }

    public func gpgKeyURL(series: String) -> String {
        "https://pgp.mongodb.com/server-\(series).asc"
    }

    public var serverPackageName: String {
        "\(rawValue)-server"
    }
}

public enum OMConnectionMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case directPublicIP = "direct_public_ip"
    case sshTunnel = "ssh_tunnel"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .directPublicIP:
            return "Direct via EC2 Public IP (:8080)"
        case .sshTunnel:
            return "SSH Tunnel via EC2 Public IP (localhost)"
        }
    }

    public var explanation: String {
        switch self {
        case .directPublicIP:
            return "Opens http://<EC2-Public-IP>:8080 directly. Requires TCP 8080 inbound on the Security Group."
        case .sshTunnel:
            return "Forwards a local port over SSH (TCP 22 only) to 127.0.0.1:8080 on the EC2 host."
        }
    }

    public func centralURL(publicHost: String, localPort: Int) -> String {
        switch self {
        case .directPublicIP:
            return "http://\(publicHost):8080"
        case .sshTunnel:
            return "http://localhost:\(localPort)"
        }
    }
}

public struct OMRelease: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let buildNumber: String
    public let releaseTimestamp: String?
    public let architecture: String
    public let rpmURL: URL
    public var isLatestInMajor: Bool

    public init(
        major: Int,
        minor: Int,
        patch: Int,
        buildNumber: String,
        releaseTimestamp: String?,
        architecture: String = "x86_64",
        rpmURL: URL,
        isLatestInMajor: Bool = false
    ) {
        self.id = "\(major).\(minor).\(patch).\(buildNumber)" + (releaseTimestamp.map { ".\($0)" } ?? "")
        self.major = major
        self.minor = minor
        self.patch = patch
        self.buildNumber = buildNumber
        self.releaseTimestamp = releaseTimestamp
        self.architecture = architecture
        self.rpmURL = rpmURL
        self.isLatestInMajor = isLatestInMajor
    }

    public var semanticVersion: String {
        "\(major).\(minor).\(patch)"
    }

    public var fullBuildString: String {
        if let ts = releaseTimestamp, !ts.isEmpty {
            return "\(semanticVersion).\(buildNumber).\(ts)"
        }
        return "\(semanticVersion).\(buildNumber)"
    }

    public var formattedReleaseDate: String? {
        guard let ts = releaseTimestamp, ts.count >= 8 else { return nil }
        let prefix = String(ts.prefix(8))
        guard prefix.allSatisfy(\.isNumber) else { return nil }
        let y = prefix.prefix(4)
        let m = prefix.dropFirst(4).prefix(2)
        let d = prefix.dropFirst(6).prefix(2)
        return "\(y)-\(m)-\(d)"
    }

    public var majorVersionEnum: OMMajorVersion? {
        OMMajorVersion(rawValue: major)
    }

    public var recommendedAppDBSeries: String {
        majorVersionEnum?.recommendedAppDBSeries ?? "8.0"
    }

    public var supportedAppDBSeries: [String] {
        majorVersionEnum?.supportedAppDBSeries ?? ["8.0", "7.0"]
    }
}

public struct AppDBMemoryPlan: Equatable, Sendable {
    public let instanceMemoryGiB: Int
    public let replicaSetMemberCount: Int
    public let perNodeWiredTigerCacheGB: Double
    public let omJavaHeapMB: Int

    public var totalAppDBCacheGB: Double {
        Double(replicaSetMemberCount) * perNodeWiredTigerCacheGB
    }

    /// Computes safe memory bounds for 3 colocated mongod AppDB nodes + Ops Manager JVM on a single EC2 host.
    public static func calculate(instanceMemoryGiB: Int, memberCount: Int = 3) -> AppDBMemoryPlan {
        let clampedGiB = max(8, instanceMemoryGiB)
        // Allocate ~28% of host RAM across all 3 AppDB mongod WiredTiger caches (min 0.5 GB/node, max 8 GB/node)
        let rawPerNode = (Double(clampedGiB) * 0.28) / Double(max(1, memberCount))
        let roundedHalf = (rawPerNode * 2.0).rounded(.down) / 2.0
        let perNodeWT = min(8.0, max(0.5, roundedHalf))

        // Allocate ~38% of host RAM to Ops Manager JVM heap (min 3072 MB, max 24576 MB)
        let rawHeapMB = Int((Double(clampedGiB) * 1024.0 * 0.38).rounded())
        let alignedHeapMB = max(3072, min(24576, (rawHeapMB / 256) * 256))

        return AppDBMemoryPlan(
            instanceMemoryGiB: clampedGiB,
            replicaSetMemberCount: memberCount,
            perNodeWiredTigerCacheGB: perNodeWT,
            omJavaHeapMB: alignedHeapMB
        )
    }
}

public enum BootstrapStage: Int, CaseIterable, Identifiable, Sendable {
    case launchingInstance = 1
    case waitingForSSH = 2
    case preparingOS = 3
    case configuringAppDB = 4
    case installingOpsManager = 5
    case startingOpsManager = 6
    case runningMigrations = 7
    case verifyingWebUI = 8

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .launchingInstance:
            return "Provisioning EC2 instance & tagging resources"
        case .waitingForSSH:
            return "Waiting for EC2 Public IP & SSH readiness"
        case .preparingOS:
            return "Preparing Amazon Linux 2023, kernel tuning & XFS storage"
        case .configuringAppDB:
            return "Installing MongoDB & initiating 3-node colocated AppDB RS"
        case .installingOpsManager:
            return "Downloading & installing Ops Manager RPM"
        case .startingOpsManager:
            return "Configuring conf-mms.properties & launching mongodb-mms"
        case .runningMigrations:
            return "Running initial Ops Manager AppDB schema migrations"
        case .verifyingWebUI:
            return "Starting Ops Manager Jetty web server & verifying :8080 UI"
        }
    }

    public var subtitleHint: String {
        switch self {
        case .launchingInstance:
            return "Creating tagged EC2 instance, EBS volume & ENI"
        case .waitingForSSH:
            return "Fast-polling Public IPv4 & SSH daemon handshake on :22"
        case .preparingOS:
            return "Expanding XFS root, pre-fetching OM RPM in background & tuning kernel"
        case .configuringAppDB:
            return "Starting 3× mongod (27017–27019) in parallel & electing PRIMARY"
        case .installingOpsManager:
            return "Verifying pre-fetched ~2 GB RPM & unpacking bundled JDK"
        case .startingOpsManager:
            return "Applying AppDB URI, JVM heap sizing & invoking systemd start"
        case .runningMigrations:
            return "MigrationRunner JVM creating AppDB collections, metadata & compound indexes"
        case .verifyingWebUI:
            return "ServerMain JVM wiring Guice services & binding Jetty HTTP on :8080"
        }
    }
}
