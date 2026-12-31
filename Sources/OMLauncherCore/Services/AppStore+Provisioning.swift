import Foundation

/// Tracks live per-stage and overall elapsed duration for active and completed Ops Manager bootstrap runs.
@MainActor
public final class BootstrapTelemetryTracker: ObservableObject {
    @Published public private(set) var runStartedAt: Date?
    @Published public private(set) var runFinishedAt: Date?
    @Published public private(set) var currentStage: BootstrapStage?
    @Published public private(set) var stageStartedAt: [BootstrapStage: Date] = [:]
    @Published public private(set) var completedDurations: [BootstrapStage: TimeInterval] = [:]

    public init() {}

    public func sync(isRunning: Bool, activeStage: BootstrapStage?, hasError: Bool, isCompleted: Bool, now: Date = Date()) {
        if isRunning {
            if runStartedAt == nil || runFinishedAt != nil {
                runStartedAt = now
                runFinishedAt = nil
                stageStartedAt = [:]
                completedDurations = [:]
                currentStage = nil
            }
            if let stage = activeStage, stage != currentStage {
                if let prev = currentStage, let prevStart = stageStartedAt[prev] {
                    completedDurations[prev] = max(0, now.timeIntervalSince(prevStart))
                }
                for earlier in BootstrapStage.allCases where earlier.rawValue < stage.rawValue {
                    if completedDurations[earlier] == nil, let s = stageStartedAt[earlier] {
                        completedDurations[earlier] = max(0, now.timeIntervalSince(s))
                    }
                }
                if stageStartedAt[stage] == nil {
                    stageStartedAt[stage] = now
                }
                currentStage = stage
            }
        } else if runStartedAt != nil && runFinishedAt == nil && (hasError || isCompleted || activeStage != nil) {
            if let curr = currentStage ?? activeStage, let s = stageStartedAt[curr] {
                completedDurations[curr] = max(0, now.timeIntervalSince(s))
            }
            runFinishedAt = now
        }
    }

    public func stageDuration(_ stage: BootstrapStage, isRunning: Bool, now: Date = Date()) -> TimeInterval? {
        if let done = completedDurations[stage] {
            return done
        }
        if isRunning, currentStage == stage, let start = stageStartedAt[stage] {
            return max(0, now.timeIntervalSince(start))
        }
        return nil
    }

    public func totalElapsed(isRunning: Bool, now: Date = Date()) -> TimeInterval? {
        guard let start = runStartedAt else { return nil }
        let end = runFinishedAt ?? (isRunning ? now : start)
        return max(0, end.timeIntervalSince(start))
    }

    public static func progressFraction(
        activeStage: BootstrapStage?,
        isRunning: Bool,
        isCompleted: Bool,
        hasError: Bool,
        stageElapsed: TimeInterval = 0
    ) -> Double {
        if isCompleted && !hasError {
            return 1.0
        }
        guard let stage = activeStage else {
            return 0.0
        }
        let total = Double(BootstrapStage.allCases.count)
        let base = Double(stage.rawValue - 1) / total
        guard isRunning else {
            return base
        }
        // Smoothly advance within the current stage slice (15% -> 92% asymptotically over ~75s)
        // so longer stages (RPM unpack, AppDB migrations, Jetty startup) never look frozen.
        let intra = 0.15 + 0.77 * (1.0 - exp(-max(0, stageElapsed) / 45.0))
        return min(0.99, base + (intra / total))
    }

    /// Extracts the most recent `[OM-STATUS]` or SSH diagnostic line for live sub-stage UI display.
    public static func latestSubstatus(from logLines: [String]) -> String? {
        for line in logLines.reversed() {
            if let range = line.range(of: "[OM-STATUS]") {
                let clean = line[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { return clean }
            }
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("↳ ") {
                return String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    public static func formatConsoleLine(_ line: String) -> String {
        if let range = line.range(of: "[OM-STATUS]") {
            let clean = line[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            return "  ↳ \(clean)"
        }
        return line
    }

    public static func shouldAutoExpandConsole(currentlyExpanded: Bool, hasError: Bool) -> Bool {
        currentlyExpanded || hasError
    }

    public static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let mins = total / 60
        let secs = total % 60
        if mins > 0 {
            return String(format: "%d:%02d", mins, secs)
        }
        return "\(secs)s"
    }
}

@MainActor
extension AppStore {
    /// Pre-warms VPCs, AMIs, KeyPairs, Subnets, and Security Groups for the active region in the background
    /// so opening the Provision Wizard is instantaneous.
    public func prewarmSelectedRegionInfrastructure() async {
        let profile = preferences.selectedProfile
        let region = preferences.selectedRegion
        guard callerIdentity != nil, !profile.isEmpty, !region.isEmpty else { return }
        if awsService.cachedRegionSnapshot(profile: profile, region: region) != nil {
            return
        }
        let (snap, _) = await awsService.loadRegionSnapshot(profile: profile, region: region, forceRefresh: false)
        if let recVPC = snap.recommendedVPC {
            _ = await awsService.loadVPCChildren(
                profile: profile,
                region: region,
                vpcId: recVPC.vpcId,
                forceRefresh: false
            )
        }
    }
}
