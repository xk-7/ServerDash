#if os(macOS)
import Foundation
import SwiftData

enum MachineBatchOrganizationError: LocalizedError, Equatable {
    case missingTargets(Int)
    case differentContext

    var errorDescription: String? {
        switch self {
        case .missingTargets(let count): "所选主机中有 \(count) 台已被删除或不再可用。请重新选择后再操作。"
        case .differentContext: "所选主机的数据已变化。请重新选择后再操作。"
        }
    }
}

struct MachineBatchOrganizationRequest: Identifiable {
    let id = UUID()
    let selectedIDs: Set<String>
    var count: Int { selectedIDs.count }

    @MainActor func resolve(machines: [WorkbenchMachine]) throws -> [WorkbenchMachine] {
        var found: Set<String> = []
        let targets = machines.filter { machine in
            guard machine.organizationContext != nil, !machine.organizationIsDeleted else { return false }
            let id = machine.id
            return selectedIDs.contains(id) && found.insert(id).inserted
        }
        let missingCount = selectedIDs.subtracting(found).count
        guard missingCount == 0 else { throw MachineBatchOrganizationError.missingTargets(missingCount) }
        return targets
    }
}

struct MachineOrganizationFields: Equatable {
    let groupName: String
    let tagsText: String
}

struct MachineBatchOrganizationPlan {
    let groupName: String?
    let addedTags: [String]

    init(groupInput: String, tagInput: String, groupNames: [String], tagNames: [String]) {
        let group = MachineOrganization.cleanName(groupInput)
        groupName = group.isEmpty ? nil : groupNames.first {
            $0.localizedCaseInsensitiveCompare(group) == .orderedSame
        } ?? group
        addedTags = tagInput.split(whereSeparator: { ",，;；".contains($0) }).compactMap { value in
            let input = MachineOrganization.cleanName(String(value))
            guard !input.isEmpty else { return nil }
            return tagNames.first { $0.localizedCaseInsensitiveCompare(input) == .orderedSame } ?? input
        }
    }

    func updatedFields(_ current: MachineOrganizationFields, tags: [String]) -> MachineOrganizationFields {
        let existing = Set(tags)
        let combined = existing.union(addedTags)
        return MachineOrganizationFields(
            groupName: groupName ?? current.groupName,
            tagsText: combined == existing ? current.tagsText : combined.sorted().joined(separator: ",")
        )
    }

    @MainActor func changeCount(machines: [WorkbenchMachine], selectedIDs: Set<String>) throws -> Int {
        try MachineBatchOrganizationRequest(selectedIDs: selectedIDs).resolve(machines: machines).filter {
            updatedFields($0.organizationFields, tags: $0.tags) != $0.organizationFields
        }.count
    }

    @MainActor @discardableResult
    func apply(
        machines: [WorkbenchMachine],
        selectedIDs: Set<String>,
        context: ModelContext,
        save: (() throws -> Void)? = nil
    ) throws -> Int {
        let targets = try MachineBatchOrganizationRequest(selectedIDs: selectedIDs).resolve(machines: machines)
        guard targets.allSatisfy({ $0.organizationContext === context }) else {
            throw MachineBatchOrganizationError.differentContext
        }
        let updates = targets.map { machine in
            let previous = machine.organizationFields
            return (machine: machine, previous: previous, next: updatedFields(previous, tags: machine.tags))
        }
        let changed = updates.filter { $0.previous != $0.next }
        guard !changed.isEmpty else { return 0 }
        let additions = try MachineOrganization.prepareInclusions(
            names: updates.map {
                let name = MachineOrganization.cleanName($0.next.groupName)
                return name.isEmpty ? "默认分组" : name
            },
            tags: updates.flatMap { update in
                if addedTags.isEmpty { return update.machine.tags }
                return Array(Set(update.machine.tags + addedTags)).sorted()
            },
            context: context
        )
        additions.insert(into: context)
        changed.forEach { $0.machine.restoreOrganizationFields($0.next) }
        do {
            if let save { try save() } else { try context.save() }
        } catch {
            changed.forEach { $0.machine.restoreOrganizationFields($0.previous) }
            additions.remove(from: context)
            throw error
        }
        return changed.count
    }
}

private extension WorkbenchMachine {
    var organizationFields: MachineOrganizationFields {
        switch self {
        case .ssh(let record): .init(groupName: record.groupName, tagsText: record.tagsText)
        case .rdp(let record): .init(groupName: record.groupName, tagsText: record.tagsText)
        case .vnc(let record): .init(groupName: record.groupName, tagsText: record.tagsText)
        case .serial(let record): .init(groupName: record.groupName, tagsText: record.tagsText)
        }
    }

    @MainActor var organizationContext: ModelContext? {
        switch self {
        case .ssh(let record): record.modelContext
        case .rdp(let record): record.modelContext
        case .vnc(let record): record.modelContext
        case .serial(let record): record.modelContext
        }
    }

    @MainActor var organizationIsDeleted: Bool {
        switch self {
        case .ssh(let record): record.isDeleted
        case .rdp(let record): record.isDeleted
        case .vnc(let record): record.isDeleted
        case .serial(let record): record.isDeleted
        }
    }

    func restoreOrganizationFields(_ fields: MachineOrganizationFields) {
        switch self {
        case .ssh(let record): record.groupName = fields.groupName; record.tagsText = fields.tagsText
        case .rdp(let record): record.groupName = fields.groupName; record.tagsText = fields.tagsText
        case .vnc(let record): record.groupName = fields.groupName; record.tagsText = fields.tagsText
        case .serial(let record): record.groupName = fields.groupName; record.tagsText = fields.tagsText
        }
    }
}
#endif
