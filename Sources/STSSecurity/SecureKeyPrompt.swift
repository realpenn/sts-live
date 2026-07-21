import AppKit
import Foundation

public enum SecureKeyPromptError: Error, Equatable, CustomStringConvertible, Sendable {
    case emptyAPIKey

    public var description: String {
        switch self {
        case .emptyAPIKey:
            "The Gemini API key cannot be empty"
        }
    }
}

@MainActor
public final class SecureKeyPrompt {
    private let credentials: any CredentialStore

    public init(credentials: any CredentialStore) {
        self.credentials = credentials
    }

    /// Presents a secure AppKit field and writes the accepted key to the dotenv store.
    /// Returns `false` when the user cancels without modifying the stored key.
    @discardableResult
    public func promptAndSave() throws -> Bool {
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        field.placeholderString = "Gemini API key"

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Set Gemini API Key"
        alert.informativeText = "The key is stored in this Mac's local .env file."
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn else {
            field.stringValue = ""
            return false
        }

        let value = field.stringValue
        field.stringValue = ""
        guard !value.isEmpty else {
            throw SecureKeyPromptError.emptyAPIKey
        }

        let secret = Secret(value)
        defer { secret.erase() }
        try credentials.save(secret)
        return true
    }
}
