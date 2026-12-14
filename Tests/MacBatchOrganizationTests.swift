#if os(macOS)
import Foundation
import SwiftData
import XCTest
@testable import ServerDash

@MainActor
final class MacBatchOrganizationTests: XCTestCase {
    private enum SaveFailure: Error { case fixture }

    func testMixedProtocolsSaveOneBatchWithCanonicalNamesAndLeaveUnselectedAlone() throws {
        let context = try context()
        let targets = try machines(context: context)
        let unselected = ServerRecord(name: "Unselected", host: "192.0.2.20", username: "fixture", groupName: "Original", tagsText: "old")
        context.insert(unselected)
        context.insert(MachineGroupRecord(name: "Production"))
        context.insert(MachineTagRecord(name: "Ready"))
        try context.save()
        let ids = Set(targets.map(\.id))
        let rows = targets + [targets[0], .ssh(unselected)]
        let plan = MachineBatchOrganizationPlan(groupInput: " production \n", tagInput: "ready, new， ready", groupNames: ["Production"], tagNames: ["Ready"])
        var saves = 0

        XCTAssertEqual(try plan.changeCount(machines: rows, selectedIDs: ids), 4)
        XCTAssertEqual(try plan.apply(machines: rows, selectedIDs: ids, context: context, save: {
            saves += 1
            try context.save()
        }), 4)

        XCTAssertEqual(saves, 1)
        XCTAssertTrue(targets.allSatisfy { $0.group == "Production" && $0.tags == ["Ready", "new", "old"] })
        XCTAssertEqual(unselected.groupName, "Original")
        XCTAssertEqual(unselected.tagsText, "old")
        XCTAssertEqual(Set(try context.fetch(FetchDescriptor<MachineGroupRecord>()).map(\.name)), ["Production"])
        XCTAssertEqual(Set(try context.fetch(FetchDescriptor<MachineTagRecord>()).map(\.name)), ["Ready", "new", "old"])
        let reloaded = ModelContext(context.container)
        XCTAssertEqual(try reloaded.fetch(FetchDescriptor<ServerRecord>()).first { $0.id == targets[0].uuid }?.groupName, "Production")
        XCTAssertEqual(try reloaded.fetch(FetchDescriptor<RDPConnectionRecord>()).first?.tagsText, "Ready,new,old")
        XCTAssertEqual(try reloaded.fetch(FetchDescriptor<VNCConnectionRecord>()).first?.groupName, "Production")
        XCTAssertEqual(try reloaded.fetch(FetchDescriptor<SerialConnectionRecord>()).first?.tagsText, "Ready,new,old")
    }

    func testRequestKeepsOriginalSelectionAndDeduplicatesRepeatedRows() throws {
        let context = try context()
        let first = server("First"), second = server("Second")
        context.insert(first)
        context.insert(second)
        try context.save()
        let rows: [WorkbenchMachine] = [.ssh(first), .ssh(second)]
        var selectedIDs: Set<String> = [rows[0].id]
        let request = MachineBatchOrganizationRequest(selectedIDs: selectedIDs)
        selectedIDs = [rows[1].id]
        let plan = MachineBatchOrganizationPlan(groupInput: "New", tagInput: "", groupNames: [], tagNames: [])

        XCTAssertEqual(request.count, 1)
        XCTAssertEqual(try request.resolve(machines: [rows[1], rows[0], rows[0]]).map(\.id), [rows[0].id])
        XCTAssertEqual(try plan.apply(machines: rows, selectedIDs: request.selectedIDs, context: context), 1)
        XCTAssertEqual(first.groupName, "New")
        XCTAssertEqual(second.groupName, "Original")
        XCTAssertEqual(selectedIDs, [rows[1].id])
    }

    func testMissingTargetRejectsWholeBatchBeforeAnyMutationOrSave() throws {
        let context = try context()
        let first = server("First"), removed = server("Removed")
        context.insert(first)
        context.insert(removed)
        try context.save()
        let rows: [WorkbenchMachine] = [.ssh(first), .ssh(removed)]
        let request = MachineBatchOrganizationRequest(selectedIDs: Set(rows.map(\.id)))
        context.delete(removed)
        try context.save()
        let plan = MachineBatchOrganizationPlan(groupInput: "New", tagInput: "new", groupNames: [], tagNames: [])

        XCTAssertThrowsError(try plan.changeCount(machines: [rows[0]], selectedIDs: request.selectedIDs)) {
            XCTAssertEqual($0 as? MachineBatchOrganizationError, .missingTargets(1))
        }
        XCTAssertThrowsError(try plan.apply(machines: [rows[0]], selectedIDs: request.selectedIDs, context: context, save: { XCTFail("Missing targets must prevent saving.") })) {
            XCTAssertEqual($0 as? MachineBatchOrganizationError, .missingTargets(1))
        }
        XCTAssertThrowsError(try plan.changeCount(machines: rows, selectedIDs: request.selectedIDs)) {
            XCTAssertEqual($0 as? MachineBatchOrganizationError, .missingTargets(1))
        }
        XCTAssertThrowsError(try plan.apply(machines: rows, selectedIDs: request.selectedIDs, context: context, save: { XCTFail("Saved-deleted references in an old array must prevent saving.") })) {
            XCTAssertEqual($0 as? MachineBatchOrganizationError, .missingTargets(1))
        }
        XCTAssertEqual(first.groupName, "Original")
        XCTAssertEqual(first.tagsText, "old")
        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MachineGroupRecord>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MachineTagRecord>()), 0)
    }

    func testPendingDeletedTargetIsRejectedEvenWhenStillInRows() throws {
        let context = try context()
        let first = server("First"), deleted = server("Deleted")
        context.insert(first)
        context.insert(deleted)
        try context.save()
        let rows: [WorkbenchMachine] = [.ssh(first), .ssh(deleted)]
        let ids = Set(rows.map(\.id))
        context.delete(deleted)
        let plan = MachineBatchOrganizationPlan(groupInput: "New", tagInput: "new", groupNames: [], tagNames: [])

        XCTAssertThrowsError(try plan.apply(machines: rows, selectedIDs: ids, context: context, save: { XCTFail("Pending deletions must prevent saving.") })) {
            XCTAssertEqual($0 as? MachineBatchOrganizationError, .missingTargets(1))
        }
        XCTAssertEqual(first.groupName, "Original")
        XCTAssertEqual(first.tagsText, "old")
    }

    func testForeignContextRejectsAllTargetsBeforeChangingValidRecord() throws {
        let context = try context()
        let other = ModelContext(context.container)
        other.autosaveEnabled = false
        let first = server("First"), foreign = server("Foreign")
        context.insert(first)
        other.insert(foreign)
        try context.save()
        try other.save()
        let rows: [WorkbenchMachine] = [.ssh(first), .ssh(foreign)]
        let plan = MachineBatchOrganizationPlan(groupInput: "New", tagInput: "new", groupNames: [], tagNames: [])

        XCTAssertThrowsError(try plan.apply(machines: rows, selectedIDs: Set(rows.map(\.id)), context: context, save: { XCTFail("Foreign contexts must prevent saving.") })) {
            XCTAssertEqual($0 as? MachineBatchOrganizationError, .differentContext)
        }
        XCTAssertEqual(first.groupName, "Original")
        XCTAssertEqual(foreign.groupName, "Original")
        XCTAssertFalse(context.hasChanges)
        XCTAssertFalse(other.hasChanges)
    }

    func testInputUsesExistingCanonicalNamesAndAllCurrentSeparatorsOnce() {
        let plan = MachineBatchOrganizationPlan(groupInput: " PROD ", tagInput: " READY ， custom;ready；, \n ;", groupNames: ["Prod", "PROD"], tagNames: ["Ready", "READY"])
        let previous = MachineOrganizationFields(groupName: "Original", tagsText: "z,Ready,z")

        XCTAssertEqual(plan.groupName, "Prod")
        XCTAssertEqual(plan.addedTags, ["Ready", "custom", "Ready"])
        XCTAssertEqual(plan.updatedFields(previous, tags: ["z", "Ready", "z"]), .init(groupName: "Prod", tagsText: "Ready,custom,z"))
        let custom = MachineBatchOrganizationPlan(groupInput: " New Group \n", tagInput: "", groupNames: ["Original"], tagNames: [])
        XCTAssertEqual(custom.updatedFields(previous, tags: ["z", "Ready", "z"]), .init(groupName: "New Group", tagsText: previous.tagsText))
    }

    func testEmptyInputPreservesRawFieldsAndDoesNotSaveOrCreateCatalog() throws {
        let context = try context()
        let item = server("Raw")
        item.groupName = " \n"
        item.tagsText = " z, a,z ,\n"
        context.insert(item)
        try context.save()
        let row = WorkbenchMachine.ssh(item)
        let plan = MachineBatchOrganizationPlan(groupInput: " \n", tagInput: " ,，;； \n", groupNames: [], tagNames: [])

        XCTAssertEqual(try plan.changeCount(machines: [row], selectedIDs: [row.id]), 0)
        XCTAssertEqual(try plan.apply(machines: [row], selectedIDs: [row.id], context: context, save: { XCTFail("No-op must not save.") }), 0)
        XCTAssertEqual(item.groupName, " \n")
        XCTAssertEqual(item.tagsText, " z, a,z ,\n")
        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MachineGroupRecord>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MachineTagRecord>()), 0)
        XCTAssertEqual(try plan.apply(machines: [row], selectedIDs: [], context: context, save: { XCTFail("Empty selection must not save.") }), 0)
    }

    func testAlreadyMatchingInputAndRepeatedPreviewAreReadOnly() throws {
        let context = try context()
        let item = server("Same")
        item.tagsText = "a,b"
        context.insert(item)
        try context.save()
        let row = WorkbenchMachine.ssh(item)
        let same = MachineBatchOrganizationPlan(groupInput: " original ", tagInput: "b", groupNames: ["Original"], tagNames: [])
        XCTAssertEqual(try same.apply(machines: [row], selectedIDs: [row.id], context: context, save: { XCTFail("Matching input must not save.") }), 0)
        let changing = MachineBatchOrganizationPlan(groupInput: "New", tagInput: "new", groupNames: [], tagNames: [])
        for _ in 0..<10 { XCTAssertEqual(try changing.changeCount(machines: [row], selectedIDs: [row.id]), 1) }
        XCTAssertEqual(item.groupName, "Original")
        XCTAssertEqual(item.tagsText, "a,b")
        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MachineGroupRecord>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MachineTagRecord>()), 0)
    }

    func testAddingExistingTagPreservesOriginalSpacingAndOrderWithoutSaving() throws {
        let context = try context()
        let item = server("Raw existing tag")
        item.tagsText = "Beta, alpha"
        context.insert(item)
        try context.save()
        let row = WorkbenchMachine.ssh(item)
        let plan = MachineBatchOrganizationPlan(groupInput: "", tagInput: " alpha,alpha ", groupNames: [], tagNames: ["alpha", "Beta"])

        XCTAssertEqual(try plan.changeCount(machines: [row], selectedIDs: [row.id]), 0)
        XCTAssertEqual(try plan.apply(machines: [row], selectedIDs: [row.id], context: context, save: { XCTFail("Adding an existing tag must not save formatting-only changes.") }), 0)
        XCTAssertEqual(item.tagsText, "Beta, alpha")
        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MachineTagRecord>()), 0)
    }

    func testSaveFailureRestoresExactRawFieldsAndOnlyRemovesOwnedCatalogRecords() throws {
        let context = try context()
        let targets = try machines(context: context)
        let raw: [(String, String)] = [("", " z, a,z ,\n"), (" \t", "r，d;r"), (" Original \n", "v；x,v"), ("Serial Group", "s；s,x")]
        for (machine, fields) in zip(targets, raw) { setRaw(machine, group: fields.0, tags: fields.1) }
        let keepGroup = MachineGroupRecord(name: "Keep")
        let keepTag = MachineTagRecord(name: "KeepTag")
        context.insert(keepGroup)
        context.insert(keepTag)
        let unrelated = server("Unrelated")
        context.insert(unrelated)
        try context.save()
        let pendingGroup = MachineGroupRecord(name: "Pending Other Group")
        let pendingTag = MachineTagRecord(name: "Pending Other Tag")
        context.insert(pendingGroup)
        context.insert(pendingTag)
        unrelated.name = "Unrelated Pending Rename"
        if case .ssh(let target) = targets[0] { target.notes = "Unrelated pending note" }
        keepTag.colorName = "purple"
        let plan = MachineBatchOrganizationPlan(groupInput: "Batch New", tagInput: "BatchTag", groupNames: ["Keep"], tagNames: ["KeepTag"])
        var saves = 0

        XCTAssertThrowsError(try plan.apply(machines: targets, selectedIDs: Set(targets.map(\.id)), context: context, save: {
            saves += 1
            XCTAssertTrue(targets.allSatisfy { $0.group == "Batch New" && $0.tags.contains("BatchTag") })
            throw SaveFailure.fixture
        }))

        XCTAssertEqual(saves, 1)
        for (machine, fields) in zip(targets, raw) { XCTAssertEqual(rawFields(machine), [fields.0, fields.1]) }
        XCTAssertEqual(unrelated.name, "Unrelated Pending Rename")
        XCTAssertEqual(targets[0].notes, "Unrelated pending note")
        XCTAssertEqual(keepTag.colorName, "purple")
        XCTAssertTrue(context.hasChanges)
        try context.save()
        let reloaded = ModelContext(context.container)
        XCTAssertEqual(Set(try reloaded.fetch(FetchDescriptor<MachineGroupRecord>()).map(\.name)), ["Keep", "Pending Other Group"])
        XCTAssertEqual(Set(try reloaded.fetch(FetchDescriptor<MachineTagRecord>()).map(\.name)), ["KeepTag", "Pending Other Tag"])
        XCTAssertEqual(try reloaded.fetch(FetchDescriptor<ServerRecord>()).first { $0.id == targets[0].uuid }?.tagsText, raw[0].1)
        XCTAssertEqual(try reloaded.fetch(FetchDescriptor<RDPConnectionRecord>()).first?.groupName, raw[1].0)
        XCTAssertEqual(try reloaded.fetch(FetchDescriptor<VNCConnectionRecord>()).first?.tagsText, raw[2].1)
        XCTAssertEqual(try reloaded.fetch(FetchDescriptor<SerialConnectionRecord>()).first?.groupName, raw[3].0)
    }

    func testApplySnapshotsLatestFieldsAfterPreviewAndCountsOnlyChangedTargets() throws {
        let context = try context()
        let first = server("First"), matching = server("Matching")
        matching.groupName = "New"
        context.insert(first)
        context.insert(matching)
        try context.save()
        let rows: [WorkbenchMachine] = [.ssh(first), .ssh(matching)]
        let ids = Set(rows.map(\.id))
        let plan = MachineBatchOrganizationPlan(groupInput: "New", tagInput: "", groupNames: [], tagNames: [])
        XCTAssertEqual(try plan.changeCount(machines: rows, selectedIDs: ids), 1)
        first.groupName = "Pending Latest Group"
        first.tagsText = " pending,raw ,pending"

        XCTAssertThrowsError(try plan.apply(machines: rows, selectedIDs: ids, context: context, save: { throw SaveFailure.fixture }))

        XCTAssertEqual(first.groupName, "Pending Latest Group")
        XCTAssertEqual(first.tagsText, " pending,raw ,pending")
        XCTAssertEqual(matching.groupName, "New")
        XCTAssertEqual(try plan.apply(machines: rows, selectedIDs: ids, context: context), 1)
        XCTAssertEqual(first.groupName, "New")
        XCTAssertEqual(first.tagsText, " pending,raw ,pending")
    }

    func testPreparingInclusionsDoesNotInsertAndExistingIncludeRemainsAdditive() throws {
        let context = try context()
        context.insert(MachineGroupRecord(name: "Keep"))
        context.insert(MachineTagRecord(name: "KeepTag"))
        try context.save()

        let prepared = try MachineOrganization.prepareInclusions(names: ["Keep", "New", " New ", ""], tags: ["KeepTag", "NewTag", " NewTag ", ""], context: context)

        XCTAssertEqual(prepared.groups.map(\.name), ["New"])
        XCTAssertEqual(prepared.tags.map(\.name), ["NewTag"])
        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MachineGroupRecord>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MachineTagRecord>()), 1)
        try MachineOrganization.include(names: ["Keep", "New"], tags: ["KeepTag", "NewTag"], context: context)
        try context.save()
        XCTAssertEqual(Set(try context.fetch(FetchDescriptor<MachineGroupRecord>()).map(\.name)), ["Keep", "New"])
        XCTAssertEqual(Set(try context.fetch(FetchDescriptor<MachineTagRecord>()).map(\.name)), ["KeepTag", "NewTag"])
    }

    func testPureValuePreparationBenchmark() throws {
        guard ProcessInfo.processInfo.environment["SERVERDASH_RUN_HOST_BENCHMARKS"] == "1" else {
            throw XCTSkip("Opt-in Release benchmark: SERVERDASH_RUN_HOST_BENCHMARKS=1")
        }
        let groupNames = (0..<500).map { String(format: "Group %04d", $0) }
        let tagNames = (0..<500).map { String(format: "Tag %04d", $0) }
        let groupInput = " group 0023 \n", tagInput = "tag 0017， Tag 0049;Tag 0071；new-tag"
        var reports: [[String: Any]] = []
        for count in [1_000, 10_000] {
            let inputs = (0..<count).map { MachineOrganizationFields(groupName: groupNames[$0 % groupNames.count], tagsText: "Tag 0002,Tag 0001,Tag 0002") }
            var baselineOutput: [MachineOrganizationFields] = [], plannedOutput: [MachineOrganizationFields] = []
            let preparation = samplePair(baseline: {
                baselineOutput = inputs.map { Self.legacyUpdatedFields($0, groupInput: groupInput, tagInput: tagInput, groupNames: groupNames, tagNames: tagNames) }
            }, planned: {
                let plan = MachineBatchOrganizationPlan(groupInput: groupInput, tagInput: tagInput, groupNames: groupNames, tagNames: tagNames)
                plannedOutput = inputs.map { plan.updatedFields($0, tags: Self.parsedTags($0.tagsText)) }
            })
            XCTAssertEqual(plannedOutput, baselineOutput)
            XCTAssertEqual(plannedOutput.count, count)
            let commit = try sampleOrganizationCommit(count: count, groupNames: groupNames, tagNames: tagNames, groupInput: groupInput, tagInput: tagInput)
            let report: [String: Any] = ["targets": count, "groups": groupNames.count, "tags": tagNames.count, "warmups": 3, "iterations": 30, "legacyPreparation": preparation.baseline, "plannedPreparation": preparation.planned, "legacyFullCommit": commit.baseline, "plannedFullCommit": commit.planned]
            reports.append(report)
            let progress = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
            print("HOST_BATCH_ORGANIZATION_FIXTURE \(String(decoding: progress, as: UTF8.self))")
        }
        let payload: [String: Any] = ["fixtures": reports,
            "preparationScope": "Pure value input parsing, existing-name matching and per-host tag merging. Excludes models, selection resolution, catalog fetches, persistence, UI and rendering. Each preparation includes all host outputs; planned input parsing runs once per batch, legacy parsing runs once per host.",
            "fullCommitScope": "Independent in-memory SwiftData stores with identical committed host fields and 500 group plus 500 tag records. Fixture construction and initial save are outside timing. Baseline replays the prior per-host organization loop plus the retained current include helper and context.save; planned timing includes plan creation plus actual apply, target validation, catalog inclusion and context.save. Committed fields and catalog names are compared after each warmup and measured pair. Excludes disk durability, UI and rendering; no prior binary is measured.",
            "sampling": "Both comparisons alternate baseline-first and planned-first order for 3 warmup pairs and 30 measured pairs. Full-commit fixtures and validation are released in an autoreleasepool after each pair."]
        let bytes = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("serverdash-host-organization-benchmark.json")
        try bytes.write(to: url, options: .atomic)
        print("HOST_BATCH_ORGANIZATION_PREPARATION \(String(decoding: bytes, as: UTF8.self)); report=\(url.path)")
    }

    private func context() throws -> ModelContext {
        let result = ModelContext(try PersistenceController.makeInMemoryContainer())
        result.autosaveEnabled = false
        return result
    }

    private func server(_ name: String) -> ServerRecord {
        ServerRecord(name: name, host: "192.0.2.10", username: "fixture", groupName: "Original", tagsText: "old")
    }

    private func machines(context: ModelContext) throws -> [WorkbenchMachine] {
        let ssh = server("SSH")
        let rdp = try RDPConnectionRecord(name: "RDP", host: "192.0.2.11", username: "fixture", groupName: "Original", tagsText: "old")
        let vnc = VNCConnectionRecord(name: "VNC", host: "192.0.2.12", groupName: "Original", tagsText: "old")
        let serial = SerialConnectionRecord(name: "Serial", groupName: "Original", tagsText: "old")
        context.insert(ssh)
        context.insert(rdp)
        context.insert(vnc)
        context.insert(serial)
        return [.ssh(ssh), .rdp(rdp), .vnc(vnc), .serial(serial)]
    }

    private func setRaw(_ machine: WorkbenchMachine, group: String, tags: String) {
        switch machine {
        case .ssh(let record): record.groupName = group; record.tagsText = tags
        case .rdp(let record): record.groupName = group; record.tagsText = tags
        case .vnc(let record): record.groupName = group; record.tagsText = tags
        case .serial(let record): record.groupName = group; record.tagsText = tags
        }
    }

    private func rawFields(_ machine: WorkbenchMachine) -> [String] {
        switch machine {
        case .ssh(let record): [record.groupName, record.tagsText]
        case .rdp(let record): [record.groupName, record.tagsText]
        case .vnc(let record): [record.groupName, record.tagsText]
        case .serial(let record): [record.groupName, record.tagsText]
        }
    }

    private static func parsedTags(_ input: String) -> [String] {
        input.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private static func legacyUpdatedFields(_ current: MachineOrganizationFields, groupInput: String, tagInput: String, groupNames: [String], tagNames: [String]) -> MachineOrganizationFields {
        let input = MachineOrganization.cleanName(groupInput)
        let group = groupNames.first { $0.localizedCaseInsensitiveCompare(input) == .orderedSame } ?? input
        let added = tagInput.split(whereSeparator: { ",，;；".contains($0) }).map { value in
            let input = MachineOrganization.cleanName(String(value))
            return tagNames.first { $0.localizedCaseInsensitiveCompare(input) == .orderedSame } ?? input
        }.filter { !$0.isEmpty }
        return MachineOrganizationFields(groupName: group.isEmpty ? current.groupName : group,
            tagsText: added.isEmpty ? current.tagsText : Array(Set(parsedTags(current.tagsText) + added)).sorted().joined(separator: ","))
    }

    @MainActor
    private struct OrganizationBenchmarkFixture {
        let context: ModelContext
        let machines: [WorkbenchMachine]
        let groups: [MachineGroupRecord]
        let tags: [MachineTagRecord]
    }

    private struct OrganizationBenchmarkSnapshot: Equatable {
        let fields: [UUID: MachineOrganizationFields]
        let groups: [String]
        let tags: [String]
    }

    private func organizationBenchmarkFixture(
        ids: [UUID], groupNames: [String], tagNames: [String], groupIDs: [UUID], tagIDs: [UUID]
    ) throws -> OrganizationBenchmarkFixture {
        let context = try context()
        let groups = zip(groupIDs, groupNames).map { MachineGroupRecord(id: $0.0, name: $0.1) }
        let tags = zip(tagIDs, tagNames).map { MachineTagRecord(id: $0.0, name: $0.1) }
        groups.forEach { context.insert($0) }
        tags.forEach { context.insert($0) }
        let machines = ids.enumerated().map { index, id in
            let record = ServerRecord(id: id, name: String(format: "Host %05d", index), host: "192.0.2.10", username: "fixture",
                groupName: groupNames[index % groupNames.count], tagsText: "Tag 0002,Tag 0001,Tag 0002", createdAt: Date(timeIntervalSince1970: 0))
            context.insert(record)
            return WorkbenchMachine.ssh(record)
        }
        try context.save()
        return OrganizationBenchmarkFixture(context: context, machines: machines, groups: groups, tags: tags)
    }

    private static func legacyOrganizationCommit(_ fixture: OrganizationBenchmarkFixture, groupInput: String, tagInput: String) throws {
        for machine in fixture.machines {
            let input = MachineOrganization.cleanName(groupInput)
            let name = fixture.groups.first { $0.name.localizedCaseInsensitiveCompare(input) == .orderedSame }?.name ?? input
            if !name.isEmpty { machine.setGroup(name) }
            let added = tagInput.split(whereSeparator: { ",，;；".contains($0) }).map { value in
                let input = MachineOrganization.cleanName(String(value))
                return fixture.tags.first { $0.name.localizedCaseInsensitiveCompare(input) == .orderedSame }?.name ?? input
            }.filter { !$0.isEmpty }
            if !added.isEmpty { machine.setTags(Array(Set(machine.tags + added)).sorted()) }
        }
        try MachineOrganization.include(names: fixture.machines.map(\.group), tags: fixture.machines.flatMap(\.tags), context: fixture.context)
        try fixture.context.save()
    }

    private func committedOrganizationSnapshot(_ fixture: OrganizationBenchmarkFixture) throws -> OrganizationBenchmarkSnapshot {
        let reader = ModelContext(fixture.context.container)
        reader.autosaveEnabled = false
        let records = try reader.fetch(FetchDescriptor<ServerRecord>())
        return OrganizationBenchmarkSnapshot(
            fields: Dictionary(uniqueKeysWithValues: records.map { ($0.id, MachineOrganizationFields(groupName: $0.groupName, tagsText: $0.tagsText)) }),
            groups: try reader.fetch(FetchDescriptor<MachineGroupRecord>()).map(\.name).sorted(),
            tags: try reader.fetch(FetchDescriptor<MachineTagRecord>()).map(\.name).sorted()
        )
    }

    private func sampleOrganizationCommit(
        count: Int, groupNames: [String], tagNames: [String], groupInput: String, tagInput: String
    ) throws -> (baseline: [String: Any], planned: [String: Any]) {
        let ids = (0..<count).map { _ in UUID() }
        let selectedIDs = Set(ids.map { "SSH/" + $0.uuidString })
        let groupIDs = groupNames.map { _ in UUID() }, tagIDs = tagNames.map { _ in UUID() }
        var baselineRaw: [Double] = [], plannedRaw: [Double] = []
        for iteration in 0..<33 {
            try autoreleasepool {
                let baseline = try organizationBenchmarkFixture(ids: ids, groupNames: groupNames, tagNames: tagNames, groupIDs: groupIDs, tagIDs: tagIDs)
                let planned = try organizationBenchmarkFixture(ids: ids, groupNames: groupNames, tagNames: tagNames, groupIDs: groupIDs, tagIDs: tagIDs)
                var baselineTime = 0.0, plannedTime = 0.0, changedCount = 0
                let runBaseline: @MainActor () throws -> Void = {
                    baselineTime = try Self.elapsedMilliseconds { try Self.legacyOrganizationCommit(baseline, groupInput: groupInput, tagInput: tagInput) }
                }
                let runPlanned: @MainActor () throws -> Void = {
                    plannedTime = try Self.elapsedMilliseconds {
                        let plan = MachineBatchOrganizationPlan(groupInput: groupInput, tagInput: tagInput, groupNames: planned.groups.map(\.name), tagNames: planned.tags.map(\.name))
                        changedCount = try plan.apply(machines: planned.machines, selectedIDs: selectedIDs, context: planned.context)
                    }
                }
                if iteration.isMultiple(of: 2) { try runBaseline(); try runPlanned() }
                else { try runPlanned(); try runBaseline() }
                XCTAssertEqual(changedCount, count)
                let beforeSnapshot = try committedOrganizationSnapshot(baseline)
                let afterSnapshot = try committedOrganizationSnapshot(planned)
                XCTAssertEqual(beforeSnapshot, afterSnapshot)
                XCTAssertEqual(afterSnapshot.fields.count, count)
                XCTAssertTrue(afterSnapshot.fields.values.allSatisfy { $0.groupName == "Group 0023" && $0.tagsText == "Tag 0001,Tag 0002,Tag 0017,Tag 0049,Tag 0071,new-tag" })
                XCTAssertEqual(afterSnapshot.groups.count, 500)
                XCTAssertEqual(afterSnapshot.tags.count, 501)
                if iteration >= 3 {
                    baselineRaw.append(baselineTime)
                    plannedRaw.append(plannedTime)
                }
            }
        }
        return (summary(baselineRaw), summary(plannedRaw))
    }

    private func samplePair(baseline: @MainActor () -> Void, planned: @MainActor () -> Void) -> (baseline: [String: Any], planned: [String: Any]) {
        var baselineRaw: [Double] = [], plannedRaw: [Double] = []
        for iteration in 0..<33 {
            autoreleasepool {
                let baselineTime: Double, plannedTime: Double
                if iteration.isMultiple(of: 2) {
                    baselineTime = Self.elapsedMilliseconds(baseline)
                    plannedTime = Self.elapsedMilliseconds(planned)
                } else {
                    plannedTime = Self.elapsedMilliseconds(planned)
                    baselineTime = Self.elapsedMilliseconds(baseline)
                }
                if iteration >= 3 {
                    baselineRaw.append(baselineTime)
                    plannedRaw.append(plannedTime)
                }
            }
        }
        return (summary(baselineRaw), summary(plannedRaw))
    }

    private static func elapsedMilliseconds(_ operation: @MainActor () throws -> Void) rethrows -> Double {
        let start = ContinuousClock.now
        try operation()
        let elapsed = start.duration(to: .now)
        return Double(elapsed.components.seconds) * 1_000 + Double(elapsed.components.attoseconds) / 1e15
    }

    private func summary(_ raw: [Double]) -> [String: Any] {
        let sorted = raw.sorted()
        return ["rawMilliseconds": raw, "medianMS": (sorted[14] + sorted[15]) / 2, "p95MS": sorted[28], "maxMS": sorted[29]]
    }
}
#endif
