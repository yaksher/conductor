import Foundation
import Network

/// Only an HTTPS origin is accepted. Avoid URL repair, ambiguous numeric hosts,
/// credentials, path prefixes and aliases that browsers serialize differently.
struct PhoneOrigin: Sendable {
    let url: URL
    let string: String

    init(_ input: String) throws {
        let invalid = PhoneClientError.invalidOrigin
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
        let authority = canonicalHost + (port == 443 ? "" : ":\(port)")
        string = "https://" + authority
        guard let parsed = URL(string: string) else { throw invalid }
        url = parsed
    }
}
