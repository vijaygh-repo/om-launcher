import Foundation

public enum LogRedactor {
    private static let pemBlockRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"#,
            options: [.caseInsensitive]
        )
    }()

    private static let awsSecretRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"(?i)(aws_secret_access_key|aws_session_token|SecretAccessKey|SessionToken)\s*[:=]\s*["']?[^\s"',}]+["']?"#,
            options: []
        )
    }()

    /// Redacts private key blocks and AWS credential secrets from any log, command output, or UI error string.
    public static func redact(_ input: String) -> String {
        guard !input.isEmpty else { return input }
        var result = pemBlockRegex.stringByReplacingMatches(
            in: input,
            options: [],
            range: NSRange(resultRange(input), in: input),
            withTemplate: "[REDACTED PRIVATE KEY]"
        )
        result = awsSecretRegex.stringByReplacingMatches(
            in: result,
            options: [],
            range: NSRange(resultRange(result), in: result),
            withTemplate: "$1=[REDACTED]"
        )
        return result
    }

    private static func resultRange(_ text: String) -> Range<String.Index> {
        text.startIndex..<text.endIndex
    }
}
