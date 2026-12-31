import Foundation
import AppKit

public enum OMServiceAction: String, Sendable {
    case start
    case stop
    case restart
    case gracefulDrainAll
}

public struct OMHostRuntimeStatus: Equatable, Sendable {
    public let omServiceState: String
    public let installedOMVersion: String?
    public let configuredCentralURL: String?
    public let appDBHealthyCount: Int
    public let appDBPrimary: String?
    public let rootDiskSummary: String
    public let webEndpointHTTPCode: String

    public var isOMActive: Bool {
        omServiceState == "active"
    }

    public var isWebReady: Bool {
        webEndpointHTTPCode == "200" || webEndpointHTTPCode == "302" || webEndpointHTTPCode == "303"
    }
}

public struct ActiveSSHTunnelInfo: Identifiable, Equatable, Sendable {
    public var id: String { instanceId }
    public let instanceId: String
    public let remoteHost: String
    public let localPort: Int
    public let startedAt: Date

    public var localURL: URL {
        URL(string: "http://localhost:\(localPort)")!
    }
}

public final class SSHOperationsService: @unchecked Sendable {
    private let keyVault: KeyVaultService
    private let runner: CommandRunning
    private let lock = NSLock()

    private struct ManagedTunnel {
        let info: ActiveSSHTunnelInfo
        let process: Process
        let agentHandle: EphemeralSSHAgentHandle?
    }

    private var activeTunnels: [String: ManagedTunnel] = [:]
    private var terminalAgents: [EphemeralSSHAgentHandle] = []

    public init(
        keyVault: KeyVaultService,
        runner: CommandRunning = SystemCommandRunner.shared
    ) {
        self.keyVault = keyVault
        self.runner = runner
    }

    deinit {
        stopAllTunnelsSync()
    }

    private static let baseSSHFlags: [String] = [
        "-F", "/dev/null",
        "-o", "IgnoreUnknown=WarnWeakCrypto",
        "-o", "WarnWeakCrypto=no",
        "-o", "IdentityAgent=SSH_AUTH_SOCK",
        "-o", "IdentitiesOnly=no",
        "-o", "PreferredAuthentications=publickey",
        "-o", "StrictHostKeyChecking=accept-new",
        "-o", "BatchMode=yes",
        "-o", "ConnectTimeout=8",
        "-o", "ServerAliveInterval=30",
        "-o", "ServerAliveCountMax=3"
    ]

    private static let probeSSHFlags: [String] = [
        "-F", "/dev/null",
        "-o", "IgnoreUnknown=WarnWeakCrypto",
        "-o", "WarnWeakCrypto=no",
        "-o", "IdentityAgent=SSH_AUTH_SOCK",
        "-o", "IdentitiesOnly=no",
        "-o", "PreferredAuthentications=publickey",
        "-o", "StrictHostKeyChecking=accept-new",
        "-o", "BatchMode=yes",
        "-o", "ConnectTimeout=4",
        "-o", "ServerAliveInterval=15",
        "-o", "ServerAliveCountMax=2"
    ]

    // MARK: - SSH Readiness & Bootstrap Execution

    public func waitForSSHReady(
        host: String,
        sshUser: String,
        keyPairName: String,
        maxAttempts: Int = 40,
        retryDelayNanoseconds: UInt64 = 1_500_000_000,
        onAttempt: (@Sendable (Int, Int) -> Void)? = nil,
        onDiagnostic: (@Sendable (String) -> Void)? = nil
    ) async throws {
        try await keyVault.withSSHAuthEnvironment(forKeyPair: keyPairName) { env in
            var consecutiveAuthFailures = 0
            var lastFailureDetail = ""

            for attempt in 1...maxAttempts {
                onAttempt?(attempt, maxAttempts)

                let res: CommandResult?
                var timedOut = false
                do {
                    res = try await runner.run(
                        executable: "/usr/bin/ssh",
                        arguments: Self.probeSSHFlags + ["\(sshUser)@\(host)", "echo OM_SSH_OK"],
                        environment: env,
                        timeout: 7
                    )
                } catch CommandError.timedOut {
                    res = nil
                    timedOut = true
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    res = nil
                    lastFailureDetail = error.localizedDescription
                }

                if let res, res.isSuccess, res.stdout.contains("OM_SSH_OK") {
                    return
                }

                let rawErr = (res?.stderr ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if timedOut {
                    lastFailureDetail = "Operation timed out"
                } else if !rawErr.isEmpty {
                    lastFailureDetail = rawErr.split(whereSeparator: \.isNewline).last.map(String.init) ?? rawErr
                }

                let lower = lastFailureDetail.lowercased()

                if lower.contains("remote host identification has changed") || lower.contains("host key verification failed") {
                    let msg = "SSH host key conflict for recycled IP \(host) in ~/.ssh/known_hosts. Run `ssh-keygen -R \(host)` in Terminal and retry."
                    onDiagnostic?(msg)
                    throw CommandError.executionFailed(command: "ssh", exitCode: 255, stderr: msg)
                }

                if lower.contains("permission denied") {
                    consecutiveAuthFailures += 1
                    if consecutiveAuthFailures >= 3 {
                        let msg = "SSH public-key authentication rejected on \(sshUser)@\(host):22 (\(lastFailureDetail)). Port 22 is open, but the PEM key in Key Vault for '\(keyPairName)' was not accepted by EC2 key pair '\(keyPairName)'."
                        onDiagnostic?(msg)
                        throw CommandError.executionFailed(command: "ssh", exitCode: 255, stderr: msg)
                    }
                } else {
                    consecutiveAuthFailures = 0
                }

                if attempt == 2 || attempt % 6 == 0 {
                    let hint = Self.describeSSHProbeFailure(lastFailureDetail, host: host)
                    onDiagnostic?("Probe \(attempt)/\(maxAttempts) status: \(hint)")
                }

                if attempt < maxAttempts {
                    let sleepNs = attempt <= 12 ? retryDelayNanoseconds : (retryDelayNanoseconds * 5) / 3
                    try await Task.sleep(nanoseconds: sleepNs)
                }
            }

            let suffix = lastFailureDetail.isEmpty ? "" : " Last SSH error: \(lastFailureDetail)."
            throw CommandError.executionFailed(
                command: "ssh",
                exitCode: 255,
                stderr: "Timed out waiting for SSH on \(sshUser)@\(host):22.\(suffix) Ensure the instance Security Group allows TCP 22 from your current public IP (click 'Allow My Public IP (:22 & :8080)') and the subnet has an Internet Gateway."
            )
        }
    }

    public static func describeSSHProbeFailure(_ detail: String, host: String) -> String {
        let lower = detail.lowercased()
        if lower.contains("timed out") || lower.contains("no route to host") || lower.contains("network is unreachable") {
            return "\(detail) — TCP :22 on \(host) is unreachable (check Security Group inbound TCP 22 for your current IP and Subnet Internet Gateway)."
        }
        if lower.contains("connection refused") || lower.contains("connection reset") {
            return "\(detail) — \(host) is reachable; waiting for EC2 sshd daemon to finish starting..."
        }
        if lower.contains("permission denied") {
            return "\(detail) — sshd is up, verifying authorized_keys for selected key pair..."
        }
        return detail.isEmpty ? "Waiting for SSH handshake on \(host):22..." : detail
    }

    public func executeBootstrapScript(
        host: String,
        sshUser: String,
        keyPairName: String,
        scriptContent: String,
        onStageDetected: (@Sendable (BootstrapStage) -> Void)? = nil,
        onLogLine: (@Sendable (String) -> Void)? = nil
    ) async throws -> String? {
        final class VersionBox: @unchecked Sendable {
            let lock = NSLock()
            var detectedVersion: String?
            func set(_ v: String) {
                lock.lock()
                detectedVersion = v
                lock.unlock()
            }
            func get() -> String? {
                lock.lock()
                defer { lock.unlock() }
                return detectedVersion
            }
        }
        let versionBox = VersionBox()

        try await keyVault.withSSHAuthEnvironment(forKeyPair: keyPairName) { env in
            let res = try await runner.run(
                executable: "/usr/bin/ssh",
                arguments: Self.baseSSHFlags + ["\(sshUser)@\(host)", "bash -s"],
                environment: env,
                stdinData: Data(scriptContent.utf8),
                timeout: 2400,
                onOutputLine: { line in
                    if line.contains("[OM-STAGE 3/") { onStageDetected?(.preparingOS) }
                    else if line.contains("[OM-STAGE 4/") { onStageDetected?(.configuringAppDB) }
                    else if line.contains("[OM-STAGE 5/") { onStageDetected?(.installingOpsManager) }
                    else if line.contains("[OM-STAGE 6/") { onStageDetected?(.startingOpsManager) }
                    else if line.contains("[OM-STAGE 7/8]") { onStageDetected?(.runningMigrations) }
                    else if line.contains("[OM-STAGE 8/8]") || line.contains("[OM-STAGE 7/7]") { onStageDetected?(.verifyingWebUI) }

                    if line.hasPrefix("OM_READY_VERSION=") {
                        let ver = String(line.dropFirst("OM_READY_VERSION=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !ver.isEmpty { versionBox.set(ver) }
                    }
                    onLogLine?(line)
                }
            )
            if !res.isSuccess {
                throw CommandError.executionFailed(command: "remote bootstrap", exitCode: res.exitCode, stderr: res.stderr)
            }
        }
        return versionBox.get()
    }

    // MARK: - Live Version Probe & Runtime Status

    /// Probes `X-MongoDB-Service-Version` over HTTP without requiring authentication.
    public func probeOMVersionHTTP(host: String, port: Int = 8080, timeout: TimeInterval = 5) async -> String? {
        guard let url = URL(string: "http://\(host):\(port)/api/public/v1.0") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "HEAD"
        guard let (_, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse
        else {
            return nil
        }
        for (k, v) in http.allHeaderFields {
            if String(describing: k).lowercased() == "x-mongodb-service-version" {
                let raw = String(describing: v).trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty {
                    // Extract clean semantic prefix (e.g. 8.0.29 from 8.0.29.500.2026...)
                    let parts = raw.split(separator: ".")
                    if parts.count >= 3 {
                        return "\(parts[0]).\(parts[1]).\(parts[2])"
                    }
                    return raw
                }
            }
        }
        return nil
    }

    public func inspectHostStatus(
        host: String,
        sshUser: String,
        keyPairName: String
    ) async throws -> OMHostRuntimeStatus {
        let probeScript = """
        set -u
        OM_STATE=$(systemctl is-active mongodb-mms 2>/dev/null || echo "inactive")
        RPM_VER=$(rpm -q --qf '%{VERSION}' mongodb-mms 2>/dev/null || echo "")
        CENTRAL=$(sudo grep -E '^mms\\.centralUrl=' /opt/mongodb/mms/conf/conf-mms.properties 2>/dev/null | head -n1 | cut -d= -f2- || echo "")
        DISK=$(df -h / | awk 'NR==2{print $3 " used / " $2 " (" $5 ")"}' || echo "")
        HTTP_CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 4 http://127.0.0.1:8080/ 2>/dev/null || echo "000")
        RS_INFO=$(mongosh --quiet "mongodb://127.0.0.1:27017,127.0.0.1:27018,127.0.0.1:27019/?replicaSet=appdb" --eval '
          try {
            const st = rs.status();
            const healthy = st.members.filter(m => m.health === 1).length;
            const prim = st.members.find(m => m.stateStr === "PRIMARY");
            print(healthy + "|" + (prim ? prim.name : "none"));
          } catch (e) { print("0|unreachable"); }
        ' 2>/dev/null || echo "0|unreachable")
        echo "OM_STATE=${OM_STATE}"
        echo "RPM_VER=${RPM_VER}"
        echo "CENTRAL=${CENTRAL}"
        echo "DISK=${DISK}"
        echo "HTTP_CODE=${HTTP_CODE}"
        echo "RS_INFO=${RS_INFO}"
        """

        return try await keyVault.withSSHAuthEnvironment(forKeyPair: keyPairName) { env in
            let res = try await runner.run(
                executable: "/usr/bin/ssh",
                arguments: Self.baseSSHFlags + ["\(sshUser)@\(host)", "bash -s"],
                environment: env,
                stdinData: Data(probeScript.utf8),
                timeout: 25
            )
            guard res.isSuccess else {
                throw CommandError.executionFailed(command: "ssh status", exitCode: res.exitCode, stderr: res.stderr)
            }

            var kv: [String: String] = [:]
            for line in res.stdout.split(whereSeparator: \.isNewline) {
                if let eq = line.firstIndex(of: "=") {
                    let k = String(line[..<eq])
                    let v = String(line[line.index(after: eq)...])
                    kv[k] = v
                }
            }

            let rsParts = (kv["RS_INFO"] ?? "0|none").split(separator: "|").map(String.init)
            let healthyCount = rsParts.first.flatMap(Int.init) ?? 0
            let primaryHost = rsParts.count > 1 ? rsParts[1] : nil

            let cleanVer: String? = {
                guard let raw = kv["RPM_VER"], !raw.isEmpty, !raw.contains("not installed") else { return nil }
                let segs = raw.split(separator: ".")
                if segs.count >= 3 {
                    return "\(segs[0]).\(segs[1]).\(segs[2])"
                }
                return raw
            }()

            return OMHostRuntimeStatus(
                omServiceState: kv["OM_STATE"] ?? "unknown",
                installedOMVersion: cleanVer,
                configuredCentralURL: kv["CENTRAL"]?.isEmpty == false ? kv["CENTRAL"] : nil,
                appDBHealthyCount: healthyCount,
                appDBPrimary: primaryHost,
                rootDiskSummary: kv["DISK"] ?? "",
                webEndpointHTTPCode: kv["HTTP_CODE"] ?? "000"
            )
        }
    }

    public func controlOMService(
        host: String,
        sshUser: String,
        keyPairName: String,
        action: OMServiceAction
    ) async throws {
        let remoteCmd: String
        switch action {
        case .start:
            remoteCmd = "sudo systemctl start om-appdb@1 om-appdb@2 om-appdb@3 && sudo systemctl start mongodb-mms"
        case .stop:
            remoteCmd = "sudo systemctl stop mongodb-mms"
        case .restart:
            remoteCmd = "sudo systemctl start om-appdb@1 om-appdb@2 om-appdb@3 && sudo systemctl restart mongodb-mms"
        case .gracefulDrainAll:
            remoteCmd = "sudo systemctl stop mongodb-mms || true; sudo systemctl stop om-appdb@1 om-appdb@2 om-appdb@3 || true"
        }

        try await keyVault.withSSHAuthEnvironment(forKeyPair: keyPairName) { env in
            let res = try await runner.run(
                executable: "/usr/bin/ssh",
                arguments: Self.baseSSHFlags + ["\(sshUser)@\(host)", remoteCmd],
                environment: env,
                timeout: 300
            )
            if !res.isSuccess {
                throw CommandError.executionFailed(command: "systemctl \(action.rawValue)", exitCode: res.exitCode, stderr: res.stderr)
            }
        }
    }

    public func syncCentralURL(
        host: String,
        sshUser: String,
        keyPairName: String,
        newCentralURL: String,
        onLogLine: (@Sendable (String) -> Void)? = nil
    ) async throws {
        let script = BootstrapScriptBuilder.buildUpdateCentralURLScript(newCentralURL: newCentralURL)
        try await keyVault.withSSHAuthEnvironment(forKeyPair: keyPairName) { env in
            let res = try await runner.run(
                executable: "/usr/bin/ssh",
                arguments: Self.baseSSHFlags + ["\(sshUser)@\(host)", "bash -s"],
                environment: env,
                stdinData: Data(script.utf8),
                timeout: 360,
                onOutputLine: onLogLine
            )
            if !res.isSuccess {
                throw CommandError.executionFailed(command: "sync mms.centralUrl", exitCode: res.exitCode, stderr: res.stderr)
            }
        }
    }

    public func fetchRecentOMLogs(
        host: String,
        sshUser: String,
        keyPairName: String,
        lines: Int = 120
    ) async throws -> String {
        try await keyVault.withSSHAuthEnvironment(forKeyPair: keyPairName) { env in
            let n = max(20, min(500, lines))
            let cmd = "sudo tail -n \(n) /opt/mongodb/mms/logs/mms0.log /opt/mongodb/mms/logs/mms0-startup.log /opt/mongodb/mms/logs/mms-migration.log 2>/dev/null || echo 'Ops Manager log files in /opt/mongodb/mms/logs/ not found yet.'"
            let res = try await runner.run(
                executable: "/usr/bin/ssh",
                arguments: Self.baseSSHFlags + ["\(sshUser)@\(host)", cmd],
                environment: env,
                timeout: 20
            )
            return LogRedactor.redact(res.stdout.isEmpty ? res.stderr : res.stdout)
        }
    }

    // MARK: - Managed SSH Local Port-Forwarding Tunnels

    public func activeTunnelsSnapshot() -> [String: ActiveSSHTunnelInfo] {
        lock.lock()
        defer { lock.unlock() }
        var alive: [String: ActiveSSHTunnelInfo] = [:]
        for (id, managed) in activeTunnels where managed.process.isRunning {
            alive[id] = managed.info
        }
        return alive
    }

    public func startTunnel(
        instanceId: String,
        host: String,
        sshUser: String,
        keyPairName: String,
        preferredLocalPort: Int
    ) async throws -> ActiveSSHTunnelInfo {
        if let existing = activeTunnelsSnapshot()[instanceId], existing.remoteHost == host {
            return existing
        }
        await stopTunnel(instanceId: instanceId)

        var agentHandle: EphemeralSSHAgentHandle?
        var authSock: String?

        if keyVault.hasKeyInVault(forKeyPair: keyPairName) {
            let h = try await keyVault.startEphemeralAgent(forKeyPair: keyPairName)
            agentHandle = h
            authSock = h.socketPath
        } else if let sysSock = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"], !sysSock.isEmpty {
            authSock = sysSock
        } else {
            throw KeyVaultError.keyNotConfigured(keyPairName: keyPairName)
        }

        let chosenPort = Self.findAvailableLocalPort(startingAt: preferredLocalPort)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = Self.baseSSHFlags + [
            "-o", "ExitOnForwardFailure=yes",
            "-N",
            "-L", "127.0.0.1:\(chosenPort):127.0.0.1:8080",
            "\(sshUser)@\(host)"
        ]
        var env = ProcessInfo.processInfo.environment
        if let authSock {
            env["SSH_AUTH_SOCK"] = authSock
        }
        proc.environment = env
        let errPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = FileHandle.nullDevice
        proc.standardInput = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            if let agentHandle { await keyVault.stopEphemeralAgent(agentHandle) }
            throw error
        }

        // Verify tunnel stays alive past handshake & port bind
        try await Task.sleep(nanoseconds: 1_500_000_000)
        if !proc.isRunning {
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let errMsg = String(data: errData, encoding: .utf8) ?? "SSH tunnel exited immediately."
            if let agentHandle { await keyVault.stopEphemeralAgent(agentHandle) }
            throw CommandError.executionFailed(command: "ssh -L", exitCode: proc.terminationStatus, stderr: errMsg)
        }

        let info = ActiveSSHTunnelInfo(
            instanceId: instanceId,
            remoteHost: host,
            localPort: chosenPort,
            startedAt: Date()
        )
        storeManagedTunnel(ManagedTunnel(info: info, process: proc, agentHandle: agentHandle), for: instanceId)
        return info
    }

    private func storeManagedTunnel(_ tunnel: ManagedTunnel, for instanceId: String) {
        lock.lock()
        activeTunnels[instanceId] = tunnel
        lock.unlock()
    }

    private func recordTerminalAgent(_ handle: EphemeralSSHAgentHandle) {
        lock.lock()
        terminalAgents.append(handle)
        lock.unlock()
    }

    public func stopTunnel(instanceId: String) async {
        let removed: ManagedTunnel? = {
            lock.lock()
            defer { lock.unlock() }
            return activeTunnels.removeValue(forKey: instanceId)
        }()
        guard let removed else { return }
        if removed.process.isRunning {
            removed.process.terminate()
        }
        if let agent = removed.agentHandle {
            await keyVault.stopEphemeralAgent(agent)
        }
    }

    private func stopAllTunnelsSync() {
        lock.lock()
        let tunnels = Array(activeTunnels.values)
        let termAgents = terminalAgents
        activeTunnels.removeAll()
        terminalAgents.removeAll()
        lock.unlock()

        for t in tunnels {
            if t.process.isRunning { t.process.terminate() }
            if let h = t.agentHandle {
                if h.agentPID > 0 { kill(h.agentPID, SIGTERM) }
                try? FileManager.default.removeItem(at: h.tempDirectory)
            }
        }
        for h in termAgents {
            if h.agentPID > 0 { kill(h.agentPID, SIGTERM) }
            try? FileManager.default.removeItem(at: h.tempDirectory)
        }
    }

    // MARK: - Launch Interactive Terminal Session (No PEM Written to Disk)

    @MainActor
    public func openInteractiveSSHTerminal(
        host: String,
        sshUser: String,
        keyPairName: String
    ) async throws {
        var sockPath = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] ?? ""
        if keyVault.hasKeyInVault(forKeyPair: keyPairName) {
            let handle = try await keyVault.startEphemeralAgent(forKeyPair: keyPairName)
            recordTerminalAgent(handle)
            sockPath = handle.socketPath
        } else if sockPath.isEmpty {
            throw KeyVaultError.keyNotConfigured(keyPairName: keyPairName)
        }

        let launcherDir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("oml-term-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(
            at: launcherDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let commandFile = launcherDir.appendingPathComponent("Connect-\(host).command")
        let script = """
        #!/usr/bin/env bash
        rm -f "\(commandFile.path)"
        rmdir "\(launcherDir.path)" 2>/dev/null || true
        export SSH_AUTH_SOCK="\(sockPath)"
        echo "Connecting to Ops Manager EC2 host \(sshUser)@\(host)..."
        exec /usr/bin/ssh -F /dev/null -o IdentityAgent=SSH_AUTH_SOCK -o IdentitiesOnly=no -o PreferredAuthentications=publickey -o StrictHostKeyChecking=accept-new "\(sshUser)@\(host)"
        """
        try Data(script.utf8).write(to: commandFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: commandFile.path)
        NSWorkspace.shared.open(commandFile)
    }

    private static func findAvailableLocalPort(startingAt preferred: Int) -> Int {
        for candidate in preferred..<(preferred + 50) {
            let sock = socket(AF_INET, SOCK_STREAM, 0)
            guard sock >= 0 else { continue }
            defer { close(sock) }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(UInt16(candidate).bigEndian)
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let bindResult = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bindResult == 0 {
                return candidate
            }
        }
        return preferred
    }
}
