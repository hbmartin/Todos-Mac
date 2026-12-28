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
}
