import Foundation
import Security

public protocol SecretStoring: Sendable {
    func containsSecret(account: String) -> Bool
    func saveSecret(_ data: Data, account: String) throws
    func loadSecret(account: String) throws -> Data?
    func deleteSecret(account: String) throws
}

public enum KeyVaultError: LocalizedError, Sendable {
    case invalidPEMMaterial
    case keychainFailure(OSStatus)
    case keyNotConfigured(keyPairName: String)
    case sshAgentFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPEMMaterial:
            return "The provided file or text is not a valid OpenSSH/PEM private key."
        case .keychainFailure(let status):
            let msg = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
            return "macOS Keychain operation failed: \(msg)"
        case .keyNotConfigured(let keyName):
            return "No local private key is registered in Key Vault for EC2 key pair '\(keyName)' (and none is loaded in your system ssh-agent). Import the PEM key in Settings / Key Vault first."
        case .sshAgentFailed(let detail):
            return "Failed to initialize ephemeral SSH agent: \(LogRedactor.redact(detail))"
        }
    }
}

public final class KeychainSecretStore: SecretStoring, @unchecked Sendable {
    private let service: String

    public init(service: String = "com.mongodb.om-launcher.ssh-keys") {
        self.service = service
    }

    public func containsSecret(account: String) -> Bool {
        guard !account.isEmpty else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status == errSecSuccess
    }

    public func saveSecret(_ data: Data, account: String) throws {
        try? deleteSecret(account: account)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeyVaultError.keychainFailure(status)
        }
    }

    public func loadSecret(account: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeyVaultError.keychainFailure(status)
        }
        return result as? Data
    }

    public func deleteSecret(account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeyVaultError.keychainFailure(status)
        }
    }
}

public final class InMemorySecretStore: SecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]

    public init() {}

    public func containsSecret(account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return storage[account] != nil
    }

    public func saveSecret(_ data: Data, account: String) throws {
        lock.lock()
        storage[account] = data
        lock.unlock()
    }

    public func loadSecret(account: String) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return storage[account]
    }

    public func deleteSecret(account: String) throws {
        lock.lock()
        storage.removeValue(forKey: account)
        lock.unlock()
    }
}

public struct StoredSSHKeyRecord: Identifiable, Codable, Equatable, Sendable {
    public var id: String { keyPairName }
    public let keyPairName: String
    public let fingerprint: String
    public let sourceLabel: String
    public let importedAt: Date

    public init(keyPairName: String, fingerprint: String, sourceLabel: String, importedAt: Date = Date()) {
        self.keyPairName = keyPairName
        self.fingerprint = fingerprint
        self.sourceLabel = sourceLabel
        self.importedAt = importedAt
    }
}

public struct EphemeralSSHAgentHandle: Sendable {
    public let socketPath: String
    public let agentPID: Int32
    public let tempDirectory: URL
}

public final class KeyVaultService: @unchecked Sendable {
    private let secretStore: SecretStoring
    private let runner: CommandRunning
    private let metadataURL: URL
    private let lock = NSLock()
    private var sessionCache: [String: Data] = [:]

    public init(
        secretStore: SecretStoring = KeychainSecretStore(),
        runner: CommandRunning = SystemCommandRunner.shared,
        metadataURL: URL? = nil
    ) {
        self.secretStore = secretStore
        self.runner = runner
        if let metadataURL {
            self.metadataURL = metadataURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let folder = appSupport.appendingPathComponent("OMLauncher", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            self.metadataURL = folder.appendingPathComponent("ssh-key-records.json")
        }
    }

    /// Validates that raw text has PEM/OpenSSH private key headers without logging or exposing the body.
    public static func validatePEMFormat(_ rawText: String) -> Bool {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("-----BEGIN ") && trimmed.contains("PRIVATE KEY-----"),
              trimmed.contains("-----END ")
        else {
            return false
        }
        let lines = trimmed.split(whereSeparator: \.isNewline)
        return lines.count >= 3
    }

    public func listStoredKeyRecords() -> [StoredSSHKeyRecord] {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: metadataURL),
              let decoded = try? JSONDecoder().decode([StoredSSHKeyRecord].self, from: data)
        else {
            return []
        }
        return decoded.sorted { $0.keyPairName.localizedCaseInsensitiveCompare($1.keyPairName) == .orderedAscending }
    }

    public func hasKeyInVault(forKeyPair keyPairName: String) -> Bool {
        let normalized = keyPairName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }
        lock.lock()
        let cached = sessionCache[normalized] != nil
        lock.unlock()
        if cached {
            return true
        }
        return secretStore.containsSecret(account: normalized)
    }

    private func loadSecretCached(forKeyPair keyPairName: String) throws -> Data? {
        let normalized = keyPairName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        lock.lock()
        if let cached = sessionCache[normalized] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let loaded = try secretStore.loadSecret(account: normalized) else {
            return nil
        }
        lock.lock()
        sessionCache[normalized] = loaded
        lock.unlock()
        return loaded
    }

    public func importPEMFile(at fileURL: URL, forKeyPair keyPairName: String) async throws -> StoredSSHKeyRecord {
        let content = try String(contentsOf: fileURL, encoding: .utf8)
        return try await importPEMString(
            content,
            forKeyPair: keyPairName,
            sourceLabel: fileURL.lastPathComponent
        )
    }

    public func importPEMString(
        _ rawPEM: String,
        forKeyPair keyPairName: String,
        sourceLabel: String = "Imported PEM"
    ) async throws -> StoredSSHKeyRecord {
        let normalizedKeyName = keyPairName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedKeyName.isEmpty, Self.validatePEMFormat(rawPEM) else {
            throw KeyVaultError.invalidPEMMaterial
        }

        var normalizedPEM = rawPEM.replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        normalizedPEM.append("\n")
        let pemData = Data(normalizedPEM.utf8)

        // Verify key loads into an isolated ephemeral ssh-agent and extract its public SHA256 fingerprint
        let fingerprint = try await verifyAndExtractFingerprint(pemData: pemData)

        try secretStore.saveSecret(pemData, account: normalizedKeyName)
        lock.withLock {
            sessionCache[normalizedKeyName] = pemData
        }

        let record = StoredSSHKeyRecord(
            keyPairName: normalizedKeyName,
            fingerprint: fingerprint,
            sourceLabel: sourceLabel,
            importedAt: Date()
        )
        saveOrUpdateRecord(record)
        return record
    }

    public func removeKey(forKeyPair keyPairName: String) throws {
        try secretStore.deleteSecret(account: keyPairName)
        lock.lock()
        defer { lock.unlock() }
        sessionCache.removeValue(forKey: keyPairName)
        var current = (try? Data(contentsOf: metadataURL))
            .flatMap { try? JSONDecoder().decode([StoredSSHKeyRecord].self, from: $0) } ?? []
        current.removeAll { $0.keyPairName == keyPairName }
        if let encoded = try? JSONEncoder().encode(current) {
            try? encoded.write(to: metadataURL, options: .atomic)
        }
    }

    /// Starts an isolated ssh-agent loaded over stdin from Keychain (private key never touches disk).
    public func startEphemeralAgent(forKeyPair keyPairName: String) async throws -> EphemeralSSHAgentHandle {
        guard let pemData = try loadSecretCached(forKeyPair: keyPairName) else {
            throw KeyVaultError.keyNotConfigured(keyPairName: keyPairName)
        }
        return try await startAgentWithPEMData(pemData)
    }

    public func stopEphemeralAgent(_ handle: EphemeralSSHAgentHandle) async {
        _ = try? await runner.run(
            executable: "/usr/bin/ssh-agent",
            arguments: ["-k"],
            environment: [
                "SSH_AUTH_SOCK": handle.socketPath,
                "SSH_AGENT_PID": String(handle.agentPID)
            ],
            timeout: 5
        )
        if handle.agentPID > 0 {
            kill(handle.agentPID, SIGTERM)
        }
        try? FileManager.default.removeItem(at: handle.tempDirectory)
    }

    /// Executes an async operation with `SSH_AUTH_SOCK` pointing to a private ephemeral ssh-agent,
    /// falling back to the user's system ssh-agent if the key is not stored in KeyVault but system agent has identities.
    public func withSSHAuthEnvironment<T>(
        forKeyPair keyPairName: String,
        operation: ([String: String]) async throws -> T
    ) async throws -> T {
        if let pemData = try loadSecretCached(forKeyPair: keyPairName) {
            let handle = try await startAgentWithPEMData(pemData)
            defer {
                Task { await stopEphemeralAgent(handle) }
            }
            return try await operation(["SSH_AUTH_SOCK": handle.socketPath])
        }

        // Check if system ssh-agent already has at least one loaded identity
        if let existingSock = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"], !existingSock.isEmpty {
            let listRes = try? await runner.run(
                executable: "/usr/bin/ssh-add",
                arguments: ["-l"],
                environment: ["SSH_AUTH_SOCK": existingSock],
                timeout: 5
            )
            if listRes?.exitCode == 0 {
                return try await operation(["SSH_AUTH_SOCK": existingSock])
            }
        }

        throw KeyVaultError.keyNotConfigured(keyPairName: keyPairName)
    }

    // MARK: - Private Helpers

    private func verifyAndExtractFingerprint(pemData: Data) async throws -> String {
        let handle = try await startAgentWithPEMData(pemData)
        defer {
            Task { await stopEphemeralAgent(handle) }
        }
        let listResult = try await runner.run(
            executable: "/usr/bin/ssh-add",
            arguments: ["-l"],
            environment: ["SSH_AUTH_SOCK": handle.socketPath],
            timeout: 10
        )
        guard listResult.isSuccess else {
            throw KeyVaultError.invalidPEMMaterial
        }
        let firstLine = listResult.stdout.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let parts = firstLine.split(separator: " ")
        if parts.count >= 2 {
            return String(parts[1])
        }
        return "Verified OpenSSH Key"
    }

    private func startAgentWithPEMData(_ pemData: Data) async throws -> EphemeralSSHAgentHandle {
        let tempRoot = URL(fileURLWithPath: "/tmp", isDirectory: true)
        let dirName = "oml-agent-\(UUID().uuidString.prefix(8))"
        let dirURL = tempRoot.appendingPathComponent(dirName, isDirectory: true)
        try FileManager.default.createDirectory(
            at: dirURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let sockPath = dirURL.appendingPathComponent("s.sock").path

        let startRes = try await runner.run(
            executable: "/usr/bin/ssh-agent",
            arguments: ["-a", sockPath, "-s"],
            timeout: 10
        )
        guard startRes.isSuccess else {
            try? FileManager.default.removeItem(at: dirURL)
            throw KeyVaultError.sshAgentFailed(startRes.stderr)
        }

        let pid = Self.parseAgentPID(from: startRes.stdout)
        let handle = EphemeralSSHAgentHandle(socketPath: sockPath, agentPID: pid, tempDirectory: dirURL)

        let addRes = try await runner.run(
            executable: "/usr/bin/ssh-add",
            arguments: ["-"],
            environment: ["SSH_AUTH_SOCK": sockPath],
            stdinData: pemData,
            timeout: 10
        )
        guard addRes.isSuccess else {
            await stopEphemeralAgent(handle)
            throw KeyVaultError.invalidPEMMaterial
        }
        return handle
    }

    private static func parseAgentPID(from stdout: String) -> Int32 {
        let pattern = #"SSH_AGENT_PID=([0-9]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: stdout, range: NSRange(stdout.startIndex..<stdout.endIndex, in: stdout)),
              let r = Range(match.range(at: 1), in: stdout),
              let pid = Int32(stdout[r])
        else {
            return 0
        }
        return pid
    }

    private func saveOrUpdateRecord(_ record: StoredSSHKeyRecord) {
        lock.lock()
        defer { lock.unlock() }
        var current = (try? Data(contentsOf: metadataURL))
            .flatMap { try? JSONDecoder().decode([StoredSSHKeyRecord].self, from: $0) } ?? []
        current.removeAll { $0.keyPairName == record.keyPairName }
        current.append(record)
        if let encoded = try? JSONEncoder().encode(current) {
            try? encoded.write(to: metadataURL, options: .atomic)
        }
    }
}
