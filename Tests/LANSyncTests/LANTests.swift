import AutomergeRepo
import Foundation
import Security
import Network
import Synchronization
import Testing
import TodoModel

@testable import LANSync

struct LANTests {
    @Test func manualAddresses() throws {
        for address in ["fe80::1%en0", "fe80::1", "febf::123", "169.254.4.5", "127.0.0.1"] {
            #expect(ManualAddress.endpoint(interface: "en0", host: address, port: 47321) == nil)
        }
        let vpn = try #require(ManualAddress.endpoint(interface: "utun3", host: "100.64.0.1", port: 49222))
        #expect(vpn.network == "VPN")
        #expect(vpn.address == "100.64.0.1:49222")
        #expect(ManualAddress.endpoint(interface: "en0", host: "fd00::1", port: 47321)?.address == "[fd00::1]:47321")
    }

    @Test func receiveBufferReleasesConsumedPrefixes() {
        let payload = Data(repeating: 1, count: 4 * 1024 * 1024)
        let nextHeader = Data([0x82, 0x80])
        var buffer = Data()
        for _ in 0..<8 {
            buffer.append(payload)
            buffer.append(nextHeader)
            WebSocket.consume(payload.count, from: &buffer)
            #expect(buffer.startIndex == 0)
            #expect(buffer == nextHeader)
            WebSocket.consume(nextHeader.count, from: &buffer)
            #expect(buffer.startIndex == 0)
            #expect(buffer.isEmpty)
        }
    }

    @Test(arguments: ["join", "peer", "request", "sync"])
    func recordedPeerFrames(_ name: String) throws {
        let file = try #require(
            Bundle.module.url(forResource: name, withExtension: "cbor", subdirectory: "Fixtures"))
        let message = try RepoWireCodec.decode(Data(contentsOf: file))
        switch (name, message) {
        case ("join", .join): return
        case ("peer", .peer), ("request", .request), ("sync", .sync):
            _ = try RepoWireCodec.decode(RepoWireCodec.encode(message))
        default: Issue.record("Unexpected message")
        }
    }

    @Test func pendingNetworksAndEviction() {
        var pending = PendingHandshakes()
        let ids = (0..<16).map { _ in UUID() }
        for (index, id) in ids.enumerated() {
            let address = NWEndpoint.Host("2001:db8:\(index / 4)::1")
            #expect(pending.admit(id, from: address) == nil)
        }
        let arrival = UUID()
        #expect(pending.admit(arrival, from: "192.0.2.1", authenticated: Set(ids)) == arrival)
        #expect(pending.admit(UUID(), from: "2001:db8:2::1") == ids[8])
        #expect(pending.admit(arrival, from: "192.0.2.1") == arrival)
        pending.remove(ids[0])
        #expect(pending.admit(UUID(), from: "2001:db8:2::ff") == nil)
    }

    @Test(arguments: ["192.0.2.1", "2001:db8:4::1"])
    func globalEvictionProtectsUpgrades(_ address: String) {
        var pending = PendingHandshakes()
        let start = ContinuousClock.now
        let ids = (0..<16).map { _ in UUID() }
        for (index, id) in ids.enumerated() {
            let source = NWEndpoint.Host("2001:db8:\(index / 4)::1")
            #expect(pending.admit(id, from: source, now: start) == nil)
        }
        let host = NWEndpoint.Host(address)
        let arrival = UUID()
        let early = start.advanced(by: .milliseconds(999))
        let ready = start.advanced(by: .seconds(1))
        #expect(pending.admit(arrival, from: host, now: early) == arrival)
        #expect(pending.admit(arrival, from: host, authenticated: Set(ids), now: ready) == arrival)
        #expect(pending.admit(arrival, from: host, authenticated: [ids[0]], now: ready) == ids[1])
        #expect(pending.admit(UUID(), from: "2001:db8:5::1", authenticated: [ids[0]], now: ready) == ids[2])
    }

    @Test func rotatingAddressesLeaveCapacity() {
        var pending = PendingHandshakes()
        let start = ContinuousClock.now
        let first = UUID()
        for index in 1...8 {
            let address = NWEndpoint.Host("2001:db8::\(index)")
            #expect(pending.admit(index == 1 ? first : UUID(), from: address, now: start) == nil)
        }
        let phone = UUID()
        #expect(pending.admit(phone, from: "2001:db8::9", now: start) == phone)
        #expect(pending.admit(phone, from: "2001:db8::9", now: start.advanced(by: .seconds(1))) == first)
        #expect(pending.admit(UUID(), from: "2001:db8:1::1") == nil)
    }

    @Test func auth() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try PairingStore(directory: directory)
        let token = try store.issue()
        #expect(store.deviceID(for: nil) == nil)
        #expect(store.deviceID(for: "Bearer garbage") == nil)
        #expect(store.deviceID(for: "Bearer " + token) == store.devices.first)
        try store.update(store.devices[0], nil)
        #expect(store.deviceID(for: "Bearer " + token) == nil)
    }

    @Test func pairingWindowExpiryAndPadding() {
        #expect(PairingWindow.Window(code: 42).pin == "000042")
        let window = PairingWindow()
        window.open(now: .now.advanced(by: .seconds(-120)))
        #expect(window.current == nil)
    }
}

// Concurrent persistent key creation and cleanup in the same login Keychain
// can return errSecItemNotFound even with distinct application tags.
@Suite(.serialized) struct KeychainTests {
    @Test func certificateSelectsMatchingKey() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let tag = Data(newID().utf8)
        let query: [CFString: Any] = [kSecClass: kSecClassKey, kSecAttrApplicationTag: tag, kSecMatchLimit: kSecMatchLimitAll]
        defer {
            SecItemDelete(query as CFDictionary)
            try? FileManager.default.removeItem(at: directory)
        }
        func load() throws -> TLSIdentityStore {
            try TLSIdentityStore(directory: directory, ephemeral: false, tag: tag)
        }
        let first = try load()
        try FileManager.default.removeItem(at: directory.appendingPathComponent("certificate.der"))
        let second = try load()
        #expect(first.fingerprint != second.fingerprint)
        let restored = try load()
        #expect(restored.fingerprint == second.fingerprint)
        var expected: SecKey?
        var actual: SecKey?
        #expect(SecIdentityCopyPrivateKey(second.identity, &expected) == errSecSuccess)
        #expect(SecIdentityCopyPrivateKey(restored.identity, &actual) == errSecSuccess)
        #expect(CFEqual(expected, actual))
        let check = try #require(restored.signingCheck)
        try check.sign()
        #expect(SecItemDelete(query as CFDictionary) == errSecSuccess)
        #expect(throws: SigningFailure.missing) { try check.sign() }
        let replacement = try load()
        #expect(replacement.fingerprint != second.fingerprint)
        #expect(try load().fingerprint == replacement.fingerprint)
    }
}

extension LANTests {
    @Test(arguments: [false, true])
    func pairingRequiresUnattendedAccess(quit: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try await RepoHost(directory: directory, ephemeral: true, preferredPort: 0)
        for error in [SigningFailure.denied, .singleUse, .missing] {
            try await host.preparePairing { _, _ in throw error }
            let status = await host.networkStatus
            #expect(status.pairingAccess == .failed(error.localizedDescription, canReplaceIdentity: error == .missing))
            #expect(status.pin == nil)
            #expect(status.seconds == 0)
        }
        let started = AsyncStream<Void>.makeStream()
        let pending = Task {
            try await host.preparePairing { process, _ in
                defer { started.continuation.finish() }
                process.executableURL = URL(fileURLWithPath: "/bin/sleep")
                process.arguments = ["5"]
                try process.run()
                started.continuation.finish()
                while process.isRunning { try await Task.sleep(for: .milliseconds(10)) }
                #expect(process.terminationReason == .uncaughtSignal)
            }
        }
        for await _ in started.stream {}
        #expect(await host.networkStatus.pairingAccess == .checking)
        #expect(await host.pairingStatus == nil)
        if quit { await host.stop() } else { await host.closePairing() }
        try await pending.value
        #expect(await host.pairingStatus == nil)
        #expect(await host.networkStatus.pairingAccess == .idle)
        if quit {
            #expect(await host.port == nil)
            return
        }
        try await host.openPairing()
        #expect(await host.pairingStatus != nil)
        await host.stop()
    }

    @Test func retryRestartsUnavailableListener() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try await RepoHost(directory: directory, ephemeral: true, preferredPort: 0)
        await host.stop()
        #expect(await host.port == nil)
        #expect(await host.networkStatus.canRetryIdentity)
        try await host.openPairing()
        #expect(await host.port != nil)
        #expect(await host.pairingStatus != nil)
        await host.stop()
    }

    @Test func interruptedFirstLaunchReusesCheckpoint() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try await RepoHost(directory: directory, ephemeral: true, preferredPort: 0)
        let initial = try first.document.fork().heads
        await first.stop()
        let id = directory.appendingPathComponent("document-id")
        try FileManager.default.removeItem(at: id)
        let recovered = try await RepoHost(directory: directory, ephemeral: true, preferredPort: 0)
        #expect(try recovered.document.fork().heads == initial)
        #expect(FileManager.default.fileExists(atPath: id.path))
        _ = try await recovered.issue()
        await recovered.stop()
        try FileManager.default.removeItem(at: id)
        await #expect(throws: LANError.storage) {
            _ = try await RepoHost(directory: directory, ephemeral: true, preferredPort: 0)
        }
    }
}

extension KeychainTests {
    @Test func installationReportsLockAndObserverFailureIndependently() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        let tag = Data(newID().utf8)
        defer {
            try? FileManager.default.removeItem(at: directory)
            let query: [CFString: Any] = [kSecClass: kSecClassKey, kSecAttrApplicationTag: tag]
            SecItemDelete(query as CFDictionary)
        }
        let unlocked = Mutex(false)
        let host = try await RepoHost(directory: directory, ephemeral: false, preferredPort: 0,
            identityTag: tag, registerObserver: { false }, signingKeyUnlocked: { _ in unlocked.withLock { $0 } })
        #expect(await host.port != nil)
        #expect(await host.networkStatus.message?.contains("Unlock") == true)
        #expect(await host.networkStatus.message?.contains("monitor Keychain") == true)
        unlocked.withLock { $0 = true }
        try await host.preparePairing { _, check in try check?.sign() }
        #expect(await host.pairingStatus != nil)
        #expect(await host.networkStatus.message?.contains("Unlock") == false)
        #expect(await host.networkStatus.message?.contains("monitor Keychain") == true)
        await host.stop()
    }

    @Test func firstIdentityCanFinishOnUnlock() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        let tag = Data(newID().utf8)
        defer {
            try? FileManager.default.removeItem(at: directory)
            let query: [CFString: Any] = [kSecClass: kSecClassKey, kSecAttrApplicationTag: tag]
            SecItemDelete(query as CFDictionary)
        }
        // Block the initial save without locking the test runner's login keychain.
        let seed = try await RepoHost(directory: directory, ephemeral: true, preferredPort: 0)
        await seed.stop()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        let host = try await RepoHost(directory: directory, ephemeral: false, preferredPort: 0, identityTag: tag)
        #expect(await host.port == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        await host.keychainChanged(.unlock)
        #expect(await host.port != nil)
        #expect(await host.networkStatus.message == nil)
        #expect(await host.pairingStatus == nil)
        await host.stop()
    }

    @Test func recoveryWaitsForPairingAndSetup() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        let tag = Data(newID().utf8)
        defer {
            try? FileManager.default.removeItem(at: directory)
            let query: [CFString: Any] = [kSecClass: kSecClassKey, kSecAttrApplicationTag: tag]
            SecItemDelete(query as CFDictionary)
        }
        let seed = try await RepoHost(directory: directory, ephemeral: false, preferredPort: 0, identityTag: tag)
        await seed.stop()
        let attempts = Mutex(0)
        let resume = AsyncStream<Void>.makeStream()
        defer { resume.continuation.finish() }
        let host = try await RepoHost(directory: directory, ephemeral: false, preferredPort: 0,
            identityTag: tag, verifyStartup: { _ in
                let attempt = attempts.withLock { count in
                    count += 1
                    return count
                }
                if attempt == 1 { throw SigningFailure.denied }
                if attempt == 2 {
                    for await _ in resume.stream {}
                    throw SigningFailure.denied
                }
                if attempt == 3 { throw SigningFailure.missing }
            })
        try await host.preparePairing { _, _ in
            await host.keychainChanged(.unlock)
            throw SigningFailure.denied
        }
        for _ in 0..<100 {
            if attempts.withLock({ $0 }) == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(attempts.withLock { $0 } == 2)
        await host.keychainChanged(.addition)
        resume.continuation.finish()
        for _ in 0..<200 {
            if await host.port != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(attempts.withLock { $0 } == 4)
        #expect(await host.port != nil)
        #expect(await host.networkStatus.message == nil)
        #expect(await host.networkStatus.pairingAccess == .idle)
        await host.stop()
    }

    @Test func failedSaveAndMissingKeyDoNotRotateIdentity() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let tag = Data(newID().utf8)
        let query: [CFString: Any] = [kSecClass: kSecClassKey, kSecAttrApplicationTag: tag]
        defer {
            try? FileManager.default.removeItem(at: directory)
            SecItemDelete(query as CFDictionary)
        }
        let original = try TLSIdentityStore(directory: directory, ephemeral: false, tag: tag)
        let check = try #require(original.signingCheck)
        let missingDirectory = directory.appendingPathComponent("absent")
        #expect(throws: (any Error).self) {
            try TLSIdentityStore(directory: missingDirectory, ephemeral: false, tag: tag)
        }
        try check.sign()
        var keys: CFTypeRef?
        var lookup = query
        lookup[kSecReturnRef] = true
        lookup[kSecMatchLimit] = kSecMatchLimitAll
        #expect(SecItemCopyMatching(lookup as CFDictionary, &keys) == errSecSuccess)
        #expect((keys as? [SecKey])?.count == 1)

        let first = try await RepoHost(directory: directory, ephemeral: false, preferredPort: 0, identityTag: tag)
        _ = try await first.issue()
        try await first.preparePairing { _, check in try check?.sign() }
        #expect(await first.pairingStatus != nil)
        #expect(SecItemDelete(query as CFDictionary) == errSecSuccess)
        await first.keychainChanged(.deletion)
        #expect(await first.networkStatus.message?.contains("missing") == true)
        #expect(await first.pairingStatus != nil)
        await first.stop()
        let attempts = Mutex(0)
        let host = try await RepoHost(directory: directory, ephemeral: false, preferredPort: 0,
            identityTag: tag, verifyStartup: { _ in
                try attempts.withLock { count in
                    count += 1
                    if count == 1 { throw SigningFailure.denied }
                }
                try check.sign()
            })
        let recovery = Task { await host.keychainChanged(.unlock) }
        for _ in 0..<100 {
            if attempts.withLock({ $0 }) == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(attempts.withLock { $0 } == 2)
        try await host.preparePairing { _, _ in Issue.record("Pair replaced a missing identity") }
        await recovery.value
        #expect(await host.networkStatus.pairingAccess == .failed(SigningFailure.missing.localizedDescription,
            canReplaceIdentity: true))
        #expect(await host.networkStatus.message?.contains("missing") == true)
        #expect(await host.port == nil)
        #expect(SecItemCopyMatching(lookup as CFDictionary, &keys) == errSecItemNotFound)
        #expect(try Data(contentsOf: directory.appendingPathComponent("certificate.der")) == check.certificate)
        let priorAttempts = attempts.withLock { $0 }
        let automatic = Task { await host.keychainChanged(.addition) }
        for _ in 0..<100 {
            if attempts.withLock({ $0 }) > priorAttempts { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try await host.preparePairing(replaceIdentity: true) { _, check in try check?.sign() }
        await automatic.value
        #expect(await host.warning?.contains("TLS identity changed") == true)
        #expect(await host.pairingStatus != nil)
        #expect(SecItemDelete(query as CFDictionary) == errSecSuccess)
        await host.keychainChanged(.deletion)
        #expect(await host.warning?.contains("missing") == true)
        try await host.preparePairing { _, _ in throw SigningFailure.missing }
        try await host.preparePairing(replaceIdentity: true) { _, _ in throw SigningFailure.denied }
        #expect(await host.warning?.contains("missing") == false)
        #expect(await host.warning?.contains("TLS identity changed") == true)
        await host.stop()
    }

    @Test func automaticSigningRecovery() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let tag = Data(newID().utf8)
        defer {
            try? FileManager.default.removeItem(at: directory)
            let query: [CFString: Any] = [kSecClass: kSecClassKey, kSecAttrApplicationTag: tag]
            SecItemDelete(query as CFDictionary)
        }
        let original = try TLSIdentityStore(directory: directory, ephemeral: false, tag: tag)
        let check = try #require(original.signingCheck)
        #expect(try original.isUnlocked())
        let attempts = Mutex(0)
        let host = try await RepoHost(directory: directory, ephemeral: false, preferredPort: 0,
            identityTag: tag, verifyStartup: { certificate in
                #expect(certificate == check.certificate)
                try attempts.withLock { count in
                    count += 1
                    if count == 1 { throw SigningFailure.denied }
                }
                try check.sign()
            })
        #expect(await host.port == nil)
        await host.refreshKeychain(unlocked: false)
        #expect(attempts.withLock { $0 } == 1)
        await host.refreshKeychain(unlocked: true)
        let port = try #require(await host.port)
        #expect(await host.networkStatus.message == nil)
        #expect(await host.pairingStatus == nil)
        try await host.preparePairing { _, check in try check?.sign() }
        #expect(await host.pairingStatus != nil)
        await host.refreshKeychain(unlocked: false)
        #expect(await host.networkStatus.message?.contains("Unlock") == true)
        #expect(await host.pairingStatus == nil)
        await host.refreshKeychain(unlocked: true)
        #expect(await host.networkStatus.message == nil)
        #expect(await host.port == port)
        #expect(attempts.withLock { $0 } == 2)
        try await check.verifyListener(port: port)
        await host.stop()

        let probeFailure = Mutex<SigningFailure?>(.missing)
        let restarted = try await RepoHost(directory: directory, ephemeral: false, preferredPort: 0,
            identityTag: tag, verifyStartup: { _ in
                if let failure = probeFailure.withLock({ $0 }) { throw failure }
                try check.sign()
            })
        #expect(await restarted.port == nil)
        probeFailure.withLock { $0 = .denied }
        await restarted.keychainChanged(.addition)
        #expect(await restarted.networkStatus.pairingAccess == .idle)
        #expect(await restarted.networkStatus.message?.contains("authorize") == true)
        try await restarted.preparePairing { _, _ in throw SigningFailure.singleUse }
        await restarted.keychainChanged(.unlock)
        #expect(await restarted.networkStatus.pairingAccess == .failed(SigningFailure.singleUse.localizedDescription))
        await restarted.keychainChanged(.addition)
        #expect(await restarted.networkStatus.pairingAccess == .failed(SigningFailure.singleUse.localizedDescription))
        #expect(await restarted.pairingStatus == nil)
        probeFailure.withLock { $0 = nil }
        await restarted.keychainChanged(.addition)
        let recoveredPort = try #require(await restarted.port)
        #expect(await restarted.networkStatus.pairingAccess == .idle)
        #expect(await restarted.networkStatus.message == nil)
        try await check.verifyListener(port: recoveredPort)
        await restarted.stop()
    }

    @Test func localDocumentSurvivesIdentityFailure() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("certificate.der"), withIntermediateDirectories: true)
        let tag = Data(newID().utf8)
        defer {
            let query: [CFString: Any] = [kSecClass: kSecClassKey, kSecAttrApplicationTag: tag]
            SecItemDelete(query as CFDictionary)
        }
        let host = try await RepoHost(directory: directory, ephemeral: false, preferredPort: 0, identityTag: tag)
        #expect(await host.failure != nil)
        #expect(await host.port == nil)
        await #expect(throws: (any Error).self) { try await host.issue() }
        let list = TodoList(name: "Offline")
        try await host.edit { $0.lists[list.id] = list }
        #expect(try host.document.snapshot().lists[list.id]?.name == list.name)
        #expect(await host.networkStatus.canRetryIdentity)
        try FileManager.default.removeItem(at: directory.appendingPathComponent("certificate.der"))
        _ = try host.pairing.issue(name: "Previous")
        try await host.preparePairing { _, _ in Issue.record("Expected missing identity warning") }
        #expect(await host.networkStatus.pairingAccess == .failure(SigningFailure.missing))
        @AutomergeRepo func cancelAndRetry() async throws {
            // Queue Cancel on the same actor so it runs while setup is suspended.
            let retry = Task {
                #expect(host.networkStatus.pairingAccess == .checking)
                host.closePairing()
                try await host.preparePairing { _, check in
                    let check = try #require(check)
                    let saved = try Data(contentsOf: directory.appendingPathComponent("certificate.der"))
                    #expect(check.certificate == saved)
                    try check.sign()
                }
            }
            try await host.preparePairing(replaceIdentity: true) { _, _ in
                Issue.record("Cancelled pairing reached signing")
            }
            try await retry.value
        }
        try await cancelAndRetry()
        #expect(await host.warning?.contains("TLS identity changed") == true)
        #expect(await host.pairingStatus != nil)
        let boundPort = try #require(await host.port)
        let certificate = directory.appendingPathComponent("certificate.der")
        let saved = try Data(contentsOf: certificate)
        try await host.preparePairing { _, _ in throw SigningFailure.listener }
        try FileManager.default.removeItem(at: certificate)
        try FileManager.default.createDirectory(at: certificate, withIntermediateDirectories: false)
        try await host.preparePairing { _, _ in Issue.record("Identity reload should fail") }
        #expect(await host.pairingStatus == nil)
        #expect(await host.port == boundPort)
        _ = try await host.issue()
        let check = TLSIdentityStore.SigningCheck(certificate: saved, tag: tag)
        try await check.verifyListener(port: boundPort)
        try FileManager.default.removeItem(at: certificate)
        try saved.write(to: certificate)
        try await host.preparePairing { _, check in try check?.sign() }
        #expect(await host.pairingStatus != nil)
        #expect(await host.port != nil)
        #expect(try host.document.snapshot().lists[list.id]?.name == list.name)
        await host.stop()
    }
}

extension LANTests {
    @Test func concurrentPhoneAndMenuTitlesSurviveCheckpointRetry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try await RepoHost(directory: directory, ephemeral: true, preferredPort: 0)
        let list = TodoList(name: "Work")
        let item = TodoItem(title: "Call", listId: list.id)
        let base = try await host.edit {
            $0.lists[list.id] = list
            $0.todos[item.id] = item
        }
        let phone = try host.document.fork()
        try phone.edit { $0.todos[item.id]?.title = "Today: Call" }
        try await host.publish(phone)
        let checkpoint = directory.appendingPathComponent("checkpoint")
        try FileManager.default.removeItem(at: checkpoint)
        try FileManager.default.createDirectory(at: checkpoint, withIntermediateDirectories: false)
        await #expect(throws: (any Error).self) {
            try await host.edit(at: base) { $0.todos[item.id]?.title = "Call Sam" }
        }
        #expect(try host.document.snapshot().todos[item.id]?.title == "Today: Call")
        try FileManager.default.removeItem(at: checkpoint)
        try await host.edit(at: base) { $0.todos[item.id]?.title = "Call Sam" }
        #expect(try host.document.snapshot().todos[item.id]?.title == "Today: Call Sam")
        #expect(await host.storageFailure == nil)
        await host.stop()
    }

    @Test(arguments: [false, true]) func recoverSavedCheckpoint(removeRepository: Bool) async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appending(path: newID())
        defer { try? files.removeItem(at: directory) }
        let host = try await RepoHost(directory: directory, ephemeral: true, preferredPort: 0)
        let list = TodoList(name: "Local")
        try await host.edit { $0.lists[list.id] = list }
        await host.stop()
        let file = directory.appending(path: "document-id")
        let id = try String(contentsOf: file, encoding: .utf8)
        try files.removeItem(at: file)
        let repository = directory.appending(path: id)
        let range = directory.appending(path: id + ".incrChanges")
        try Data().write(to: directory.appending(path: "bak"))
        if files.fileExists(atPath: repository.path) { try files.removeItem(at: repository) }
        if removeRepository {
            if files.fileExists(atPath: range.path) { try files.removeItem(at: range) }
        } else {
            let saved = try Data(contentsOf: directory.appending(path: "checkpoint"))
            try PropertyListEncoder().encode([saved]).write(to: range)
        }
        var replaced = false
        try CheckpointHistory.recoverLocalID(in: directory) { replaced = true }
        #expect(replaced == removeRepository)
        let restoredID = try String(contentsOf: file, encoding: .utf8)
        #expect((restoredID != id) == removeRepository)
        let recovered = try await RepoHost(directory: directory, ephemeral: true, preferredPort: 0)
        #expect(try recovered.document.snapshot().lists[list.id]?.name == list.name)
        await recovered.stop()
    }

    @Test(arguments: [true, false]) func reopenAfterCompactionLostBase(corrupt: Bool) async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appending(path: newID())
        defer { try? files.removeItem(at: directory) }
        let first = try await RepoHost(directory: directory, ephemeral: true, preferredPort: 0)
        let list = TodoList(name: "Survives compaction")
        try await first.edit { $0.lists[list.id] = list }
        await first.stop()
        let id = try String(contentsOf: directory.appending(path: "document-id"), encoding: .utf8)
        let base = directory.appending(path: id)
        if files.fileExists(atPath: base.path) { try files.removeItem(at: base) }
        let bytes = corrupt ? Data([1]) : try PropertyListEncoder().encode([Data]())
        try bytes.write(to: directory.appending(path: id + ".incrChanges"))
        let reopened = try await RepoHost(directory: directory, ephemeral: true, preferredPort: 0)
        #expect(try reopened.document.snapshot().lists[list.id]?.name == list.name)
        await reopened.stop()
    }

    @Test func reloadHost() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try await RepoHost(directory: directory, ephemeral: true)
        let list = TodoList(name: "Persist")
        try await host.edit { $0.lists[list.id] = list }
        await host.stop()
        let second = try await RepoHost(directory: directory, ephemeral: true)
        #expect(try second.document.snapshot().lists[list.id]?.name == list.name)
        await second.stop()
    }
}

struct PairingTests {
    @Test func windowBudget() throws {
        let window = PairingWindow()
        #expect(window.current == nil)
        window.open()
        let first = try #require(window.current)
        #expect(first.pin.count == 6)
        window.reject(first.id)
        window.reject(first.id)
        #expect(window.current != nil)
        window.reject(first.id)
        #expect(window.current == nil)
        window.open()
        #expect(window.current?.id != first.id)
    }

    @Test func portConflict() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try await RepoHost(directory: directory, ephemeral: true, preferredPort: 0)
        let port = try #require(await first.port)
        let other = try await RepoHost(directory: directory.appendingPathComponent("other"),
            ephemeral: true, preferredPort: port)
        let fallback = try #require(await other.port)
        #expect(await other.warning != nil)
        #expect(fallback != port)
        #expect(try await other.issue().hasSuffix("&port=\(fallback)"))
        let original = try await other.issue()
        await first.stop()
        // Simulate a failed live TLS probe while the port still looks ready.
        try await other.preparePairing { _, _ in throw SigningFailure.listener }
        #expect(await other.pairingStatus == nil)
        try await other.openPairing()
        #expect(await other.pairingStatus != nil)
        #expect(await other.port == fallback)
        #expect(await other.warning != nil)
        // An ephemeral host always generates a new certificate on rebuild.
        let replacement = try await other.issue()
        func fingerprint(_ link: String) -> String? {
            URLComponents(string: link)?.queryItems?.first { $0.name == "fingerprint" }?.value
        }
        let changed = fingerprint(original) != fingerprint(replacement)
        #expect(changed)
        await other.stop()
        let blocker = try await RepoHost(directory: directory.appendingPathComponent("blocker"),
            ephemeral: true, preferredPort: fallback)
        #expect(await blocker.port == fallback)
        try await other.openPairing()
        #expect(await other.port == port)
        #expect(await other.warning == nil)
        await blocker.stop()
        await other.stop()
    }
}

struct CredentialTests {
    @Test(arguments: ["omitted", "malformed", "broken", "revoked"])
    func credentialReview(reason: String) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: newID())
        defer { try? files.removeItem(at: root) }
        let legacy = root.appending(path: "old")
        try files.createDirectory(at: legacy, withIntermediateDirectories: true)
        let store = try PairingStore(directory: root)
        let header = "Bearer " + (try store.issue())
        let id = try #require(store.deviceID(for: header))
        let oldFile = legacy.appending(path: "devices.json")
        switch reason {
        case "revoked":
            try files.copyItem(at: root.appending(path: "devices.json"), to: oldFile)
            try PairingStore(directory: legacy).update(id, nil)
        case "broken":
            try files.createSymbolicLink(at: oldFile, withDestinationURL: root.appending(path: "missing"))
        case "malformed": try Data([1]).write(to: oldFile)
        default: try Data("{}".utf8).write(to: oldFile)
        }
        try PairingStore.honorRevocations(in: root, from: legacy)
        let restarted = try PairingStore(directory: root)
        #expect(restarted.deviceID(for: header) == nil)
        if reason == "revoked" {
            #expect(restarted.authorization(for: header) == .revoked)
            #expect(throws: LANError.self) { try restarted.restore(id) }
        } else {
            #expect(restarted.devices(connected: []).first?.needsApproval == true)
            try restarted.restore(id)
            #expect(try PairingStore(directory: root).deviceID(for: header) == id)
            try PairingStore.honorRevocations(in: root, from: legacy)
            let paused = try PairingStore(directory: root)
            try paused.update(id, nil)
            #expect(try PairingStore(directory: root).authorization(for: header) == .revoked)
        }
    }

    @Test func migrationFailureAndRestart() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(newID())
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("devices.json")
        let original = try PairingStore(directory: directory)
        let header = "Bearer " + (try original.issue())
        let id = try #require(original.deviceID(for: header))
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        let legacy = try JSONSerialization.data(withJSONObject: saved["active"]!)
        try legacy.write(to: file)
        let migrated = try PairingStore(directory: directory)
        #expect(migrated.authorization(for: header) == .active(id))
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try migrated.update(id, nil) }
        #expect(migrated.authorization(for: header) == .active(id))
        try FileManager.default.removeItem(at: file)
        try migrated.update(id, nil)
        let restarted = try PairingStore(directory: directory)
        #expect(restarted.authorization(for: header) == .revoked)
        #expect(restarted.devices.isEmpty)
        #expect(restarted.authorization(for: "Bearer unknown") == .unknown)
        var invalid = saved
        invalid["revoked"] = Array((saved["active"] as! [String: String]).values)
        try JSONSerialization.data(withJSONObject: invalid).write(to: file)
        #expect(throws: (any Error).self) { try PairingStore(directory: directory) }
    }
}
