import Foundation

@main
enum MacWardCommand {
    static func main() async {
        do { exit(try await run()) }
        catch {
            let message = (error as? CommandFailure)?.message ?? "Could not run MacWard."
            FileHandle.standardError.write(Data((message + "\n").utf8))
            exit(2)
        }
    }

    static func run() async throws -> Int32 {
        guard let command = Command(Array(CommandLine.arguments.dropFirst())) else { throw CommandFailure(Command.usage) }
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        else { throw CommandFailure("Missing MacWard version.") }
        if command == .version { print(version); return 0 }
        if command == .help { print(Command.usage); return 0 }
        let files = LocalFiles.current()
        guard files.home != "/../invalid",
              let defaults = files.isolated ? files.preferences : UserDefaults(suiteName: "com.macward.app")
        else { throw CommandFailure("Cannot open MacWard preferences.") }
        let inspector = Inspector(files: files, defaults: defaults, version: version)
        switch command {
        case .check(let sections, let projects, let json, let all):
            let report = try await inspector.check(sections, projects: projects)
            let color = isatty(STDOUT_FILENO) == 1 && getenv("NO_COLOR") == nil
            print(json ? String(decoding: try report.json(), as: UTF8.self) : report.text(color: color, all: all))
            return report.status
        case .diff(let name):
            let (text, status) = try await inspector.diff(name)
            print(text)
            return status
        case .mcp:
            try await MCP(inspector).serve()
            return 0
        case .help, .version: return 0
        }
    }
}
