import AutomergeRepo
import ComposableArchitecture
import Foundation
import Security
import Testing
import TodoDocument
import TodoModel

@testable import AppFeatures
@testable import RemindersBridge

@MainActor struct TodosTests {
    private static let certificates: [Data] = {
        var anchors: CFArray?
        precondition(SecTrustCopyAnchorCertificates(&anchors) == errSecSuccess)
        return (anchors as! [SecCertificate]).prefix(2).map { SecCertificateCopyData($0) as Data }
    }()

    let clock = TestClock()
    let list = TodoList(name: "Work")

    @Test(arguments: [ENOSPC, EDQUOT]) func directoryLockAtQuota(failure: Int32) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = AppStorageDirectory(root: root)
        try storage.prepare { false }
        let locks = try storage.claimVolume(
            openFile: { _ in errno = failure; return -1 },
            lock: { flock($0, LOCK_EX | LOCK_NB) })
        let held = try #require(locks)
        #expect(held.count == 1)
        #expect(try storage.claimVolume() == nil)
        for lock in held { try lock.close() }
        #expect(try storage.claimVolume() != nil)
    }

    @Test func networkLocksRequireAWorkingFileLock() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = AppStorageDirectory(root: root)
        try storage.prepare { false }
        let create = { (path: String) in open(path, O_CREAT | O_RDWR, 0o600) }
        #expect(throws: POSIXError.self) {
            _ = try storage.claimVolume(openFile: create, lock: { _ in errno = ENOLCK; return -1 })
        }
        #expect(throws: POSIXError.self) {
            _ = try storage.claimVolume(openFile: { _ in errno = EDQUOT; return -1 }, lock: { _ in 0 }, local: false)
        }
        var first = true
        let locks = try storage.claimVolume(openFile: create, lock: { fd in
            if first {
                first = false
                errno = EISDIR
                return -1
            }
            return flock(fd, LOCK_EX | LOCK_NB)
        }, local: false)
        #expect(locks?.count == 1)
        try locks?.first?.close()
        let path = storage.directory.appending(path: "instance.lock").path
        let old = open(path, O_RDWR | O_EXLOCK | O_NONBLOCK)
        try #require(old >= 0)
        defer { close(old) }
        #expect(try storage.claimVolume() == nil)
    }

    @Test(arguments: [true, false]) func privateStorageCopiesOnce(upgrade: Bool) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let legacy = root.appending(path: "me.haroldmartin.TodosSync")
        let storage = AppStorageDirectory(root: root)
        let oldFile = legacy.appending(path: "checkpoint")
        let newFile = storage.directory.appending(path: "checkpoint")
        let saved = try TodoDocument().raw.save()
        if upgrade {
            try files.createDirectory(at: legacy, withIntermediateDirectories: true)
            try saved.write(to: oldFile)
            try Data("doc".utf8).write(to: legacy.appending(path: "document-id"))
            #expect(throws: AppStorageDirectory.MigrationError.self) { try storage.prepare { true } }
            #expect(!files.fileExists(atPath: storage.directory.path))
        }
        try storage.prepare { false }
        let attributes = try files.attributesOfItem(atPath: storage.directory.path)
        #expect(attributes[.posixPermissions] as? Int == 0o700)
        let first = try #require(try storage.claimVolume())
        #expect(try storage.claimVolume() == nil)
        for lock in first { try lock.close() }
        #expect(try storage.claimVolume() != nil)
        if upgrade { #expect(try Data(contentsOf: newFile) == saved) }
        if upgrade { #expect(try Data(contentsOf: oldFile) == saved) }
        try storage.retireLegacy { false }
        #expect(try !files.contentsOfDirectory(atPath: storage.directory.path).contains { $0.hasPrefix("Previous-") })
        try Data([2]).write(to: newFile)
        try storage.prepare { false }
        #expect(try Data(contentsOf: newFile) == Data([2]))
        try storage.retireLegacy { false }
        #expect(!files.fileExists(atPath: oldFile.path))
        #expect(throws: CocoaError.self) { try files.createDirectory(at: legacy, withIntermediateDirectories: true) }
        #expect(try Data(contentsOf: newFile) == Data([2]))
    }

    // The marker is stored data, so it keeps the app's earlier name.
    @Test func acceptsMarkerFromEarlierVersions() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let legacy = root.appending(path: "me.haroldmartin.TodosSync")
        let marker = Data("Migrated to Riso Todos\n".utf8)
        try marker.write(to: legacy)
        let storage = AppStorageDirectory(root: root)
        #expect(storage.directory.lastPathComponent == "me.haroldmartin.RisoTodos")
        try storage.prepare { false }
        try storage.retireLegacy { false }
        #expect(try Data(contentsOf: legacy) == marker)

        // A new install writes the same marker, which earlier versions also check.
        try files.removeItem(at: legacy)
        try storage.retireLegacy { false }
        #expect(try Data(contentsOf: legacy) == marker)
    }

    @Test(arguments: [false, true]) func migrateLinkedData(repair: Bool) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let legacy = root.appending(path: "me.haroldmartin.TodosSync")
        let storage = AppStorageDirectory(root: root)
        try files.createDirectory(at: legacy, withIntermediateDirectories: true)
        if repair { try storage.prepare { false } }
        let source = root.appending(path: "moved")
        try files.createSymbolicLink(at: legacy.appending(path: "devices.json"), withDestinationURL: source)
        let valid = Data("{}".utf8)
        try valid.write(to: source)
        try storage.prepare { false }
        try storage.retireLegacy { false }
        try Data([2]).write(to: source)
        #expect(try Data(contentsOf: storage.directory.appending(path: "devices.json")) == valid)
        #expect(!files.fileExists(atPath: legacy.appending(path: "devices.json").path))
    }

    @Test func unrelatedLinksAndResetAfterMigration() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let storage = AppStorageDirectory(root: root)
        let legacy = root.appending(path: "me.haroldmartin.TodosSync")
        try files.createDirectory(at: legacy, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: legacy.appending(path: "folder"), withDestinationURL: root)
        try files.createSymbolicLink(at: legacy.appending(path: "unused"), withDestinationURL: root.appending(path: "missing"))
        try storage.prepare { false }
        try storage.retireLegacy { false }
        try files.removeItem(at: storage.directory)
        try storage.prepare { false }
        try storage.retireLegacy { false }
        #expect(try files.contentsOfDirectory(atPath: storage.directory.path).isEmpty)
    }

    @Test(arguments: [true, false]) func interruptedUpgradeRefreshesDevices(marked: Bool) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let storage = AppStorageDirectory(root: root)
        let legacy = root.appending(path: "me.haroldmartin.TodosSync")
        try files.createDirectory(at: legacy, withIntermediateDirectories: true)
        let devices = legacy.appending(path: "devices.json")
        let digest = String(repeating: "a", count: 64)
        try JSONEncoder().encode(["phone": digest]).write(to: devices)
        try storage.prepare { false }
        #expect(throws: AppStorageDirectory.MigrationError.self) { try storage.retireLegacy { true } }
        if !marked { try files.removeItem(at: storage.directory.appending(path: ".upgrade-pending")) }
        let revoked = try JSONSerialization.data(withJSONObject: ["version": 2, "active": [:], "revoked": [digest]])
        try revoked.write(to: devices)
        try storage.prepare { false }
        try storage.retireLegacy { false }
        let data = try Data(contentsOf: storage.directory.appending(path: "devices.json"))
        let saved = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(saved["active"] as? [String: String] == [:])
        #expect(saved["revoked"] as? [String] == [digest])
    }

    @Test func malformedCurrentPairingsDoNotPreventRetirement() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let storage = AppStorageDirectory(root: root)
        try storage.prepare { false }
        let legacy = root.appending(path: "me.haroldmartin.TodosSync")
        try files.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: legacy.appending(path: "devices.json"))
        let current = storage.directory.appending(path: "devices.json")
        try Data([1]).write(to: current)
        try storage.retireLegacy { false }
        #expect(try Data(contentsOf: current) == Data([1]))
    }

    @Test(arguments: [true, false]) func brokenLegacyIdentityPreservesLocalOnlyPairings(unrelated: Bool) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let storage = AppStorageDirectory(root: root)
        try storage.prepare { false }
        let legacy = root.appending(path: "me.haroldmartin.TodosSync")
        try files.createDirectory(at: legacy, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: legacy.appending(path: "document-id"), withDestinationURL: root.appending(path: "missing"))
        try Data("doc".utf8).write(to: storage.directory.appending(path: "document-id"))
        let checkpoint = storage.directory.appending(path: "checkpoint")
        try Data([1]).write(to: checkpoint)
        if unrelated { try Data([2]).write(to: legacy.appending(path: "checkpoint")) }
        let devices = storage.directory.appending(path: "devices.json")
        try Data("{}".utf8).write(to: devices)
        try storage.retireLegacy { false }
        #expect(try Data(contentsOf: devices) == Data("{}".utf8))
        #expect(try Data(contentsOf: checkpoint) == Data([1]))
    }

    @Test(arguments: ["missing", "dangling", "placeholder", "submitted", "offline"])
    func recoverFreshCheckpoint(scenario: String) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let storage = AppStorageDirectory(root: root)
        let legacy = root.appending(path: "me.haroldmartin.TodosSync")
        try files.createDirectory(at: legacy, withIntermediateDirectories: true)
        let document = try TodoDocument()
        let list = TodoList(name: "Saved")
        try document.edit { $0.lists[list.id] = list }
        let checkpoint = document.raw.save()
        try checkpoint.write(to: legacy.appending(path: "checkpoint"))
        let drafts = legacy.appending(path: "menu-drafts.json")
        try Data([1]).write(to: drafts)
        try storage.prepare { false }
        let local = storage.directory
        if scenario == "dangling" {
            try files.createSymbolicLink(at: legacy.appending(path: "document-id"), withDestinationURL: root.appending(path: "offline"))
        }
        let offline = root.appending(path: "offline")
        let devices = local.appending(path: "devices.json")
        let pairing = try JSONEncoder().encode(["phone": String(repeating: "a", count: 64)])
        if scenario == "offline" {
            try pairing.write(to: legacy.appending(path: "devices.json"))
            try files.createSymbolicLink(at: legacy.appending(path: "certificate.der"), withDestinationURL: offline)
            try Self.certificates[1].write(to: local.appending(path: "certificate.der"))
        }
        if scenario == "placeholder" || scenario == "offline" {
            try files.removeItem(at: local.appending(path: ".upgrade-pending"))
            try TodoDocument().raw.save().write(to: local.appending(path: "checkpoint"))
            try Data(DocumentId().id.utf8).write(to: legacy.appending(path: "document-id"))
        }
        if scenario == "submitted" { try files.removeItem(at: drafts) }
        try storage.retireLegacy { false }
        if scenario == "offline" {
            #expect(!files.fileExists(atPath: devices.path))
            try Self.certificates[0].write(to: offline)
            try storage.retireLegacy { false }
            #expect(try Data(contentsOf: devices) == pairing)
            #expect(try Data(contentsOf: local.appending(path: "certificate.der")) == Self.certificates[0])
        }
        let id = try String(contentsOf: local.appending(path: "document-id"), encoding: .utf8)
        #expect(try Data(contentsOf: local.appending(path: "checkpoint")) == checkpoint)
        #expect(try Data(contentsOf: local.appending(path: id)) == checkpoint)
        #expect(files.fileExists(atPath: local.appending(path: "menu-drafts.json").path) == (scenario != "submitted"))
    }

    @Test(arguments: ["pendingDeletion", "lagging", "localDevices", "legacyImport"])
    func newerLegacyMapping(scenario: String) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let storage = AppStorageDirectory(root: root)
        try storage.prepare { false }
        let local = storage.directory
        let legacy = root.appending(path: "me.haroldmartin.TodosSync")
        try files.createDirectory(at: legacy, withIntermediateDirectories: true)
        let id = DocumentId().id
        try Data(id.utf8).write(to: local.appending(path: "document-id"))
        let document = try TodoDocument()
        try document.raw.save().write(to: local.appending(path: scenario == "lagging" ? id : "checkpoint"))
        let list = TodoList(name: "Linked")
        try document.edit { $0.lists[list.id] = list }
        let mapping = Shadow(snapshot: try document.snapshot(), heads: document.heads, calendars: [list.id: "calendar"])
        let data = try JSONEncoder().encode(mapping)
        let shadow = local.appending(path: "shadow.json")
        let devices = local.appending(path: "devices.json")
        if scenario == "localDevices" {
            try Data("{}".utf8).write(to: devices)
            try Data().write(to: local.appending(path: "certificate.der"))
        } else {
            try Data(id.utf8).write(to: legacy.appending(path: "document-id"))
            if scenario == "legacyImport" {
                let item = TodoItem(title: "Milk", listId: list.id)
                let pending = TodoItem(title: "Interrupted save", listId: list.id)
                let localOnly = TodoItem(title: "Local only", listId: list.id)
                try document.edit {
                    $0.todos[item.id] = item
                    $0.todos[localOnly.id] = localOnly
                    $0.todos[pending.id] = pending
                }
                var interrupted = mapping
                interrupted.identifiers[item.id] = "apple"
                interrupted.pending[pending.id] = pending
                try ShadowStore(url: legacy.appending(path: "shadow.json")).save(interrupted)
            } else if scenario == "pendingDeletion" {
                try data.write(to: legacy.appending(path: "shadow.json"))
                try document.edit { $0.unlink(list.id) }
            } else {
                try data.write(to: shadow)
            }
        }
        try document.raw.save().write(to: legacy.appending(path: "checkpoint"))
        try storage.retireLegacy { false }
        switch scenario {
        case "legacyImport":
            let recovered = try ShadowStore(url: shadow).load()
            #expect(recovered.recoveredItems == Set(recovered.identifiers.keys).union(recovered.pending.keys))
            #expect(recovered.recoveredItems?.count == 2)
        case "pendingDeletion": #expect(try Data(contentsOf: shadow) == data)
        case "lagging": #expect(try ShadowStore(url: shadow).load().calendars == mapping.calendars)
        default: #expect(files.fileExists(atPath: devices.path))
        }
    }

    @Test(arguments: ["local", "dangling", "diverged", "missingSource", "badShadow", "interrupted", "badSchema"]) func preferNewerRepository(scenario: String) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let storage = AppStorageDirectory(root: root)
        try storage.prepare { false }
        let local = storage.directory
        let legacy = root.appending(path: "me.haroldmartin.TodosSync")
        try files.createDirectory(at: legacy, withIntermediateDirectories: true)
        let id = DocumentId().id
        let document = try TodoDocument()
        try document.raw.save().write(to: legacy.appending(path: "checkpoint"))
        try document.raw.save().write(to: legacy.appending(path: id))
        let other = try document.fork()
        let list = TodoList(name: "Newer local list")
        try document.edit { $0.lists[list.id] = list }
        if scenario == "dangling" {
            try files.copyItem(at: legacy.appending(path: id), to: local.appending(path: id))
            try files.createSymbolicLink(at: legacy.appending(path: "document-id"), withDestinationURL: root.appending(path: "offline"))
            try document.raw.save().write(to: legacy.appending(path: "checkpoint"))
        } else {
            try document.raw.save().write(to: local.appending(path: id))
        }
        let source = legacy.appending(path: "checkpoint")
        let mapping = local.appending(path: "shadow.json")
        let additional = TodoList(name: "Legacy only")
        switch scenario {
        case "diverged":
            try other.edit { $0.lists[additional.id] = additional }
            try other.raw.save().write(to: source)
        case "badSchema":
            try document.raw.save().write(to: source)
            try Data(id.utf8).write(to: legacy.appending(path: "document-id"))
            try document.raw.put(obj: .ROOT, key: "schemaVersion", value: .Int(999))
            try document.raw.save().write(to: local.appending(path: id))
        case "missingSource": try files.removeItem(at: source)
        case "badShadow": try Data([1]).write(to: mapping)
        case "interrupted": try files.createDirectory(at: mapping, withIntermediateDirectories: false)
        default: break
        }
        try Data(id.utf8).write(to: local.appending(path: "document-id"))
        if scenario == "interrupted" {
            #expect(throws: (any Error).self) { try storage.retireLegacy { false } }
            #expect(!files.fileExists(atPath: local.appending(path: "checkpoint").path))
            try files.removeItem(at: mapping)
        }
        try storage.retireLegacy { false }
        let data = try Data(contentsOf: local.appending(path: "checkpoint"))
        let restored = try TodoDocument(.init(data))
        #expect(try restored.snapshot().lists[list.id]?.name == list.name)
        if scenario == "diverged" { #expect(try restored.snapshot().lists[additional.id]?.name == additional.name) }
        let shadow = try Data(contentsOf: local.appending(path: "shadow.json"))
        let state = try #require(try JSONSerialization.jsonObject(with: shadow) as? [String: Any])
        #expect(state["requiresRelinking"] as? Bool == true)
    }

    @Test(arguments: ["offline", "emptied", "shadow", "range", "noID"])
    func recoverRepositoryFiles(scenario: String) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let storage = AppStorageDirectory(root: root)
        try storage.prepare { false }
        let local = storage.directory
        let legacy = root.appending(path: "me.haroldmartin.TodosSync")
        try files.createDirectory(at: legacy, withIntermediateDirectories: true)
        let id = DocumentId().id
        let original = try TodoDocument().raw.save()
        let document = try TodoDocument()
        let list = TodoList(name: "Saved")
        try document.edit { $0.lists[list.id] = list }
        let populated = document.raw.save()
        let checkpoint = local.appending(path: "checkpoint")
        let identity = local.appending(path: "document-id")
        let range = legacy.appending(path: id + ".incrChanges")
        let pairing = try JSONEncoder().encode(["phone": String(repeating: "a", count: 64)])
        try populated.write(to: legacy.appending(path: "checkpoint"))
        if scenario == "noID" {
            try populated.write(to: legacy.appending(path: id))
            try pairing.write(to: legacy.appending(path: "devices.json"))
            try Self.certificates[0].write(to: legacy.appending(path: "certificate.der"))
        } else {
            try Data(id.utf8).write(to: legacy.appending(path: "document-id"))
            try original.write(to: checkpoint)
        }
        if scenario == "offline" {
            let target = root.appending(path: "offline")
            try files.createSymbolicLink(at: range, withDestinationURL: target)
            #expect(throws: CocoaError.self) { try storage.retireLegacy { false } }
            #expect(!files.fileExists(atPath: identity.path))
            #expect(try Data(contentsOf: checkpoint) == original)
            try PropertyListEncoder().encode([Data]()).write(to: target)
        } else {
            try PropertyListEncoder().encode([Data]()).write(to: range)
        }
        let kept = scenario == "emptied" || scenario == "shadow"
        let localID = DocumentId().id
        if kept {
            try original.write(to: local.appending(path: localID))
            try pairing.write(to: local.appending(path: scenario == "shadow" ? "shadow.json" : "devices.json"))
        }
        try storage.retireLegacy { false }
        let expectedID = kept ? localID : id
        #expect(try String(contentsOf: identity, encoding: .utf8) == expectedID)
        #expect(try Data(contentsOf: checkpoint) == (kept ? original : populated))
        #expect(try Data(contentsOf: local.appending(path: expectedID)) == (kept ? original : populated))
        if scenario == "noID" { #expect(try Data(contentsOf: local.appending(path: "devices.json")) == pairing) }
    }

    @Test(arguments: ["corrupt", "empty", "invalid", "linkedFolder"])
    func firstPairingCopy(scenario: String) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let storage = AppStorageDirectory(root: root)
        let legacy = root.appending(path: "me.haroldmartin.TodosSync")
        let external = root.appending(path: "volume/Todos")
        let folder = scenario == "linkedFolder" ? external : legacy
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = external.deletingLastPathComponent().appending(path: "cert")
        let certificate = folder.appending(path: "certificate.der")
        if scenario == "linkedFolder" {
            try files.createSymbolicLink(atPath: legacy.path, withDestinationPath: "volume/Todos")
            try files.createSymbolicLink(atPath: certificate.path, withDestinationPath: "../cert")
        } else {
            let bytes = scenario == "empty" ? Data() : Data([1])
            try (scenario == "corrupt" ? Self.certificates[0] : bytes).write(to: certificate)
        }
        let pairing = scenario == "corrupt" ? Data([1]) : Data("{}".utf8)
        try pairing.write(to: folder.appending(path: "devices.json"))
        try Data(DocumentId().id.utf8).write(to: folder.appending(path: "document-id"))
        try TodoDocument().raw.save().write(to: folder.appending(path: "checkpoint"))
        let devices = storage.directory.appending(path: "devices.json")
        try storage.prepare { false }
        if scenario != "corrupt" { #expect(!files.fileExists(atPath: devices.path)) }
        try storage.retireLegacy { false }
        if scenario == "corrupt" {
            #expect(try Data(contentsOf: devices) == pairing)
        } else {
            #expect(!files.fileExists(atPath: devices.path))
            #expect(!files.fileExists(atPath: storage.directory.appending(path: "certificate.der").path))
            if scenario == "linkedFolder" {
                try Self.certificates[0].write(to: target)
                try storage.retireLegacy { false }
                #expect(try Data(contentsOf: devices) == pairing)
            }
        }
    }

    @Test(arguments: ["missingIdentity", "emptyCertificate", "repair", "refresh", "relative", "corrupt", "revoked", "unreadable",
        "invalidLocal", "invalidSource", "chain", "relocated", "emptyLocal", "repairCorrupt"])
    func recoverPairings(scenario: String) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let storage = AppStorageDirectory(root: root)
        try storage.prepare { false }
        let local = storage.directory
        let legacy = root.appending(path: "me.haroldmartin.TodosSync")
        try files.createDirectory(at: legacy, withIntermediateDirectories: true)
        let document = try TodoDocument()
        let id = DocumentId().id
        for folder in [local, legacy] {
            try Data(id.utf8).write(to: folder.appending(path: "document-id"))
            try document.raw.save().write(to: folder.appending(path: "checkpoint"))
        }
        if scenario == "missingIdentity" {
            try files.removeItem(at: legacy.appending(path: "document-id"))
            try document.raw.save().write(to: legacy.appending(path: id))
            try files.removeItem(at: local.appending(path: "checkpoint"))
            try files.removeItem(at: local.appending(path: "document-id"))
        }
        let old = String(repeating: "a", count: 64)
        let new = String(repeating: "b", count: 64)
        let devices = local.appending(path: "devices.json")
        let current = try JSONEncoder().encode(["new": new])
        let source = try JSONEncoder().encode(["old": old, "new": new])
        let target = root.appending(path: "certificate")
        let certificate = local.appending(path: "certificate.der")
        try files.createSymbolicLink(atPath: legacy.appending(path: "certificate.der").path,
            withDestinationPath: "../certificate")
        let previous = legacy.appending(path: "devices.json")
        let marker = local.appending(path: ".upgrade-pairings")
        if scenario == "repairCorrupt" {
            try Self.certificates[0].write(to: target)
            try Data([1]).write(to: previous)
            try storage.retireLegacy { false }
            #expect(!files.fileExists(atPath: devices.path))
            #expect(files.fileExists(atPath: marker.path))
            let archive = try #require(try files.contentsOfDirectory(atPath: local.path).first { $0.hasPrefix("Legacy-") })
            try source.write(to: local.appending(path: archive).appending(path: "devices.json"))
            try storage.retireLegacy { false }
            #expect(try Data(contentsOf: devices) == source)
            return
        }
        if scenario == "chain" || scenario == "relocated" {
            try source.write(to: previous)
            if scenario == "chain" {
                let cert = legacy.appending(path: "certificate.der")
                try files.moveItem(at: cert, to: legacy.appending(path: "second"))
                try files.createSymbolicLink(atPath: cert.path, withDestinationPath: "second")
            }
            try storage.retireLegacy { false }
            let moved = root.appending(path: "newHome")
            try files.createDirectory(at: moved, withIntermediateDirectories: true)
            let relocated = AppStorageDirectory(root: moved)
            try files.moveItem(at: local, to: relocated.directory)
            try Self.certificates[0].write(to: target)
            try relocated.retireLegacy { false }
            #expect(try Data(contentsOf: relocated.directory.appending(path: "devices.json")) == source)
            return
        }
        if scenario == "emptyCertificate" {
            try Data().write(to: target)
            try source.write(to: previous)
            try storage.retireLegacy { false }
            #expect(!files.fileExists(atPath: certificate.path))
            #expect(!files.fileExists(atPath: devices.path))
            #expect(files.fileExists(atPath: marker.path))
            try Self.certificates[0].write(to: target)
            try storage.retireLegacy { false }
            #expect(try Data(contentsOf: devices) == source)
            #expect(!files.fileExists(atPath: marker.path))
            return
        }
        if scenario == "repair" || scenario == "refresh" {
            try current.write(to: devices)
            try source.write(to: previous)
            try Self.certificates[0].write(to: target)
            if scenario == "refresh" {
                try document.raw.put(obj: .ROOT, key: "edit", value: .String("later"))
                try document.raw.save().write(to: legacy.appending(path: "checkpoint"))
            }
        } else {
            let linked = root.appending(path: "phones")
            try files.createSymbolicLink(atPath: previous.path, withDestinationPath: "../phones")
            try storage.retireLegacy { false }
            #expect(files.fileExists(atPath: marker.path))
            if scenario == "unreadable" {
                try files.createDirectory(at: target, withIntermediateDirectories: false)
                try source.write(to: linked)
                try storage.retireLegacy { false }
                #expect(files.fileExists(atPath: marker.path))
                try files.removeItem(at: target)
            }
            try Self.certificates[0].write(to: target)
            if scenario == "invalidSource" {
                try Self.certificates[1].write(to: certificate)
                try Data([1]).write(to: linked)
                try storage.retireLegacy { false }
                #expect(try Data(contentsOf: certificate) == Self.certificates[1])
                #expect(files.fileExists(atPath: marker.path))
            }
            if scenario == "invalidLocal" {
                try Data([1]).write(to: devices)
                try source.write(to: linked)
                try storage.retireLegacy { false }
                #expect(files.fileExists(atPath: marker.path))
            }
            if scenario == "corrupt" {
                try Data([1]).write(to: linked)
                try storage.retireLegacy { false }
                #expect(files.fileExists(atPath: marker.path))
                #expect(!files.fileExists(atPath: devices.path))
            }
            try current.write(to: devices)
            try (scenario == "emptyLocal" ? Data() : Self.certificates[0]).write(to: certificate)
            if scenario == "relative" {
                try source.write(to: linked)
                try Data().write(to: target)
                try storage.retireLegacy { false }
                #expect(files.fileExists(atPath: marker.path))
                #expect(try Data(contentsOf: devices) == current)
                try Self.certificates[0].write(to: target)
            }
            if scenario == "revoked" {
                try JSONSerialization.data(withJSONObject: ["version": 2, "active": ["old": old],
                    "revoked": [new]]).write(to: linked)
            } else {
                try JSONEncoder().encode(["old": old]).write(to: linked)
            }
        }
        try storage.retireLegacy { false }
        #expect(!files.fileExists(atPath: marker.path))
        #expect(try Data(contentsOf: certificate) == Self.certificates[0])
        let saved = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: devices)) as? [String: Any])
        let active = try #require(saved["active"] as? [String: String])
        #expect(active["old"] == old)
        #expect(active["new"] == (scenario == "revoked" ? nil : new))
    }

    @Test(arguments: ["certificate.der", "menu-drafts.json", "devices.json", "unrelated",
        "unreadable", "missingLocalID", "oldJournal", "linked", "newPhone", "otherV1", "missingStore", "lostStore", "bothMissing",
        "brokenLost", "differentCorrupt", "differentBroken", "rotated", "offlineDevices", "offlineCertificate"])
    func upgradeEvidence(scenario: String) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let storage = AppStorageDirectory(root: root)
        let legacy = root.appending(path: "me.haroldmartin.TodosSync")
        try files.createDirectory(at: legacy, withIntermediateDirectories: true)
        let local = storage.directory
        let doc = try TodoDocument()
        let original = doc.raw.save()
        try doc.raw.put(obj: .ROOT, key: "edit", value: .String("later"))
        let edited = doc.raw.save()
        let oldCheckpoint = legacy.appending(path: "checkpoint")
        let oldID = legacy.appending(path: "document-id")
        let oldDevices = legacy.appending(path: "devices.json")
        let phone = String(repeating: "a", count: 64)
        let extra = String(repeating: "b", count: 64)
        try original.write(to: oldCheckpoint)
        try Data("doc".utf8).write(to: oldID)
        let certificate = legacy.appending(path: "certificate.der")
        let localCert = local.appending(path: "certificate.der")
        let offline = root.appending(path: "offline")
        let pairing = try JSONEncoder().encode(["phone": phone])
        if ["linked", "newPhone", "rotated", "offlineDevices"].contains(scenario) {
            try Self.certificates[0].write(to: certificate)
        }
        if scenario == "offlineDevices" {
            try files.createSymbolicLink(at: oldDevices, withDestinationURL: offline)
        }
        if scenario == "offlineCertificate" {
            try files.createSymbolicLink(at: certificate, withDestinationURL: offline)
            try pairing.write(to: oldDevices)
        }
        if ["missingStore", "lostStore", "newPhone", "otherV1", "rotated", "brokenLost",
            "differentCorrupt", "differentBroken"].contains(scenario) {
            try JSONSerialization.data(withJSONObject: ["version": 2, "active": ["phone": phone], "revoked": []]).write(to: oldDevices)
        }
        if scenario == "devices.json" {
            try files.createSymbolicLink(at: oldDevices, withDestinationURL: root.appending(path: "missing"))
        }
        try storage.prepare { false }
        let journal = local.appending(path: ".upgrade-pending")
        if ["missingLocalID", "bothMissing"].contains(scenario) {
            try JSONEncoder().encode(["phone": phone]).write(to: local.appending(path: "devices.json"))
        }
        let checkpoint = local.appending(path: "checkpoint")
        try edited.write(to: oldCheckpoint)
        var expected = edited
        switch scenario {
        case "certificate.der", "menu-drafts.json":
            try files.createSymbolicLink(at: legacy.appending(path: scenario), withDestinationURL: root.appending(path: "missing"))
        case "unrelated", "unreadable", "missingLocalID":
            expected = original
            try (scenario == "unreadable" ? Data([1]) : TodoDocument().raw.save()).write(to: oldCheckpoint)
            if scenario == "missingLocalID" {
                try files.removeItem(at: journal)
                try files.removeItem(at: local.appending(path: "document-id"))
            } else {
                try files.removeItem(at: oldID)
                try files.createSymbolicLink(at: oldID, withDestinationURL: root.appending(path: "missing"))
                try Data([3]).write(to: legacy.appending(path: "doc"))
            }
        case "bothMissing":
            try files.removeItem(at: journal)
            try files.removeItem(at: local.appending(path: "document-id"))
            try files.removeItem(at: oldID)
            try files.createSymbolicLink(at: oldID, withDestinationURL: root.appending(path: "missing"))
        case "oldJournal":
            try Data("Legacy-\(UUID().uuidString)".utf8).write(to: journal)
        case "linked":
            try Self.certificates[1].write(to: localCert)
            try files.removeItem(at: journal)
            try edited.write(to: checkpoint)
            try original.write(to: oldCheckpoint)
            let target = root.appending(path: "paired")
            try JSONEncoder().encode(["phone": phone]).write(to: target)
            try files.createSymbolicLink(at: oldDevices, withDestinationURL: target)
        case "newPhone", "rotated":
            if scenario == "rotated" { try Self.certificates[1].write(to: certificate) }
            try files.removeItem(at: journal)
            try JSONSerialization.data(withJSONObject: ["version": 2, "active": ["phone": phone, "extra": extra], "revoked": []]).write(to: oldDevices)
        case "otherV1":
            expected = original
            try files.removeItem(at: journal)
            try Data("other".utf8).write(to: oldID)
            try Data("{}".utf8).write(to: oldDevices)
        case "differentBroken", "differentCorrupt":
            expected = original
            try files.removeItem(at: journal)
            try Data("other".utf8).write(to: oldID)
            try files.removeItem(at: oldDevices)
            if scenario == "differentBroken" {
                try files.createSymbolicLink(at: oldDevices, withDestinationURL: offline)
            } else {
                try Data([1]).write(to: oldDevices)
            }
        case "lostStore", "brokenLost":
            if scenario == "brokenLost" {
                try files.removeItem(at: oldID)
                try files.createSymbolicLink(at: oldID, withDestinationURL: offline)
            }
            try files.removeItem(at: journal)
            try files.removeItem(at: oldDevices)
        case "missingStore":
            expected = original
            try files.removeItem(at: oldDevices)
            try files.removeItem(at: oldCheckpoint)
        default: break
        }
        try storage.retireLegacy { false }
        try storage.retireLegacy { false }
        #expect(try Data(contentsOf: checkpoint) == expected)
        if scenario == "missingLocalID" || scenario == "bothMissing" {
            #expect(try String(contentsOf: local.appending(path: "document-id"), encoding: .utf8) != "doc")
            #expect(!files.fileExists(atPath: local.appending(path: "devices.json").path))
        }
        if scenario == "offlineCertificate" || scenario == "offlineDevices" {
            #expect(!files.fileExists(atPath: local.appending(path: "devices.json").path))
            try (scenario == "offlineCertificate" ? Self.certificates[0] : pairing).write(to: offline)
            try storage.retireLegacy { false }
            #expect(try Data(contentsOf: local.appending(path: "devices.json")) == pairing)
            #expect(try Data(contentsOf: localCert) == Self.certificates[0])
        }
        if ["linked", "newPhone", "otherV1", "missingStore", "lostStore", "brokenLost",
            "differentBroken", "differentCorrupt", "rotated"].contains(scenario) {
            let data = try Data(contentsOf: local.appending(path: "devices.json"))
            let saved = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let active = (saved["active"] as? [String: String]) ?? (saved as? [String: String])
            let paused = ["missingStore", "lostStore", "brokenLost", "differentBroken", "differentCorrupt"].contains(scenario)
            #expect(active?["phone"] == (paused ? nil : phone))
            if paused { #expect((saved["pending"] as? [String: String])?["phone"] == phone) }
            if scenario == "newPhone" { #expect(active?["extra"] == extra) }
            if scenario == "rotated" { #expect(active?["extra"] == nil) }
            if scenario == "linked" || scenario == "rotated" {
                #expect(try Data(contentsOf: localCert) == Self.certificates[0])
            }
        }
    }

    @Test(arguments: [true, false], [true, false])
    func recoverIdentityWithSharedHistory(newerLegacy: Bool, brokenLegacyID: Bool) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let storage = AppStorageDirectory(root: root)
        try storage.prepare { false }
        let legacy = root.appending(path: "me.haroldmartin.TodosSync")
        try files.createDirectory(at: legacy, withIntermediateDirectories: true)
        let doc = try TodoDocument()
        let original = doc.raw.save()
        try doc.raw.put(obj: .ROOT, key: "edit", value: .String("later"))
        let edited = doc.raw.save()
        let local = storage.directory
        let drafts = local.appending(path: "menu-drafts.json")
        try Data([3]).write(to: drafts)
        let shadow = local.appending(path: "shadow.json")
        try Data([4]).write(to: shadow)
        try (newerLegacy ? original : edited).write(to: local.appending(path: "checkpoint"))
        try (newerLegacy ? edited : original).write(to: legacy.appending(path: "checkpoint"))
        try Data("doc".utf8).write(to: (brokenLegacyID ? local : legacy).appending(path: "document-id"))
        if brokenLegacyID {
            try files.createSymbolicLink(at: legacy.appending(path: "document-id"), withDestinationURL: root.appending(path: "missing"))
        }
        try storage.retireLegacy { false }
        #expect(try Data(contentsOf: local.appending(path: "checkpoint")) == edited)
        #expect(try Data(contentsOf: drafts) == Data([3]))
        if newerLegacy {
            #expect(!files.fileExists(atPath: shadow.path))
            let backup = try #require(try files.contentsOfDirectory(atPath: local.path).first { $0.hasPrefix("Previous-") })
            #expect(try Data(contentsOf: local.appending(path: backup).appending(path: "shadow.json")) == Data([4]))
        } else {
            #expect(try Data(contentsOf: shadow) == Data([4]))
        }
        #expect(try Data(contentsOf: local.appending(path: "document-id")) == Data("doc".utf8))
    }

    @Test(arguments: ["cleanup", "resume", "empty", "missingCheckpoint", "brokenID", "brokenRange"])
    func snapshotRecovery(scenario: String) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let storage = AppStorageDirectory(root: root)
        try storage.prepare { false }
        let local = storage.directory
        let legacy = root.appending(path: "me.haroldmartin.TodosSync")
        let ready = local.appending(path: ".upgrade-ready")
        let id = Data("doc".utf8)
        let checkpoint = local.appending(path: "checkpoint")
        if scenario != "empty" {
            try id.write(to: local.appending(path: "document-id"))
            try Data([2]).write(to: checkpoint)
        }
        if scenario != "cleanup" {
            try files.createDirectory(at: legacy, withIntermediateDirectories: true)
            try id.write(to: legacy.appending(path: "document-id"))
            try Data([1]).write(to: legacy.appending(path: "checkpoint"))
        }
        switch scenario {
        case "cleanup":
            try files.createDirectory(at: ready, withIntermediateDirectories: false)
        case "resume":
            try files.createDirectory(at: ready, withIntermediateDirectories: false)
            try Data().write(to: ready.appending(path: ".installing"))
            try files.moveItem(at: checkpoint, to: ready.appending(path: "checkpoint"))
            try Data().write(to: local.appending(path: ".upgrade-pending"))
        case "empty": break
        default:
            try Data().write(to: local.appending(path: ".upgrade-pending"))
            if scenario == "missingCheckpoint" {
                try files.removeItem(at: legacy.appending(path: "checkpoint"))
            } else {
                let name = scenario == "brokenID" ? "document-id" : "doc.changes"
                if scenario == "brokenID" {
                    try files.removeItem(at: legacy.appending(path: name))
                    try Data([1]).write(to: legacy.appending(path: "doc"))
                } else {
                    try Data([2]).write(to: local.appending(path: name))
                }
                try files.createSymbolicLink(at: legacy.appending(path: name), withDestinationURL: root.appending(path: "missing"))
            }
        }
        try storage.retireLegacy { false }
        try storage.retireLegacy { false }
        #expect(try Data(contentsOf: local.appending(path: "document-id")) == id)
        #expect(try Data(contentsOf: checkpoint) == Data([scenario == "empty" ? 1 : 2]))
    }

    @Test(arguments: ["noDevices", "noID", "revoked", "broken", "retry", "malformed"])
    func repairDeviceHistory(scenario: String) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let storage = AppStorageDirectory(root: root)
        try storage.prepare { false }
        let legacy = root.appending(path: "me.haroldmartin.TodosSync")
        try files.createDirectory(at: legacy, withIntermediateDirectories: true)
        let current = storage.directory.appending(path: "devices.json")
        let previous = legacy.appending(path: "devices.json")
        let digest = String(repeating: "a", count: 64)
        let active = ["phone": digest]
        try JSONSerialization.data(withJSONObject: ["version": 2, "active": active, "revoked": []]).write(to: current)
        try Data("doc".utf8).write(to: storage.directory.appending(path: "document-id"))
        try Data([1]).write(to: storage.directory.appending(path: "checkpoint"))
        if scenario != "noID" {
            let different = scenario == "revoked" || scenario == "retry"
            try Data((different ? "other" : "doc").utf8).write(to: legacy.appending(path: "document-id"))
        }
        try Data([2]).write(to: legacy.appending(path: "checkpoint"))
        if ["broken", "malformed", "retry"].contains(scenario) {
            try Data().write(to: storage.directory.appending(path: ".upgrade-pending"))
            if scenario == "malformed" {
                try Data([1]).write(to: previous)
            } else {
                try files.createSymbolicLink(at: previous, withDestinationURL: root.appending(path: "missing"))
            }
        }
        if scenario == "retry" {
            var calls = 0
            #expect(throws: AppStorageDirectory.MigrationError.self) {
                try storage.retireLegacy { calls += 1; return calls == 2 }
            }
            try Data("doc".utf8).write(to: legacy.appending(path: "document-id"))
        }
        if scenario == "revoked" {
            try JSONSerialization.data(withJSONObject: ["version": 2, "active": [:], "revoked": [digest]]).write(to: previous)
        }
        try storage.retireLegacy { false }
        let saved = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: current)) as? [String: Any])
        if scenario == "noDevices" || scenario == "noID" {
            #expect(saved["active"] as? [String: String] == active)
        } else if scenario == "revoked" {
            #expect(saved["revoked"] as? [String] == [digest])
        } else {
            #expect(saved["pending"] as? [String: String] == active)
            #expect(saved["active"] as? [String: String] == [:])
        }
    }

    @Test func repairWithoutSourceRetiresCachedDevices() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let storage = AppStorageDirectory(root: root)
        try storage.prepare { false }
        let journal = storage.directory.appending(path: ".repair-pending")
        try Data("Legacy-\(UUID().uuidString)".utf8).write(to: journal)
        let devices = storage.directory.appending(path: "devices.json")
        try Data("{}".utf8).write(to: devices)
        try storage.retireLegacy { false }
        #expect(!files.fileExists(atPath: devices.path))
        #expect(!files.fileExists(atPath: journal.path))
    }

    @Test(arguments: ["repair", "initial", "ambiguous"]) func interruptedBeforeArchiveMove(mode: String) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let storage = AppStorageDirectory(root: root)
        try storage.prepare { false }
        let legacy = root.appending(path: "me.haroldmartin.TodosSync")
        try files.createDirectory(at: legacy, withIntermediateDirectories: true)
        for folder in [legacy, storage.directory] {
            try Data("doc".utf8).write(to: folder.appending(path: "document-id"))
        }
        let checkpoint = storage.directory.appending(path: "checkpoint")
        try Data([1]).write(to: legacy.appending(path: "checkpoint"))
        try Data([2]).write(to: checkpoint)
        let journal = storage.directory.appending(path: mode == "repair" ? ".repair-pending" : ".upgrade-pending")
        let record = (mode == "initial" ? "initial:" : "") + "Legacy-\(UUID().uuidString)"
        try Data(record.utf8).write(to: journal)
        try storage.retireLegacy { false }
        #expect(try Data(contentsOf: checkpoint) == Data([mode == "initial" ? 1 : 2]))
        #expect(!files.fileExists(atPath: journal.path))
    }

    @Test(arguments: [false, true]) func resumeAfterArchiveMove(recreated: Bool) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let storage = AppStorageDirectory(root: root)
        try storage.prepare { false }
        let archive = storage.directory.appending(path: "Legacy-\(UUID().uuidString)")
        let pending = storage.directory.appending(path: ".upgrade-pending")
        try Data(archive.lastPathComponent.utf8).write(to: pending)
        try files.createDirectory(at: archive, withIntermediateDirectories: false)
        let ready = storage.directory.appending(path: ".upgrade-ready")
        try files.createDirectory(at: ready, withIntermediateDirectories: false)
        for name in ["devices.json", "checkpoint"] { try Data([2]).write(to: ready.appending(path: name)) }
        if recreated {
            try files.createDirectory(at: root.appending(path: "me.haroldmartin.TodosSync"), withIntermediateDirectories: false)
        }
        try storage.retireLegacy { false }
        try storage.retireLegacy { false }
        #expect(!files.fileExists(atPath: pending.path))
        for name in ["devices.json", "checkpoint"] {
            #expect(try Data(contentsOf: storage.directory.appending(path: name)) == Data([2]))
        }
    }

    @Test(arguments: [true, false]) func repairSkippedIDForCopiedCheckpoint(changed: Bool) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let storage = AppStorageDirectory(root: root)
        try storage.prepare { false }
        let legacy = root.appending(path: "me.haroldmartin.TodosSync")
        try files.createDirectory(at: legacy, withIntermediateDirectories: true)
        let source = root.appending(path: "id")
        try Data("doc".utf8).write(to: source)
        try files.createSymbolicLink(at: legacy.appending(path: "document-id"), withDestinationURL: source)
        let doc = try TodoDocument()
        try doc.raw.save().write(to: legacy.appending(path: "checkpoint"))
        if changed { try doc.raw.put(obj: .ROOT, key: "edit", value: .String("local")) }
        let local = doc.raw.save()
        try local.write(to: storage.directory.appending(path: "checkpoint"))
        try storage.retireLegacy { false }
        #expect(try Data(contentsOf: storage.directory.appending(path: "document-id")) == Data("doc".utf8))
        #expect(try Data(contentsOf: storage.directory.appending(path: "checkpoint")) == local)
    }

    @Test(arguments: ["edit", "remove", "replace", "broken"]) func retryUpgrade(change: String) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let storage = AppStorageDirectory(root: root)
        let legacy = root.appending(path: "me.haroldmartin.TodosSync")
        try files.createDirectory(at: legacy, withIntermediateDirectories: true)
        let names = ["checkpoint", "doc", "doc.changes", "shadow.json", "menu-drafts.json", "certificate.der"]
        try Data("doc".utf8).write(to: legacy.appending(path: "document-id"))
        try Data("{}".utf8).write(to: legacy.appending(path: "devices.json"))
        for name in names { try (name == "certificate.der" ? Self.certificates[0] : Data([1])).write(to: legacy.appending(path: name)) }
        try storage.prepare { false }
        #expect(throws: AppStorageDirectory.MigrationError.self) { try storage.retireLegacy { true } }
        switch change {
        case "edit":
            for name in names { try (name == "certificate.der" ? Self.certificates[1] : Data([2])).write(to: legacy.appending(path: name)) }
        case "remove":
            try files.removeItem(at: legacy)
        case "replace":
            try Data("other".utf8).write(to: legacy.appending(path: "document-id"))
            try Data([3]).write(to: legacy.appending(path: "devices.json"))
        default:
            let doc = legacy.appending(path: "doc")
            try files.removeItem(at: doc)
            try files.createSymbolicLink(at: doc, withDestinationURL: root.appending(path: "missing"))
        }
        try storage.prepare { false }
        try storage.retireLegacy { false }
        try storage.retireLegacy { false }
        for name in names {
            let expected = name == "certificate.der" ? Self.certificates[change == "edit" ? 1 : 0] : Data([change == "edit" ? 2 : 1])
            #expect(try Data(contentsOf: storage.directory.appending(path: name)) == expected)
        }
        #expect(try Data(contentsOf: storage.directory.appending(path: "document-id")) == Data("doc".utf8))
        if change == "replace" {
            #expect(try Data(contentsOf: storage.directory.appending(path: "devices.json")) == Data("{}".utf8))
        } else if change == "remove" {
            #expect(!files.fileExists(atPath: storage.directory.appending(path: "devices.json").path))
        }
    }

    @Test(arguments: [true, false]) func olderUpgradeRevocation(malformed: Bool) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let storage = AppStorageDirectory(root: root)
        let legacy = root.appending(path: "me.haroldmartin.TodosSync")
        try files.createDirectory(at: legacy, withIntermediateDirectories: true)
        let devices = legacy.appending(path: "devices.json")
        let digest = String(repeating: "a", count: 64)
        try JSONEncoder().encode(["phone": digest]).write(to: devices)
        try storage.prepare { false }
        try files.removeItem(at: storage.directory.appending(path: ".upgrade-pending"))
        try (malformed ? Data([1]) : Data("{}".utf8)).write(to: devices)
        try storage.retireLegacy { false }
        let data = try Data(contentsOf: storage.directory.appending(path: "devices.json"))
        let saved = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(saved["active"] as? [String: String] == [:])
        #expect(saved["pending"] as? [String: String] == ["phone": digest])
    }

    @Test(arguments: ["document-id", "doc", "doc.changes"]) func missingDocumentLink(name: String) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let storage = AppStorageDirectory(root: root)
        try storage.prepare { false }
        let legacy = root.appending(path: "me.haroldmartin.TodosSync")
        try files.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data("doc".utf8).write(to: storage.directory.appending(path: "document-id"))
        if name != "document-id" { try Data("doc".utf8).write(to: legacy.appending(path: "document-id")) }
        try files.createSymbolicLink(at: legacy.appending(path: name), withDestinationURL: root.appending(path: "missing"))
        #expect(throws: (any Error).self) { try storage.retireLegacy { false } }
        #expect(try files.contentsOfDirectory(atPath: legacy.path).contains(name))
    }

    @Test(arguments: ["document-id", "checkpoint"]) func repairSkipsDifferentDocument(current: String) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let storage = AppStorageDirectory(root: root)
        try storage.prepare { false }
        let legacy = root.appending(path: "me.haroldmartin.TodosSync")
        try files.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data([1]).write(to: legacy.appending(path: "document-id"))
        let data = current == "checkpoint" ? try TodoDocument().raw.save() : Data([2])
        try data.write(to: storage.directory.appending(path: current))
        let source = root.appending(path: "old-shadow")
        try Data([3]).write(to: source)
        try files.createSymbolicLink(at: legacy.appending(path: "shadow.json"), withDestinationURL: source)
        try storage.retireLegacy { false }
        #expect(!files.fileExists(atPath: storage.directory.appending(path: "shadow.json").path))
    }

    @Test func listSlotsRespectPinsAndKeepEveryListReachable() {
        let lists = (1...10).map { TodoList(id: String($0), name: "List \($0)") }
        let slots = ListSlots(lists: lists, pins: ["9", "removed", "8"])
        #expect(slots.visible.map(\.id) == ["9", "8", "1", "2", "3", "4", "5"])
        #expect(slots.overflow.map(\.id) == ["6", "7", "10"])
        #expect(ListSlots(lists: [list], pins: []).overflow.isEmpty)
    }

    func reducer(_ write: @escaping @MainActor @Sendable (Mutation) throws -> Void) -> Todos {
        Todos(mutate: { try write($0); return Data() }, bridge: { _ in }, lan: { _ in }, login: { $0 })
    }

    @Test func whitespaceDoesNotRequireDestination() async {
        let home = TodoList(name: "Home")
        let state = Todos.State(selection: list.id, quickAdd: " \n", lists: [list, home])
        let store = TestStore(initialState: state) { reducer { _ in } }
        var snapshot = DocumentSnapshot()
        snapshot.lists[home.id] = home
        await store.send(.snapshot(snapshot)) {
            $0.lists = [home]
            $0.selection = home.id
        }
        #expect(MenuDrafts(store.state).isEmpty)
        await store.send(.restore(MenuDrafts(input: " ", add: nil, text: [:])))
    }

    @Test func blankQuickAddAndDraftAcrossSnapshot() async {
        var item = TodoItem(title: "One", listId: list.id)
        let initial = Todos.State(selection: list.id, quickAdd: "  \n", lists: [list],
            todos: [.init(item: item, drafts: [.title: TextDraft(value: "Editing", base: Data())])])
        let store = TestStore(initialState: initial) {
            reducer { _ in Issue.record("Unexpected write") }
        }
        await store.send(.addTodoButtonTapped)
        var snapshot = DocumentSnapshot()
        item.title = "Remote"
        snapshot.lists[list.id] = list
        snapshot.todos[item.id] = item
        await store.send(.snapshot(snapshot)) {
            $0.todos[id: item.id]?.item = item
        }
        #expect(store.state.todos[id: item.id]?.drafts[.title]?.value == "Editing")
    }

    @Test func add() async {
        var changes: [Mutation] = []
        let store = TestStore(initialState: Todos.State(selection: list.id, quickAdd: " Buy milk ", lists: [list])) {
            reducer { changes.append($0) }
        } withDependencies: {
            $0.uuid = .incrementing
        }
        store.exhaustivity = .off
        await store.send(.addTodoButtonTapped) { $0.adding = true }
        let interrupted = MenuDrafts(store.state)
        #expect(interrupted.add?.id == UUID(0).uuidString.lowercased())
        store.exhaustivity = .on
        await store.receive(\.added) {
            $0.adding = false
            $0.failedAdd = nil
            $0.quickAdd = ""
        }
        await store.finish()
        guard case .add(let item) = changes.first else {
            Issue.record("Expected add")
            return
        }
        #expect(item.id == UUID(0).uuidString.lowercased())
        #expect(item.title == "Buy milk")
        #expect(item.listId == list.id)
        #expect(store.state.todos.isEmpty)
    }

    @Test func completionAndFilter() async {
        let first = TodoItem(title: "One", listId: list.id)
        let second = TodoItem(title: "Two", listId: list.id)
        let initial = Todos.State(selection: list.id, lists: [list], todos: [.init(item: first), .init(item: second)])
        var changes: [Mutation] = []
        let store = TestStore(initialState: initial) {
            reducer { changes.append($0) }
        } withDependencies: {
            $0.continuousClock = clock
        }
        await store.send(.todos(.element(id: first.id, action: .complete(true)))) {
            $0.writing = [.complete(first.id, true)]
        }
        await store.receive(\.wrote) { $0.writing = [] }
        var snapshot = DocumentSnapshot()
        snapshot.lists[list.id] = list
        snapshot.todos[first.id] = first
        snapshot.todos[first.id]?.completed = true
        snapshot.todos[second.id] = second
        await store.send(.snapshot(snapshot)) { $0.todos[id: first.id]?.item.completed = true }
        #expect(store.state.filter == .active)
        #expect(store.state.filteredTodos.map(\.id) == [second.id])
        await store.send(.binding(.set(\.filter, .all))) { $0.filter = .all }
        #expect(store.state.filteredTodos.count == 2)
        await clock.advance(by: .seconds(1))
        await store.receive(\.sortCompletedTodos) { $0.todos.swapAt(0, 1) }
        #expect(changes == [.complete(first.id, true)])
    }

    @Test func debounceTitle() async {
        let item = TodoItem(title: "One", listId: list.id)
        let store = TestStore(initialState: Todo.State(item: item)) {
            Todo()
        } withDependencies: {
            $0.continuousClock = clock
        }
        await store.send(.edit(.title, "A")) { $0.drafts[.title] = TextDraft(value: "A", base: Data()) }
        await store.send(.edit(.title, "AB")) { $0.drafts[.title]?.value = "AB" }
        await clock.advance(by: .milliseconds(350))
        await store.receive(.commit(.title))
        #expect(store.state.drafts[.title]?.value == "AB")
    }

    @Test func retryFailedEdits() async {
        let item = TodoItem(title: "Original", listId: list.id)
        let draft = TextDraft(value: "Edited", base: Data([1]))
        var fails = true
        let home = TodoList(name: "Home")
        var attempts: [TodoItem] = []
        let initial = Todos.State(selection: list.id, quickAdd: "Milk", lists: [list, home],
            todos: [.init(item: item, drafts: [.title: draft])])
        let store = TestStore(initialState: initial) {
            reducer { mutation in
                if case .add(let item) = mutation { attempts.append(item) }
                if fails { throw CocoaError(.fileWriteOutOfSpace) }
            }
        } withDependencies: { $0.uuid = .incrementing }
        store.exhaustivity = .off
        let commit = Todos.Action.todos(.element(id: item.id, action: .commit(.title)))
        await store.send(.addTodoButtonTapped)
        await store.receive(\.added)
        await store.send(commit)
        await store.receive(\.savedText)
        #expect(store.state.quickAdd == "Milk" && store.state.failedAdd != nil)
        #expect(store.state.todos[id: item.id]?.drafts[.title]?.failed == true)
        await store.send(.binding(.set(\.selection, home.id)))
        fails = false
        await store.send(.addTodoButtonTapped)
        await store.receive(\.added)
        await store.send(commit)
        await store.receive(\.savedText)
        #expect(attempts.map(\.listId) == [list.id, list.id])
        #expect(attempts.first?.id == attempts.last?.id)
        #expect(store.state.quickAdd.isEmpty && store.state.failedAdd == nil)
        #expect(store.state.todos[id: item.id]?.drafts.isEmpty == true)
    }

    @Test func blockDeletionUntilRelink() async {
        var item = TodoItem(title: "Trip", listId: list.id)
        item.completed = true
        var state = Todos.State(todos: [.init(item: item)])
        state.bridge.requiresRelinking = true
        let store = TestStore(initialState: state) { reducer { _ in Issue.record("Unexpected edit") } }
        await store.send(.todos(.element(id: item.id, action: .delete)))
        await store.send(.todos(.element(id: item.id, action: .clearCompleted)))
        #expect(store.state.removing.isEmpty)
    }

    @Test(arguments: ["reopen", "move", "rename"]) func clearSkipsChangedReminder(change: String) async {
        var item = TodoItem(title: "One", listId: list.id)
        item.completed = true
        var changes: [Mutation] = []
        let store = TestStore(initialState: Todos.State(todos: [.init(item: item)])) {
            reducer { changes.append($0) }
        } withDependencies: { $0.continuousClock = clock }
        store.exhaustivity = .off
        await store.send(.todos(.element(id: item.id, action: .clearCompleted)))
        #expect(store.state.removing[item.id] == .clearing(item))
        switch change {
        case "reopen": item.completed = false
        case "move": item.listId = "another"
        default: item.title = "New title"
        }
        var snapshot = DocumentSnapshot()
        snapshot.todos[item.id] = item
        await store.send(.snapshot(snapshot))
        await clock.advance(by: .seconds(6))
        await store.receive(\.expire)
        #expect(store.state.removing.isEmpty && changes.isEmpty)
    }

    @Test func independentUndo() async {
        let first = TodoItem(title: "One", listId: list.id)
        let second = TodoItem(title: "Two", listId: list.id)
        var changes: [Mutation] = []
        let store = TestStore(initialState: Todos.State(todos: [.init(item: first), .init(item: second)])) {
            reducer { changes.append($0) }
        } withDependencies: { $0.continuousClock = clock }
        await store.send(.todos(.element(id: first.id, action: .delete))) { $0.removing[first.id] = .undoable }
        await store.send(.todos(.element(id: second.id, action: .delete))) { $0.removing[second.id] = .undoable }
        await store.send(.undo(first.id)) { $0.removing[first.id] = nil }
        await clock.advance(by: .seconds(6))
        await store.receive(\.expire) { $0.removing[second.id] = .saving }
        await store.receive(\.wrote) { $0.removing[second.id] = nil }
        #expect(changes == [.delete(second.id)])
    }

    @Test(arguments: [true, false]) func quitDuringUndo(succeeds: Bool) async {
        let item = TodoItem(title: "Task", listId: list.id)
        var changes: [Mutation] = []
        let menu = withDependencies {
            $0.continuousClock = clock
        } operation: {
            MenuController(
                mutate: {
                    changes.append($0)
                    if !succeeds { throw CocoaError(.fileWriteOutOfSpace) }
                    return Data()
                },
                bridge: { _ in }, lan: { _ in }, login: { $0 }, enabled: false)
        }
        var snapshot = DocumentSnapshot()
        snapshot.lists[list.id] = list
        snapshot.todos[item.id] = item
        menu.update(snapshot, heads: Data())
        menu.store.send(.todos(.element(id: item.id, action: .delete)))
        #expect(menu.store.savingEdits)
        #expect(await menu.finishPendingEdits() == succeeds)
        #expect(!menu.store.savingEdits)
        #expect(changes == [.delete(item.id)])
    }

    @Test(arguments: [TextFieldKind.title, .notes])
    func quitDuringDebounce(field: TextFieldKind) async {
        let item = TodoItem(title: "Original", listId: list.id)
        var writes: [Mutation] = []
        let menu = withDependencies {
            $0.continuousClock = clock
        } operation: {
            MenuController(mutate: {
                writes.append($0)
                if writes.count == 1 { throw CocoaError(.fileWriteOutOfSpace) }
                return Data([2])
            }, bridge: { _ in }, lan: { _ in }, login: { $0 }, enabled: false)
        }
        var snapshot = DocumentSnapshot()
        snapshot.lists[list.id] = list
        snapshot.todos[item.id] = item
        menu.update(snapshot, heads: Data([1]))
        menu.store.send(.todos(.element(id: item.id, action: .edit(field, "Draft"))))
        #expect(await !menu.finishPendingEdits())
        #expect(menu.store.todos[id: item.id]?.drafts[field]?.failed == true)
        #expect(await menu.finishPendingEdits())
        await clock.advance(by: .seconds(1))
        #expect(writes == Array(repeating: .text(item.id, field, "Draft", Data([1])), count: 2))
        #expect(menu.store.todos[id: item.id]?.drafts.isEmpty == true)
    }

    @Test func saveBeforeSnapshot() async {
        let item = TodoItem(title: "", listId: list.id)
        let old = Data([1])
        let saved = Data([2])
        let draft = TextDraft(value: "AB", base: old, saving: true)
        let initial = Todos.State(todos: [.init(item: item, heads: old, drafts: [.title: draft])])
        let store = TestStore(initialState: initial) { reducer { _ in } }
        store.exhaustivity = .off
        await store.send(.savedText(item.id, .title, "AB", saved))
        #expect(store.state.todos[id: item.id]?.item.title == "AB")
        #expect(store.state.todos[id: item.id]?.heads == saved)
    }

    @Test func saveAfterPeerSnapshotKeepsMergedText() async {
        let item = TodoItem(title: "Today: Call", listId: list.id)
        let draft = TextDraft(value: "Call Sam", base: Data([1]), saving: true)
        let initial = Todos.State(todos: [.init(item: item, heads: Data([2]), drafts: [.title: draft])])
        let store = TestStore(initialState: initial) {
            Todos(currentRow: { _ in
                var merged = item
                merged.title = "Today: Call Sam"
                return (merged, Data([2, 3]))
            }, mutate: { _ in Data() }, bridge: { _ in }, lan: { _ in }, login: { $0 })
        }
        await store.send(.savedText(item.id, .title, "Call Sam", Data([3]))) {
            $0.todos[id: item.id]?.item.title = "Today: Call Sam"
            $0.todos[id: item.id]?.heads = Data([2, 3])
            $0.todos[id: item.id]?.drafts = [:]
        }
    }

    @Test func failedRowWritesKeepPersistedValues() async {
        let item = TodoItem(title: "Original", listId: list.id)
        let store = TestStore(initialState: Todos.State(todos: [.init(item: item)])) {
            reducer { _ in throw CocoaError(.fileWriteOutOfSpace) }
        } withDependencies: { $0.continuousClock = clock }
        store.exhaustivity = .off
        for action in [Todo.Action.priority(.high), .due(DueDate(rawValue: "2026-12-30")), .complete(true)] {
            await store.send(.todos(.element(id: item.id, action: action)))
            await store.receive(\.wrote)
            #expect(store.state.todos[id: item.id]?.item == item)
        }
        #expect(store.state.failedWrites.count == 3)
        await clock.advance(by: .seconds(1))
    }

    @Test func quitWaitsForFailedPriority() async {
        let item = TodoItem(title: "Task", listId: list.id)
        let menu = MenuController(mutate: { _ in
            await Task.yield()
            throw CocoaError(.fileWriteOutOfSpace)
        }, bridge: { _ in }, lan: { _ in }, login: { $0 }, enabled: false)
        var snapshot = DocumentSnapshot()
        snapshot.lists[list.id] = list
        snapshot.todos[item.id] = item
        menu.update(snapshot, heads: Data())
        menu.store.send(.todos(.element(id: item.id, action: .priority(.high))))
        #expect(menu.store.savingEdits)
        #expect(await !menu.finishPendingEdits())
        #expect(menu.store.failedWrites == [.priority(item.id, .high)])
    }

    @Test func unlinkWaitsForQuickAddFailure() async {
        let menu = withDependencies {
            $0.uuid = .incrementing
        } operation: {
            MenuController(mutate: { _ in
                await Task.yield()
                throw CocoaError(.fileWriteOutOfSpace)
            }, bridge: { _ in }, lan: { _ in }, login: { $0 }, enabled: false)
        }
        var snapshot = DocumentSnapshot()
        snapshot.lists[list.id] = list
        menu.update(snapshot, heads: Data())
        menu.store.send(.binding(.set(\.quickAdd, "Call")))
        menu.store.send(.addTodoButtonTapped)
        #expect(menu.store.adding)
        #expect(await !menu.finishPendingEdits(in: list.id))
        #expect(menu.store.failedAdd?.title == "Call")
        #expect(await menu.finishPendingEdits(in: list.id))
        menu.store.send(.addTodoButtonTapped)
        #expect(await !menu.finishPendingEdits(in: list.id))
    }

    @Test func quickAddRetriedDuringDisconnect() async {
        let item = TodoItem(title: "Before", listId: list.id)
        let failed = TodoItem(title: "Add", listId: list.id)
        let gate = AsyncStream<Void>.makeStream()
        let menu = withDependencies {
            $0.continuousClock = clock
        } operation: {
            MenuController(mutate: { mutation in
                if case .add = mutation { throw CocoaError(.fileWriteOutOfSpace) }
                for await _ in gate.stream {}
                return Data()
            }, bridge: { _ in }, lan: { _ in }, login: { $0 }, enabled: false)
        }
        var snapshot = DocumentSnapshot()
        snapshot.lists[list.id] = list
        snapshot.todos[item.id] = item
        menu.update(snapshot, heads: Data())
        menu.store.send(.restore(MenuDrafts(input: failed.title, add: failed, text: [:])))
        menu.store.send(.todos(.element(id: item.id, action: .edit(.title, "After"))))
        let disconnect = Task { await menu.finishPendingEdits(in: list.id) }
        for await _ in menu.store.publisher.first(where: { $0.todos[id: item.id]?.drafts[.title]?.saving == true }).values {}
        await menu.store.send(.addTodoButtonTapped).finish()
        gate.continuation.finish()
        #expect(await !disconnect.value)
        #expect(menu.store.failedAdd == failed)
        #expect(await menu.finishPendingEdits(in: list.id))
    }

    @Test func unlinkLeavesOtherUndoActive() async {
        let other = TodoList(name: "Other")
        let first = TodoItem(title: "First", listId: list.id)
        let second = TodoItem(title: "Second", listId: other.id)
        var writes: [Mutation] = []
        let menu = withDependencies {
            $0.continuousClock = clock
        } operation: {
            MenuController(mutate: { mutation in
                writes.append(mutation)
                return Data()
            },
                bridge: { _ in }, lan: { _ in }, login: { $0 }, enabled: false)
        }
        var snapshot = DocumentSnapshot()
        snapshot.lists = [list.id: list, other.id: other]
        snapshot.todos = [first.id: first, second.id: second]
        menu.update(snapshot, heads: Data())
        menu.store.send(.todos(.element(id: first.id, action: .delete)))
        menu.store.send(.todos(.element(id: second.id, action: .delete)))
        #expect(await menu.finishPendingEdits(in: list.id))
        #expect(menu.store.removing[second.id] == .undoable)
        menu.store.send(.undo(second.id))
        await clock.advance(by: .seconds(7))
        #expect(writes == [.delete(first.id)])
    }

    @Test(arguments: [true, false]) func failedCleanupRespectsDraftReactivation(reactivate: Bool) async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        let url = directory.appending(path: "drafts.json")
        defer {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? files.removeItem(at: directory)
        }
        func makeMenu() -> MenuController {
            MenuController(mutate: { _ in Data() }, bridge: { _ in },
                lan: { _ in }, login: { $0 }, enabled: false)
        }
        let old = MenuDrafts(input: "Resolved", add: nil, text: [:])
        try JSONEncoder().encode(old).write(to: url)
        let menu = makeMenu()
        menu.restoreDrafts(from: url)
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        menu.store.send(.binding(.set(\.quickAdd, "")))
        #expect(await menu.finishPendingEdits(savingDraftsTo: url))
        #expect(files.fileExists(atPath: url.path))
        if reactivate {
            menu.store.send(.binding(.set(\.quickAdd, "Resolved")))
        }
        let resumed = makeMenu()
        resumed.restoreDrafts(from: url)
        #expect(resumed.store.quickAdd == (reactivate ? "Resolved" : ""))
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let newer = MenuDrafts(input: "New draft", add: nil, text: [:])
        try JSONEncoder().encode(newer).write(to: url)
        let repaired = makeMenu()
        repaired.restoreDrafts(from: url)
        #expect(repaired.store.quickAdd == "New draft")
        repaired.store.send(.binding(.set(\.quickAdd, "")))
    }

    @Test func unreadableDraftsDoNotBlockStartupOrQuit() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let invalid = Data("broken".utf8)
        try invalid.write(to: url)
        let menu = MenuController(mutate: { _ in Data() }, bridge: { _ in },
            lan: { _ in }, login: { $0 }, enabled: false)
        menu.restoreDrafts(from: url)
        #expect(menu.store.error != nil)
        #expect(await menu.finishPendingEdits(savingDraftsTo: url))
        #expect(try Data(contentsOf: url) == invalid)
        let repaired = MenuDrafts(input: "Repaired", add: nil, text: [:])
        let bytes = try JSONEncoder().encode(repaired)
        try bytes.write(to: url)
        #expect(await menu.finishPendingEdits(savingDraftsTo: url))
        #expect(try Data(contentsOf: url) == bytes)
    }

    @Test func recoveredTextSurvivesRowDeletion() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let item = TodoItem(title: "Task", listId: list.id)
        let draft = TextDraft(value: "Keep this", base: Data([1]), failed: true)
        let saved = MenuDrafts(input: "", add: nil, text: [item.id: [.notes: draft]])
        try JSONEncoder().encode(saved).write(to: url)
        let menu = MenuController(mutate: { _ in Data() }, bridge: { _ in },
            lan: { _ in }, login: { $0 }, enabled: false)
        var snapshot = DocumentSnapshot()
        snapshot.lists[list.id] = list
        snapshot.todos[item.id] = item
        menu.update(snapshot, heads: Data([1]))
        menu.restoreDrafts(from: url)
        snapshot.todos.removeAll()
        menu.update(snapshot, heads: Data([2]))
        #expect(await menu.finishPendingEdits(savingDraftsTo: url))
        let resumed = MenuController(mutate: { _ in Data() }, bridge: { _ in },
            lan: { _ in }, login: { $0 }, enabled: false)
        resumed.restoreDrafts(from: url)
        let recovered = Mutation.text(item.id, .notes, draft.value, draft.base)
        #expect(resumed.store.failedWrites == [recovered])
        resumed.store.send(.discardRecovered(recovered))
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(await resumed.finishPendingEdits(savingDraftsTo: url))
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func unsentQuickAddSurvivesQuit() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let menu = MenuController(mutate: { _ in Data() }, bridge: { _ in },
            lan: { _ in }, login: { $0 }, enabled: false)
        var snapshot = DocumentSnapshot()
        let home = TodoList(name: "Home")
        snapshot.lists = [home.id: home, list.id: list]
        menu.update(snapshot, heads: Data())
        menu.store.send(.binding(.set(\.selection, list.id)))
        menu.store.send(.binding(.set(\.quickAdd, "Call plumber")))
        #expect(await menu.finishPendingEdits(savingDraftsTo: url))
        let resumed = MenuController(mutate: { _ in Data() }, bridge: { _ in },
            lan: { _ in }, login: { $0 }, enabled: false)
        resumed.update(snapshot, heads: Data())
        #expect(resumed.store.selection == home.id)
        resumed.restoreDrafts(from: url)
        #expect(resumed.store.selection == list.id)
        #expect(resumed.store.quickAdd == "Call plumber")
        #expect(resumed.store.failedAdd == nil)
        resumed.store.send(.binding(.set(\.quickAdd, "")))
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test(arguments: [true, false])
    func missingQuickAddDestinationRequiresChoice(legacy: Bool) async throws {
        let home = TodoList(name: "Home")
        let saved: MenuDrafts
        if legacy {
            saved = try JSONDecoder().decode(MenuDrafts.self, from: Data(#"{"input":"Call","text":{}}"#.utf8))
        } else {
            saved = MenuDrafts(Todos.State(selection: list.id, quickAdd: "Call", lists: [list]))
        }
        var changes: [Mutation] = []
        let store = TestStore(initialState: Todos.State(selection: home.id, lists: [home])) {
            reducer { changes.append($0) }
        } withDependencies: {
            $0.uuid = .incrementing
        }
        store.exhaustivity = .off
        await store.send(.restore(saved))
        #expect(store.state.selection.isEmpty)
        var snapshot = DocumentSnapshot()
        snapshot.lists[home.id] = home
        await store.send(.snapshot(snapshot))
        await store.send(.addTodoButtonTapped)
        await store.finish()
        #expect(changes.isEmpty)
        #expect(store.state.quickAdd == "Call")
        await store.send(.binding(.set(\.selection, home.id)))
        await store.send(.addTodoButtonTapped)
        await store.finish()
        guard case .add(let item) = changes.first else {
            Issue.record("Expected add after choosing a list")
            return
        }
        #expect(item.listId == home.id)
        #expect(item.title == "Call")
    }

    @Test func retryUpdatesBackupBeforeNextQuit() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let item = TodoItem(title: "Milk", listId: list.id)
        let draft = TextDraft(value: "Buy milk", base: Data([1]), failed: true)
        let add = TodoItem(title: "Call", listId: list.id)
        let saved = MenuDrafts(input: add.title, add: add, text: [item.id: [.title: draft]])
        try JSONEncoder().encode(saved).write(to: url)
        let menu = MenuController(mutate: { _ in Data([2]) }, bridge: { _ in },
            lan: { _ in }, login: { $0 }, enabled: false)
        var snapshot = DocumentSnapshot()
        snapshot.lists[list.id] = list
        snapshot.todos[item.id] = item
        menu.update(snapshot, heads: Data([1]))
        menu.restoreDrafts(from: url)
        await menu.store.send(.todos(.element(id: item.id, action: .commit(.title)))).finish()
        let partial = try JSONDecoder().decode(MenuDrafts.self, from: Data(contentsOf: url))
        #expect(partial.text.isEmpty)
        #expect(partial.add == add)
        #expect(await menu.finishPendingEdits(in: list.id))
        await menu.store.send(.addTodoButtonTapped).finish()
        #expect(!FileManager.default.fileExists(atPath: url.path))
        snapshot.todos[item.id]?.title = "Buy oat milk"
        let resumed = MenuController(mutate: { _ in Data() }, bridge: { _ in },
            lan: { _ in }, login: { $0 }, enabled: false)
        resumed.update(snapshot, heads: Data([3]))
        resumed.restoreDrafts(from: url)
        #expect(resumed.store.todos[id: item.id]?.drafts.isEmpty == true)
        #expect(resumed.store.failedAdd == nil)
    }

    @Test func revisedQuickAddSurvivesAnotherQuit() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let failed = TodoItem(title: "Original", listId: "unavailable")
        let menu = MenuController(mutate: { _ in Data() }, bridge: { _ in },
            lan: { _ in }, login: { $0 }, enabled: false)
        var snapshot = DocumentSnapshot()
        snapshot.lists[list.id] = list
        menu.update(snapshot, heads: Data())
        menu.store.send(.restore(MenuDrafts(input: failed.title, add: failed, text: [:])))
        menu.store.send(.binding(.set(\.quickAdd, " Revised ")))
        #expect(await menu.finishPendingEdits(savingDraftsTo: url))
        let saved = try JSONDecoder().decode(MenuDrafts.self, from: Data(contentsOf: url))
        #expect(saved.input == " Revised ")
        #expect(saved.add?.title == "Revised")
        #expect(saved.add?.id == failed.id)
        #expect(saved.add?.listId == list.id)
    }

    @Test func recoverFailedDraftsOnLaunch() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let item = TodoItem(title: "Task", listId: list.id)
        var snapshot = DocumentSnapshot()
        snapshot.lists[list.id] = list
        snapshot.todos[item.id] = item
        let menu = withDependencies {
            $0.uuid = .incrementing
            $0.continuousClock = clock
        } operation: {
            MenuController(mutate: { _ in throw CocoaError(.fileWriteOutOfSpace) },
                bridge: { _ in }, lan: { _ in }, login: { $0 }, enabled: false)
        }
        menu.update(snapshot, heads: Data([1]))
        menu.store.send(.binding(.set(\.quickAdd, "  New reminder ")))
        await menu.store.send(.addTodoButtonTapped).finish()
        let failed = try #require(menu.store.failedAdd)
        #expect(await !menu.finishPendingEdits())
        for field in [TextFieldKind.title, .notes] {
            menu.store.send(.todos(.element(id: item.id, action: .edit(field, "Draft"))))
        }
        #expect(await menu.finishPendingEdits(savingDraftsTo: url))
        var writes: [Mutation] = []
        let resumed = withDependencies {
            $0.continuousClock = clock
        } operation: {
            MenuController(mutate: {
                writes.append($0)
                return Data([3])
            }, bridge: { _ in }, lan: { _ in }, login: { $0 }, enabled: false)
        }
        resumed.update(snapshot, heads: Data([2]))
        resumed.restoreDrafts(from: url)
        #expect(resumed.store.failedAdd == failed)
        #expect(resumed.store.quickAdd == "  New reminder ")
        await resumed.store.send(.addTodoButtonTapped).finish()
        #expect(await resumed.finishPendingEdits(savingDraftsTo: url))
        #expect(writes.contains(.add(failed)))
        for field in [TextFieldKind.title, .notes] {
            #expect(writes.contains(.text(item.id, field, "Draft", Data([1]))))
        }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func oldDeleteFailureDoesNotBlockQuit() async {
        let old = TodoItem(title: "Old", listId: list.id)
        let new = TodoItem(title: "New", listId: list.id)
        let menu = withDependencies {
            $0.continuousClock = clock
        } operation: {
            MenuController(mutate: { _ in Data() }, bridge: { _ in }, lan: { _ in }, login: { $0 }, enabled: false)
        }
        var snapshot = DocumentSnapshot()
        snapshot.lists[list.id] = list
        snapshot.todos = [old.id: old, new.id: new]
        menu.update(snapshot, heads: Data())
        menu.store.send(.wrote(.delete(old.id), false))
        menu.store.send(.todos(.element(id: new.id, action: .delete)))
        #expect(await menu.finishPendingEdits())
    }

    @Test func diagnosticsExcludeContent() {
        var state = Todos.State(quickAdd: "private", error: "private")
        state.bridge.error = "private"
        state.bridge.deletionPreview = ["private"]
        state.bridge.lastSync = Date()
        let report = state.diagnostics
        #expect(!report.contains("private"))
        #expect(report.contains("reminders-v1, revocation-v1"))
        #expect(report.contains(state.bridge.lastSync!.ISO8601Format()))
    }

    @Test func mutations() {
        var state = DocumentSnapshot()
        let item = TodoItem(title: "A", listId: list.id)
        state.lists[list.id] = list
        Mutation.add(item).apply(to: &state)
        Mutation.priority(item.id, .medium).apply(to: &state)
        Mutation.due(item.id, DueDate(rawValue: "2026-05-02")).apply(to: &state)
        #expect(state.todos[item.id]?.priority == .medium)
        #expect(state.todos[item.id]?.due?.rawValue == "2026-05-02")
        Mutation.complete(item.id, true).apply(to: &state)
        let completed = state
        Mutation.complete(item.id, true).apply(to: &state)
        #expect(completed == state)
        let destination = TodoList(name: "Other")
        state.lists[destination.id] = destination
        Mutation.text(item.id, .notes, "Notes", Data()).apply(to: &state)
        Mutation.move(item.id, destination.id).apply(to: &state)
        #expect(state.todos[item.id]?.listId == destination.id)
        #expect(state.todos[item.id]?.notes == "Notes")
        Mutation.delete(item.id).apply(to: &state)
        Mutation.text(item.id, .title, "Delayed", Data()).apply(to: &state)
        #expect(state.todos.isEmpty)
    }
}
