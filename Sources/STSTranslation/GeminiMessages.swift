import Foundation

enum GeminiMessageCodec {
    static func setup(handle: String?) throws -> Data {
        try JSONEncoder().encode(GeminiSetupEnvelope(
            setup: GeminiSetup(
                model: GeminiLiveEngine.model,
                generationConfig: GeminiGenerationConfig(
                    responseModalities: ["AUDIO"],
                    translationConfig: GeminiTranslationConfig(
                        targetLanguageCode: "zh-Hans",
                        echoTargetLanguage: false
                    )
                ),
                inputAudioTranscription: GeminiEmptyConfiguration(),
                outputAudioTranscription: GeminiEmptyConfiguration(),
                sessionResumption: GeminiSessionResumption(handle: handle),
                contextWindowCompression: GeminiContextWindowCompression(
                    slidingWindow: GeminiEmptyConfiguration()
                )
            )
        ))
    }

    static func audio(_ data: Data) throws -> Data {
        try JSONEncoder().encode(GeminiRealtimeEnvelope(
            realtimeInput: GeminiRealtimeInput(
                audio: GeminiBlob(
                    mimeType: GeminiLiveEngine.inputMIMEType,
                    data: data.base64EncodedString()
                ),
                audioStreamEnd: nil
            )
        ))
    }

    static func endStream() throws -> Data {
        try JSONEncoder().encode(GeminiRealtimeEnvelope(
            realtimeInput: GeminiRealtimeInput(audio: nil, audioStreamEnd: true)
        ))
    }

    static func decodeServer(_ data: Data) throws -> GeminiServerEnvelope {
        try JSONDecoder().decode(GeminiServerEnvelope.self, from: data)
    }
}

private struct GeminiSetupEnvelope: Encodable {
    let setup: GeminiSetup
}

private struct GeminiSetup: Encodable {
    let model: String
    let generationConfig: GeminiGenerationConfig
    let inputAudioTranscription: GeminiEmptyConfiguration
    let outputAudioTranscription: GeminiEmptyConfiguration
    let sessionResumption: GeminiSessionResumption
    let contextWindowCompression: GeminiContextWindowCompression
}

private struct GeminiGenerationConfig: Encodable {
    let responseModalities: [String]
    let translationConfig: GeminiTranslationConfig
}

private struct GeminiTranslationConfig: Encodable {
    let targetLanguageCode: String
    let echoTargetLanguage: Bool
}

private struct GeminiSessionResumption: Encodable {
    let handle: String?
}

private struct GeminiContextWindowCompression: Encodable {
    let slidingWindow: GeminiEmptyConfiguration
}

struct GeminiEmptyConfiguration: Codable {}

private struct GeminiRealtimeEnvelope: Encodable {
    let realtimeInput: GeminiRealtimeInput
}

private struct GeminiRealtimeInput: Encodable {
    let audio: GeminiBlob?
    let audioStreamEnd: Bool?
}

struct GeminiBlob: Codable {
    let mimeType: String
    let data: String
}

struct GeminiServerEnvelope: Decodable {
    let setupComplete: GeminiEmptyConfiguration?
    let serverContent: GeminiServerContent?
    let sessionResumptionUpdate: GeminiSessionResumptionUpdate?
    let goAway: GeminiGoAway?
    let error: GeminiServerError?
}

struct GeminiServerContent: Decodable {
    let modelTurn: GeminiModelTurn?
    let inputTranscription: GeminiTranscription?
    let outputTranscription: GeminiTranscription?
    let generationComplete: Bool?
    let turnComplete: Bool?
    let interrupted: Bool?
}

struct GeminiModelTurn: Decodable {
    let parts: [GeminiPart]
}

struct GeminiPart: Decodable {
    let inlineData: GeminiBlob?
}

struct GeminiTranscription: Decodable {
    let text: String
}

struct GeminiSessionResumptionUpdate: Decodable {
    let newHandle: String
    let resumable: Bool
}

struct GeminiGoAway: Decodable {
    let timeLeft: String?
}

struct GeminiServerError: Decodable {
    let code: Int
    let message: String?
}
