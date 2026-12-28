import Foundation
import Testing
import TodoDocument

@testable import AppFeatures

@MainActor struct FailureReportTests {
    @Test func keepsOnlyDomainsAndCodes() {
        let cause = NSError(domain: NSCocoaErrorDomain, code: 640, userInfo: [
            NSFilePathErrorKey: "/Users/private/checkpoint",
        ])
        let error = NSError(domain: "TodosSync.LAN", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "private reminder", NSUnderlyingErrorKey: cause,
        ])
        let report = FailureReport(error, in: .lan)
        #expect(report.causes.map(\.description) == ["TodosSync.LAN 2", "NSCocoaErrorDomain 640"])
        #expect(!String(reflecting: report).contains("private"))
    }

    @Test func dropsAssociatedValues() {
        let report = FailureReport(SchemaError.invalid("private title"), in: .document)
        #expect(report.causes.map(\.domain) == ["TodoDocument.SchemaError"])
        #expect(!String(reflecting: report).contains("private"))
    }

    @Test func sendsEachFailureOnce() {
        var sent = [FailureReport]()
        let reporter = FailureReporter { sent.append($0) }
        for _ in 0..<3 { reporter.report(POSIXError(.ENOSPC), in: .checkpoint) }
        reporter.report(nil, in: .checkpoint)
        reporter.report(CancellationError(), in: .checkpoint)
        reporter.report(POSIXError(.ENOSPC), in: .document)
        #expect(sent.map(\.area) == [.checkpoint, .document])
        #expect(sent.first?.causes.map(\.code) == [Int(ENOSPC)])
    }

    @Test func traversesMultipleUnderlyingErrorsUpToCap() {
        let leaf = NSError(domain: "Leaf", code: 6)
        let nested = NSError(domain: "Nested", code: 5, userInfo: [NSUnderlyingErrorKey: leaf])
        let first = NSError(domain: "First", code: 2, userInfo: [NSUnderlyingErrorKey: nested])
        let second = NSError(domain: "Second", code: 3)
        let third = NSError(domain: "Third", code: 4)
        let root = NSError(domain: "Root", code: 1, userInfo: [
            NSMultipleUnderlyingErrorsKey: [first, second, third],
        ])
        let report = FailureReport(root, in: .reminders)
        #expect(report.causes.map(\.description) == ["Root 1", "First 2", "Second 3", "Third 4", "Nested 5"])
    }

    @Test func validatesDSN() {
        #expect(ReportingPreference.validDSN(nil) == nil)
        #expect(ReportingPreference.validDSN("") == nil)
        #expect(ReportingPreference.validDSN("  \n ") == nil)
        #expect(ReportingPreference.validDSN("$(SENTRY_DSN)") == nil)
        #expect(ReportingPreference.validDSN("file:///tmp/sentry") == nil)
        #expect(ReportingPreference.validDSN("https://") == nil)
        #expect(ReportingPreference.validDSN("  https://key@o1.ingest.sentry.io/42\n")
            == "https://key@o1.ingest.sentry.io/42")
    }

    @Test func purgesQueuedEnvelopesWhileKeepingDirectories() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? files.removeItem(at: root) }
        let dsnDir = root.appending(path: "io.sentry/abc123", directoryHint: .isDirectory)
        let envelopes = dsnDir.appending(path: "envelopes", directoryHint: .isDirectory)
        try files.createDirectory(at: envelopes, withIntermediateDirectories: true)
        let queued = envelopes.appending(path: "report-1.json")
        let marker = dsnDir.appending(path: "session.current")
        try Data("{}".utf8).write(to: queued)
        try Data("active".utf8).write(to: marker)

        ReportingPreference.purgeQueuedReports(in: root)

        #expect(files.fileExists(atPath: envelopes.path))
        #expect(!files.fileExists(atPath: queued.path))
        #expect(files.fileExists(atPath: marker.path))
    }
}
