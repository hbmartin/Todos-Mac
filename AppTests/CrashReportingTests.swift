import AppFeatures
import Foundation
import Sentry
import Testing

struct CrashReportingTests {
    @Test func scrubsEverythingThatCanQuoteTheUser() throws {
        let frame = Frame()
        frame.function = "BridgeCoordinator.pass"
        frame.package = "/Users/private/Riso Todos.app/Contents/MacOS/Riso Todos"
        frame.fileName = "/Users/private/BridgeCoordinator.swift"
        frame.vars = ["title": "private"]
        let exception = Exception(value: "private reminder", type: "NSRangeException")
        exception.stacktrace = SentryStacktrace(frames: [frame], registers: [:])
        exception.mechanism = Mechanism(type: "nsexception")
        exception.mechanism?.desc = "private"
        exception.mechanism?.data = ["reason": "private"]
        let image = DebugMeta()
        image.debugID = "debug-id"
        image.codeFile = "/Users/private/Riso Todos.app/Contents/MacOS/Riso Todos"
        let user = User()
        user.userId = "installation"
        user.name = "private"
        user.ipAddress = "private"

        let event = Event(level: .fatal)
        event.exceptions = [exception]
        event.debugMeta = [image]
        event.user = user
        event.message = SentryMessage(formatted: "private")
        event.serverName = "private"
        event.transaction = "private"
        event.extra = ["title": "private"]
        event.tags = ["area": "reminders", "list": "private"]
        event.breadcrumbs = [Breadcrumb(level: .info, category: "private")]
        event.context = [
            "device": ["name": "private", "model": "Mac16,1"], "os": ["name": "macOS"],
            "custom": ["title": "private"],
        ]

        let scrubbed = try #require(CrashReporting.scrub(event)).serialize()
        let data = try JSONSerialization.data(withJSONObject: scrubbed)
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("private"))
        for kept in ["NSRangeException", "BridgeCoordinator.pass", "Riso Todos", "debug-id", "installation",
            "Mac16,1", "macOS", "reminders"] {
            #expect(text.contains(kept), "\(kept) is missing")
        }
    }
}
