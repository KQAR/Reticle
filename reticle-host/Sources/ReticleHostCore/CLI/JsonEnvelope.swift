import Foundation

/// Canonical machine-readable CLI envelope.
///
/// Text output remains the default UX. `--json` switches successful commands to
/// `{ "ok": true, "data": ... }` and failures to `{ "ok": false, "error": ... }`
/// so agents can consume every helper-backed command with one parser.
public enum JsonEnvelope {
    public static func enabled(_ args: Args) -> Bool {
        args.option("json") != nil
    }

    public static func success(_ data: Any = [:], to handle: FileHandle = .standardOutput) throws {
        try write(["ok": true, "data": jsonSafe(data)], to: handle)
    }

    public static func error(_ error: Error, to handle: FileHandle = .standardOutput) {
        try? write(errorObject(error), to: handle)
    }

    public static func encodeSuccess(_ data: Any = [:]) throws -> Data {
        try encode(["ok": true, "data": jsonSafe(data)])
    }

    public static func encodeError(_ error: Error) throws -> Data {
        try encode(errorObject(error))
    }

    private static func errorObject(_ error: Error) -> [String: Any] {
        var object: [String: Any] = [
            "ok": false, "error": (error as? HelperError)?.message ?? String(describing: error),
        ]
        if let data = (error as? JsonErrorData)?.jsonErrorData { object["data"] = jsonSafe(data) }
        return object
    }

    private static func write(_ object: Any, to handle: FileHandle) throws {
        let data = try encode(object)
        handle.write(data)
        handle.write(Data([0x0A]))
    }

    private static func encode(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private static func jsonSafe(_ value: Any) -> Any {
        switch value {
        case let dict as [String: Any]:
            return dict.mapValues(jsonSafe)
        case let array as [Any]:
            return array.map(jsonSafe)
        case let value as String:
            return value
        // NSNumber must be inspected before Bool/Int: an NSNumber wrapping 0 or 1
        // (as produced by JSONSerialization when parsing helper replies) bridges
        // to Bool, so `as? Bool` would turn integer counts into true/false.
        // Distinguish real booleans via CFBoolean, matching JSONValue.fromAny.
        case let value as NSNumber:
            if CFGetTypeID(value) == CFBooleanGetTypeID() {
                return value.boolValue
            }
            return value
        case let value as Bool:
            return value
        case let value as Int:
            return value
        case let value as Int64:
            return value
        case let value as Double:
            return value
        case let value as Float:
            return Double(value)
        case is NSNull:
            return value
        case Optional<Any>.none:
            return NSNull()
        default:
            return String(describing: value)
        }
    }
}

/// An error that still has results to hand over: printed as `data` beside `error`.
protocol JsonErrorData {
    var jsonErrorData: [String: Any] { get }
}
