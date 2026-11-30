// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

enum ServerAddress {
    static func parse(_ input: String) throws -> URL {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.contains("\\"),
              !trimmed.contains(where: { $0.isWhitespace }) else { throw ClientError.invalidServer }
        let full = trimmed.contains(":/") ? trimmed : "https://" + trimmed
        let url = try Service.validatedBase(full)
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false), let host = url.host,
              parts.port.map({ (1...65535).contains($0) }) != false else { throw ClientError.invalidServer }
        parts.scheme = "https"
        parts.host = host.lowercased()
        if parts.port == 443 { parts.port = nil }
        guard !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { throw ClientError.invalidServer }
        while parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath.removeLast() }
        guard let normalized = parts.url else { throw ClientError.invalidServer }
        return normalized
    }
}
