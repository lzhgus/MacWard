import Foundation
import Observation

final class CatalogRequest: NSObject, URLSessionTaskDelegate {
    static let limit = 48 * 1024 * 1024
    static let url = URL(string: "https://formulae.brew.sh/api/cask.json")!

    struct Response {
        let status: Int
        var body = Data()
        var etag: String?
        var modified: String?
    }

    static func request(etag: String?, modified: String?) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpShouldHandleCookies = false
        request.setValue("PublicCatalog/1", forHTTPHeaderField: "User-Agent")
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        request.setValue(modified, forHTTPHeaderField: "If-Modified-Since")
        return request
    }

    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 30
        return config
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static func download(_ request: URLRequest) async throws -> Response {
        #if MACWARD_TESTS
        preconditionFailure("Tests must inject a local response")
        #else
        let session = URLSession(configuration: configuration(), delegate: CatalogRequest(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await receive(request, session)
        } onCancel: { session.invalidateAndCancel() }
        #endif
    }

    private static func receive(_ request: URLRequest, _ session: URLSession) async throws -> Response {
        let (bytes, reply) = try await session.bytes(for: request)
        guard let http = reply as? HTTPURLResponse, http.url == url, [200, 304].contains(http.statusCode)
        else { throw URLError(.badServerResponse) }
        var result = Response(status: http.statusCode, etag: http.value(forHTTPHeaderField: "ETag"),
                              modified: http.value(forHTTPHeaderField: "Last-Modified"))
        if result.status == 200 {
            result.body = try await read(bytes)
        }
        return result
    }

    static func read<S: AsyncSequence>(_ bytes: S, limit: Int = limit) async throws -> Data where S.Element == UInt8 {
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            if data.count % 16384 == 0 { try Task.checkCancellation() }
            data.append(byte)
        }
        return data
    }
}

@MainActor
@Observable
final class AppUpdates {
    struct Snapshot: Codable {
        let catalog: AppCatalog
        var date: Date
        var etag: String?
        var modified: String?
    }

    typealias Fetch = @Sendable (URLRequest) async throws -> CatalogRequest.Response
    private let defaults: UserDefaults
    private let file: URL
    private let now: () -> Date
    private let minimum: Int
    private let fetch: Fetch
    private let installed: @Sendable () throws -> [InstalledApp]
    private let sample: Bool
    private(set) var retryAt: Date?
    private var job: Task<Void, Never>?
    private var automaticJob = false
    private var downloadingSince: Date?

    func cancelAutomatic() -> Bool {
        guard automaticJob, let job else { return false }
        job.cancel()
        if let downloadingSince, defaults.object(forKey: "catalogAttempt") as? Date == downloadingSince {
            defaults.removeObject(forKey: "catalogAttempt")
        }
        downloadingSince = nil
        self.job = nil
        return true
    }
    private(set) var enabled: Bool
    private(set) var failed = false
    private(set) var validatedAt: Date?
    private(set) var rows: [AppComparison] = []
    var busy: Bool { job != nil }
    private(set) var expired = false

    func markExpired() {
        guard let validatedAt, !sample else { return }
        let age = now().timeIntervalSince(validatedAt)
        expired = age < 0 || age >= 2 * 86400
    }

    var count: Int? {
        guard enabled, !failed, validatedAt != nil, !expired else { return nil }
        return rows.filter { $0.status == .newer }.count
    }

    init(defaults: UserDefaults, home: String, sample: Bool = false, now: @escaping () -> Date = Date.init,
         minimum: Int = 3000, installed: @escaping @Sendable () throws -> [InstalledApp] = {
             try InstalledApp.read(.current())
         }, fetch: @escaping Fetch = { try await CatalogRequest.download($0) }) {
        self.defaults = defaults
        self.now = now
        self.minimum = minimum
        self.installed = installed
        self.fetch = fetch
        self.sample = sample
        file = URL(fileURLWithPath: home).appendingPathComponent("Library/Caches/com.macward.app/versions.json")
        enabled = sample || defaults.bool(forKey: "appUpdates")
        #if DEBUG
        if sample {
            validatedAt = now()
            rows = [.init(id: "Example Studio.app", status: .newer, installed: "3.2.1", listed: "3.4.0"),
                    .init(id: "Example Player.app", status: .newer, installed: "1.8", listed: "1.9.2"),
                    .init(id: "Example Notes.app", status: .possible, installed: "5.0", listed: "5.1"),
                    .init(id: "Example Clock.app", status: .notNewer, installed: "2.0", listed: "2.0"),
                    .init(id: "Example Calendar.app", status: .unknown),
                    .init(id: "Example Maps.app", status: .store)]
        }
        #endif
    }

    @discardableResult
    func setEnabled(_ value: Bool) -> Task<Void, Never>? {
        guard !sample, value != enabled else { return job }
        enabled = value
        defaults.set(value, forKey: "appUpdates")
        if value { return refresh() }
        job?.cancel()
        downloadingSince = nil
        job = nil
        rows = []
        validatedAt = nil
        expired = false
        failed = false
        retryAt = nil
        defaults.removeObject(forKey: "catalogAttempt")
        if let fd = try? LocalFiles.current().descriptor(file.deletingLastPathComponent().path, directory: true) {
            unlinkat(fd, file.lastPathComponent, 0)
            close(fd)
        }
        return nil
    }

    private func save(_ updated: Snapshot) throws {
        let dir = file.deletingLastPathComponent()
        let files = LocalFiles.current()
        guard let parent = try files.descriptor(dir.deletingLastPathComponent().path, directory: true) else {
            throw LocalFiles.Failure.blocked
        }
        defer { close(parent) }
        guard mkdirat(parent, dir.lastPathComponent, 0o700) == 0 || errno == EEXIST,
              let fd = try files.descriptor(dir.path, directory: true) else { throw LocalFiles.Failure.blocked }
        defer { close(fd) }
        let data = try JSONEncoder().encode(updated)
        guard data.count <= LocalFiles.limit else { throw LocalFiles.Failure.invalid }
        try data.write(to: file, options: .atomic)
    }

    private func cached() -> Snapshot? {
        guard let data = try? LocalFiles.current().data(file.path),
              let saved = try? JSONDecoder().decode(Snapshot.self, from: data),
              saved.catalog.platform == AppCatalog.platform,
              saved.catalog.entries.count >= max(1, minimum / 2), saved.date <= now() else { return nil }
        return saved
    }

    @discardableResult
    func refresh(automatic: Bool = false, cacheOnly: Bool = false) -> Task<Void, Never>? {
        guard enabled, !sample else { return nil }
        if let job { return job }
        automaticJob = automatic
        let task = Task {
            defer { if !Task.isCancelled { job = nil } }
            guard !Task.isCancelled else { return }
            var saved = cached()
            let start = now()
            let fresh = saved.map { start.timeIntervalSince($0.date) < 86400 } ?? false
            let last = defaults.object(forKey: "catalogAttempt") as? Date
            let retry = last.map { start.timeIntervalSince($0) >= (automatic ? 3600 : 300) } ?? true
            if !fresh && !cacheOnly && retry {
                downloadingSince = start
                defaults.set(start, forKey: "catalogAttempt")
                do {
                    let response = try await fetch(CatalogRequest.request(etag: saved?.etag, modified: saved?.modified))
                    try Task.checkCancellation()
                    let catalog: AppCatalog
                    switch response.status {
                    case 200 where response.body.count <= CatalogRequest.limit:
                        catalog = try await Self.parse(response.body, minimum: minimum)
                    case 304:
                        guard let saved, saved.etag != nil || saved.modified != nil else { throw URLError(.badServerResponse) }
                        catalog = saved.catalog
                    default: throw URLError(.badServerResponse)
                    }
                    try Task.checkCancellation()
                    let updated = Snapshot(catalog: catalog, date: start,
                                           etag: response.etag ?? (response.status == 304 ? saved?.etag : nil),
                                           modified: response.modified ?? (response.status == 304 ? saved?.modified : nil))
                    try save(updated)
                    saved = updated
                } catch {
                    if Task.isCancelled { return }
                }
                downloadingSince = nil
            }
            guard !Task.isCancelled else { return }
            let results = await Self.compare(saved?.catalog, installed)
            guard !Task.isCancelled else { return }
            validatedAt = saved?.date
            markExpired()
            let attempt = defaults.object(forKey: "catalogAttempt") as? Date
            // A successful request stamps both dates with the same start time.
            failed = results == nil || (attempt ?? .distantPast) > (validatedAt ?? .distantPast)
            retryAt = failed ? attempt?.addingTimeInterval(300) : nil
            rows = results ?? []
        }
        job = task
        return task
    }

    private nonisolated static func parse(_ data: Data, minimum: Int) async throws -> AppCatalog {
        try AppCatalog.parse(data, minimum: minimum)
    }

    private nonisolated static func compare(_ catalog: AppCatalog?, _ read: @Sendable () throws -> [InstalledApp]) async -> [AppComparison]? {
        guard let catalog, let apps = try? read() else { return nil }
        return apps.map(catalog.compare).sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }
}
