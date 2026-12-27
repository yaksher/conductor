import Foundation
import Network

/// Only an HTTPS origin is accepted. Avoid URL repair, ambiguous numeric hosts,
/// credentials, path prefixes and aliases that browsers serialize differently.
struct MobileOrigin {
    let value: String
    let authority: String
    let port: UInt16

    init(_ input: String) throws {
        let invalid = ConductorError("Enter an HTTPS hostname or IP address with an optional port and no path.")
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.utf8.count <= 280, raw.utf8.allSatisfy({ (33...126).contains($0) }),
              !raw.contains("%"), let parts = URLComponents(string: raw, encodingInvalidCharacters: false),
              parts.scheme?.lowercased() == "https", let host = parts.host?.lowercased(), !host.isEmpty,
              let port = UInt16(exactly: parts.port ?? 443), port > 0 else { throw invalid }
        let explicit = "https://" + host + (parts.port == nil ? "" : ":\(port)")
        guard raw.lowercased() == explicit || raw.lowercased() == explicit + "/" else { throw invalid }

        let canonicalHost: String
        if host.hasPrefix("["), host.hasSuffix("]") {
            guard let ip = IPv6Address(String(host.dropFirst().dropLast())) else { throw invalid }
            canonicalHost = "[\(ip)]"
        } else {
            let labels = host.split(separator: ".", omittingEmptySubsequences: false)
            guard host.utf8.count <= 253, labels.allSatisfy({ label in
                (1...63).contains(label.count) && label.first != "-" && label.last != "-"
                    && label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
            }) else { throw invalid }
            if let last = labels.last, last.allSatisfy(\.isNumber) || last.hasPrefix("0x") {
                guard let ip = IPv4Address(host), "\(ip)" == host else { throw invalid }
            }
            canonicalHost = host
        }
        self.port = port
        authority = canonicalHost + (port == 443 ? "" : ":\(port)")
        value = "https://" + authority
    }
}

/// One HTTP/1.1 request per connection. No pipelining, compression, chunking,
/// duplicate fields or forwarding-based URL reconstruction.
struct MobileHTTPRequest {
    static let imagePath = "/api/images"
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data

    struct Reader {
        private var bytes = Data()
        private var head: (method: String, path: String, headers: [String: String], length: Int)?
        private static let separator = Data("\r\n\r\n".utf8)
        private static let headerLimit = 8192
        private static let bodyLimit = 16384

        mutating func append(_ chunk: Data, authorizeImages: (MobileHTTPRequest) throws -> Void = { _ in
            throw MobileHTTPError.unauthorized
        }) throws -> MobileHTTPRequest? {
            let start = max(0, bytes.count - 3)
            bytes.append(chunk)
            if head == nil {
                guard let boundary = bytes.range(of: Self.separator, in: start..<bytes.count) else {
                    guard bytes.count < Self.headerLimit else { throw MobileHTTPError.tooLarge }
                    return nil
                }
                guard boundary.upperBound <= Self.headerLimit else { throw MobileHTTPError.tooLarge }
                let raw = String(decoding: bytes[..<boundary.lowerBound], as: UTF8.self)
                let lines = raw.components(separatedBy: "\r\n")
                var request = lines[0].components(separatedBy: " ")
                // Only the landing page accepts a QR query. GET never redeems a code.
                if request.count == 3, request[0] == "GET",
                   request[1].wholeMatch(of: #/\/\?code=[0-9A-HJKMNP-TV-Z]{26}/#) != nil {
                    request[1] = "/"
                }
                guard lines.count <= 65, request.count == 3,
                      ["GET", "POST"].contains(request[0]), request[2] == "HTTP/1.1",
                      request[1].hasPrefix("/"), request[1].utf8.count <= 128,
                      request[1].utf8.allSatisfy({ (33...126).contains($0) && $0 != 63 && $0 != 35 })
                else { throw MobileHTTPError.invalid }
                var headers = [String: String]()
                for line in lines.dropFirst() {
                    guard let separator = line.firstIndex(of: ":"), separator != line.startIndex,
                          line.utf8.allSatisfy({ (32...126).contains($0) }),
                          line[..<separator].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" })
                    else { throw MobileHTTPError.invalid }
                    let field = line[..<separator].lowercased()
                    let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
                    guard headers.updateValue(value, forKey: field) == nil else { throw MobileHTTPError.invalid }
                }
                let size = headers["content-length"] ?? "0"
                guard headers["transfer-encoding"] == nil, headers["content-encoding"] == nil,
                      headers["expect"] == nil, headers["upgrade"] == nil,
                      size.allSatisfy(\.isNumber), let length = Int(size),
                      request[0] == "POST" ? length > 0 : length == 0 else { throw MobileHTTPError.invalid }
                if request[0] == "POST", request[1] == MobileHTTPRequest.imagePath {
                    guard length <= MobileImageDecoder.bodyLimit else { throw MobileHTTPError.tooLarge }
                    // Authenticate before buffering a large body, then check again on receipt.
                    try authorizeImages(MobileHTTPRequest(method: request[0], path: request[1], headers: headers, body: Data()))
                } else if length > Self.bodyLimit { throw MobileHTTPError.tooLarge }
                head = (request[0], request[1], headers, length)
                bytes = Data(bytes[boundary.upperBound...])
            }
            guard let head, bytes.count >= head.length else { return nil }
            guard bytes.count == head.length else { throw MobileHTTPError.invalid }
            return MobileHTTPRequest(method: head.method, path: head.path, headers: head.headers, body: bytes)
        }
    }

    func validate(origin: MobileOrigin, proxy: Bool) throws {
        guard headers["host"]?.lowercased() == origin.authority,
              !proxy || headers["x-forwarded-proto"] == "https",
              headers["origin"] == nil || headers["origin"] == origin.value
        else { throw MobileHTTPError.forbidden }
        if method == "POST" {
            guard headers["origin"] == origin.value,
                  headers["sec-fetch-site"] == nil || headers["sec-fetch-site"] == "same-origin",
                  headers["content-type"]?.lowercased() == "application/json",
                  requestID != nil else { throw MobileHTTPError.forbidden }
        }
    }

    var requestID: UUID? {
        guard let id = headers["x-request-id"], id.count == 36 else { return nil }
        return UUID(uuidString: id)
    }

    var token: String? {
        let prefix = MobileHTTPResponse.cookie + "="
        let cookies = headers["cookie"]?.components(separatedBy: ";")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.hasPrefix(prefix) }
        guard cookies?.count == 1, let value = cookies?.first else { return nil }
        return String(value.dropFirst(prefix.count))
    }
}

enum MobileHTTPError: Int, Error {
    case invalid = 400, unauthorized = 401, forbidden = 403, missing = 404
    case replay = 409, tooLarge = 413, limited = 429, unavailable = 503

    var reason: String {
        switch self {
        case .invalid: "Bad Request"
        case .unauthorized: "Unauthorized"
        case .forbidden: "Forbidden"
        case .missing: "Not Found"
        case .replay: "Conflict"
        case .tooLarge: "Payload Too Large"
        case .limited: "Too Many Requests"
        case .unavailable: "Service Unavailable"
        }
    }

    var response: MobileHTTPResponse {
        MobileHTTPResponse(body: Data("{\"error\":\"\(reason)\"}".utf8), error: self)
    }
}

struct MobileHTTPResponse {
    static let cookie = "__Host-ConductorMobile"
    var body: Data
    var contentType = "application/json"
    var error: MobileHTTPError?
    var setCookie: String?

    static func asset(_ path: String) throws -> Self {
        let type: String
        switch path {
        case "/": type = "text/html; charset=utf-8"
        case "/app.css": type = "text/css"
        case "/app.js": type = "text/javascript"
        case "/manifest.webmanifest": type = "application/manifest+json"
        case "/icon-180.png", "/icon-192.png", "/icon-512.png": type = "image/png"
        default: throw MobileHTTPError.missing
        }
        guard let data = MobileWeb.data(path: path) else { throw MobileHTTPError.missing }
        return Self(body: data, contentType: type)
    }

    var encoded: Data {
        var lines = [
            "HTTP/1.1 \(error?.rawValue ?? 200) \(error?.reason ?? "OK")",
            "Content-Type: \(contentType)", "Content-Length: \(body.count)", "Connection: close",
            "Cache-Control: private, no-store", "X-Content-Type-Options: nosniff",
            "Referrer-Policy: no-referrer", "Cross-Origin-Resource-Policy: same-origin",
            "Content-Security-Policy: default-src 'self'; img-src 'self' blob:; object-src 'none'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'"
        ]
        if let setCookie { lines.append("Set-Cookie: \(setCookie)") }
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) + body
    }
}
