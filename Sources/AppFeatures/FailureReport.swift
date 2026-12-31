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
        var queue: [Error] = [error]
        var index = 0
        while index < queue.count, causes.count < 5 {
            let bridged = queue[index] as NSError
            index += 1
            causes.append(Cause(domain: bridged.domain, code: bridged.code))
            queue.append(contentsOf: bridged.underlyingErrors)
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
    // Apps outside the sandbox share the Caches folder, so use a private one.
    public static let storage = URL.cachesDirectory
        .appending(path: "me.haroldmartin.TodosSync/Reports", directoryHint: .isDirectory)

    public static func validDSN(_ raw: String?) -> String? {
        guard let candidate = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
            !candidate.isEmpty,
            let url = URL(string: candidate),
            let scheme = url.scheme?.lowercased(),
            scheme == "https" || scheme == "http",
            let host = url.host(), !host.isEmpty else { return nil }
        return candidate
    }

    // Release builds carry a DSN. The variable lets a local build send reports.
    public static var dsn: String? {
        let bundled = Bundle.main.object(forInfoDictionaryKey: "SentryDSN") as? String
        return [bundled, ProcessInfo.processInfo.environment["SENTRY_DSN"]]
            .compactMap(validDSN).first
    }

    public static var allowed: Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? true
    }

    // Remove queued Sentry envelopes while leaving cache directories intact
    // for an already-started SDK if sharing is turned back on before restart.
    public static func purgeQueuedReports(in root: URL = storage) {
        let files = FileManager.default
        guard let entries = files.enumerator(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return }
        var envelopes = [URL]()
        for case let url as URL in entries {
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDirectory, url.lastPathComponent == "envelopes" {
                envelopes.append(url)
                entries.skipDescendants()
            }
        }
        for directory in envelopes {
            guard let queued = try? files.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil
            ) else { continue }
            for file in queued {
                try? files.removeItem(at: file)
            }
        }
    }
}
