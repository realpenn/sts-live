import Foundation

public struct Redactor: Sendable {
    private static let patterns: [(pattern: String, replacement: String)] = [
        (
            #"(?i)(authorization\s*:\s*(?:bearer|token)\s+)[^\s,;]+"#,
            "$1[REDACTED]"
        ),
        (
            #"(?i)(x-goog-api-key\s*:\s*)[^\s,;]+"#,
            "$1[REDACTED]"
        ),
        (
            #"(?i)(\"(?:session_token|ephemeral_token|api_key)\"\s*:\s*\")([^\"]*)(\")"#,
            "$1[REDACTED]$3"
        ),
        (
            #"(?i)\b(session_token|ephemeral_token|api_key)\b(\s*[:=]\s*)[^\s,;}]+"#,
            "$1$2[REDACTED]"
        ),
    ]

    private let secrets: [String]

    public init(secrets: [String] = []) {
        self.secrets = secrets.filter { !$0.isEmpty }
    }

    public func redact(_ input: String) -> String {
        var output = input

        for entry in Self.patterns {
            guard let expression = try? NSRegularExpression(
                pattern: entry.pattern,
                options: []
            ) else {
                continue
            }
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = expression.stringByReplacingMatches(
                in: output,
                options: [],
                range: range,
                withTemplate: entry.replacement
            )
        }

        for secret in secrets {
            output = output.replacingOccurrences(of: secret, with: "[REDACTED]")
        }

        return output
    }
}
