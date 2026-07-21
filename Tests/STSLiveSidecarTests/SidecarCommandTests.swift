import Foundation
import Testing
@testable import STSLiveSidecar

@Suite("STSLiveSidecarCommandTests")
struct SidecarCommandTests {
    @Test func cancelledConfigurationReturnsStableNonzeroStatus() async throws {
        let dataRootURL = FileManager.default.temporaryDirectory
            .appending(path: "sts-live-sidecar-command-tests-\(UUID().uuidString)")

        let status = try await STSLiveSidecarMain.run(
            arguments: ["--configure-api-key", "--data-root", dataRootURL.path],
            configureAPIKey: { _ in false }
        )

        #expect(status == 2)
        #expect(status != EXIT_SUCCESS)
    }
}
