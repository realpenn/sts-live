public enum StableError: String, Codable, Equatable, Sendable {
    case unsupportedSource = "unsupported_source"
    case nonJapaneseTrack = "non_japanese_track"
    case unsupportedSpeed = "unsupported_speed"
    case sidecarUnavailable = "sidecar_unavailable"
    case decodeFailed = "decode_failed"
    case modelGateFailed = "model_gate_failed"
    case authenticationFailed = "authentication_failed"
    case translationUnavailable = "translation_unavailable"
    case cacheCorrupt = "cache_corrupt"
    case sessionInUse = "session_in_use"
}
