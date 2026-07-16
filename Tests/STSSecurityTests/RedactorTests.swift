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
}
