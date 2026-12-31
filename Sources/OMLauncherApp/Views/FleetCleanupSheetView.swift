import SwiftUI
import OMLauncherCore

@MainActor
private final class FleetCleanupViewState: ObservableObject {
    @Published var selectedIDs: Set<String> = []
    @Published var showTerminateConfirmation: Bool = false
    @Published var isExecutingBatch: Bool = false
}

struct FleetCleanupSheetView: View {
    @ObservedObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var ui = FleetCleanupViewState()

    private var candidateInstances: [OwnedEC2Instance] {
        store.ownedInstances.filter { $0.state != .terminated }
    }

    private var selectedInstances: [OwnedEC2Instance] {
        candidateInstances.filter { ui.selectedIDs.contains($0.id) }
    }

    private var stoppableSelectedCount: Int {
        selectedInstances.filter { $0.state == .running || $0.state == .pending }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Batch Manage & Clean Up EC2 Instances")
                        .font(.title3.weight(.bold))
                    Text("Quickly stop idle hosts or terminate leftover test instances across all tracked regions.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }
            }
            .padding(16)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            HStack(spacing: 10) {
                Button("Select Stopped & Incomplete") {
                    ui.selectedIDs = Set(
                        candidateInstances
                            .filter { $0.state == .stopped || ($0.omVersion ?? "").isEmpty }
                            .map(\.id)
                    )
                }
                .controlSize(.small)

                Button("Select Expired / Missing keep_until") {
                    ui.selectedIDs = Set(
                        candidateInstances
                            .filter {
                                switch $0.keepUntilStatus() {
                                case .expired, .missing, .invalidFormat: return true
                                default: return false
                                }
                            }
                            .map(\.id)
                    )
                }
                .controlSize(.small)

                Button("Select All") {
                    ui.selectedIDs = Set(candidateInstances.map(\.id))
                }
                .controlSize(.small)

                if !ui.selectedIDs.isEmpty {
                    Button("Clear Selection") {
                        ui.selectedIDs.removeAll()
                    }
                    .controlSize(.small)
                }

                Spacer()

                Text("\(ui.selectedIDs.count) of \(candidateInstances.count) selected")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            if candidateInstances.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 32))
                        .foregroundStyle(.green)
                    Text("No active or stopped EC2 instances to clean up.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(candidateInstances) { inst in
                        Toggle(
                            isOn: Binding(
                                get: { ui.selectedIDs.contains(inst.id) },
                                set: { checked in
                                    if checked { ui.selectedIDs.insert(inst.id) }
                                    else { ui.selectedIDs.remove(inst.id) }
                                }
                            )
                        ) {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 8) {
                                        Text(inst.name)
                                            .font(.callout.weight(.semibold))
                                        InstanceStatePill(state: inst.state)
                                        OMVersionPill(version: inst.omVersion, state: inst.state, compact: true)
                                    }
                                    HStack(spacing: 8) {
                                        Text(inst.instanceId)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                        Text("•")
                                            .foregroundStyle(.tertiary)
                                        Text(inst.region)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Text("•")
                                            .foregroundStyle(.tertiary)
                                        Text(inst.instanceType)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        if let ip = inst.publicIPv4 {
                                            Text("• \(ip)")
                                                .font(.caption.monospaced())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                Spacer()
                                KeepUntilPill(instance: inst)
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }
            }

            Divider()

            HStack(spacing: 12) {
                if ui.isExecutingBatch {
                    ProgressView().controlSize(.small)
                    Text("Applying batch EC2 operation...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()

                Button {
                    Task {
                        ui.isExecutingBatch = true
                        await store.batchStopInstances(selectedInstances)
                        ui.isExecutingBatch = false
                    }
                } label: {
                    Label("Stop Selected (\(stoppableSelectedCount))", systemImage: "stop.fill")
                }
                .disabled(stoppableSelectedCount == 0 || ui.isExecutingBatch)

                Button(role: .destructive) {
                    ui.showTerminateConfirmation = true
                } label: {
                    Label("Terminate Selected (\(selectedInstances.count))...", systemImage: "trash.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(selectedInstances.isEmpty || ui.isExecutingBatch)
            }
            .padding(14)
            .background(Color(nsColor: .controlBackgroundColor))
        }
        .frame(width: 720, height: 500)
        .onAppear {
            ui.selectedIDs = Set(
                candidateInstances
                    .filter { $0.state == .stopped || ($0.state == .running && ($0.omVersion ?? "").isEmpty) }
                    .map(\.id)
            )
        }
        .confirmationDialog(
            "Permanently Terminate \(selectedInstances.count) EC2 Instance(s)?",
            isPresented: $ui.showTerminateConfirmation,
            titleVisibility: .visible
        ) {
            Button("Permanently Terminate \(selectedInstances.count) Instance(s)", role: .destructive) {
                Task {
                    ui.isExecutingBatch = true
                    let targets = selectedInstances
                    await store.batchTerminateInstances(targets)
                    ui.selectedIDs.removeAll()
                    ui.isExecutingBatch = false
                    if store.ownedInstances.isEmpty {
                        dismiss()
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            let summary = selectedInstances.prefix(6).map { "\($0.name) (\($0.instanceId) • \($0.region))" }.joined(separator: "\n")
            Text("This will permanently destroy the selected EC2 instances and their gp3/gp2 EBS volumes:\n\(summary)")
        }
    }
}
