import Foundation

/// Every method name on the Android helper's JSONL RPC wire — the Swift copy of
/// the table in `reticle-protocol/helper-rpc.md`, which is the authority.
///
/// Two things become possible by naming them once as a type rather than as
/// sixteen string literals:
///
///  - **`AndroidBackend` spells a method through the compiler.** "The one place
///    the helper's method names are spelled" was true by convention; a typo in a
///    literal still compiled and failed at runtime on a device.
///  - **The daemon's helper broker can refuse anything else.**
///    `POST /helper/rpc` forwarded whatever `method` string a caller sent
///    straight into the helper process, which quietly undid the typed
///    `HostBackend` boundary the rest of the host is built on: the broker was a
///    stringly-typed side door into the same process. It is localhost-only, so
///    this is a boundary fix rather than a vulnerability — but a boundary with a
///    hole in it is not the boundary the architecture doc describes.
///
/// `HelperMethodContractTests` reads the markdown table and asserts these are the
/// same set, so a method added on one side fails the build instead of drifting.
public enum HelperMethod: String, CaseIterable, Sendable {
    case ping
    /// CI-only native-image smoke; the host never calls it.
    case decodeSnapshot
    case listDevices
    /// Raw props + proxy readings for `doctor`; interpreted by `AndroidDeviceCheckup`.
    case deviceFacts
    case status
    case inject
    case launch
    case uiReport
    /// One raw agent `/snapshot`, for the loops the host runs itself (`act wait`,
    /// a tap's settle, `--verify`); with `screenshotPath`, also a trace side.
    case snapshot
    /// One `adb shell input` dispatch; the host decides where and when.
    case input
    /// The Toast Queue watch an action is wrapped in: `start` → token, `stop` → toasts.
    case toastWatch
    /// Agent IMM hide, `KEYCODE_ESCAPE` fallback — an Android-only fallback, so one call.
    case hideKeyboard
    /// The focused field's IME action; `KEYCODE_ENTER` fallback, one call for the same reason.
    case editorAction
    /// Stage text for a `paste` — the only path for non-ASCII text.
    case setClipboard
    case mutate
    case logs
    case logcat
    case screenshot
    case proxyStatus
    case proxySet
    case proxyClear
    case proxyInstallCa

    /// Is this a method the helper wire contract knows about? The broker's gate.
    public static func isKnown(_ method: String) -> Bool {
        HelperMethod(rawValue: method) != nil
    }
}

public extension HelperCalling {
    @discardableResult
    func call(_ method: HelperMethod, _ params: [String: Any] = [:]) throws -> [String: Any] {
        try call(method.rawValue, params)
    }
}
