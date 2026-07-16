import Foundation

public struct Redactor: Sendable {
    private static let patterns: [CompiledPattern] = [
        .init(
            #"(?i)(authorization\s*[:=]\s*(?:bearer|token)\s+)[^\s,;]+"#,
            replacement: "$1[REDACTED]"
        ),
        .init(
            #"(?i)(x-goog-api-key\s*[:=]\s*)[^\s,;]+"#,
            replacement: "$1[REDACTED]"
        ),
        .init(
            #"(?i)(\"(?:session[_-]?token|ephemeral[_-]?token|api[_-]?key)\"\s*:\s*\")([^\"]*)(\")"#,
            replacement: "$1[REDACTED]$3"
        ),
        .init(
            #"(?i)\b(session[_-]?token|ephemeral[_-]?token|api[_-]?key)\b(\s*[:=]\s*)[^\s,;}\"]+"#,
            replacement: "$1$2[REDACTED]"
        ),
    ]

    private let secrets: [String]

    public init(secrets: [String] = []) {
        self.secrets = secrets.filter { !$0.isEmpty }
    }

    public func redact(_ input: String) -> String {
        var output = input

        for entry in Self.patterns {
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = entry.expression.stringByReplacingMatches(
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

private struct CompiledPattern: @unchecked Sendable {
    let expression: NSRegularExpression
    let replacement: String

    init(_ pattern: String, replacement: String) {
        expression = try! NSRegularExpression(pattern: pattern)
        self.replacement = replacement
    }
}
