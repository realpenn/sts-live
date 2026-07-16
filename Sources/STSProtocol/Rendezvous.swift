public struct Rendezvous: Codable, Equatable, Sendable {
    public let port: UInt16
    public let processID: Int32
    public let sessionToken: String

    public init(port: UInt16, processID: Int32, sessionToken: String) {
        self.port = port
        self.processID = processID
        self.sessionToken = sessionToken
    }

    private enum CodingKeys: String, CodingKey {
        case port
        case processID = "process_id"
        case sessionToken = "session_token"
    }
}
