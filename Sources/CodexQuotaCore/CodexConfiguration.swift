import Foundation

/// One configuration root for both the read-only app server and local log scanner.
public enum CodexConfiguration {
    public static func home(explicit: URL? = nil,
                            environment: [String: String] = ProcessInfo.processInfo.environment,
                            userHome: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        let configured = environment["CODEX_HOME"].flatMap { value -> URL? in
            let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return nil }
            return URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
        }
        return (explicit ?? configured ?? userHome.appendingPathComponent(".codex")).standardizedFileURL
    }
}
