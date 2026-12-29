import Foundation

enum AppGroup {
    static var identifier: String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "SheafAppGroupIdentifier") as? String,
              !value.isEmpty, !value.contains("$(") else { return nil }
        return value
    }

    static var inboxURL: URL? {
        #if os(iOS)
        guard let identifier,
              let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier) else {
            return nil
        }
        return root.appendingPathComponent("Intake", isDirectory: true)
        #else
        // Shared intake belongs to the iOS share extension. On macOS, resolving
        // an unentitled App Group can return a URL that the sandbox cannot access.
        return nil
        #endif
    }
}
