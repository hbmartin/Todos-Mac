import AppFeatures
import Foundation
import Sentry
import Testing

// The tests share the sharing preference.
@Suite(.serialized) struct CrashReportingTests {
    @Test func scrubsEverythingThatCanQuoteTheUser() throws {
        UserDefaults.standard.removeObject(forKey: ReportingPreference.key)
        defer { UserDefaults.standard.removeObject(forKey: ReportingPreference.key) }
        let frame = Frame()
        frame.function = "BridgeCoordinator.pass"
        frame.package = "/Users/private/Riso Todos Sync.app/Contents/MacOS/Riso Todos Sync"
        frame.fileName = "/Users/private/BridgeCoordinator.swift"
        frame.module = "private.module"
        frame.contextLine = "let note = \"private\""
        frame.preContext = ["// private before"]
        frame.postContext = ["// private after"]
        frame.vars = ["title": "private"]
        let threadFrame = Frame()
        threadFrame.function = "RepoHost.pollStatus"
        threadFrame.fileName = "/Users/private/RepoHost.swift"
        threadFrame.vars = ["secret": "private"]
        let thread = SentryThread(threadId: 1)
        thread.stacktrace = SentryStacktrace(frames: [threadFrame], registers: [:])
        let topFrame = Frame()
        topFrame.function = "Launcher.main"
        topFrame.package = "/Users/private/Riso Todos Sync.app/Contents/MacOS/Riso Todos Sync"
        topFrame.contextLine = "private"
        let exception = Exception(value: "private reminder", type: "NSRangeException")
        exception.module = "private.exception"
        exception.stacktrace = SentryStacktrace(frames: [frame], registers: [:])
        exception.mechanism = Mechanism(type: "nsexception")
        exception.mechanism?.desc = "private"
        exception.mechanism?.data = ["reason": "private"]
        exception.mechanism?.helpLink = "https://private.invalid/help"
        let image = DebugMeta()
        image.debugID = "debug-id"
        image.codeFile = "/Users/private/Riso Todos Sync.app/Contents/MacOS/Riso Todos Sync"
        let user = User()
        user.userId = "installation"
        user.name = "private"
        user.ipAddress = "private"

        let event = Event(level: .fatal)
        event.exceptions = [exception]
        event.threads = [thread]
        event.stacktrace = SentryStacktrace(frames: [topFrame], registers: [:])
        event.debugMeta = [image]
        event.user = user
        event.message = SentryMessage(formatted: "private")
        event.serverName = "private"
        event.transaction = "private"
        event.logger = "private.logger"
        event.modules = ["private": "1.0"]
        event.extra = ["title": "private"]
        event.tags = ["area": "reminders", "list": "private"]
        event.breadcrumbs = [Breadcrumb(level: .info, category: "private")]
        event.context = [
            "app": ["app_version": "1.0", "device_app_hash": "private-hash"],
            "device": ["name": "private", "model": "Mac16,1", "locale": "private_LOCALE"],
            "os": ["name": "macOS", "kernel_version": "private-kernel"],
            "custom": ["title": "private"],
        ]

        let scrubbed = try #require(CrashReporting.scrub(event)).serialize()
        let data = try JSONSerialization.data(withJSONObject: scrubbed)
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("private"))
        for kept in ["NSRangeException", "BridgeCoordinator.pass", "RepoHost.pollStatus", "Launcher.main",
            "Riso Todos Sync", "debug-id", "installation", "1.0", "Mac16,1", "macOS", "reminders"] {
            #expect(text.contains(kept), "\(kept) is missing")
        }
    }

    @Test func dropsUserWithoutInstallationID() throws {
        UserDefaults.standard.removeObject(forKey: ReportingPreference.key)
        defer { UserDefaults.standard.removeObject(forKey: ReportingPreference.key) }
        let user = User()
        user.name = "private"
        user.email = "private@example.invalid"
        user.ipAddress = "192.0.2.1"
        let event = Event(level: .error)
        event.user = user

        let scrubbed = try #require(CrashReporting.scrub(event))
        #expect(scrubbed.user == nil)
        let data = try JSONSerialization.data(withJSONObject: scrubbed.serialize())
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("private"))
        #expect(!text.contains("192.0.2.1"))
    }

    @Test func sendsNothingAfterSharingIsTurnedOff() async throws {
        UserDefaults.standard.set(false, forKey: ReportingPreference.key)
        defer { UserDefaults.standard.removeObject(forKey: ReportingPreference.key) }
        #expect(CrashReporting.scrub(Event(level: .error)) == nil)
        // A stored report no longer passes through `scrub` before a retry.
        let request = try URLRequest(url: #require(URL(string: "https://example.invalid/1")))
        await #expect {
            _ = try await CrashReporting.session().data(for: request)
        } throws: { error in
            (error as? URLError)?.code == .dataNotAllowed
        }
    }
}
