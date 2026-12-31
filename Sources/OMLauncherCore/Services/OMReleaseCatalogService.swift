import Foundation

public final class OMReleaseCatalogService: @unchecked Sendable {
    public static let livePages: [URL] = [
        URL(string: "https://www.mongodb.com/try/download/ops-manager")!,
        URL(string: "https://www.mongodb.com/try/download/ops-manager/releases/archive")!
    ]

    public init() {}

    /// Verified snapshot of all public Ops Manager 9.x, 8.x, and 7.x x86_64 RPM releases.
    public static let bundledRPMURLStrings: [String] = [
        // Ops Manager 9.x
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-9.0.3.500.20261202T0715Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-9.0.2.532.20261110T1952Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-9.0.1.532.20260928T1452Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-9.0.0.500.20260921T1537Z.x86_64.rpm",
        // Ops Manager 8.x
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.29.500.20261202T0720Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.28.500.20261110T1953Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.27.500.20260925T1753Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.26.500.20260812T1154Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.25.500.20260703T0841Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.24.500.20260610T1425Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.23.500.20260502T0817Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.22.500.20260407T1111Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.21.500.20260316T1959Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.20.500.20260218T0837Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.19.500.20260114T0939Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.18.500.20251215T1152Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.17.500.20251204T1318Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.16.500.20251105T1414Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.15.500.20251015T2125Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.14.500.20250915T2014Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.13.500.20250909T1801Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.12.500.20250804T1959Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.11.500.20250715T1534Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.10.500.20250703T1318Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.9.500.20250625T1327Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.8.500.20250604T1500Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.7.500.20250505T1426Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.6.500.20250402T0915Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.5.500.20250303T1924Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.4.500.20250203T1407Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.3.500.20250109T2333Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.2.500.20241205T1612Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.1.500.20241030T1559Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.0.500.20240924T1611Z.x86_64.rpm",
        // Ops Manager 7.x
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-7.0.23.500.20260218T1415Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-7.0.22.500.20260113T0829Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-7.0.21.500.20251215T1503Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-7.0.20.500.20251204T1317Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-7.0.19.500.20251106T1457Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-7.0.18.500.20250905T1300Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-7.0.17.500.20250806T1728Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-7.0.16.500.20250703T0919Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-7.0.15.500.20250402T0912Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-7.0.14.500.20250121T1020Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-7.0.13.500.20250109T1502Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-7.0.12.500.20241029T1917Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-7.0.11.500.20240830T1718Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-7.0.10.500.20240731T2149Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-7.0.9.500.20240716T1703Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-7.0.8.500.20240627T1703Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-7.0.7.500.20240605T1833Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-7.0.6.500.20240509T1453Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-7.0.5.500.20240429T1414Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-7.0.4.500.20240405T1431Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-7.0.3.500.20240305T1921Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-7.0.2.500.20240130T2055Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-7.0.1.500.20240105T0225Z.x86_64.rpm",
        "https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-7.0.0.500.20231218T1955Z.x86_64.rpm"
    ]

    public func bundledReleases() -> [OMRelease] {
        Self.buildSortedCatalog(fromURLStrings: Self.bundledRPMURLStrings)
    }

    public func fetchLiveReleases() async throws -> [OMRelease] {
        var collected = Set(Self.bundledRPMURLStrings)
        for pageURL in Self.livePages {
            var request = URLRequest(url: pageURL, timeoutInterval: 20)
            request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X)", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
               let html = String(data: data, encoding: .utf8) {
                for extracted in Self.extractRPMURLStrings(fromHTML: html) {
                    collected.insert(extracted)
                }
            }
        }
        return Self.buildSortedCatalog(fromURLStrings: Array(collected))
    }

    public static func extractRPMURLStrings(fromHTML html: String) -> [String] {
        let pattern = #"https://downloads\.mongodb\.com/on-prem-mms/rpm/mongodb-mms-[789]\.[0-9]+\.[0-9]+[^\s"'<>\\]+\.x86_64\.rpm"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let nsRange = NSRange(html.startIndex..<html.endIndex, in: html)
        return regex.matches(in: html, range: nsRange).compactMap { match in
            Range(match.range, in: html).map { String(html[$0]) }
        }
    }

    public static func parseRelease(fromRPMURL urlString: String) -> OMRelease? {
        guard let url = URL(string: urlString) else { return nil }
        let filename = url.lastPathComponent
        // Pattern: mongodb-mms-<major>.<minor>.<patch>.<build>.<timestamp>.<arch>.rpm
        let pattern = #"^mongodb-mms-([789])\.([0-9]+)\.([0-9]+)\.([0-9]+)(?:\.([0-9]{8}T[0-9]{4}Z))?(?:-[0-9]+)?\.(x86_64|aarch64)\.rpm$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: filename, range: NSRange(filename.startIndex..<filename.endIndex, in: filename)),
              let r1 = Range(match.range(at: 1), in: filename),
              let r2 = Range(match.range(at: 2), in: filename),
              let r3 = Range(match.range(at: 3), in: filename),
              let r4 = Range(match.range(at: 4), in: filename),
              let r6 = Range(match.range(at: 6), in: filename),
              let major = Int(filename[r1]),
              let minor = Int(filename[r2]),
              let patch = Int(filename[r3])
        else {
            return nil
        }

        let buildNumber = String(filename[r4])
        let timestamp: String? = {
            let ns = match.range(at: 5)
            guard ns.location != NSNotFound, let r5 = Range(ns, in: filename) else { return nil }
            return String(filename[r5])
        }()
        let arch = String(filename[r6])

        return OMRelease(
            major: major,
            minor: minor,
            patch: patch,
            buildNumber: buildNumber,
            releaseTimestamp: timestamp,
            architecture: arch,
            rpmURL: url
        )
    }

    public static func buildSortedCatalog(fromURLStrings urls: [String]) -> [OMRelease] {
        var bySemanticAndArch: [String: OMRelease] = [:]
        for raw in urls {
            guard let parsed = parseRelease(fromRPMURL: raw) else { continue }
            let key = "\(parsed.semanticVersion):\(parsed.architecture)"
            if let existing = bySemanticAndArch[key] {
                if (parsed.releaseTimestamp ?? "") > (existing.releaseTimestamp ?? "") {
                    bySemanticAndArch[key] = parsed
                }
            } else {
                bySemanticAndArch[key] = parsed
            }
        }

        var sorted = bySemanticAndArch.values.sorted { lhs, rhs in
            if lhs.major != rhs.major { return lhs.major > rhs.major }
            if lhs.minor != rhs.minor { return lhs.minor > rhs.minor }
            if lhs.patch != rhs.patch { return lhs.patch > rhs.patch }
            return (lhs.releaseTimestamp ?? "") > (rhs.releaseTimestamp ?? "")
        }

        var markedMajors = Set<Int>()
        for idx in sorted.indices {
            if markedMajors.insert(sorted[idx].major).inserted {
                sorted[idx].isLatestInMajor = true
            }
        }
        return sorted
    }

    public static func filter(
        releases: [OMRelease],
        major: OMMajorVersion?,
        searchQuery: String = ""
    ) -> [OMRelease] {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return releases.filter { rel in
            if let major, rel.major != major.rawValue {
                return false
            }
            if trimmed.isEmpty {
                return true
            }
            return rel.semanticVersion.lowercased().contains(trimmed)
                || rel.fullBuildString.lowercased().contains(trimmed)
                || (rel.formattedReleaseDate?.lowercased().contains(trimmed) ?? false)
        }
    }
}
