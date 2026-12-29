import Foundation
import Hummingbird
import NIOCore

func query(_ request: Request, _ key: String) -> String? {
    request.uri.queryParameters[Substring(key)].map(String.init)
}

func sessionParameter(_ context: BasicRequestContext) throws -> String {
    guard let session = context.parameters.get("session"), !session.isEmpty else {
        throw HTTPError(.badRequest, message: "session route parameter is required")
    }
    return session
}

func jsonResponse<T: Encodable>(
    _ value: T,
    status: HTTPResponse.Status = .ok
) throws -> Response {
    Response(
        status: status,
        headers: [.contentType: "application/json; charset=utf-8"],
        body: .init(byteBuffer: buffer(from: try JSONEncoder().encode(value)))
    )
}

func buffer(from data: Data) -> ByteBuffer {
    var buffer = ByteBufferAllocator().buffer(capacity: data.count)
    buffer.writeBytes(data)
    return buffer
}

func contentType(for url: URL) -> String {
    switch url.pathExtension.lowercased() {
    case "json":
        "application/json; charset=utf-8"
    case "png":
        "image/png"
    case "jpg", "jpeg":
        "image/jpeg"
    case "webp":
        "image/webp"
    default:
        "application/octet-stream"
    }
}

func badRequestOnDecode<T>(_ operation: () async throws -> T) async throws -> T {
    do {
        return try await operation()
    } catch {
        throw HTTPError(.badRequest, message: "\(error)")
    }
}

func decode<T: Decodable>(_ type: T.Type, from request: Request) async throws -> T {
    try JSONDecoder().decode(type, from: try await requestBodyData(request))
}

func requestBodyData(_ request: Request) async throws -> Data {
    var request = request
    let body = try await request.collectBody(upTo: 2 * 1024 * 1024)
    return Data(body.readableBytesView)
}

/// Refuses requests a web page sent.
///
/// Binding to 127.0.0.1 keeps other machines out, not other origins: any page open
/// in this Mac's browser can POST here without a CORS preflight, and a domain
/// re-pointed at 127.0.0.1 can read the answers. That reaches the traffic rules, the
/// captured flows and, with `--helper-broker`, taps on the device.
struct LocalCallersOnly<Context: RequestContext>: RouterMiddleware {
    func handle(
        _ request: Request, context: Context,
        next: @concurrent (Request, Context) async throws -> Response
    ) async throws -> Response {
        if let reason = foreignCaller(authority: request.head.authority, origin: request.headers[.origin]) {
            throw HTTPError(.forbidden, message: reason)
        }
        return try await next(request, context)
    }
}

/// Why this request did not come from this Mac's own tools or the panel, or nil.
/// `authority` is the Host header. A browser always sends one and cannot forge it,
/// so a re-pointed domain shows here under its own name; the port is free, for a
/// panel reached through a port forward. The CLI and curl send no Origin; the
/// panel's is the address it was loaded from.
func foreignCaller(authority: String?, origin: String?) -> String? {
    if let authority {
        let name = authority.replacing(/:\d+$/, with: "").lowercased()
        guard ["127.0.0.1", "localhost", "[::1]"].contains(name) else {
            return "reticle serve answers only 127.0.0.1 and localhost, not Host '\(authority)'"
        }
    }
    if let origin, origin.lowercased() != "http://\(authority ?? "")".lowercased() {
        return "reticle serve does not take requests from web pages (Origin '\(origin)')"
    }
    return nil
}
