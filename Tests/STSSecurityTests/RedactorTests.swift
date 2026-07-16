import STSSecurity
import Testing

@Suite("RedactorTests")
struct RedactorTests {
    @Test func removesHeadersStructuredSecretsAndLiteralValues() {
        let redactor = Redactor(secrets: ["local-secret"])
        let input = """
        Authorization: Bearer ephemeral-value
        x-goog-api-key: api-key-value
        {"session_token":"local-secret","ephemeral_token":"short-lived"}
        """

        let output = redactor.redact(input)

        #expect(!output.contains("ephemeral-value"))
        #expect(!output.contains("api-key-value"))
        #expect(!output.contains("local-secret"))
        #expect(!output.contains("short-lived"))
        #expect(output.contains("[REDACTED]"))
    }

    @Test func leavesOrdinaryDiagnosticsReadable() {
        let input = "state=prebuffering generation_id=7 buffer_seconds=6.5"

        #expect(Redactor().redact(input) == input)
    }

    @Test func removesCaseSeparatorAndCamelCaseVariants() {
        let input = """
        authorization = token short-token
        X-Goog-Api-Key = cloud-secret
        {"sessionToken":"session-secret","ephemeral-token":"ephemeral-secret","apiKey":"api-secret"}
        """

        let output = Redactor().redact(input)

        #expect(!output.contains("short-token"))
        #expect(!output.contains("cloud-secret"))
        #expect(!output.contains("session-secret"))
        #expect(!output.contains("ephemeral-secret"))
        #expect(!output.contains("api-secret"))
    }
}
