import SwiftUI
import AppKit
import OMLauncherCore

@MainActor
private final class BootstrapConsoleState: ObservableObject {
    @Published var showConsoleLogs: Bool = false
    @Published var logSearchText: String = ""
    @Published var autoScrollLogs: Bool = true
    @Published var didCopyLogs: Bool = false
}

struct BootstrapProgressSheetView: View {
    @ObservedObject var store: AppStore
    var onBackToEdit: (() -> Void)? = nil
    let onClose: () -> Void

    @StateObject private var telemetry = BootstrapTelemetryTracker()
    @StateObject private var ui = BootstrapConsoleState()

    private var isCompletedSuccess: Bool {
        !store.isBootstrapRunning && store.bootstrapError == nil && store.bootstrapCompletedURL != nil
    }

    private var displayedLogs: [(Int, String)] {
        let indexed = Array(store.bootstrapLogLines.enumerated())
        let q = ui.logSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return indexed }
        return indexed.filter { $0.1.lowercased().contains(q) }
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            let now = context.date
            let activeStageElapsed = store.activeBootstrapStage
                .flatMap { telemetry.stageDuration($0, isRunning: store.isBootstrapRunning, now: now) } ?? 0
            let progress = BootstrapTelemetryTracker.progressFraction(
                activeStage: store.activeBootstrapStage,
                isRunning: store.isBootstrapRunning,
                isCompleted: isCompletedSuccess,
                hasError: store.bootstrapError != nil,
                stageElapsed: activeStageElapsed
            )
            let liveSubstatus = BootstrapTelemetryTracker.latestSubstatus(from: store.bootstrapLogLines)

            VStack(alignment: .leading, spacing: 14) {
                headerRow(now: now, progress: progress)

                ProgressView(value: progress, total: 1.0)
                    .tint(store.bootstrapError != nil ? .red : (isCompletedSuccess ? .green : .accentColor))

                stagesChecklist(now: now, liveSubstatus: liveSubstatus)

                if let err = store.bootstrapError {
                    NoticeBannerView(
                        tone: .error,
                        title: "Setup Interrupted",
                        message: err
                    )
                }

                if let readyURL = store.bootstrapCompletedURL {
                    HStack(spacing: 12) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.title2)
                            .foregroundStyle(.green)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Ops Manager Is Ready")
                                .font(.callout.weight(.bold))
                            Text(readyURL.absoluteString)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        Spacer()
                        Button {
                            NSWorkspace.shared.open(readyURL)
                        } label: {
                            Label("Open First-Time Registration", systemImage: "safari.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                    }
                    .padding(12)
                    .background(Color.green.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }

                collapsibleConsoleSection

                Spacer(minLength: 0)
            }
            .padding(20)
            .frame(width: 760, height: ui.showConsoleLogs ? 640 : 450)
            .animation(.easeInOut(duration: 0.18), value: ui.showConsoleLogs)
            .onAppear {
                ui.showConsoleLogs = BootstrapTelemetryTracker.shouldAutoExpandConsole(
                    currentlyExpanded: ui.showConsoleLogs,
                    hasError: store.bootstrapError != nil
                )
                telemetry.sync(
                    isRunning: store.isBootstrapRunning,
                    activeStage: store.activeBootstrapStage,
                    hasError: store.bootstrapError != nil,
                    isCompleted: isCompletedSuccess,
                    now: now
                )
            }
            .onChange(of: store.bootstrapError) { _, newErr in
                ui.showConsoleLogs = BootstrapTelemetryTracker.shouldAutoExpandConsole(
                    currentlyExpanded: ui.showConsoleLogs,
                    hasError: newErr != nil
                )
            }
            .onChange(of: store.activeBootstrapStage) { _, newStage in
                telemetry.sync(
                    isRunning: store.isBootstrapRunning,
                    activeStage: newStage,
                    hasError: store.bootstrapError != nil,
                    isCompleted: isCompletedSuccess
                )
            }
            .onChange(of: store.isBootstrapRunning) { _, running in
                telemetry.sync(
                    isRunning: running,
                    activeStage: store.activeBootstrapStage,
                    hasError: store.bootstrapError != nil,
                    isCompleted: isCompletedSuccess
                )
            }
        }
    }

    private func headerRow(now: Date, progress: Double) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 10) {
                    Text(
                        store.isBootstrapRunning
                            ? "Setting Up Ops Manager..."
                            : (isCompletedSuccess ? "Ops Manager Ready" : "Setup Summary")
                    )
                    .font(.title3.weight(.bold))

                    if let totalSecs = telemetry.totalElapsed(isRunning: store.isBootstrapRunning, now: now) {
                        Label(BootstrapTelemetryTracker.formatDuration(totalSecs), systemImage: "stopwatch")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.secondary.opacity(0.14))
                            .clipShape(Capsule())
                    }

                    Text("\(Int((progress * 100).rounded()))%")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if let id = store.activeBootstrapInstanceId {
                    Text("Instance: \(id)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }

            Spacer()

            if !store.isBootstrapRunning {
                if store.bootstrapError != nil {
                    if store.activeBootstrapInstanceId != nil {
                        Button {
                            Task { await store.allowMyIPAndRetryActiveBootstrap() }
                        } label: {
                            Label("Allow My IP & Retry", systemImage: "shield.lefthalf.filled.badge.checkmark")
                        }
                        .buttonStyle(.bordered)

                        Button("Retry Setup") {
                            Task { await store.retryActiveBootstrapInstance() }
                        }
                        .buttonStyle(.borderedProminent)
                    } else if let onBackToEdit {
                        Button("← Edit Configuration", action: onBackToEdit)
                            .buttonStyle(.borderedProminent)
                    }
                }
                Button("Close", action: onClose)
            } else {
                if store.activeBootstrapStage == .waitingForSSH,
                   let instId = store.activeBootstrapInstanceId,
                   let inst = store.ownedInstances.first(where: { $0.instanceId == instId }) {
                    Button {
                        Task { await store.authorizeMyPublicIPForInstance(inst) }
                    } label: {
                        Label("Allow My IP (:22 & :8080)", systemImage: "shield.lefthalf.filled.badge.checkmark")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                Button("Minimize", action: onClose)
                    .controlSize(.small)
                    .help("Continue setup in the background")
            }
        }
    }

    private func stagesChecklist(now: Date, liveSubstatus: String?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(BootstrapStage.allCases) { stage in
                let isCurrent = store.activeBootstrapStage == stage && store.isBootstrapRunning
                HStack(alignment: .top, spacing: 10) {
                    stageIcon(for: stage)
                        .frame(width: 16, height: 16)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(stage.rawValue). \(stage.title)")
                            .font(.callout.weight(isCurrent ? .semibold : .regular))
                            .foregroundStyle(stageTextColor(for: stage, isCurrent: isCurrent))

                        if isCurrent {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(Color.accentColor)
                                    .frame(width: 5, height: 5)
                                Text(liveSubstatus ?? stage.subtitleHint)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(Color.accentColor)
                                    .lineLimit(2)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.accentColor.opacity(0.10))
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                        }
                    }

                    Spacer()

                    if let dur = telemetry.stageDuration(stage, isRunning: store.isBootstrapRunning, now: now) {
                        Text(BootstrapTelemetryTracker.formatDuration(dur))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(isCurrent ? Color.primary : Color.secondary)
                    }
                }
                .padding(.vertical, 1)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func stageTextColor(for stage: BootstrapStage, isCurrent: Bool) -> Color {
        if isCompletedSuccess { return Color.primary }
        let currentRaw = store.activeBootstrapStage?.rawValue ?? 0
        if isCurrent || stage.rawValue < currentRaw {
            return Color.primary
        }
        return Color.secondary
    }

    // MARK: - Collapsible Console Logs (Collapsed by Default, Auto-Expanded on Error)

    private var collapsibleConsoleSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    ui.showConsoleLogs.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: ui.showConsoleLogs ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.bold))
                            .frame(width: 12)
                        Text(ui.showConsoleLogs ? "Hide Live Console Logs" : "Show Live Console Logs (\(store.bootstrapLogLines.count) lines)")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(Color.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer()

                if ui.showConsoleLogs {
                    TextField("Filter...", text: $ui.logSearchText)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.mini)
                        .frame(width: 140)

                    Toggle("Auto-scroll", isOn: $ui.autoScrollLogs)
                        .controlSize(.mini)
                        .font(.caption2)

                    Button {
                        let text = store.bootstrapLogLines.joined(separator: "\n")
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                        ui.didCopyLogs = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            ui.didCopyLogs = false
                        }
                    } label: {
                        Label(ui.didCopyLogs ? "Copied" : "Copy", systemImage: ui.didCopyLogs ? "checkmark" : "doc.on.doc")
                    }
                    .controlSize(.mini)
                    .disabled(store.bootstrapLogLines.isEmpty)
                }
            }

            if ui.showConsoleLogs {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(displayedLogs, id: \.0) { idx, line in
                                Text(BootstrapTelemetryTracker.formatConsoleLine(line))
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(logLineColor(line))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(idx)
                            }
                        }
                        .padding(10)
                        .textSelection(.enabled)
                    }
                    .frame(minHeight: 160, maxHeight: 220)
                    .background(Color.black.opacity(0.9))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .onChange(of: store.bootstrapLogLines.count) { _, newCount in
                        if ui.autoScrollLogs, ui.logSearchText.isEmpty, newCount > 0 {
                            proxy.scrollTo(newCount - 1, anchor: .bottom)
                        }
                    }
                }
            }
        }
    }

    private func logLineColor(_ line: String) -> Color {
        if line.contains("ERROR:") || line.contains("FAILED") {
            return Color(red: 1.0, green: 0.45, blue: 0.45)
        }
        if line.contains("NOTICE:") || line.contains("WARNING") {
            return Color(red: 1.0, green: 0.82, blue: 0.4)
        }
        if line.contains("[OM-STAGE") || line.contains("complete!") || line.contains("OM_READY_VERSION=") {
            return Color(red: 0.45, green: 0.95, blue: 0.65)
        }
        if line.contains("[OM-STATUS]") {
            return Color(red: 0.55, green: 0.84, blue: 1.0)
        }
        return .white.opacity(0.92)
    }

    @ViewBuilder
    private func stageIcon(for stage: BootstrapStage) -> some View {
        let currentRaw = store.activeBootstrapStage?.rawValue ?? 0
        if isCompletedSuccess {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        } else if stage.rawValue < currentRaw {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        } else if stage.rawValue == currentRaw {
            if store.isBootstrapRunning {
                ProgressView().controlSize(.small)
            } else if store.bootstrapError != nil {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
            } else {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
        } else {
            Image(systemName: "circle").foregroundStyle(.tertiary)
        }
    }
}
