import AppFeatures
import Foundation
import Sentry

enum CrashReporting {
    @MainActor private static var started = false

    private static let allowedContextKeys: [String: Set<String>] = [
        "app": ["app_identifier", "app_name", "app_version", "app_build", "app_start_time", "in_foreground", "is_active"],
        "device": ["arch", "family", "model", "model_id", "simulator"],
        "os": ["name", "version", "build"],
        "trace": ["trace_id", "span_id", "parent_span_id", "op", "status"],
    ]

    @MainActor static func start() {
        guard !started else { return }
        guard ReportingPreference.allowed else {
            // Discard reports that were still waiting for a connection.
            try? FileManager.default.removeItem(at: ReportingPreference.storage)
            return
        }
        guard let dsn = ReportingPreference.dsn else { return }
        try? FileManager.default.createDirectory(at: ReportingPreference.storage, withIntermediateDirectories: true)
        let options = Options()
        options.dsn = dsn
        options.cacheDirectoryPath = ReportingPreference.storage.path
        options.urlSession = session()
        #if DEBUG
        options.environment = "development"
        #else
        options.environment = "production"
        #endif
        // AppKit otherwise swallows these and continues in an unknown state.
        options.enableUncaughtNSExceptionReporting = true
        options.sendDefaultPii = false
        options.sendClientReports = false
        options.enableAutoSessionTracking = false
        options.enableAutoPerformanceTracing = false
        options.enableAutoBreadcrumbTracking = false
        options.enableNetworkBreadcrumbs = false
        options.enableNetworkTracking = false
        options.enableCaptureFailedRequests = false
        options.enableMetrics = false
        options.beforeSend = scrub
        SentrySDK.start(options: options)
        started = true
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SharingGate.self] + (configuration.protocolClasses ?? [])
        return URLSession(configuration: configuration)
    }

    @MainActor static func capture(_ report: FailureReport) {
        guard ReportingPreference.allowed, SentrySDK.isEnabled else { return }
        let event = Event(level: .error)
        // Sentry lists the root cause first.
        event.exceptions = report.causes.reversed().map { Exception(value: nil, type: $0.description) }
        event.fingerprint = [report.area.rawValue] + report.causes.map(\.description)
        event.tags = ["area": report.area.rawValue]
        SentrySDK.capture(event: event)
    }

    // Exception reasons and other free text can quote reminders. Paths can
    // include the user's name. Sentry calls this from a background queue, so
    // it must stay nonisolated.
    nonisolated static func scrub(_ event: Event) -> Event? {
        guard ReportingPreference.allowed else { return nil }
        event.message = nil
        event.error = nil
        event.extra = nil
        event.breadcrumbs = nil
        event.request = nil
        event.serverName = nil
        event.transaction = nil
        event.logger = nil
        event.modules = nil
        event.tags = event.tags?.filter { $0.key == "area" }
        if let context = event.context {
            var filtered = [String: [String: Any]]()
            for (section, keys) in allowedContextKeys {
                guard let values = context[section] else { continue }
                let kept = values.filter { keys.contains($0.key) }
                if !kept.isEmpty { filtered[section] = kept }
            }
            event.context = filtered.isEmpty ? nil : filtered
        }
        if let id = event.user?.userId {
            // This is a random identifier created by Sentry for the installation.
            let user = User()
            user.userId = id
            event.user = user
        } else {
            event.user = nil
        }
        for exception in event.exceptions ?? [] {
            exception.value = nil
            exception.module = nil
            exception.mechanism?.desc = nil
            exception.mechanism?.data = nil
            exception.mechanism?.helpLink = nil
            shorten(exception.stacktrace)
        }
        for thread in event.threads ?? [] { shorten(thread.stacktrace) }
        shorten(event.stacktrace)
        for image in event.debugMeta ?? [] { image.codeFile = fileName(image.codeFile) }
        return event
    }

    nonisolated private static func shorten(_ stacktrace: SentryStacktrace?) {
        for frame in stacktrace?.frames ?? [] {
            frame.package = fileName(frame.package)
            frame.fileName = fileName(frame.fileName)
            frame.module = nil
            frame.contextLine = nil
            frame.preContext = nil
            frame.postContext = nil
            frame.vars = nil
        }
    }

    nonisolated private static func fileName(_ path: String?) -> String? {
        path.map { ($0 as NSString).lastPathComponent }
    }
}

// Sentry retries stored reports when the Mac reconnects, long after `scrub`
// has seen them. Refuse each request once sharing is off.
final class SharingGate: URLProtocol, @unchecked Sendable {
    override static func canInit(with request: URLRequest) -> Bool { !ReportingPreference.allowed }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.dataNotAllowed))
    }
    override func stopLoading() {}
}
