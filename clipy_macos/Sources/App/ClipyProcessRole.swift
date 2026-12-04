import Foundation

/// Runtime role of the current ClipyClone process.
///
/// Production launches split into two roles using the exact same signed executable:
/// - `residentHost`: always-on menu-bar agent (~12–15 MB) owning NSStatusItem,
///   clipboard monitoring, SQLite writes, global hotkeys, LAN/Relay sync,
///   Keep Awake assertions, Screen Control, and system notification routing.
///   It never initializes SwiftUI, Metal, ScreenCaptureKit, CoreImage, PDFKit,
///   or Vision in-process.
/// - `uiWorker`: ephemeral child (`--clipy-ui-child`) launched on demand for the
///   menu-bar panel, MainWindow, screenshots/recording/pins/editors, onboarding,
///   and logs. Exits automatically once all UI/capture surfaces close so the OS
///   reclaims 100% of framework/GPU/malloc memory.
/// - `monolith`: single-process mode retained for `CLIPY_CORE_TESTS` and explicit
///   `--clipy-monolith` debugging.
enum ClipyProcessRole: Equatable {
    case monolith
    case residentHost
    case uiWorker

    static let uiWorkerArgument = "--clipy-ui-child"
    static let monolithArgument = "--clipy-monolith"

    static let current: ClipyProcessRole = {
        #if CLIPY_CORE_TESTS
        return .monolith
        #else
        let args = CommandLine.arguments
        if args.contains(uiWorkerArgument) { return .uiWorker }
        if args.contains(monolithArgument) { return .monolith }
        return .residentHost
        #endif
    }()

    static var isResidentHost: Bool { current == .residentHost }
    static var isUIWorker: Bool { current == .uiWorker }
    static var isMonolith: Bool { current == .monolith }

    /// PID of the long-lived Resident Host (equals `getpid()` in resident/monolith mode).
    static let hostPID: pid_t = {
        if current == .uiWorker,
           let raw = ProcessInfo.processInfo.environment[UIWorkerIPC.hostPIDEnv],
           let parsed = pid_t(raw), parsed > 1 {
            return parsed
        }
        return getpid()
    }()

    /// True if `pid` belongs to either this process or its paired Resident Host.
    static func isOwnProcess(_ pid: pid_t) -> Bool {
        pid == getpid() || pid == hostPID
    }
}
