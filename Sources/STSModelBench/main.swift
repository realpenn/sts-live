import Darwin
import Foundation
import STSModels

do {
    let report = try await SeparatorBenchmarkCommand.run(
        arguments: Array(CommandLine.arguments.dropFirst())
    )
    if !report.accepted {
        FileHandle.standardError.write(
            Data("separator qualification blocked: \(report.stopReason ?? "unknown")\n".utf8)
        )
        exit(2)
    }
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(64)
}
