import Foundation

struct PairingInput {
    var address = ""
    var code = ""
    var name = "My iPhone"

    enum Invalid: Error {
        case address, code, name

        var message: String {
            switch self {
            case .address: "Use the HTTPS address shown on your Mac, including its port if shown."
            case .code: "Enter the 26-character code from your Mac. Spaces and dashes are optional."
            case .name: "Enter a short device name of up to 64 bytes without control characters."
            }
        }
    }

    struct Confirmation: Identifiable {
        let id = UUID()
        let origin: URL
        let code: String
        let name: String
    }

    private static func normalized(_ value: String) throws -> String {
        guard value.utf8.count <= 128, value.utf8.allSatisfy({ $0 < 128 }) else { throw Invalid.code }
        let result = value.filter { $0 != "-" && $0 != " " }.uppercased()
        guard result.count == 26, result.allSatisfy("0123456789ABCDEFGHJKMNPQRSTVWXYZ".contains)
        else { throw Invalid.code }
        return result
    }

    mutating func scan(_ value: String) throws {
        // Never reuse a code across hosts, including a replacement QR without a code.
        code = ""
        address = ""
        let parts = value.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard let origin = try? PhoneOrigin(String(parts[0])) else { throw Invalid.address }
        if parts.count == 2 {
            guard parts[1].hasPrefix("code=") else { throw Invalid.code }
            code = try Self.normalized(String(parts[1].dropFirst(5)))
        }
        address = origin.string
    }

    func confirmation() throws -> Confirmation {
        guard let origin = try? PhoneOrigin(address) else { throw Invalid.address }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...64).contains(trimmed.utf8.count),
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil else { throw Invalid.name }
        return try Confirmation(origin: origin.url, code: Self.normalized(code), name: trimmed)
    }
}
