import Foundation

public struct LocalLaunchedInstanceRecord: Codable, Equatable, Sendable {
    public let instanceId: String
    public let region: String
    public let omVersion: String
    public let localTunnelPort: Int
    public let launchedAt: Date

    public init(instanceId: String, region: String, omVersion: String, localTunnelPort: Int, launchedAt: Date = Date()) {
        self.instanceId = instanceId
        self.region = region
        self.omVersion = omVersion
        self.localTunnelPort = localTunnelPort
        self.launchedAt = launchedAt
    }
}

public struct AppPreferences: Codable, Equatable, Sendable {
    public var selectedProfile: String
    public var selectedRegion: String
    public var defaultOwnerTag: String
    public var defaultKeepUntilDate: String
    public var defaultInstanceType: String
    public var defaultStorageGiB: Int
    public var defaultKeyPairName: String
    public var defaultConnectionMode: OMConnectionMode
    public var includeCloudTrailDiscovery: Bool

    public init(
        selectedProfile: String = "",
        selectedRegion: String = "",
        defaultOwnerTag: String = "vijay.kaushik",
        defaultKeepUntilDate: String = "2027-01-03",
        defaultInstanceType: String = "m6i.xlarge",
        defaultStorageGiB: Int = 100,
        defaultKeyPairName: String = "gen",
        defaultConnectionMode: OMConnectionMode = .directPublicIP,
        includeCloudTrailDiscovery: Bool = false
    ) {
        self.selectedProfile = selectedProfile
        self.selectedRegion = selectedRegion
        self.defaultOwnerTag = defaultOwnerTag
        self.defaultKeepUntilDate = defaultKeepUntilDate
        self.defaultInstanceType = defaultInstanceType
        self.defaultStorageGiB = defaultStorageGiB
        self.defaultKeyPairName = defaultKeyPairName
        self.defaultConnectionMode = defaultConnectionMode
        self.includeCloudTrailDiscovery = includeCloudTrailDiscovery
    }

    public static func defaultKeepUntilString(daysFromNow: Int = 8, referenceDate: Date = Date()) -> String {
        let cal = Calendar(identifier: .gregorian)
        let future = cal.date(byAdding: .day, value: daysFromNow, to: referenceDate) ?? referenceDate
        let fmt = DateFormatter()
        fmt.calendar = cal
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt.string(from: future)
    }
}

public final class LocalInstanceRegistry: @unchecked Sendable {
    private let registryURL: URL
    private let preferencesURL: URL
    private let lock = NSLock()

    public init(baseDirectory: URL? = nil) {
        let dir: URL
        if let baseDirectory {
            dir = baseDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            dir = appSupport.appendingPathComponent("OMLauncher", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.registryURL = dir.appendingPathComponent("launched-instances.json")
        self.preferencesURL = dir.appendingPathComponent("preferences.json")
    }

    public func loadPreferences() -> AppPreferences {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: preferencesURL),
              let prefs = try? JSONDecoder().decode(AppPreferences.self, from: data)
        else {
            return AppPreferences()
        }
        return prefs
    }

    public func savePreferences(_ prefs: AppPreferences) {
        lock.lock()
        defer { lock.unlock() }
        if let data = try? JSONEncoder().encode(prefs) {
            try? data.write(to: preferencesURL, options: .atomic)
        }
    }

    public func listRecords() -> [LocalLaunchedInstanceRecord] {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: registryURL),
              let records = try? JSONDecoder().decode([LocalLaunchedInstanceRecord].self, from: data)
        else {
            return []
        }
        return records
    }

    public func recordLaunch(_ record: LocalLaunchedInstanceRecord) {
        lock.lock()
        defer { lock.unlock() }
        var current = (try? Data(contentsOf: registryURL))
            .flatMap { try? JSONDecoder().decode([LocalLaunchedInstanceRecord].self, from: $0) } ?? []
        current.removeAll { $0.instanceId == record.instanceId && $0.region == record.region }
        current.append(record)
        if let data = try? JSONEncoder().encode(current) {
            try? data.write(to: registryURL, options: .atomic)
        }
    }

    public func removeRecord(instanceId: String, region: String) {
        lock.lock()
        defer { lock.unlock() }
        guard var current = (try? Data(contentsOf: registryURL))
            .flatMap({ try? JSONDecoder().decode([LocalLaunchedInstanceRecord].self, from: $0) })
        else { return }
        current.removeAll { $0.instanceId == instanceId && $0.region == region }
        if let data = try? JSONEncoder().encode(current) {
            try? data.write(to: registryURL, options: .atomic)
        }
    }

    public func tunnelPort(for instanceId: String, defaultBase: Int = 18080) -> Int {
        if let existing = listRecords().first(where: { $0.instanceId == instanceId }) {
            return existing.localTunnelPort
        }
        // Deterministic port in 18080...18999 derived from instanceId hash
        var hash: UInt32 = 5381
        for byte in instanceId.utf8 {
            hash = ((hash << 5) &+ hash) &+ UInt32(byte)
        }
        return defaultBase + Int(hash % 900)
    }
}
