import Darwin
import Foundation
import STSModels

do {
    let arguments = Array(CommandLine.arguments.dropFirst())
    if arguments.contains("--router") {
        let report = try await RouterBenchmarkCommand.run(arguments: arguments)
        if !report.accepted {
            FileHandle.standardError.write(
                Data("router qualification blocked: \(report.stopReason ?? "unknown")\n".utf8)
            )
            exit(2)
        }
    } else {
        let report = try await SeparatorBenchmarkCommand.run(arguments: arguments)
        if !report.accepted {
            FileHandle.standardError.write(
                Data("separator qualification blocked: \(report.stopReason ?? "unknown")\n".utf8)
            )
            exit(2)
        }
    }
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(64)
}
