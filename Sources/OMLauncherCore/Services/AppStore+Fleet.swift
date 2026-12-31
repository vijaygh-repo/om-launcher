import Foundation
import AppKit

@MainActor
extension AppStore {
    // MARK: - Fleet Filtering, Region Grouping & Summary Metrics

    public var distinctInstanceRegions: [String] {
        Array(Set(ownedInstances.map(\.region))).sorted()
    }

    public func count(for filter: FleetFilter, referenceDate: Date = Date()) -> Int {
        ownedInstances.filter { filter.matches($0, referenceDate: referenceDate) }.count
    }

    public func filteredInstances(
        searchText: String,
        filter: FleetFilter,
        regionFilter: String = "",
        referenceDate: Date = Date()
    ) -> [OwnedEC2Instance] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let reg = regionFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        return ownedInstances.filter { inst in
            if !reg.isEmpty && inst.region != reg {
                return false
            }
            guard filter.matches(inst, referenceDate: referenceDate) else { return false }
            guard !q.isEmpty else { return true }
            return inst.name.lowercased().contains(q)
                || inst.instanceId.lowercased().contains(q)
                || inst.region.lowercased().contains(q)
                || inst.instanceType.lowercased().contains(q)
                || (inst.omVersion?.lowercased().contains(q) ?? false)
                || (inst.publicIPv4?.lowercased().contains(q) ?? false)
                || (inst.privateIPv4?.lowercased().contains(q) ?? false)
        }
    }

    // MARK: - Additional EC2 & Batch Fleet Operations

    public func rebootEC2Instance(_ instance: OwnedEC2Instance) async {
        busyInstanceIDs.insert(instance.instanceId)
        defer { busyInstanceIDs.remove(instance.instanceId) }

        do {
            await sshService.stopTunnel(instanceId: instance.instanceId)
            activeTunnels = sshService.activeTunnelsSnapshot()
            try await awsService.rebootInstance(
                profile: preferences.selectedProfile,
                region: instance.region,
                instanceId: instance.instanceId
            )
            runtimeStatuses.removeValue(forKey: instance.instanceId)
            await refreshOwnedInstances()
        } catch {
            presentError("Failed to Reboot Instance", error)
        }
    }

    public func batchStopInstances(_ instances: [OwnedEC2Instance]) async {
        let stoppable = instances.filter { $0.state == .running || $0.state == .pending }
        guard !stoppable.isEmpty else { return }

        for inst in stoppable {
            busyInstanceIDs.insert(inst.instanceId)
            await sshService.stopTunnel(instanceId: inst.instanceId)
            runtimeStatuses.removeValue(forKey: inst.instanceId)
        }
        activeTunnels = sshService.activeTunnelsSnapshot()
        defer {
            for inst in stoppable { busyInstanceIDs.remove(inst.instanceId) }
        }

        let byRegion = Dictionary(grouping: stoppable, by: \.region)
        var errors: [String] = []
        for (region, group) in byRegion {
            do {
                try await awsService.stopInstances(
                    profile: preferences.selectedProfile,
                    region: region,
                    instanceIds: group.map(\.instanceId)
                )
            } catch {
                errors.append("\(region): \(LogRedactor.redact(error.localizedDescription))")
            }
        }
        await refreshOwnedInstances()
        if !errors.isEmpty {
            alertTitle = "Batch Stop Completed with Errors"
            alertMessage = errors.joined(separator: "\n")
        }
    }

    public func batchTerminateInstances(_ instances: [OwnedEC2Instance]) async {
        let terminable = instances.filter { $0.state != .terminated }
        guard !terminable.isEmpty else { return }

        for inst in terminable {
            busyInstanceIDs.insert(inst.instanceId)
            await sshService.stopTunnel(instanceId: inst.instanceId)
            runtimeStatuses.removeValue(forKey: inst.instanceId)
            instanceLogs.removeValue(forKey: inst.instanceId)
        }
        activeTunnels = sshService.activeTunnelsSnapshot()
        defer {
            for inst in terminable { busyInstanceIDs.remove(inst.instanceId) }
        }

        let byRegion = Dictionary(grouping: terminable, by: \.region)
        var errors: [String] = []
        for (region, group) in byRegion {
            do {
                try await awsService.terminateInstances(
                    profile: preferences.selectedProfile,
                    region: region,
                    instanceIds: group.map(\.instanceId)
                )
                for inst in group {
                    registry.removeRecord(instanceId: inst.instanceId, region: region)
                }
            } catch {
                errors.append("\(region): \(LogRedactor.redact(error.localizedDescription))")
            }
        }
        await refreshOwnedInstances()
        if !errors.isEmpty {
            alertTitle = "Batch Termination Completed with Errors"
            alertMessage = errors.joined(separator: "\n")
        }
    }

    // MARK: - Non-Blocking Host Health Probing, URL Sync & Configurable Logs

    public func autoProbeRuntimeStatusIfNeeded(_ instance: OwnedEC2Instance) async {
        guard runtimeStatuses[instance.instanceId] == nil,
              !busyInstanceIDs.contains(instance.instanceId),
              instance.state == .running,
              let pubIP = instance.publicIPv4,
              let keyName = instance.keyName,
              hasStoredKey(forKeyPair: keyName)
        else { return }

        if let status = try? await sshService.inspectHostStatus(
            host: pubIP,
            sshUser: instance.sshUser,
            keyPairName: keyName
        ) {
            runtimeStatuses[instance.instanceId] = status
        }
    }

    public func syncInstanceCentralURLToPublicIP(_ instance: OwnedEC2Instance) async {
        guard let pubIP = instance.publicIPv4, let keyName = instance.keyName else { return }
        busyInstanceIDs.insert(instance.instanceId)
        defer { busyInstanceIDs.remove(instance.instanceId) }

        do {
            let newCentral = "http://\(pubIP):8080"
            try await sshService.syncCentralURL(
                host: pubIP,
                sshUser: instance.sshUser,
                keyPairName: keyName,
                newCentralURL: newCentral
            )
            await refreshInstanceRuntimeStatus(instance)
        } catch {
            presentError("Failed to Sync mms.centralUrl", error)
        }
    }

    public func loadRecentOMLogs(_ instance: OwnedEC2Instance, lineLimit: Int) async {
        guard let pubIP = instance.publicIPv4, let keyName = instance.keyName else { return }
        busyInstanceIDs.insert(instance.instanceId)
        defer { busyInstanceIDs.remove(instance.instanceId) }

        do {
            let logs = try await sshService.fetchRecentOMLogs(
                host: pubIP,
                sshUser: instance.sshUser,
                keyPairName: keyName,
                lines: lineLimit
            )
            instanceLogs[instance.instanceId] = logs
        } catch {
            presentError("Failed to Fetch Ops Manager Logs", error)
        }
    }
}
