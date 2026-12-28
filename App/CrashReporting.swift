import AppFeatures
import Foundation
import Sentry

enum CrashReporting {
    @MainActor static func start() {
        guard ReportingPreference.allowed, let dsn = ReportingPreference.dsn else { return }
        let options = Options()
        options.dsn = dsn
        #if DEBUG
        options.environment = "development"
        #else
        options.environment = "production"
        #endif
        // AppKit otherwise swallows these and continues in an unknown state.
        options.enableUncaughtNSExceptionReporting = true
        options.sendDefaultPii = false
        options.enableAutoSessionTracking = false
        options.enableAutoPerformanceTracing = false
        options.enableAutoBreadcrumbTracking = false
        options.enableNetworkBreadcrumbs = false
        options.enableNetworkTracking = false
        options.enableCaptureFailedRequests = false
        options.enableMetrics = false
        options.beforeSend = scrub
        SentrySDK.start(options: options)
    }

    @MainActor static func capture(_ report: FailureReport) {
        guard SentrySDK.isEnabled else { return }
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
        event.tags = event.tags?.filter { $0.key == "area" }
        event.context = event.context?.filter { ["app", "device", "os", "trace"].contains($0.key) }
        event.context?["device"]?["name"] = nil
        if let id = event.user?.userId {
            // This is a random identifier created by Sentry for the installation.
            let user = User()
            user.userId = id
            event.user = user
        }
        for exception in event.exceptions ?? [] {
            exception.value = nil
            exception.mechanism?.desc = nil
            exception.mechanism?.data = nil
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
            frame.vars = nil
        }
    }

    nonisolated private static func fileName(_ path: String?) -> String? {
        path.map { ($0 as NSString).lastPathComponent }
    }
}
