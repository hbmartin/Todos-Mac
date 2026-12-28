import Foundation

// Failure messages can contain reminder text or file paths. Only an error's
// domain and code, and those of its underlying errors, may leave this Mac.
public struct FailureReport: Hashable, Sendable {
    public enum Area: String, Sendable {
        case startup, document, reminders, lan, checkpoint
    }

    public struct Cause: Hashable, Sendable, CustomStringConvertible {
        public let domain: String
        public let code: Int
        public var description: String { "\(domain) \(code)" }
    }

    public let area: Area
    // The error itself comes first, followed by what caused it.
    public let causes: [Cause]

    public init(_ error: Error, in area: Area) {
        self.area = area
        var causes = [Cause]()
        var next: Error? = error
        while let current = next, causes.count < 5 {
            let bridged = current as NSError
            causes.append(Cause(domain: bridged.domain, code: bridged.code))
            next = bridged.userInfo[NSUnderlyingErrorKey] as? Error
        }
        self.causes = causes
    }
}

// Sync retries every minute, so send each distinct failure once per launch.
@MainActor public final class FailureReporter {
    private var sent = Set<FailureReport>()
    private let send: (FailureReport) -> Void

    public init(send: @escaping (FailureReport) -> Void) { self.send = send }

    public func report(_ error: Error?, in area: FailureReport.Area) {
        guard let error, !(error is CancellationError) else { return }
        let report = FailureReport(error, in: area)
        if sent.insert(report).inserted { send(report) }
    }
}

public enum ReportingPreference {
    public static let key = "shareFailureReports"

    // Release builds carry a DSN. The variable lets a local build send reports.
    public static var dsn: String? {
        let bundled = Bundle.main.object(forInfoDictionaryKey: "SentryDSN") as? String
        return [bundled, ProcessInfo.processInfo.environment["SENTRY_DSN"]]
            .compactMap { $0 }.first { !$0.isEmpty }
    }

    public static var allowed: Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? true
    }
}
