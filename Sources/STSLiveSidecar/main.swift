import Foundation
import STSCore
import STSProtocol

@main
enum STSLiveSidecarMain {
    static func main() {
        guard CommandLine.arguments.dropFirst().first == "--version" else {
            return
        }

        print("sts-live-sidecar 0.1.0 protocol=\(STSProtocolVersion.current) core=\(STSCoreVersion.current)")
    }
}
