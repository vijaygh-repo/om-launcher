import Foundation
import Testing
@testable import OMLauncherCore

@Suite("OMLauncherCore Behavior Tests")
struct OMLauncherCoreTests {
    @Test("Release catalog sorts multi-digit patches numerically and marks latest per major")
    func releaseCatalogNumericSortingAndMajorLatestFlags() {
        let catalog = OMReleaseCatalogService().bundledReleases()

        let v9 = OMReleaseCatalogService.filter(releases: catalog, major: .v9)
        let v8 = OMReleaseCatalogService.filter(releases: catalog, major: .v8)
        let v7 = OMReleaseCatalogService.filter(releases: catalog, major: .v7)

        #expect(!v9.isEmpty)
        #expect(!v8.isEmpty)
        #expect(!v7.isEmpty)

        #expect(v9.first?.semanticVersion == "9.0.3")
        #expect(v9.first?.isLatestInMajor == true)
        #expect(v9.dropFirst().contains(where: \.isLatestInMajor) == false)

        #expect(v8.first?.semanticVersion == "8.0.29")
        #expect(v8.first?.isLatestInMajor == true)

        let idx10 = v8.firstIndex(where: { $0.semanticVersion == "8.0.10" })
        let idx9 = v8.firstIndex(where: { $0.semanticVersion == "8.0.9" })
        #expect(idx10 != nil && idx9 != nil)
        if let idx10, let idx9 {
            #expect(idx10 < idx9)
        }

        #expect(v7.first?.semanticVersion == "7.0.23")
        #expect(v7.first?.recommendedAppDBSeries == "7.0")
        #expect(v9.first?.recommendedAppDBSeries == "8.0")
    }

    @Test("AWS SSO config parser resolves sso-session inheritance and caller owner handle")
    func awsConfigSSOParsingAndCallerIdentityOwnerExtraction() {
        let sampleConfig = """
        [default]
        region = us-east-1

        [sso-session mongo-sso]
        sso_start_url = https://corp.awsapps.com/start
        sso_region = us-east-1

        [profile om-dev]
        sso_session = mongo-sso
        sso_account_id = 123456789012
        sso_role_name = PowerUserAccess
        region = eu-west-1
        """

        let profiles = AWSCLIService.parseAWSConfig(contents: sampleConfig)
        #expect(profiles.count == 2)
        #expect(profiles.first?.name == "om-dev")
        #expect(profiles.first?.isSSO == true)
        #expect(profiles.first?.ssoStartURL == "https://corp.awsapps.com/start")
        #expect(profiles.first?.region == "eu-west-1")

        let identity = AWSCallerIdentity(
            userId: "AROAEXAMPLE:vijay.kaushik@mongodb.com",
            account: "123456789012",
            arn: "arn:aws:sts::123456789012:assumed-role/AWSReservedSSO_PowerUser_12345/vijay.kaushik@mongodb.com"
        )
        #expect(identity.inferredOwnerHandle == "vijay.kaushik")
    }

    @Test("3-tier EC2 ownership resolution honors owner tag, CloudTrail fallback, and keep_until")
    func threeTierOwnershipResolutionAndKeepUntilStatus() throws {
        let describeJSON = """
        {
          "Reservations": [
            {
              "Instances": [
                {
                  "InstanceId": "i-ownedbytag",
                  "InstanceType": "m6i.xlarge",
                  "State": { "Name": "running" },
                  "PublicIpAddress": "54.10.20.30",
                  "KeyName": "gen",
                  "Tags": [
                    { "Key": "Name", "Value": "om-9-test" },
                    { "Key": "owner", "Value": "vijay.kaushik" },
                    { "Key": "keep_until", "Value": "2027-01-03" },
                    { "Key": "om-launcher:om-version", "Value": "9.0.3" }
                  ]
                },
                {
                  "InstanceId": "i-someoneelse",
                  "InstanceType": "m6i.xlarge",
                  "State": { "Name": "running" },
                  "Tags": [
                    { "Key": "owner", "Value": "another.engineer" }
                  ]
                },
                {
                  "InstanceId": "i-cloudtrailmatch",
                  "InstanceType": "m7i.xlarge",
                  "State": { "Name": "stopped" },
                  "Tags": [
                    { "Key": "Name", "Value": "untagged-om" }
                  ]
                }
              ]
            }
          ]
        }
        """.data(using: .utf8)!

        let resolved = try AWSCLIService.resolveOwnedInstances(
            describeInstancesJSON: describeJSON,
            region: "us-east-1",
            ownerIdentifiers: ["vijay.kaushik", "vijay.kaushik@mongodb.com"],
            cloudTrailInstanceCreators: [
                "i-cloudtrailmatch": "vijay.kaushik@mongodb.com",
                "i-someoneelse": "vijay.kaushik@mongodb.com"
            ],
            localInstanceIDs: ["i-someoneelse"]
        )

        #expect(resolved.map(\.instanceId) == ["i-ownedbytag", "i-cloudtrailmatch"])
        #expect(resolved[0].omVersion == "9.0.3")
        #expect(resolved[0].ownershipSource.needsTagReconciliation == false)
        #expect(resolved[1].ownershipSource.needsTagReconciliation == true)

        let fmt = ISO8601DateFormatter()
        let refDate = fmt.date(from: "2026-12-26T00:00:00Z")!
        #expect(resolved[0].keepUntilStatus(referenceDate: refDate) == .valid(daysRemaining: 8))
        #expect(resolved[1].keepUntilStatus(referenceDate: refDate) == .missing)
    }

    @Test("AWS Price List parser extracts On-Demand rate and includes gp3 + Public IPv4 cost")
    func awsPricingExtractionAndCostMath() {
        let samplePriceListJSON = """
        {
          "PriceList": [
            "{\\"terms\\":{\\"OnDemand\\":{\\"OFFER1\\":{\\"priceDimensions\\":{\\"DIM1\\":{\\"pricePerUnit\\":{\\"USD\\":\\"0.1920000000\\"}}}}}}}"
          ]
        }
        """.data(using: .utf8)!

        let extracted = AWSCLIService.extractFirstUSDPriceFromPricingJSON(samplePriceListJSON)
        #expect(extracted == 0.192)

        let estimate = AWSCostEstimate(
            region: "us-east-1",
            instanceType: "m6i.xlarge",
            storageGiB: 100,
            includesPublicIPv4: true,
            computeHourlyUSD: 0.192,
            ebsGP3PerGBMonthUSD: 0.08,
            pricingSource: "Test"
        )
        #expect(abs((estimate.storageMonthlyUSD ?? 0) - 8.0) < 0.001)
        #expect(abs((estimate.runningMonthlyUSD ?? 0) - 151.81) < 0.01)
    }

    @Test("Colocated 3-node AppDB memory plan and AL2023 bootstrap script preserve First-Time Registration")
    func colocatedMemoryPlanAndBootstrapScriptGuarantees() {
        let plan16 = AppDBMemoryPlan.calculate(instanceMemoryGiB: 16, memberCount: 3)
        let combinedGiB = plan16.totalAppDBCacheGB + (Double(plan16.omJavaHeapMB) / 1024.0)
        #expect(combinedGiB < 12.0)
        #expect(plan16.perNodeWiredTigerCacheGB >= 1.0)

        let release = OMReleaseCatalogService().bundledReleases().first!
        let script = BootstrapScriptBuilder.buildScript(
            omRelease: release,
            appDBSeries: "8.0",
            appDBEdition: .community,
            centralURL: "http://203.0.113.10:8080",
            instanceMemoryGiB: 16
        )

        #expect(script.contains("sudo mkdir -p /etc/init.d"))
        #expect(script.contains("replSetName: appdb"))
        #expect(script.contains("127.0.0.1:27017,127.0.0.1:27018,127.0.0.1:27019"))
        #expect(script.contains("http://203.0.113.10:8080"))
        #expect(!script.contains("mms.ignoreInitialUiSetup=true"))
    }

    @Test("LogRedactor strips PEM private key blocks and AWS session tokens")
    func privateKeyAndSecretRedaction() {
        let sampleOutput = """
        Connecting with key:
        -----BEGIN OPENSSH PRIVATE KEY-----
        b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
        -----END OPENSSH PRIVATE KEY-----
        aws_session_token = FwoGZXIvYXdzEBYaDExampleSecretTokenValue123
        Done.
        """
        let redacted = LogRedactor.redact(sampleOutput)
        #expect(!redacted.contains("b3BlbnNzaC1rZXktdjE"))
        #expect(!redacted.contains("FwoGZXIvYXdz"))
        #expect(redacted.contains("[REDACTED PRIVATE KEY]"))
        #expect(redacted.contains("[REDACTED]"))
    }

    @Test("SystemCommandRunner drains >64 KB stdout and stderr without pipe deadlock when onOutputLine is nil")
    func commandRunnerDrainsLargeOutputWithoutDeadlock() async throws {
        let runner = SystemCommandRunner()
        let stdoutBytes = 524_288
        let stderrBytes = 131_072

        let result = try await runner.run(
            executable: "/bin/sh",
            arguments: [
                "-c",
                "head -c \(stdoutBytes) /dev/zero | tr '\\0' 'A'; head -c \(stderrBytes) /dev/zero | tr '\\0' 'B' >&2"
            ],
            timeout: 10
        )

        #expect(result.isSuccess)
        #expect(result.stdout.utf8.count == stdoutBytes)
        #expect(result.stderr.utf8.count == stderrBytes)
    }

    @Test("SystemCommandRunner enforces timeout and propagates Swift Task cancellation")
    func commandRunnerTimeoutAndTaskCancellation() async throws {
        let runner = SystemCommandRunner()

        do {
            _ = try await runner.run(
                executable: "/bin/sleep",
                arguments: ["10"],
                timeout: 0.25
            )
            Issue.record("Expected CommandError.timedOut to be thrown")
        } catch let CommandError.timedOut(command, seconds) {
            #expect(command == "sleep")
            #expect(abs(seconds - 0.25) < 0.01)
        }

        let cancelledTask = Task {
            try await runner.run(
                executable: "/bin/sleep",
                arguments: ["10"],
                timeout: 30
            )
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        cancelledTask.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await cancelledTask.value
        }
    }

    @Test("AWSCLIService projects AMI fields via --query and includes subcommand/region in timeout errors")
    func awsCLIServiceProjectedAMIQueryAndTimeoutContext() async throws {
        final class MockRunner: CommandRunning, @unchecked Sendable {
            var lastArguments: [String] = []
            var lastTimeout: TimeInterval?
            var shouldTimeout = false

            func run(
                executable: String,
                arguments: [String],
                environment: [String: String]?,
                stdinData: Data?,
                timeout: TimeInterval?,
                onOutputLine: (@Sendable (String) -> Void)?
            ) async throws -> CommandResult {
                lastArguments = arguments
                lastTimeout = timeout
                if shouldTimeout {
                    throw CommandError.timedOut(command: "aws", seconds: timeout ?? 0)
                }
                let json = """
                {
                  "Images": [
                    {
                      "ImageId": "ami-0123456789abcdef0",
                      "Name": "al2023-ami-2023.6.20250101.0-kernel-6.1-x86_64",
                      "Description": null,
                      "CreationDate": "2025-01-01T00:00:00.000Z",
                      "Architecture": "x86_64",
                      "RootDeviceName": null
                    },
                    {
                      "ImageId": "ami-minimal123",
                      "Name": "al2023-ami-minimal-2023.6-kernel-6.1-x86_64",
                      "Description": null,
                      "CreationDate": "2025-02-01T00:00:00.000Z",
                      "Architecture": "x86_64",
                      "RootDeviceName": "/dev/xvda"
                    }
                  ]
                }
                """
                return CommandResult(exitCode: 0, stdout: json, stderr: "")
            }
        }

        let mock = MockRunner()
        let service = AWSCLIService(runner: mock)

        let amis = try await service.listAmazonLinux2023AMIs(profile: "dev", region: "us-east-1")
        #expect(amis.count == 1)
        #expect(amis.first?.imageId == "ami-0123456789abcdef0")
        #expect(amis.first?.rootDeviceName == "/dev/xvda")
        #expect(mock.lastTimeout == 90)
        #expect(mock.lastArguments.contains("--query"))
        #expect(mock.lastArguments.contains("--no-cli-pager"))
        #expect(mock.lastArguments.contains("Name=image-type,Values=machine"))

        mock.shouldTimeout = true
        do {
            _ = try await service.listAmazonLinux2023AMIs(profile: "dev", region: "us-east-1")
            Issue.record("Expected timeout error")
        } catch {
            #expect(error.localizedDescription == "aws ec2 describe-images (us-east-1) timed out after 90s.")
        }
    }

    @Test("Subnets prioritize standard AZs ahead of Local Zones and provisionInstance falls back from gp3 to gp2 on VolumeTypeNotAvailableInZone")
    func localZoneSubnetOrderingAndGP3ToGP2Fallback() async throws {
        final class ZoneMockRunner: CommandRunning, @unchecked Sendable {
            var runInstancesCalls: [[String]] = []

            func run(
                executable: String,
                arguments: [String],
                environment: [String: String]?,
                stdinData: Data?,
                timeout: TimeInterval?,
                onOutputLine: (@Sendable (String) -> Void)?
            ) async throws -> CommandResult {
                if arguments.contains("describe-subnets") {
                    let json = """
                    {
                      "Subnets": [
                        {
                          "SubnetId": "subnet-del-lz",
                          "VpcId": "vpc-1",
                          "CidrBlock": "172.31.64.0/20",
                          "AvailabilityZone": "ap-south-1-del-1a",
                          "MapPublicIpOnLaunch": true,
                          "AvailableIpAddressCount": 4090,
                          "Tags": null
                        },
                        {
                          "SubnetId": "subnet-mum-1a",
                          "VpcId": "vpc-1",
                          "CidrBlock": "172.31.0.0/20",
                          "AvailabilityZone": "ap-south-1a",
                          "MapPublicIpOnLaunch": true,
                          "AvailableIpAddressCount": 4090,
                          "Tags": null
                        }
                      ]
                    }
                    """
                    return CommandResult(exitCode: 0, stdout: json, stderr: "")
                }

                if arguments.contains("run-instances") {
                    runInstancesCalls.append(arguments)
                    let bdmIdx = arguments.firstIndex(of: "--block-device-mappings")!
                    let bdmJSON = arguments[bdmIdx + 1]
                    if bdmJSON.contains("\"gp3\"") {
                        return CommandResult(
                            exitCode: 254,
                            stdout: "",
                            stderr: "An error occurred (VolumeTypeNotAvailableInZone) when calling the RunInstances operation: Instance launch can not be fulfilled as 'gp3' volumes are not supported in this zone."
                        )
                    }
                    return CommandResult(
                        exitCode: 0,
                        stdout: #"{"Instances":[{"InstanceId":"i-0fallbackgp2ok"}]}"#,
                        stderr: ""
                    )
                }

                return CommandResult(exitCode: 1, stdout: "", stderr: "Unexpected command")
            }
        }

        let mock = ZoneMockRunner()
        let service = AWSCLIService(runner: mock)

        let subnets = try await service.listSubnets(profile: "dev", region: "ap-south-1", vpcId: "vpc-1")
        #expect(subnets.map(\.subnetId) == ["subnet-mum-1a", "subnet-del-lz"])
        #expect(subnets[0].isLocalOrWavelengthZone == false)
        #expect(subnets[1].isLocalOrWavelengthZone == true)
        #expect(subnets[1].displayLabel.contains("[Local/Wavelength Zone]"))

        let release = OMReleaseCatalogService().bundledReleases().first!
        let ami = AWSAMI(
            imageId: "ami-123",
            name: "al2023-ami-2023.6-x86_64",
            description: "AL2023",
            creationDate: "2025-01-01",
            architecture: "x86_64",
            rootDeviceName: "/dev/xvda"
        )
        let config = ProvisionConfiguration(
            profileName: "dev",
            region: "ap-south-1",
            vpcId: "vpc-1",
            subnetId: "subnet-del-lz",
            securityGroupIds: ["sg-1"],
            ami: ami,
            instanceType: "m6i.xlarge",
            storageGiB: 50,
            volumeType: .gp3,
            keyPairName: "gen",
            instanceName: "om-test",
            keepUntilDateString: "2027-01-03",
            omRelease: release,
            appDBSeries: "8.0"
        )

        final class NoticeBox: @unchecked Sendable {
            var notices: [String] = []
        }
        let box = NoticeBox()
        let instanceId = try await service.provisionInstance(config: config) { msg in
            box.notices.append(msg)
        }

        #expect(instanceId == "i-0fallbackgp2ok")
        #expect(mock.runInstancesCalls.count == 2)
        #expect(box.notices.count == 1)
        #expect(box.notices[0].contains("gp2"))
    }

    @Test("waitForInstanceRunning resolves owner-tagged instance without filtering it out and waits for Public IPv4")
    func waitForInstanceRunningResolvesTaggedInstanceAndPublicIP() async throws {
        final class WaitMockRunner: CommandRunning, @unchecked Sendable {
            var describePollCount = 0

            func run(
                executable: String,
                arguments: [String],
                environment: [String: String]?,
                stdinData: Data?,
                timeout: TimeInterval?,
                onOutputLine: (@Sendable (String) -> Void)?
            ) async throws -> CommandResult {
                if arguments.contains("wait") {
                    return CommandResult(exitCode: 0, stdout: "", stderr: "")
                }
                if arguments.contains("describe-instances") {
                    describePollCount += 1
                    let publicIPField = describePollCount >= 2 ? "\"13.232.10.20\"" : "null"
                    let json = """
                    {
                      "Reservations": [
                        {
                          "Instances": [
                            {
                              "InstanceId": "i-01477557f1972d044",
                              "InstanceType": "m6i.xlarge",
                              "State": { "Name": "running" },
                              "PublicIpAddress": \(publicIPField),
                              "PrivateIpAddress": "172.31.12.34",
                              "KeyName": "gen",
                              "Tags": [
                                { "Key": "Name", "Value": "om-9-0-3-vijay" },
                                { "Key": "owner", "Value": "vijay.kaushik" },
                                { "Key": "keep_until", "Value": "2027-01-03" },
                                { "Key": "om-launcher:om-version", "Value": "9.0.3" }
                              ]
                            }
                          ]
                        }
                      ]
                    }
                    """
                    return CommandResult(exitCode: 0, stdout: json, stderr: "")
                }
                return CommandResult(exitCode: 1, stdout: "", stderr: "Unexpected")
            }
        }

        let mock = WaitMockRunner()
        let service = AWSCLIService(runner: mock)

        let running = try await service.waitForInstanceRunning(
            profile: "dev",
            region: "ap-south-1",
            instanceId: "i-01477557f1972d044",
            ownerIdentifiers: ["vijay.kaushik"],
            requirePublicIP: true
        )

        #expect(running.instanceId == "i-01477557f1972d044")
        #expect(running.publicIPv4 == "13.232.10.20")
        #expect(running.ownerTagValue == "vijay.kaushik")
        #expect(mock.describePollCount == 2)
    }

    @Test("KeyVaultService checks key existence without reading secret payload and caches decrypted keys per session")
    func keyVaultExistenceDoesNotDecryptAndCachesReads() async throws {
        final class CountingSecretStore: SecretStoring, @unchecked Sendable {
            var storage: [String: Data] = ["vijay": Data("secret-pem".utf8)]
            var containsCallCount = 0
            var loadSecretCallCount = 0

            func containsSecret(account: String) -> Bool {
                containsCallCount += 1
                return storage[account] != nil
            }

            func saveSecret(_ data: Data, account: String) throws {
                storage[account] = data
            }

            func loadSecret(account: String) throws -> Data? {
                loadSecretCallCount += 1
                return storage[account]
            }

            func deleteSecret(account: String) throws {
                storage.removeValue(forKey: account)
            }
        }

        final class AgentMockRunner: CommandRunning, @unchecked Sendable {
            func run(
                executable: String,
                arguments: [String],
                environment: [String: String]?,
                stdinData: Data?,
                timeout: TimeInterval?,
                onOutputLine: (@Sendable (String) -> Void)?
            ) async throws -> CommandResult {
                if executable.hasSuffix("ssh-agent") && arguments.contains("-s") {
                    return CommandResult(exitCode: 0, stdout: "SSH_AUTH_SOCK=/tmp/mock.sock; export SSH_AUTH_SOCK;\nSSH_AGENT_PID=0; export SSH_AGENT_PID;\n", stderr: "")
                }
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
        }

        let store = CountingSecretStore()
        let tempMeta = FileManager.default.temporaryDirectory.appendingPathComponent("kv-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempMeta) }

        let vault = KeyVaultService(secretStore: store, runner: AgentMockRunner(), metadataURL: tempMeta)

        // Repeated UI existence checks must NEVER decrypt secret data (loadSecretCallCount == 0).
        #expect(vault.hasKeyInVault(forKeyPair: "vijay") == true)
        #expect(vault.hasKeyInVault(forKeyPair: "vijay") == true)
        #expect(vault.hasKeyInVault(forKeyPair: "missing") == false)
        #expect(store.loadSecretCallCount == 0)
        #expect(store.containsCallCount == 3)

        // Multiple SSH sessions for the same key pair should only read from Keychain once per app session.
        let h1 = try await vault.startEphemeralAgent(forKeyPair: "vijay")
        await vault.stopEphemeralAgent(h1)
        let h2 = try await vault.startEphemeralAgent(forKeyPair: "vijay")
        await vault.stopEphemeralAgent(h2)
        #expect(store.loadSecretCallCount == 1)
    }

    @Test("waitForSSHReady isolates ~/.ssh/config via -F /dev/null and fails fast on Permission denied, and authorizeIngressForInstance handles duplicate rules idempotently")
    func sshConfigIsolationFastFailAndIdempotentSGIngress() async throws {
        final class SSHAndAWSMockRunner: CommandRunning, @unchecked Sendable {
            var sshInvocations: [[String]] = []
            var awsInvocations: [[String]] = []

            func run(
                executable: String,
                arguments: [String],
                environment: [String: String]?,
                stdinData: Data?,
                timeout: TimeInterval?,
                onOutputLine: (@Sendable (String) -> Void)?
            ) async throws -> CommandResult {
                if executable.hasSuffix("ssh-agent") && arguments.contains("-s") {
                    return CommandResult(exitCode: 0, stdout: "SSH_AUTH_SOCK=/tmp/mock.sock; export SSH_AUTH_SOCK;\nSSH_AGENT_PID=0; export SSH_AGENT_PID;\n", stderr: "")
                }
                if executable.hasSuffix("ssh-add") || executable.hasSuffix("ssh-agent") {
                    return CommandResult(exitCode: 0, stdout: "", stderr: "")
                }
                if executable == "/usr/bin/ssh" {
                    sshInvocations.append(arguments)
                    return CommandResult(exitCode: 255, stdout: "", stderr: "ec2-user@13.127.37.228: Permission denied (publickey).")
                }
                if executable == "aws" {
                    awsInvocations.append(arguments)
                    if arguments.contains("describe-instances") {
                        return CommandResult(
                            exitCode: 0,
                            stdout: #"{"Reservations":[{"Instances":[{"SecurityGroups":[{"GroupId":"sg-0abc123"}]}]}]}"#,
                            stderr: ""
                        )
                    }
                    if arguments.contains("authorize-security-group-ingress") && arguments.contains("22") {
                        return CommandResult(
                            exitCode: 254,
                            stdout: "",
                            stderr: "An error occurred (InvalidPermission.Duplicate) when calling the AuthorizeSecurityGroupIngress operation"
                        )
                    }
                    return CommandResult(exitCode: 0, stdout: #"{"Return":true}"#, stderr: "")
                }
                return CommandResult(exitCode: 1, stdout: "", stderr: "Unexpected")
            }
        }

        let mockRunner = SSHAndAWSMockRunner()
        let memStore = InMemorySecretStore()
        try memStore.saveSecret(Data("mock-pem".utf8), account: "vijay")
        let tempMeta = FileManager.default.temporaryDirectory.appendingPathComponent("kv-ssh-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempMeta) }

        let vault = KeyVaultService(secretStore: memStore, runner: mockRunner, metadataURL: tempMeta)
        let sshService = SSHOperationsService(keyVault: vault, runner: mockRunner)

        final class DiagBox: @unchecked Sendable {
            var messages: [String] = []
        }
        let diagBox = DiagBox()

        do {
            try await sshService.waitForSSHReady(
                host: "13.127.37.228",
                sshUser: "ec2-user",
                keyPairName: "vijay",
                maxAttempts: 20,
                onDiagnostic: { msg in diagBox.messages.append(msg) }
            )
            Issue.record("Expected fast-fail error on Permission denied (publickey)")
        } catch {
            #expect(error.localizedDescription.contains("authentication rejected"))
        }

        // Must fail fast at attempt 3 rather than exhausting all 20 attempts, and pass -F /dev/null + IdentityAgent=SSH_AUTH_SOCK.
        #expect(mockRunner.sshInvocations.count == 3)
        #expect(mockRunner.sshInvocations.first?.contains("/dev/null") == true)
        #expect(mockRunner.sshInvocations.first?.contains("IdentityAgent=SSH_AUTH_SOCK") == true)
        #expect(!diagBox.messages.isEmpty)

        let awsService = AWSCLIService(runner: mockRunner)
        let sgId = try await awsService.authorizeIngressForInstance(
            profile: "dev",
            region: "ap-south-1",
            instanceId: "i-055fb18cf86bd2f95",
            allowedCIDR: "203.0.113.5/32",
            allowPort8080: true
        )
        #expect(sgId == "sg-0abc123")
        #expect(mockRunner.awsInvocations.count == 3)
    }

    @Test("All bootstrap stages pass bash -n validation, avoid AL2023 curl-minimal conflicts, and configure real OM 9 mms.conf & conf-mms.properties")
    func bootstrapStagesEndToEndSyntaxAndConfigExecution() async throws {
        let runner = SystemCommandRunner()
        let catalog = OMReleaseCatalogService().bundledReleases()
        let om9 = OMReleaseCatalogService.filter(releases: catalog, major: .v9).first!
        let om8 = OMReleaseCatalogService.filter(releases: catalog, major: .v8).first!
        let om7 = OMReleaseCatalogService.filter(releases: catalog, major: .v7).first!

        for rel in [om9, om8, om7] {
            for edition in AppDBEdition.allCases {
                let script = BootstrapScriptBuilder.buildScript(
                    omRelease: rel,
                    appDBSeries: rel.recommendedAppDBSeries,
                    appDBEdition: edition,
                    centralURL: "http://13.127.37.228:8080",
                    instanceMemoryGiB: 16
                )

                // 1. Validate bash syntax via /bin/bash -n
                let syntaxRes = try await runner.run(
                    executable: "/bin/bash",
                    arguments: ["-n"],
                    stdinData: Data(script.utf8),
                    timeout: 10
                )
                #expect(syntaxRes.isSuccess, "bash -n failed for \(rel.semanticVersion) \(edition.rawValue): \(syntaxRes.stderr)")

                // 2. Verify Stage 3 never passes conflicting 'curl' package in STAGE3_PKGS and includes AL2023 deps
                #expect(!script.contains("shadow-utils curl "))
                for requiredPkg in ["iproute", "ncurses", "openldap-compat", "fontconfig", "freetype", "tzdata", "python3"] {
                    #expect(script.contains(requiredPkg), "Missing AL2023 package \(requiredPkg)")
                }

                // 3. Verify Stage 5 uses disk-backed /var/tmp rather than RAM-backed /tmp
                #expect(script.contains("RPM_FILE=\"/var/tmp/mongodb-mms-"))
                #expect(!script.contains("RPM_FILE=\"/tmp/mongodb-mms-"))

                // 4. Verify Stage 6 preserves uuidRepresentation=standard for OM 8/9 Java driver
                #expect(script.contains("uuidRepresentation=standard"))
            }
        }

        let updateScript = BootstrapScriptBuilder.buildUpdateCentralURLScript(newCentralURL: "http://13.232.99.10:8080")
        let updateSyntax = try await runner.run(
            executable: "/bin/bash",
            arguments: ["-n"],
            stdinData: Data(updateScript.utf8),
            timeout: 10
        )
        #expect(updateSyntax.isSuccess)

        // 5. Execute the actual embedded Python configurators from Stage 6 against real OM 9.0.3 mms.conf & conf-mms.properties templates
        let script9 = BootstrapScriptBuilder.buildScript(
            omRelease: om9,
            appDBSeries: "8.0",
            appDBEdition: .community,
            centralURL: "http://13.127.37.228:8080",
            instanceMemoryGiB: 16
        )

        let pyBlocks: [String] = {
            var blocks: [String] = []
            let lines = script9.components(separatedBy: "\n")
            var collecting = false
            var current: [String] = []
            for line in lines {
                if line.contains("<<'PYEOF'") {
                    collecting = true
                    current = []
                    continue
                }
                if collecting && line.trimmingCharacters(in: .whitespaces) == "PYEOF" {
                    blocks.append(current.joined(separator: "\n"))
                    collecting = false
                    continue
                }
                if collecting {
                    current.append(line)
                }
            }
            return blocks
        }()
        #expect(pyBlocks.count == 2)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("om-stage6-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mmsConfURL = tempDir.appendingPathComponent("mms.conf")
        let realOM9MmsConf = """
        MMS_USER=mongodb-mms
        JAVA_HOME="${APP_DIR}/jdk"
        ENC_KEY_PATH=/etc/mongodb-mms/gen.key
        BASE_PORT=8080
        MMS_HEAP_SIZE=${MMS_HEAP_SIZE:-8096}
        JAVA_MMS_UI_OPTS="${JAVA_MMS_UI_OPTS} ${JAVA_MMS_COMMON_OPTS} -Xss512k -Xmx${MMS_HEAP_SIZE}m -Xms${MMS_HEAP_SIZE}m"
        JAVA_DAEMON_OPTS="${JAVA_DAEMON_OPTS} ${JAVA_MMS_COMMON_OPTS} -DMONGO.BIN.PREFIX="
        """
        try realOM9MmsConf.write(to: mmsConfURL, atomically: true, encoding: .utf8)

        let heapRes = try await runner.run(
            executable: "/usr/bin/python3",
            arguments: ["-", mmsConfURL.path, "6144"],
            stdinData: Data(pyBlocks[0].utf8),
            timeout: 10
        )
        #expect(heapRes.isSuccess, "mms.conf Python updater failed: \(heapRes.stderr)")
        let updatedMmsConf = try String(contentsOf: mmsConfURL, encoding: .utf8)
        #expect(updatedMmsConf.contains("MMS_HEAP_SIZE=6144"))
        #expect(!updatedMmsConf.contains("MMS_HEAP_SIZE=${MMS_HEAP_SIZE:-8096}"))
        #expect(updatedMmsConf.contains("-Xmx1536m"))

        let propURL = tempDir.appendingPathComponent("conf-mms.properties")
        let realOM9Props = """
        mongo.mongoUri=mongodb://127.0.0.1:27017/?maxPoolSize=150&retryWrites=false&retryReads=false&uuidRepresentation=standard
        mongo.ssl=false
        mms.ignoreInitialUiSetup=true
        """
        try realOM9Props.write(to: propURL, atomically: true, encoding: .utf8)

        let expectedURI = "mongodb://127.0.0.1:27017,127.0.0.1:27018,127.0.0.1:27019/?maxPoolSize=150&replicaSet=appdb&retryWrites=false&retryReads=false&uuidRepresentation=standard"
        let propRes = try await runner.run(
            executable: "/usr/bin/python3",
            arguments: ["-", propURL.path, expectedURI, "http://13.127.37.228:8080"],
            stdinData: Data(pyBlocks[1].utf8),
            timeout: 10
        )
        #expect(propRes.isSuccess, "conf-mms.properties Python updater failed: \(propRes.stderr)")
        let updatedProps = try String(contentsOf: propURL, encoding: .utf8)
        #expect(updatedProps.contains("mongo.mongoUri=\(expectedURI)"))
        #expect(updatedProps.contains("mms.centralUrl=http://13.127.37.228:8080"))
        #expect(!updatedProps.contains("ignoreInitialUiSetup"))
    }

    @Test("AppStore.refreshOwnedInstances aggregates instances across toolbar region and locally launched regions")
    @MainActor
    func multiRegionFleetAggregationIncludesLaunchedRegions() async throws {
        final class MultiRegionMockRunner: CommandRunning, @unchecked Sendable {
            func run(
                executable: String,
                arguments: [String],
                environment: [String: String]?,
                stdinData: Data?,
                timeout: TimeInterval?,
                onOutputLine: (@Sendable (String) -> Void)?
            ) async throws -> CommandResult {
                guard let regIdx = arguments.firstIndex(of: "--region"), regIdx + 1 < arguments.count else {
                    return CommandResult(exitCode: 0, stdout: #"{"Reservations":[]}"#, stderr: "")
                }
                let reg = arguments[regIdx + 1]
                if reg == "ap-south-1" {
                    let json = """
                    {
                      "Reservations": [
                        {
                          "Instances": [
                            {
                              "InstanceId": "i-testapsouth1",
                              "InstanceType": "m6i.xlarge",
                              "State": { "Name": "running" },
                              "PrivateIpAddress": "172.31.10.10",
                              "Tags": [
                                { "Key": "Name", "Value": "om-9-0-3-vijay" },
                                { "Key": "owner", "Value": "vijay.kaushik" },
                                { "Key": "keep_until", "Value": "2027-01-03" }
                              ]
                            }
                          ]
                        }
                      ]
                    }
                    """
                    return CommandResult(exitCode: 0, stdout: json, stderr: "")
                }
                return CommandResult(exitCode: 0, stdout: #"{"Reservations":[]}"#, stderr: "")
            }
        }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("om-reg-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let registry = LocalInstanceRegistry(baseDirectory: tempDir)
        var prefs = AppPreferences()
        prefs.selectedProfile = "dev"
        prefs.selectedRegion = "us-east-1" // Toolbar left on us-east-1
        prefs.defaultOwnerTag = "vijay.kaushik"
        registry.savePreferences(prefs)

        // While instances were launched in ap-south-1
        registry.recordLaunch(
            LocalLaunchedInstanceRecord(
                instanceId: "i-testapsouth1",
                region: "ap-south-1",
                omVersion: "9.0.3",
                localTunnelPort: 18080
            )
        )

        let store = AppStore(
            awsService: AWSCLIService(runner: MultiRegionMockRunner()),
            keyVault: KeyVaultService(secretStore: InMemorySecretStore(), metadataURL: tempDir.appendingPathComponent("kv.json")),
            registry: registry
        )

        #expect(store.trackedRegions == ["us-east-1", "ap-south-1"])
        await store.refreshOwnedInstances()
        #expect(store.ownedInstances.map(\.instanceId) == ["i-testapsouth1"])
        #expect(store.ownedInstances.first?.region == "ap-south-1")
    }

    @Test("Region & VPC infrastructure snapshots cache within TTL and select optimal Default VPC, Standard-AZ Subnet, SSH+OM Security Group, and Keychain Key Pair")
    func infrastructureCachingAndSmartDefaultSelection() async throws {
        final class CountingInfraRunner: CommandRunning, @unchecked Sendable {
            let lock = NSLock()
            var callCounts: [String: Int] = [:]

            func run(
                executable: String,
                arguments: [String],
                environment: [String: String]?,
                stdinData: Data?,
                timeout: TimeInterval?,
                onOutputLine: (@Sendable (String) -> Void)?
            ) async throws -> CommandResult {
                let op = arguments.count > 1 ? arguments[1] : "unknown"
                lock.withLock {
                    callCounts[op, default: 0] += 1
                }
                switch op {
                case "describe-vpcs":
                    return CommandResult(
                        exitCode: 0,
                        stdout: #"{"Vpcs":[{"VpcId":"vpc-custom","CidrBlock":"10.0.0.0/16","IsDefault":false,"Tags":[{"Key":"Name","Value":"Custom"}]},{"VpcId":"vpc-default","CidrBlock":"172.31.0.0/16","IsDefault":true,"Tags":null}]}"#,
                        stderr: ""
                    )
                case "describe-images":
                    return CommandResult(
                        exitCode: 0,
                        stdout: #"{"Images":[{"ImageId":"ami-newest","Name":"al2023-ami-2023.6.20261201-kernel-6.1-x86_64","Description":"AL2023","CreationDate":"2026-12-01T00:00:00Z","Architecture":"x86_64","RootDeviceName":"/dev/xvda"}]}"#,
                        stderr: ""
                    )
                case "describe-key-pairs":
                    return CommandResult(
                        exitCode: 0,
                        stdout: #"{"KeyPairs":[{"KeyName":"unimported-key","KeyPairId":"kp-1","KeyFingerprint":null,"KeyType":"rsa"},{"KeyName":"vijay-vault-key","KeyPairId":"kp-2","KeyFingerprint":null,"KeyType":"ed25519"}]}"#,
                        stderr: ""
                    )
                case "describe-subnets":
                    return CommandResult(
                        exitCode: 0,
                        stdout: #"{"Subnets":[{"SubnetId":"subnet-lz","VpcId":"vpc-default","CidrBlock":"172.31.64.0/20","AvailabilityZone":"ap-south-1-del-1a","MapPublicIpOnLaunch":true,"AvailableIpAddressCount":200,"Tags":null},{"SubnetId":"subnet-private-nat","VpcId":"vpc-default","CidrBlock":"172.31.32.0/20","AvailabilityZone":"ap-south-1a","MapPublicIpOnLaunch":true,"AvailableIpAddressCount":200,"Tags":null},{"SubnetId":"subnet-public-std","VpcId":"vpc-default","CidrBlock":"172.31.0.0/20","AvailabilityZone":"ap-south-1b","MapPublicIpOnLaunch":true,"AvailableIpAddressCount":200,"Tags":null}]}"#,
                        stderr: ""
                    )
                case "describe-route-tables":
                    return CommandResult(
                        exitCode: 0,
                        stdout: #"{"RouteTables":[{"Associations":[{"Main":true,"SubnetId":null}],"Routes":[{"DestinationCidrBlock":"0.0.0.0/0","GatewayId":"igw-0main123"}]},{"Associations":[{"Main":false,"SubnetId":"subnet-private-nat"}],"Routes":[{"DestinationCidrBlock":"0.0.0.0/0","GatewayId":"nat-0priv123"}]}]}"#,
                        stderr: ""
                    )
                case "describe-security-groups":
                    return CommandResult(
                        exitCode: 0,
                        stdout: #"{"SecurityGroups":[{"GroupId":"sg-default","GroupName":"default","Description":"AWS default self-ref only","VpcId":"vpc-default","IpPermissions":[{"IpProtocol":"-1","FromPort":null,"ToPort":null,"IpRanges":[]}]},{"GroupId":"sg-stale-ip","GroupName":"old-office-ip","Description":"Stale /32","VpcId":"vpc-default","IpPermissions":[{"IpProtocol":"tcp","FromPort":22,"ToPort":22,"IpRanges":[{"CidrIp":"198.51.100.9/32"}]}]},{"GroupId":"sg-om-ready","GroupName":"om-access","Description":"SSH+OM for current Mac","VpcId":"vpc-default","IpPermissions":[{"IpProtocol":"tcp","FromPort":22,"ToPort":22,"IpRanges":[{"CidrIp":"49.36.10.25/32"}]},{"IpProtocol":"tcp","FromPort":8080,"ToPort":8080,"IpRanges":[{"CidrIp":"49.36.0.0/16"}]}]}]}"#,
                        stderr: ""
                    )
                default:
                    return CommandResult(exitCode: 0, stdout: "{}", stderr: "")
                }
            }
        }

        #expect(IPv4CIDRMatcher.contains(cidr: "0.0.0.0/0", ip: "49.36.10.25") == true)
        #expect(IPv4CIDRMatcher.contains(cidr: "49.36.10.25/32", ip: "49.36.10.25") == true)
        #expect(IPv4CIDRMatcher.contains(cidr: "198.51.100.9/32", ip: "49.36.10.25") == false)
        #expect(IPv4CIDRMatcher.contains(cidr: "49.36.0.0/16", ip: "49.36.10.25") == true)

        let runner = CountingInfraRunner()
        let service = AWSCLIService(
            runner: runner,
            cacheTTLSeconds: 300,
            publicIPProvider: { "49.36.10.25" }
        )

        let (snap1, errs1) = await service.loadRegionSnapshot(profile: "dev", region: "ap-south-1", forceRefresh: false)
        #expect(errs1.isEmpty)
        #expect(snap1.recommendedVPC?.vpcId == "vpc-default")
        #expect(snap1.recommendedAMI?.imageId == "ami-newest")
        #expect(snap1.recommendedKeyPairName(preferredKeyName: "gen", storedKeyNames: ["vijay-vault-key"]) == "vijay-vault-key")

        // Second call hits cache with zero extra AWS CLI invocations
        let (snap2, _) = await service.loadRegionSnapshot(profile: "dev", region: "ap-south-1", forceRefresh: false)
        #expect(snap2 == snap1)
        #expect(runner.callCounts["describe-vpcs"] == 1)
        #expect(runner.callCounts["describe-images"] == 1)

        let (vpcSnap1, vpcErrs) = await service.loadVPCChildren(profile: "dev", region: "ap-south-1", vpcId: "vpc-default", forceRefresh: false)
        #expect(vpcErrs.isEmpty)
        // Must skip subnet-private-nat (NAT gateway, no igw-*) AND subnet-lz (Local Zone) and pick subnet-public-std!
        #expect(vpcSnap1.recommendedSubnet?.subnetId == "subnet-public-std")
        #expect(vpcSnap1.subnets.first(where: { $0.subnetId == "subnet-private-nat" })?.isConfirmedPrivateNoIGW == true)

        // Must reject sg-default (IpProtocol -1 with empty IpRanges) AND sg-stale-ip (different /32) and pick sg-om-ready!
        let defaultSG = vpcSnap1.securityGroups.first(where: { $0.groupId == "sg-default" })
        let staleSG = vpcSnap1.securityGroups.first(where: { $0.groupId == "sg-stale-ip" })
        #expect(defaultSG?.allowsSSH == false)
        #expect(staleSG?.allowsSSH == false)
        #expect(staleSG?.openPortsSummary.contains("not 49.36.10.25") == true)
        #expect(vpcSnap1.recommendedSecurityGroupIds(connectionMode: .directPublicIP) == ["sg-om-ready"])

        // Cached VPC children hit with zero extra AWS CLI calls
        _ = await service.loadVPCChildren(profile: "dev", region: "ap-south-1", vpcId: "vpc-default", forceRefresh: false)
        #expect(runner.callCounts["describe-subnets"] == 1)
        #expect(runner.callCounts["describe-security-groups"] == 1)

        // When no SG allows SSH, recommendedSecurityGroupIds returns empty so UI prompts creating a /32 SG
        let lockedDownSnap = VPCChildrenSnapshot(
            region: "ap-south-1",
            vpcId: "vpc-default",
            subnets: vpcSnap1.subnets,
            securityGroups: [AWSSecurityGroup(groupId: "sg-closed", groupName: "default", description: "", vpcId: "vpc-default", allowsSSH: false, allowsOMHTTP: false, openPortsSummary: "No :22/:8080")]
        )
        #expect(lockedDownSnap.recommendedSecurityGroupIds(connectionMode: .directPublicIP).isEmpty)
    }

    @Test("Fast waitForInstanceRunning handles transient NotFound + pending states without invoking slow 'ec2 wait', and fails fast on terminated")
    func fastAdaptiveWaitForInstanceRunningBehavior() async throws {
        final class FastWaitMockRunner: CommandRunning, @unchecked Sendable {
            var calls: [[String]] = []
            var mode: String = "normal"

            func run(
                executable: String,
                arguments: [String],
                environment: [String: String]?,
                stdinData: Data?,
                timeout: TimeInterval?,
                onOutputLine: (@Sendable (String) -> Void)?
            ) async throws -> CommandResult {
                calls.append(arguments)
                let idx = calls.count
                if mode == "terminated" {
                    return CommandResult(
                        exitCode: 0,
                        stdout: #"{"Reservations":[{"Instances":[{"InstanceId":"i-dead","InstanceType":"m6i.xlarge","State":{"Name":"terminated"},"Tags":[{"Key":"owner","Value":"vijay.kaushik"}]}]}]}"#,
                        stderr: ""
                    )
                }
                if idx == 1 {
                    return CommandResult(exitCode: 254, stdout: "", stderr: "An error occurred (InvalidInstanceID.NotFound) when calling DescribeInstances")
                }
                if idx == 2 {
                    return CommandResult(
                        exitCode: 0,
                        stdout: #"{"Reservations":[{"Instances":[{"InstanceId":"i-fast1","InstanceType":"m6i.xlarge","State":{"Name":"pending"},"PrivateIpAddress":"172.31.1.5","Tags":[{"Key":"owner","Value":"vijay.kaushik"}]}]}]}"#,
                        stderr: ""
                    )
                }
                return CommandResult(
                    exitCode: 0,
                    stdout: #"{"Reservations":[{"Instances":[{"InstanceId":"i-fast1","InstanceType":"m6i.xlarge","State":{"Name":"running"},"PublicIpAddress":"52.66.10.20","PrivateIpAddress":"172.31.1.5","Tags":[{"Key":"owner","Value":"vijay.kaushik"}]}]}]}"#,
                    stderr: ""
                )
            }
        }

        let mock = FastWaitMockRunner()
        let service = AWSCLIService(runner: mock)

        let inst = try await service.waitForInstanceRunning(
            profile: "dev",
            region: "ap-south-1",
            instanceId: "i-fast1",
            ownerIdentifiers: ["vijay.kaushik"],
            requirePublicIP: true,
            maxPolls: 10,
            pollIntervalNanoseconds: 10_000_000 // 10ms for fast unit test
        )
        #expect(inst.publicIPv4 == "52.66.10.20")
        #expect(mock.calls.count == 3)
        // Verify we never invoked the slow 15s-interval 'aws ec2 wait' command
        #expect(mock.calls.allSatisfy { !$0.contains("wait") })

        mock.calls.removeAll()
        mock.mode = "terminated"
        await #expect(throws: AWSServiceError.self) {
            _ = try await service.waitForInstanceRunning(
                profile: "dev",
                region: "ap-south-1",
                instanceId: "i-dead",
                ownerIdentifiers: ["vijay.kaushik"],
                requirePublicIP: true,
                maxPolls: 10,
                pollIntervalNanoseconds: 10_000_000
            )
        }
        #expect(mock.calls.count == 1)
    }

    @Test("Parallel background RPM pre-fetch, wait, and atomic .part promotion execute end-to-end in bash")
    func parallelRPMPrefetchExecutionEndToEnd() async throws {
        let runner = SystemCommandRunner()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("om-prefetch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sourceRPM = tempDir.appendingPathComponent("mock-om.rpm")
        let payload = String(repeating: "MONGODB_OM_RPM_PAYLOAD_", count: 2048)
        try payload.write(to: sourceRPM, atomically: true, encoding: .utf8)

        let targetRPM = tempDir.appendingPathComponent("downloaded.rpm")
        let script = """
        #!/usr/bin/env bash
        set -euo pipefail
        OM_RPM_URL="file://\(sourceRPM.path)"
        RPM_FILE="\(targetRPM.path)"
        RPM_PART="${RPM_FILE}.part"
        RPM_DL_PID=""
        cleanup_bg_prefetch() {
            if [[ -n "${RPM_DL_PID:-}" ]]; then
                kill "$RPM_DL_PID" >/dev/null 2>&1 || true
            fi
        }
        trap cleanup_bg_prefetch EXIT

        (
            curl -fsSL -o "$RPM_PART" "$OM_RPM_URL" && mv -f "$RPM_PART" "$RPM_FILE"
        ) &
        RPM_DL_PID=$!

        # Simulate concurrent OS + AppDB setup work while background download runs
        sleep 0.05

        if [[ -n "${RPM_DL_PID:-}" ]]; then
            wait "$RPM_DL_PID" || true
            RPM_DL_PID=""
        fi
        test -s "$RPM_FILE"
        test ! -e "$RPM_PART"
        echo "PREFETCH_VERIFIED_BYTES=$(wc -c < "$RPM_FILE" | tr -d ' ')"
        """

        let res = try await runner.run(
            executable: "/bin/bash",
            arguments: ["-s"],
            stdinData: Data(script.utf8),
            timeout: 10
        )
        #expect(res.isSuccess, "Prefetch harness failed: \(res.stderr)")
        #expect(res.stdout.contains("PREFETCH_VERIFIED_BYTES=\(payload.utf8.count)"))
    }

    @Test("Fleet filters, multi-region batch stop/terminate, and BootstrapTelemetryTracker work end-to-end")
    @MainActor
    func fleetFilteringBatchCleanupAndTelemetryEndToEnd() async throws {
        final class BatchFleetMockRunner: CommandRunning, @unchecked Sendable {
            var terminatedByRegion: [String: [String]] = [:]
            var stoppedByRegion: [String: [String]] = [:]

            func run(
                executable: String,
                arguments: [String],
                environment: [String: String]?,
                stdinData: Data?,
                timeout: TimeInterval?,
                onOutputLine: (@Sendable (String) -> Void)?
            ) async throws -> CommandResult {
                let regIdx = arguments.firstIndex(of: "--region")
                let region = regIdx.map { arguments[$0 + 1] } ?? "us-east-1"

                if arguments.contains("stop-instances"),
                   let idsIdx = arguments.firstIndex(of: "--instance-ids") {
                    let ids = Array(arguments[(idsIdx + 1)...].prefix { !$0.hasPrefix("--") })
                    stoppedByRegion[region, default: []].append(contentsOf: ids)
                    return CommandResult(exitCode: 0, stdout: #"{"StoppingInstances":[]}"#, stderr: "")
                }

                if arguments.contains("terminate-instances"),
                   let idsIdx = arguments.firstIndex(of: "--instance-ids") {
                    let ids = Array(arguments[(idsIdx + 1)...].prefix { !$0.hasPrefix("--") })
                    terminatedByRegion[region, default: []].append(contentsOf: ids)
                    return CommandResult(exitCode: 0, stdout: #"{"TerminatingInstances":[]}"#, stderr: "")
                }

                if arguments.contains("describe-instances") {
                    if region == "ap-south-1" {
                        let terminated = Set(terminatedByRegion["ap-south-1"] ?? [])
                        let stopped = Set(stoppedByRegion["ap-south-1"] ?? [])
                        var instancesJSON: [String] = []
                        if !terminated.contains("i-run-incomplete") {
                            let st = stopped.contains("i-run-incomplete") ? "stopped" : "running"
                            instancesJSON.append(#"{"InstanceId":"i-run-incomplete","InstanceType":"m6i.xlarge","State":{"Name":"\#(st)"},"Tags":[{"Key":"Name","Value":"om-incomplete"},{"Key":"owner","Value":"vijay.kaushik"},{"Key":"keep_until","Value":"2027-01-10"}]}"#)
                        }
                        if !terminated.contains("i-stopped-old") {
                            instancesJSON.append(#"{"InstanceId":"i-stopped-old","InstanceType":"m6i.xlarge","State":{"Name":"stopped"},"Tags":[{"Key":"Name","Value":"om-old"},{"Key":"owner","Value":"vijay.kaushik"},{"Key":"keep_until","Value":"2026-01-01"},{"Key":"om-launcher:om-version","Value":"8.0.29"}]}"#)
                        }
                        return CommandResult(exitCode: 0, stdout: "{\"Reservations\":[{\"Instances\":[\(instancesJSON.joined(separator: ","))]}]}", stderr: "")
                    }
                    return CommandResult(
                        exitCode: 0,
                        stdout: #"{"Reservations":[{"Instances":[{"InstanceId":"i-healthy-om9","InstanceType":"m6i.xlarge","State":{"Name":"running"},"Tags":[{"Key":"Name","Value":"om-prod-9"},{"Key":"owner","Value":"vijay.kaushik"},{"Key":"keep_until","Value":"2027-02-01"},{"Key":"om-launcher:om-version","Value":"9.0.3"}]}]}]}"#,
                        stderr: ""
                    )
                }
                return CommandResult(exitCode: 0, stdout: "{}", stderr: "")
            }
        }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("om-batch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let registry = LocalInstanceRegistry(baseDirectory: tempDir)
        var prefs = AppPreferences()
        prefs.selectedProfile = "dev"
        prefs.selectedRegion = "us-east-1"
        prefs.defaultOwnerTag = "vijay.kaushik"
        registry.savePreferences(prefs)
        registry.recordLaunch(LocalLaunchedInstanceRecord(instanceId: "i-run-incomplete", region: "ap-south-1", omVersion: "9.0.3", localTunnelPort: 18080))
        registry.recordLaunch(LocalLaunchedInstanceRecord(instanceId: "i-stopped-old", region: "ap-south-1", omVersion: "8.0.29", localTunnelPort: 18081))

        let mock = BatchFleetMockRunner()
        let store = AppStore(
            awsService: AWSCLIService(runner: mock),
            keyVault: KeyVaultService(secretStore: InMemorySecretStore(), metadataURL: tempDir.appendingPathComponent("kv.json")),
            registry: registry
        )

        await store.refreshOwnedInstances()
        #expect(store.ownedInstances.count == 3)
        #expect(store.distinctInstanceRegions == ["ap-south-1", "us-east-1"])

        let refDate = ISO8601DateFormatter().date(from: "2026-12-31T00:00:00Z")!
        #expect(store.count(for: .running, referenceDate: refDate) == 2)
        #expect(store.count(for: .stopped, referenceDate: refDate) == 1)
        // i-run-incomplete (running with nil omVersion) + i-stopped-old (expired keep_until) => 2 attention items
        #expect(store.count(for: .needsAttention, referenceDate: refDate) == 2)
        #expect(store.filteredInstances(searchText: "9.0.3", filter: .all, referenceDate: refDate).map(\.instanceId) == ["i-healthy-om9"])

        // Batch terminate the two ap-south-1 test instances in a single grouped AWS call
        let toClean = store.ownedInstances.filter { $0.region == "ap-south-1" }
        await store.batchTerminateInstances(toClean)
        #expect(Set(mock.terminatedByRegion["ap-south-1"] ?? []) == ["i-run-incomplete", "i-stopped-old"])
        #expect(store.ownedInstances.map(\.instanceId) == ["i-healthy-om9"])
        #expect(registry.listRecords().isEmpty)

        // Verify BootstrapTelemetryTracker stage timing & progress math
        let tracker = BootstrapTelemetryTracker()
        let t0 = Date(timeIntervalSince1970: 1_000)
        tracker.sync(isRunning: true, activeStage: .launchingInstance, hasError: false, isCompleted: false, now: t0)
        tracker.sync(isRunning: true, activeStage: .waitingForSSH, hasError: false, isCompleted: false, now: t0.addingTimeInterval(12))
        tracker.sync(isRunning: false, activeStage: .verifyingWebUI, hasError: false, isCompleted: true, now: t0.addingTimeInterval(195))

        #expect(tracker.completedDurations[.launchingInstance] == 12)
        #expect(tracker.totalElapsed(isRunning: false, now: t0.addingTimeInterval(300)) == 195)
        #expect(BootstrapTelemetryTracker.formatDuration(195) == "3:15")
        #expect(BootstrapTelemetryTracker.progressFraction(activeStage: .verifyingWebUI, isRunning: false, isCompleted: true, hasError: false) == 1.0)
    }

    @Test("Stage 7 (MigrationRunner) and Stage 8 (ServerMain/Jetty) emit distinct stage transitions, live [OM-STATUS] snippets, and smooth intra-stage progress")
    @MainActor
    func stage7And8MigrationToJettyVisibilityEndToEnd() async throws {
        #expect(BootstrapStage.allCases.count == 8)
        #expect(BootstrapStage.runningMigrations.rawValue == 7)
        #expect(BootstrapStage.verifyingWebUI.rawValue == 8)

        // 1. Verify smooth intra-stage progress advances monotonically during long stages without freezing
        let p0 = BootstrapTelemetryTracker.progressFraction(activeStage: .runningMigrations, isRunning: true, isCompleted: false, hasError: false, stageElapsed: 0)
        let p30 = BootstrapTelemetryTracker.progressFraction(activeStage: .runningMigrations, isRunning: true, isCompleted: false, hasError: false, stageElapsed: 30)
        let p75 = BootstrapTelemetryTracker.progressFraction(activeStage: .runningMigrations, isRunning: true, isCompleted: false, hasError: false, stageElapsed: 75)
        let pStage8 = BootstrapTelemetryTracker.progressFraction(activeStage: .verifyingWebUI, isRunning: true, isCompleted: false, hasError: false, stageElapsed: 30)
        #expect(p0 < p30 && p30 < p75 && p75 < pStage8 && pStage8 < 1.0)

        // 2. Verify SSHOperationsService.executeBootstrapScript parses all 8 stage markers & [OM-STATUS] lines
        final class StreamMockRunner: CommandRunning, @unchecked Sendable {
            func run(
                executable: String,
                arguments: [String],
                environment: [String: String]?,
                stdinData: Data?,
                timeout: TimeInterval?,
                onOutputLine: (@Sendable (String) -> Void)?
            ) async throws -> CommandResult {
                if executable == "/usr/bin/ssh" {
                    let lines = [
                        "[OM-STAGE 3/8] Preparing Amazon Linux 2023...",
                        "[OM-STAGE 4/8] Installing MongoDB 8.0...",
                        "[OM-STAGE 5/8] Downloading & installing Ops Manager 9.0.3 RPM...",
                        "[OM-STATUS] Pre-fetching Ops Manager RPM in background: 1280 MB / ~1965 MB written to /var/tmp...",
                        "[OM-STAGE 6/8] Configuring conf-mms.properties & launching mongodb-mms...",
                        "[OM-STAGE 7/8] Running initial Ops Manager AppDB schema migrations...",
                        "[OM-STATUS] MigrationRunner JVM (PID 4120) • Building AppDB schema & indexes (148 log lines) — Running migration CreateIndexOnHosts",
                        "[OM-STAGE 8/8] Starting Ops Manager Jetty web server & verifying :8080 UI...",
                        "[OM-STATUS] ServerMain JVM (PID 4399) • Wiring Guice & starting Jetty on :8080 (312 log lines) — Started ServerConnector@8080",
                        "OM_READY_VERSION=9.0.3"
                    ]
                    for l in lines {
                        onOutputLine?(l)
                    }
                    return CommandResult(exitCode: 0, stdout: lines.joined(separator: "\n"), stderr: "")
                }
                if executable.hasSuffix("ssh-agent") && arguments.contains("-s") {
                    return CommandResult(exitCode: 0, stdout: "SSH_AUTH_SOCK=/tmp/mock.sock; export SSH_AUTH_SOCK;\nSSH_AGENT_PID=0; export SSH_AGENT_PID;\n", stderr: "")
                }
                return CommandResult(exitCode: 0, stdout: "", stderr: "")
            }
        }

        let memStore = InMemorySecretStore()
        try memStore.saveSecret(Data("mock-pem".utf8), account: "vijay")
        let tempMeta = FileManager.default.temporaryDirectory.appendingPathComponent("kv-s78-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempMeta) }

        let mockRunner = StreamMockRunner()
        let vault = KeyVaultService(secretStore: memStore, runner: mockRunner, metadataURL: tempMeta)
        let ssh = SSHOperationsService(keyVault: vault, runner: mockRunner)

        final class StageCapture: @unchecked Sendable {
            let lock = NSLock()
            var stages: [BootstrapStage] = []
            var logs: [String] = []
        }
        let capture = StageCapture()

        let detectedVer = try await ssh.executeBootstrapScript(
            host: "13.233.55.86",
            sshUser: "ec2-user",
            keyPairName: "vijay",
            scriptContent: "echo ok",
            onStageDetected: { st in capture.lock.withLock { capture.stages.append(st) } },
            onLogLine: { ln in capture.lock.withLock { capture.logs.append(ln) } }
        )

        #expect(detectedVer == "9.0.3")
        #expect(capture.stages == [.preparingOS, .configuringAppDB, .installingOpsManager, .startingOpsManager, .runningMigrations, .verifyingWebUI])
        #expect(BootstrapTelemetryTracker.latestSubstatus(from: capture.logs)?.contains("Started ServerConnector@8080") == true)
        #expect(BootstrapTelemetryTracker.formatConsoleLine("[OM-STATUS] Hello world") == "  ↳ Hello world")

        // 3. Execute the exact bash awk/sed snippet extraction against realistic OM logs under set -euo pipefail
        let sysRunner = SystemCommandRunner()
        let logDir = FileManager.default.temporaryDirectory.appendingPathComponent("om-logs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: logDir) }

        let migLog = logDir.appendingPathComponent("mms-migration.log")
        try ("""
        2026-12-31T12:00:01.123+0000 [main] INFO  com.xgen.cloud.migration.MigrationRunner - Running migration AddAutomationConfigIndex
        \tat java.base/java.lang.Thread.run(Thread.java:1583)
        Caused by: ignored
        """ + "\n").write(to: migLog, atomically: true, encoding: .utf8)

        let snippetScript = """
        set -euo pipefail
        MIG_LINES=$(wc -l < "\(migLog.path)" 2>/dev/null | tr -d ' ' || true)
        MIG_SNIP=$(tail -n 20 "\(migLog.path)" 2>/dev/null | awk 'NF && !/^\\tat / && !/^Caused by:/ {line=$0} END {print line}' | sed -E 's/^[0-9T:.,+-]+[[:space:]]+(\\[[^]]+\\][[:space:]]+)?([A-Z]+[[:space:]]+)?//' | cut -c1-88 || true)
        echo "LINES=${MIG_LINES}|SNIP=${MIG_SNIP}"
        """
        let bashRes = try await sysRunner.run(executable: "/bin/bash", arguments: ["-s"], stdinData: Data(snippetScript.utf8), timeout: 10)
        #expect(bashRes.isSuccess)
        #expect(bashRes.stdout.contains("LINES=3|"))
        #expect(bashRes.stdout.contains("Running migration AddAutomationConfigIndex"))
    }

    @Test("Quick Launch summary strip, 1-click remediation vs auto-advanced disclosure, compact sidebar retention labels, and console auto-expand work end-to-end")
    @MainActor
    func quickLaunchSummaryCompactRetentionAndConsoleAutoExpand() {
        let vpc = AWSVPC(vpcId: "vpc-1", name: "main", cidrBlock: "172.31.0.0/16", isDefault: true)
        let pubSub = AWSSubnet(
            subnetId: "subnet-pub",
            vpcId: "vpc-1",
            name: nil,
            cidrBlock: "172.31.0.0/20",
            availabilityZone: "ap-south-1a",
            mapPublicIpOnLaunch: true,
            availableIpAddressCount: 250,
            region: "ap-south-1",
            hasInternetGatewayRoute: true
        )
        let readySG = AWSSecurityGroup(
            groupId: "sg-ready",
            groupName: "om-sg",
            description: "Ready",
            vpcId: "vpc-1",
            allowsSSH: true,
            allowsOMHTTP: true,
            openPortsSummary: "Allows SSH:22, OM:8080"
        )
        let closedSG = AWSSecurityGroup(
            groupId: "sg-closed",
            groupName: "default",
            description: "Default",
            vpcId: "vpc-1",
            allowsSSH: false,
            allowsOMHTTP: false,
            openPortsSummary: "No external :22/:8080"
        )
        let ami = AWSAMI(
            imageId: "ami-al2023",
            name: "al2023-ami-2023.6",
            description: "AL2023",
            creationDate: "2026-12-01",
            architecture: "x86_64",
            rootDeviceName: "/dev/xvda"
        )
        let cost = AWSCostEstimate(
            region: "ap-south-1",
            instanceType: "m6i.xlarge",
            storageGiB: 100,
            volumeType: .gp3,
            includesPublicIPv4: true,
            computeHourlyUSD: 0.192,
            ebsGP3PerGBMonthUSD: 0.08,
            pricingSource: "Test"
        )

        // 1. Fully ready Quick Launch keeps Advanced collapsed and displays compact summary + cost badge
        let ready = ProvisionQuickSummary.evaluate(
            isSignedIn: true,
            isLoadingInfra: false,
            infraError: nil,
            vpc: vpc,
            subnet: pubSub,
            selectedSGs: [readySG],
            ami: ami,
            keyPairName: "gen",
            hasKeyMaterial: true,
            storageGiB: 100,
            volumeType: .gp3,
            appDBSeries: "8.0",
            connectionMode: .directPublicIP,
            costEstimate: cost
        )
        #expect(ready.isReady == true)
        #expect(ready.remediation == nil)
        #expect(ready.shouldAutoExpandAdvanced == false)
        #expect(ready.summaryText == "Default VPC · Public ap-south-1a · SG Ready ✓ · Key 'gen' ✓ · 100 GB gp3 · AppDB 8.0")
        #expect(ready.costBadgeText?.contains("/day") == true)

        // 2. Missing SG offers 1-click inline .createRestrictedSG button WITHOUT forcing Advanced open
        let missingSG = ProvisionQuickSummary.evaluate(
            isSignedIn: true,
            isLoadingInfra: false,
            infraError: nil,
            vpc: vpc,
            subnet: pubSub,
            selectedSGs: [closedSG],
            ami: ami,
            keyPairName: "gen",
            hasKeyMaterial: true,
            storageGiB: 100,
            volumeType: .gp3,
            appDBSeries: "8.0",
            connectionMode: .directPublicIP,
            costEstimate: cost
        )
        #expect(missingSG.isReady == false)
        #expect(missingSG.remediation == .createRestrictedSG)
        #expect(missingSG.shouldAutoExpandAdvanced == false)

        // 3. Private No-IGW subnet automatically expands Advanced Settings so user notices
        let privSub = AWSSubnet(
            subnetId: "subnet-priv",
            vpcId: "vpc-1",
            name: nil,
            cidrBlock: "172.31.64.0/20",
            availabilityZone: "ap-south-1b",
            mapPublicIpOnLaunch: false,
            availableIpAddressCount: 250,
            region: "ap-south-1",
            hasInternetGatewayRoute: false
        )
        let nonStandard = ProvisionQuickSummary.evaluate(
            isSignedIn: true,
            isLoadingInfra: false,
            infraError: nil,
            vpc: vpc,
            subnet: privSub,
            selectedSGs: [readySG],
            ami: ami,
            keyPairName: "gen",
            hasKeyMaterial: true,
            storageGiB: 100,
            volumeType: .gp3,
            appDBSeries: "8.0",
            connectionMode: .directPublicIP,
            costEstimate: nil
        )
        #expect(nonStandard.shouldAutoExpandAdvanced == true)

        // 4. Compact 2-line sidebar retention labels
        let refDate = ISO8601DateFormatter().date(from: "2026-12-31T00:00:00Z")!
        let validInst = OwnedEC2Instance(
            instanceId: "i-1",
            name: "om-test",
            state: .running,
            instanceType: "m6i.xlarge",
            region: "ap-south-1",
            availabilityZone: "ap-south-1a",
            publicIPv4: "13.233.1.2",
            publicDNS: nil,
            privateIPv4: "172.31.1.2",
            keyName: "gen",
            sshUser: "ec2-user",
            launchTime: nil,
            ownerTagValue: "vijay.kaushik",
            keepUntilTagValue: "2027-01-05",
            omVersion: "9.0.3",
            omBuildVersion: nil,
            appDBVersion: "8.0",
            connectionMode: .directPublicIP,
            ownershipSource: .ownerTag(key: "owner", value: "vijay.kaushik"),
            tags: [:]
        )
        #expect(validInst.compactRetentionLabel(referenceDate: refDate) == "5d left")

        // 5. Console log disclosure stays collapsed by default and auto-expands on error
        #expect(BootstrapTelemetryTracker.shouldAutoExpandConsole(currentlyExpanded: false, hasError: false) == false)
        #expect(BootstrapTelemetryTracker.shouldAutoExpandConsole(currentlyExpanded: false, hasError: true) == true)
        #expect(BootstrapTelemetryTracker.shouldAutoExpandConsole(currentlyExpanded: true, hasError: false) == true)
    }
}

