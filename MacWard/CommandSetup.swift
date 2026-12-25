import Foundation

struct CommandSetup {
    let link: String
    let claude: String
    let codex: String

    init?(app: URL) {
        guard !app.path.contains("/AppTranslocation/"), !app.path.hasPrefix("/Volumes/") else { return nil }
        let path = app.appending(path: "Contents/Helpers/macward").path
        let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        link = "mkdir -p \"$HOME/.local/bin\" && ln -s \(quoted) \"$HOME/.local/bin/macward\""
        claude = "claude mcp add --scope user macward -- \(quoted) mcp"
        codex = "codex mcp add macward -- \(quoted) mcp"
    }
}
