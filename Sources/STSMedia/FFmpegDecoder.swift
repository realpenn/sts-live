import Foundation

public struct FFmpegDecoder: Sendable {
    private let executableURL: URL
    private let blockFrames: Int

    public init(
        executableURL: URL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg"),
        blockFrames: Int = 4_800
    ) {
        self.executableURL = executableURL
        self.blockFrames = max(1, blockFrames)
    }

    public func decode(
        file: URL,
        trackID: Int,
        start: Double,
        generationID: UInt64
    ) -> AsyncThrowingStream<PCMBlock, Error> {
        let lifetime = ProcessLifetime()
        return AsyncThrowingStream { continuation in
            continuation.onTermination = { @Sendable _ in
                lifetime.cancel()
            }

            Task.detached(priority: .utility) {
                guard start.isFinite, start >= 0 else {
                    continuation.finish(throwing: MediaError.invalidStartTime)
                    return
                }
                guard trackID >= 0 else {
                    continuation.finish(throwing: MediaError.invalidTrackID)
                    return
                }
                guard FileManager.default.fileExists(atPath: file.path) else {
                    continuation.finish(throwing: MediaError.fileNotFound)
                    return
                }
                guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
                    continuation.finish(throwing: MediaError.executableUnavailable)
                    return
                }

                let process = Process()
                let standardOutput = Pipe()
                let standardError = Pipe()
                process.executableURL = executableURL
                process.arguments = [
                    "-hide_banner", "-loglevel", "error", "-nostdin",
                    "-ss", String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), start),
                    "-i", file.path,
                    "-map", "0:\(trackID)",
                    "-vn", "-sn", "-dn",
                    "-f", "f32le", "-acodec", "pcm_f32le",
                    "-ar", "48000", "-ac", "2", "pipe:1",
                ]
                process.standardOutput = standardOutput
                process.standardError = standardError
                guard lifetime.install(process: process, output: standardOutput.fileHandleForReading) else {
                    return
                }

                do {
                    try process.run()
                } catch {
                    continuation.finish(throwing: MediaError.executableUnavailable)
                    return
                }
                if lifetime.isCancelled {
                    lifetime.cancel()
                    return
                }

                let errorDrain = Task.detached(priority: .utility) {
                    standardError.fileHandleForReading.readDataToEndOfFile()
                }
                let blockBytes = blockFrames * PCMFormat.float32Stereo48k.bytesPerFrame
                var pending = Data()
                var mediaCursor = start

                do {
                    while !lifetime.isCancelled,
                          let chunk = try standardOutput.fileHandleForReading.read(upToCount: blockBytes),
                          !chunk.isEmpty
                    {
                        pending.append(chunk)
                        while pending.count >= blockBytes {
                            let blockData = Data(pending.prefix(blockBytes))
                            pending.removeFirst(blockBytes)
                            if !yield(
                                blockData,
                                mediaCursor: &mediaCursor,
                                generationID: generationID,
                                continuation: continuation
                            ) {
                                lifetime.cancel()
                                break
                            }
                        }
                    }
                    process.waitUntilExit()
                    _ = await errorDrain.value

                    if lifetime.isCancelled { return }
                    guard process.terminationStatus == 0 else {
                        continuation.finish(throwing: MediaError.decodeFailed)
                        return
                    }
                    if !pending.isEmpty {
                        guard pending.count.isMultiple(of: PCMFormat.float32Stereo48k.bytesPerFrame) else {
                            continuation.finish(throwing: MediaError.invalidPCM)
                            return
                        }
                        _ = yield(
                            pending,
                            mediaCursor: &mediaCursor,
                            generationID: generationID,
                            continuation: continuation
                        )
                    }
                    continuation.finish()
                } catch {
                    if !lifetime.isCancelled {
                        continuation.finish(throwing: MediaError.decodeFailed)
                    }
                }
            }
        }
    }

    /// Decodes directly into an asynchronous consumer. The decoder does not read
    /// another block from FFmpeg until the consumer returns, so a bounded
    /// downstream queue applies real backpressure to the process pipe.
    public func produce(
        file: URL,
        trackID: Int,
        start: Double,
        generationID: UInt64,
        consume: @escaping @Sendable (PCMBlock) async -> Bool
    ) async throws {
        let lifetime = ProcessLifetime()
        try await withTaskCancellationHandler {
            try await Task.detached(priority: .utility) {
                guard start.isFinite, start >= 0 else {
                    throw MediaError.invalidStartTime
                }
                guard trackID >= 0 else {
                    throw MediaError.invalidTrackID
                }
                guard FileManager.default.fileExists(atPath: file.path) else {
                    throw MediaError.fileNotFound
                }
                guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
                    throw MediaError.executableUnavailable
                }

                let process = Process()
                let standardOutput = Pipe()
                let standardError = Pipe()
                process.executableURL = executableURL
                process.arguments = [
                    "-hide_banner", "-loglevel", "error", "-nostdin",
                    "-ss", String(
                        format: "%.3f",
                        locale: Locale(identifier: "en_US_POSIX"),
                        start
                    ),
                    "-i", file.path,
                    "-map", "0:\(trackID)",
                    "-vn", "-sn", "-dn",
                    "-f", "f32le", "-acodec", "pcm_f32le",
                    "-ar", "48000", "-ac", "2", "pipe:1",
                ]
                process.standardOutput = standardOutput
                process.standardError = standardError
                guard lifetime.install(
                    process: process,
                    output: standardOutput.fileHandleForReading
                ) else {
                    return
                }
                do {
                    try process.run()
                } catch {
                    throw MediaError.executableUnavailable
                }
                if lifetime.isCancelled {
                    lifetime.cancel()
                    return
                }

                let errorDrain = Task.detached(priority: .utility) {
                    standardError.fileHandleForReading.readDataToEndOfFile()
                }
                let blockBytes =
                    blockFrames * PCMFormat.float32Stereo48k.bytesPerFrame
                var pending = Data()
                var mediaCursor = start

                do {
                    decodeLoop: while !lifetime.isCancelled,
                                      let chunk = try standardOutput
                                        .fileHandleForReading
                                        .read(upToCount: blockBytes),
                                      !chunk.isEmpty
                    {
                        pending.append(chunk)
                        while pending.count >= blockBytes {
                            let blockData = Data(pending.prefix(blockBytes))
                            pending.removeFirst(blockBytes)
                            let block = makePCMBlock(
                                blockData,
                                mediaCursor: &mediaCursor,
                                generationID: generationID
                            )
                            guard await consume(block) else {
                                lifetime.cancel()
                                break decodeLoop
                            }
                        }
                    }
                    process.waitUntilExit()
                    _ = await errorDrain.value
                    if lifetime.isCancelled { return }
                    guard process.terminationStatus == 0 else {
                        throw MediaError.decodeFailed
                    }
                    if !pending.isEmpty {
                        guard pending.count.isMultiple(
                            of: PCMFormat.float32Stereo48k.bytesPerFrame
                        ) else {
                            throw MediaError.invalidPCM
                        }
                        _ = await consume(makePCMBlock(
                            pending,
                            mediaCursor: &mediaCursor,
                            generationID: generationID
                        ))
                    }
                } catch let error as MediaError {
                    if lifetime.isCancelled { return }
                    throw error
                } catch {
                    if lifetime.isCancelled { return }
                    throw MediaError.decodeFailed
                }
            }.value
        } onCancel: {
            lifetime.cancel()
        }
    }
}

private func makePCMBlock(
    _ data: Data,
    mediaCursor: inout Double,
    generationID: UInt64
) -> PCMBlock {
    let samples = data.withUnsafeBytes { rawBuffer in
        Array(rawBuffer.bindMemory(to: Float.self))
    }
    let frameCount = samples.count / PCMFormat.float32Stereo48k.channelCount
    let end =
        mediaCursor + Double(frameCount) / Double(PCMFormat.float32Stereo48k.sampleRate)
    let block = PCMBlock(
        samples: samples,
        range: mediaCursor..<end,
        generationID: generationID
    )
    mediaCursor = end
    return block
}

private func yield(
    _ data: Data,
    mediaCursor: inout Double,
    generationID: UInt64,
    continuation: AsyncThrowingStream<PCMBlock, Error>.Continuation
) -> Bool {
    let block = makePCMBlock(
        data,
        mediaCursor: &mediaCursor,
        generationID: generationID
    )
    switch continuation.yield(block) {
    case .enqueued:
        return true
    case .dropped, .terminated:
        return false
    @unknown default:
        return false
    }
}

private final class ProcessLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var output: FileHandle?
    private var cancelled = false

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    func install(process: Process, output: FileHandle) -> Bool {
        lock.withLock {
            guard !cancelled else { return false }
            self.process = process
            self.output = output
            return true
        }
    }

    func cancel() {
        let resources = lock.withLock { () -> (Process?, FileHandle?) in
            cancelled = true
            return (process, output)
        }
        try? resources.1?.close()
        if resources.0?.isRunning == true {
            resources.0?.terminate()
        }
    }
}
