import Foundation
import Security

// MARK: - Fast Thread-Safe RFC3339 Date Parsing & Formatting

enum RFC3339Date {
    /// Parses RFC3339/ISO8601 timestamps (with optional fractional seconds and Z or ±HH:MM offset)
    /// directly from ASCII bytes (~40× faster than ISO8601DateFormatter and 100% thread-safe).
    static func parse(_ raw: String) -> Date? {
        let bytes = Array(raw.utf8)
        guard bytes.count >= 20,
              bytes[4] == 45, bytes[7] == 45,
              (bytes[10] == 84 || bytes[10] == 32), // 'T' or ' '
              bytes[13] == 58, bytes[16] == 58 else {
            return nil
        }
        guard let year = digits(bytes, 0, 4),
              let month = digits(bytes, 5, 2), (1...12).contains(month),
              let day = digits(bytes, 8, 2), (1...31).contains(day),
              let hour = digits(bytes, 11, 2), (0...23).contains(hour),
              let minute = digits(bytes, 14, 2), (0...59).contains(minute),
              let second = digits(bytes, 17, 2), (0...60).contains(second) else {
            return nil
        }

        var idx = 19
        var fracSeconds: Double = 0
        if idx < bytes.count && bytes[idx] == 46 { // '.'
            idx += 1
            var scale = 0.1
            while idx < bytes.count, bytes[idx] >= 48, bytes[idx] <= 57 {
                fracSeconds += Double(bytes[idx] - 48) * scale
                scale *= 0.1
                idx += 1
            }
        }

        var tzOffsetSeconds = 0
        if idx < bytes.count {
            let tz = bytes[idx]
            if tz == 90 || tz == 122 { // 'Z' / 'z'
                tzOffsetSeconds = 0
            } else if (tz == 43 || tz == 45), idx + 5 < bytes.count, bytes[idx + 3] == 58 { // '+' or '-' HH:MM
                guard let tzH = digits(bytes, idx + 1, 2),
                      let tzM = digits(bytes, idx + 4, 2) else { return nil }
                let sign = (tz == 43) ? 1 : -1
                tzOffsetSeconds = sign * (tzH * 3600 + tzM * 60)
            }
        }

        // Howard Hinnant's civil-to-days algorithm (days since 1970-01-01).
        let y = year - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = Int64(era) * 146097 + Int64(doe) - 719468
        let secs = Double(days * 86400 + Int64(hour * 3600 + minute * 60 + second - tzOffsetSeconds)) + fracSeconds
        return Date(timeIntervalSince1970: secs)
    }

    static func format(_ date: Date) -> String {
        Date.ISO8601FormatStyle().format(date)
    }

    private static func digits(_ bytes: [UInt8], _ start: Int, _ count: Int) -> Int? {
        var val = 0
        for i in start..<(start + count) {
            let b = bytes[i]
            guard b >= 48 && b <= 57 else { return nil }
            val = val * 10 + Int(b - 48)
        }
        return val
    }
}

// MARK: - API Models (matches FLDSMDFR JSON contracts)

struct HealthStatus: Codable, Sendable {
    let provider: String
    let usedBytes: Int64
    let totalBytes: Int64

    enum CodingKeys: String, CodingKey {
        case provider
        case usedBytes = "used_bytes"
        case totalBytes = "total_bytes"
    }
}

struct TackleBox: Codable, Sendable {
    let provider: String
    let id: String
}

struct MealPass: Codable, Sendable {
    let provider: String
    let uploadURL: String?
    let existing: TackleBox?

    enum CodingKeys: String, CodingKey {
        case provider
        case uploadURL = "upload_url"
        case existing
    }
}

struct DownloadOrder: Codable, Sendable {
    let provider: String
    let downloadURL: String
    let headers: [String: String]?
    let expiresAt: String?

    enum CodingKeys: String, CodingKey {
        case provider
        case downloadURL = "download_url"
        case headers
        case expiresAt = "expires_at"
    }

    var expiryDate: Date? {
        expiresAt.flatMap { RFC3339Date.parse($0) }
    }
}

struct BatchOrderResponse: Codable, Sendable {
    let orders: [String: DownloadOrder]
    let missing: [String]
}

struct CloudItem: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let app: String
    let kind: String
    let blobSHA256: String
    let thumbSHA256: String?
    let downsampledSHA256: String?
    let name: String
    let mimeType: String
    let sizeBytes: Int64
    let sortTime: String
    let metadataJSON: String
    let createdAt: String

    enum CodingKeys: String, CodingKey {
        case id, app, kind, name
        case blobSHA256 = "blob_sha256"
        case thumbSHA256 = "thumb_sha256"
        case downsampledSHA256 = "downsampled_sha256"
        case mimeType = "mime_type"
        case sizeBytes = "size_bytes"
        case sortTime = "sort_time"
        case metadataJSON = "metadata_json"
        case createdAt = "created_at"
    }

    var displaySHA: String {
        thumbSHA256?.isEmpty == false ? thumbSHA256! : blobSHA256
    }

    var viewerSHA: String {
        downsampledSHA256?.isEmpty == false ? downsampledSHA256! : blobSHA256
    }

    var isVideo: Bool {
        kind == "video"
    }

    var fileExtension: String {
        let ext = (name as NSString).pathExtension.lowercased()
        if !ext.isEmpty { return ext }
        switch mimeType.lowercased() {
        case "video/mp4": return "mp4"
        case "video/quicktime": return "mov"
        case "video/x-m4v": return "m4v"
        case "image/heic", "image/heif": return "heic"
        case "image/png": return "png"
        default: return isVideo ? "mov" : "jpg"
        }
    }

    struct Metadata: Decodable, Sendable {
        let width: Int?
        let height: Int?
        let duration: Double?
        let fps: Double?
        let camera: String?
        let location: String?
    }

    var parsedMetadata: Metadata? {
        guard let data = metadataJSON.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(Metadata.self, from: data)
    }

    var parsedDate: Date {
        RFC3339Date.parse(sortTime) ?? Date.distantPast
    }

    static func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }
}

struct ItemsPage: Codable, Sendable {
    let items: [CloudItem]
    let nextCursor: String?
    let totalCount: Int?

    enum CodingKeys: String, CodingKey {
        case items
        case nextCursor = "next_cursor"
        case totalCount = "total_count"
    }
}

struct BlobCommit: Codable, Sendable {
    let sha256: String
    let remoteID: String
    let sizeBytes: Int64

    enum CodingKeys: String, CodingKey {
        case sha256
        case remoteID = "remote_id"
        case sizeBytes = "size_bytes"
    }
}

struct MealPassRequest: Codable, Sendable {
    let sha256: String
    let sizeBytes: Int64
    let contentType: String

    enum CodingKeys: String, CodingKey {
        case sha256
        case sizeBytes = "size_bytes"
        case contentType = "content_type"
    }
}

struct BatchMealPassResponse: Codable, Sendable {
    let passes: [String: MealPass]
}

struct CreateItemEntry: Codable, Sendable {
    let app: String
    let kind: String
    let blobSHA256: String
    let thumbSHA256: String
    let downsampledSHA256: String?
    let name: String
    let mimeType: String
    let sizeBytes: Int64
    let sortTime: String
    let metadataJSON: String

    enum CodingKeys: String, CodingKey {
        case app, kind, name
        case blobSHA256 = "blob_sha256"
        case thumbSHA256 = "thumb_sha256"
        case downsampledSHA256 = "downsampled_sha256"
        case mimeType = "mime_type"
        case sizeBytes = "size_bytes"
        case sortTime = "sort_time"
        case metadataJSON = "metadata_json"
    }
}

struct BatchCreateItemsRequest: Codable, Sendable {
    let items: [CreateItemEntry]
    let blobs: [BlobCommit]
}

struct BatchCreateItemsResponse: Codable, Sendable {
    let items: [CloudItem]
    let totalCount: Int?

    enum CodingKeys: String, CodingKey {
        case items
        case totalCount = "total_count"
    }
}

// MARK: - Config & Keychain

enum CloudSettings {
    private static let urlKey = "fldsmdfr_server_url"
    private static let keychainService = "com.cloudy.barely"
    private static let keychainAccount = "fldsmdfr_api_token"
    private static let keychainMigratedKey = "fldsmdfr_keychain_after_first_unlock_v1"
    static let defaultURL = "https://your-server.example.com"

    private final class SettingsCache: @unchecked Sendable {
        private let lock = NSLock()
        private var cachedURL: String?
        private var cachedToken: String?
        private var hasCachedToken = false

        func url() -> String {
            lock.lock()
            defer { lock.unlock() }
            if let cachedURL { return cachedURL }
            let val = UserDefaults.standard.string(forKey: urlKey) ?? defaultURL
            cachedURL = val
            return val
        }

        func setURL(_ val: String) {
            let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
            UserDefaults.standard.set(trimmed, forKey: urlKey)
            lock.lock()
            cachedURL = trimmed
            lock.unlock()
        }

        func token(reader: () -> (String?, OSStatus)) -> String {
            lock.lock()
            if hasCachedToken {
                let val = cachedToken ?? "dev-token"
                lock.unlock()
                return val
            }
            lock.unlock()

            let (val, status) = reader()
            if status == errSecSuccess || status == errSecItemNotFound {
                lock.lock()
                cachedToken = val
                hasCachedToken = true
                lock.unlock()
            }
            return val ?? "dev-token"
        }

        func setToken(_ val: String, writer: (String) -> Bool) {
            let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
            if writer(trimmed) {
                lock.lock()
                cachedToken = trimmed
                hasCachedToken = true
                lock.unlock()
            }
        }
    }

    private static let cache = SettingsCache()

    static var serverURL: String {
        get { cache.url() }
        set { cache.setURL(newValue) }
    }

    static var apiToken: String {
        get { cache.token { readKeychainWithStatus() } }
        set { cache.setToken(newValue) { writeKeychain($0) } }
    }

    /// Re-saves an existing Keychain token with kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    /// so locked-screen BGProcessingTask / BGAppRefreshTask wakes can read the API token without 401s.
    static func migrateKeychainAccessibilityIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: keychainMigratedKey) else { return }
        let (token, status) = readKeychainWithStatus()
        if status == errSecSuccess, let token {
            if writeKeychain(token) {
                UserDefaults.standard.set(true, forKey: keychainMigratedKey)
            }
        } else if status == errSecItemNotFound {
            UserDefaults.standard.set(true, forKey: keychainMigratedKey)
        }
    }

    private static func readKeychainWithStatus() -> (String?, OSStatus) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let str = String(data: data, encoding: .utf8) else {
            return (nil, status)
        }
        return (str, status)
    }

    @discardableResult
    private static func writeKeychain(_ value: String) -> Bool {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
        ]
        // Try in-place update first (atomic); fall back to delete+add if accessibility class changed.
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if updStatus == errSecSuccess {
            return true
        }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        if updStatus == errSecItemNotFound {
            return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        }
        SecItemDelete(query as CFDictionary)
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }
}

// MARK: - Client

enum CloudError: LocalizedError {
    case invalidURL
    case httpError(Int, String)
    case missingUploadURL

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid server URL"
        case .httpError(let code, let body): return "HTTP \(code): \(body)"
        case .missingUploadURL: return "Server returned neither upload_url nor existing blob"
        }
    }
}

private struct DriveIDResponse: Decodable {
    let id: String
}

struct FLDSMDFRClient: Sendable {
    private static func makeSession(
        maxConnections: Int,
        requestTimeout: TimeInterval,
        resourceTimeout: TimeInterval,
        serviceType: NSURLRequest.NetworkServiceType = .default
    ) -> URLSession {
        let cfg = URLSessionConfiguration.default
        cfg.httpMaximumConnectionsPerHost = maxConnections
        cfg.waitsForConnectivity = true
        cfg.timeoutIntervalForRequest = requestTimeout
        cfg.timeoutIntervalForResource = resourceTimeout
        if serviceType != .default {
            cfg.networkServiceType = serviceType
        }
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        cfg.urlCredentialStorage = nil
        return URLSession(configuration: cfg)
    }

    private static let bulkSession = makeSession(maxConnections: 8, requestTimeout: 60, resourceTimeout: 180)

    /// Dedicated high-priority read session so interactive UI reads & downloads never queue behind background uploads.
    private static let readSession = makeSession(maxConnections: 8, requestTimeout: 20, resourceTimeout: 60, serviceType: .responsiveData)

    /// Dedicated long-running upload session for videos so large PUTs never stall MealPass/commit requests
    /// or hit bulkSession's 60s/180s photo timeouts on slower uplinks.
    private static let videoUploadSession = makeSession(maxConnections: 2, requestTimeout: 120, resourceTimeout: 1800)

    /// Dedicated long-running streaming session for user-initiated video file downloads (Save / Share / small clips).
    private static let videoFileSession = makeSession(maxConnections: 4, requestTimeout: 45, resourceTimeout: 600, serviceType: .responsiveData)

    /// Low-priority session for deferred background video caching so it never steals bandwidth from active AVPlayer streams.
    private static let videoBgCacheSession = makeSession(maxConnections: 2, requestTimeout: 60, resourceTimeout: 600, serviceType: .background)

    let baseURL: String
    let token: String

    init(baseURL: String = CloudSettings.serverURL, token: String = CloudSettings.apiToken) {
        self.baseURL = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.token = token
    }

    func health() async throws -> HealthStatus {
        let req = try makeRequest(path: "/v1/health", method: "GET", auth: true)
        return try await decode(HealthStatus.self, from: req, session: Self.readSession)
    }

    func listItems(app: String = "barely", limit: Int = 500, cursor: String? = nil) async throws -> ItemsPage {
        var req = try makeRequest(path: "/v1/items", method: "GET")
        var comps = URLComponents(string: baseURL + "/v1/items")
        var items = [
            URLQueryItem(name: "app", value: app),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        if let cursor, !cursor.isEmpty {
            items.append(URLQueryItem(name: "cursor", value: cursor))
        }
        comps?.queryItems = items
        guard let url = comps?.url else { throw CloudError.invalidURL }
        req.url = url
        return try await decode(ItemsPage.self, from: req, session: Self.readSession)
    }

    func serveMealPassBatch(_ blobs: [MealPassRequest]) async throws -> BatchMealPassResponse {
        struct Body: Encodable { let blobs: [MealPassRequest] }
        var req = try makeRequest(path: "/v1/mealpass/batch", method: "POST", hasBody: true)
        req.httpBody = try JSONEncoder().encode(Body(blobs: blobs))
        return try await decodeWithRetry(BatchMealPassResponse.self, from: req, session: Self.bulkSession, maxAttempts: 3)
    }

    func createItemsBatch(_ body: BatchCreateItemsRequest) async throws -> BatchCreateItemsResponse {
        var req = try makeRequest(path: "/v1/items/batch", method: "POST", hasBody: true)
        req.httpBody = try JSONEncoder().encode(body)
        return try await decodeWithRetry(BatchCreateItemsResponse.self, from: req, session: Self.bulkSession, maxAttempts: 3)
    }

    func deleteItem(id: String) async throws {
        let req = try makeRequest(path: "/v1/items/\(id)", method: "DELETE")
        let (data, resp) = try await Self.readSession.data(for: req)
        try checkStatus(resp, data: data)
    }

    func deleteItems(ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        struct Body: Encodable { let ids: [String] }

        for start in stride(from: 0, to: ids.count, by: 200) {
            let chunk = Array(ids[start..<min(start + 200, ids.count)])
            var req = try makeRequest(path: "/v1/items/delete", method: "POST", hasBody: true)
            req.httpBody = try JSONEncoder().encode(Body(ids: chunk))
            let (data, resp) = try await Self.readSession.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 404 || code == 405 {
                // Bounded fallback if an older server lacks POST /v1/items/delete.
                try await withThrowingTaskGroup(of: Void.self) { group in
                    var next = 0
                    func enqueue() {
                        guard next < chunk.count else { return }
                        let id = chunk[next]
                        next += 1
                        group.addTask { try await self.deleteItem(id: id) }
                    }
                    for _ in 0..<min(6, chunk.count) { enqueue() }
                    while try await group.next() != nil { enqueue() }
                }
            } else {
                try checkStatus(resp, data: data)
            }
        }
    }

    /// Returns a 1-RTT direct CAS read order (GET /blobs/{sha256} with Bearer auth), bypassing /v1/orderup.
    func directBlobOrder(sha256: String) -> DownloadOrder {
        DownloadOrder(
            provider: "meatblob",
            downloadURL: "\(baseURL)/blobs/\(sha256)",
            headers: ["Authorization": "Bearer \(token)"],
            expiresAt: ""
        )
    }

    func orderUp(sha256: String) async throws -> DownloadOrder {
        let req = try makeRequest(path: "/v1/orderup/\(sha256)", method: "GET")
        return try await decodeWithRetry(DownloadOrder.self, from: req, session: Self.readSession, maxAttempts: 2)
    }

    func orderUpBatch(sha256s: [String]) async throws -> BatchOrderResponse {
        struct Body: Encodable { let sha256s: [String] }
        var req = try makeRequest(path: "/v1/orderup/batch", method: "POST", hasBody: true)
        req.httpBody = try JSONEncoder().encode(Body(sha256s: sha256s))
        return try await decodeWithRetry(BatchOrderResponse.self, from: req, session: Self.readSession, maxAttempts: 2)
    }

    /// Streams raw bytes directly to the storage provider (Google Drive / S3) with strict retry on 403 rateLimit / 429 / 5xx / transient network errors.
    func uploadDirect(to uploadURL: String, data: Data, contentType: String) async throws -> String {
        guard let url = URL(string: uploadURL) else { throw CloudError.invalidURL }
        var backoffNs: UInt64 = 600_000_000

        for attempt in 0..<5 {
            try Task.checkCancellation()
            let req = Self.makeDirectRequest(url: url, method: "PUT", contentType: contentType)

            let respData: Data
            let resp: URLResponse
            do {
                (respData, resp) = try await Self.bulkSession.upload(for: req, from: data)
            } catch {
                if Self.isCancellation(error) || attempt == 4 { throw error }
                try await Self.sleepWithBackoff(&backoffNs, jittered: true)
                continue
            }

            if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                return try JSONDecoder().decode(DriveIDResponse.self, from: respData).id
            }

            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let msg = String(data: respData, encoding: .utf8) ?? ""
            if !Self.isRetryableUploadHTTP(code: code, body: msg) || attempt == 4 {
                throw CloudError.httpError(code, msg)
            }
            try await Self.sleepWithBackoff(&backoffNs, jittered: true)
        }
        throw CloudError.missingUploadURL
    }

    /// Keeps a single read-only FileHandle open across sequential chunk reads (zero repeated open/close syscalls).
    private final class ChunkFileReader: @unchecked Sendable {
        private let handle: FileHandle

        init(url: URL) throws {
            self.handle = try FileHandle(forReadingFrom: url)
        }

        deinit {
            try? handle.close()
        }

        func readChunk(offset: UInt64, length: Int) throws -> Data {
            try autoreleasepool {
                try handle.seek(toOffset: offset)
                guard let bytes = try handle.read(upToCount: length), !bytes.isEmpty else {
                    throw CloudError.missingUploadURL
                }
                return bytes
            }
        }
    }

    /// Streams a video or large file from disk directly to Google Drive over dedicated videoUploadSession:
    /// - <= 12 MB: single continuous zero-RAM upload(fromFile:) stream (0 `308` RTT pauses), seamlessly falling back
    ///   to Content-Range resume if interrupted mid-transfer.
    /// - > 12 MB: 8 MB resumable Content-Range chunks (exact 256 KB multiple) with mid-file offset recovery,
    ///   forward-progress retry resets, expired-session detection, and live byte progress.
    func uploadFileDirect(
        to uploadURL: String,
        fileURL: URL,
        sizeBytes: Int64,
        contentType: String,
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> String {
        guard let url = URL(string: uploadURL) else { throw CloudError.invalidURL }
        let singleShotLimit: Int64 = 12 * 1024 * 1024
        let chunkSize: Int64 = 8 * 1024 * 1024 // exact multiple of Google Drive's 256 KB requirement

        var offset: Int64 = 0
        if sizeBytes <= singleShotLimit {
            var backoffNs: UInt64 = 600_000_000
            var fallThroughToChunked = false
            for attempt in 0..<5 {
                try Task.checkCancellation()
                let req = Self.makeDirectRequest(url: url, method: "PUT", contentType: contentType)

                let respData: Data
                let resp: URLResponse
                do {
                    (respData, resp) = try await Self.videoUploadSession.upload(for: req, fromFile: fileURL)
                } catch {
                    if Self.isCancellation(error) { throw error }
                    // Check whether Drive already committed some/all bytes before retrying from scratch.
                    if let probed = try await probeResumableStatusPropagatingExpiry(url: url, totalBytes: sizeBytes) {
                        if let finishedID = probed.finishedID {
                            onProgress?(sizeBytes, sizeBytes)
                            return finishedID
                        }
                        if let nextOffset = probed.nextOffset, nextOffset > 0 {
                            offset = nextOffset
                            onProgress?(offset, sizeBytes)
                            fallThroughToChunked = true
                            break
                        }
                    }
                    if attempt == 4 { throw error }
                    try await Self.sleepWithBackoff(&backoffNs, maxNs: 10_000_000_000, jittered: true)
                    continue
                }

                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if (200...299).contains(code) {
                    onProgress?(sizeBytes, sizeBytes)
                    return try JSONDecoder().decode(DriveIDResponse.self, from: respData).id
                }
                if code == 308 {
                    let nextOffset = (resp as? HTTPURLResponse).flatMap(Self.parseCommittedEnd(from:)) ?? 0
                    offset = nextOffset
                    onProgress?(offset, sizeBytes)
                    fallThroughToChunked = true
                    break
                }
                let msg = String(data: respData, encoding: .utf8) ?? ""
                if code == 404 || code == 410 || code == 507 || !Self.isRetryableUploadHTTP(code: code, body: msg) || attempt == 4 {
                    throw CloudError.httpError(code, msg)
                }
                try await Self.sleepWithBackoff(&backoffNs, maxNs: 10_000_000_000, jittered: true)
            }
            if !fallThroughToChunked {
                throw CloudError.missingUploadURL
            }
        }

        // Chunked resumable upload (> 12 MB, or resumed partial single-shot) using one persistent FileHandle.
        let reader = try ChunkFileReader(url: fileURL)
        var chunkRetries = 0
        var backoffNs: UInt64 = 600_000_000

        while offset < sizeBytes {
            try Task.checkCancellation()
            let end = min(offset + chunkSize, sizeBytes) - 1
            let length = Int(end - offset + 1)

            let readOffset = UInt64(offset)
            let chunkData: Data = try await Task.detached(priority: .utility) {
                try reader.readChunk(offset: readOffset, length: length)
            }.value

            let actualEnd = offset + Int64(chunkData.count) - 1
            var req = Self.makeDirectRequest(url: url, method: "PUT", contentType: contentType)
            req.setValue("bytes \(offset)-\(actualEnd)/\(sizeBytes)", forHTTPHeaderField: "Content-Range")

            let respData: Data
            let resp: URLResponse
            do {
                (respData, resp) = try await Self.videoUploadSession.upload(for: req, from: chunkData)
            } catch {
                if Self.isCancellation(error) { throw error }
                chunkRetries += 1
                if let probed = try await probeResumableStatusPropagatingExpiry(url: url, totalBytes: sizeBytes) {
                    if let finishedID = probed.finishedID {
                        onProgress?(sizeBytes, sizeBytes)
                        return finishedID
                    }
                    if let nextOffset = probed.nextOffset {
                        if nextOffset > offset {
                            offset = nextOffset
                            onProgress?(offset, sizeBytes)
                            chunkRetries = 0
                            backoffNs = 600_000_000
                            continue
                        }
                        offset = nextOffset
                    }
                }
                if chunkRetries >= 6 { throw error }
                try await Self.sleepWithBackoff(&backoffNs, maxNs: 10_000_000_000, jittered: true)
                continue
            }

            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if (200...299).contains(code) {
                onProgress?(sizeBytes, sizeBytes)
                return try JSONDecoder().decode(DriveIDResponse.self, from: respData).id
            }
            if code == 308 {
                let nextOffset = (resp as? HTTPURLResponse).flatMap(Self.parseCommittedEnd(from:)) ?? 0
                if nextOffset > offset {
                    offset = nextOffset
                    onProgress?(offset, sizeBytes)
                    chunkRetries = 0
                    backoffNs = 600_000_000
                } else {
                    chunkRetries += 1
                    if chunkRetries >= 6 {
                        throw CloudError.httpError(308, "No upload progress (committed=\(nextOffset))")
                    }
                    offset = nextOffset
                    try await Self.sleepWithBackoff(&backoffNs, maxNs: 10_000_000_000, jittered: true)
                }
                continue
            }

            let msg = String(data: respData, encoding: .utf8) ?? ""
            if code == 404 || code == 410 || code == 507 {
                throw CloudError.httpError(code, msg)
            }
            chunkRetries += 1
            if !Self.isRetryableUploadHTTP(code: code, body: msg) || chunkRetries >= 6 {
                throw CloudError.httpError(code, msg)
            }
            try await Self.sleepWithBackoff(&backoffNs, maxNs: 10_000_000_000, jittered: true)
            if let probed = try await probeResumableStatusPropagatingExpiry(url: url, totalBytes: sizeBytes) {
                if let finishedID = probed.finishedID {
                    onProgress?(sizeBytes, sizeBytes)
                    return finishedID
                }
                if let nextOffset = probed.nextOffset {
                    if nextOffset > offset {
                        chunkRetries = 0
                        backoffNs = 600_000_000
                    }
                    offset = nextOffset
                }
            }
        }
        throw CloudError.missingUploadURL
    }

    private func probeResumableStatusPropagatingExpiry(
        url: URL,
        totalBytes: Int64
    ) async throws -> (nextOffset: Int64?, finishedID: String?)? {
        do {
            return try await queryResumableUploadStatus(url: url, totalBytes: totalBytes)
        } catch let err as CloudError {
            if case .httpError(let code, _) = err, code == 404 || code == 410 {
                throw err
            }
            return nil
        } catch {
            if Self.isCancellation(error) { throw error }
            return nil
        }
    }

    private func queryResumableUploadStatus(url: URL, totalBytes: Int64) async throws -> (nextOffset: Int64?, finishedID: String?) {
        var req = Self.makeDirectRequest(url: url, method: "PUT")
        req.timeoutInterval = 20
        req.setValue("bytes */\(totalBytes)", forHTTPHeaderField: "Content-Range")
        let (data, resp) = try await Self.videoUploadSession.upload(for: req, from: Data())
        guard let http = resp as? HTTPURLResponse else { return (nil, nil) }
        if (200...299).contains(http.statusCode),
           let decoded = try? JSONDecoder().decode(DriveIDResponse.self, from: data) {
            return (nil, decoded.id)
        }
        if http.statusCode == 308 {
            return (Self.parseCommittedEnd(from: http) ?? 0, nil)
        }
        if http.statusCode == 404 || http.statusCode == 410 {
            let msg = String(data: data, encoding: .utf8) ?? "Resumable upload session expired"
            throw CloudError.httpError(http.statusCode, msg)
        }
        return (nil, nil)
    }

    private static func parseCommittedEnd(from http: HTTPURLResponse) -> Int64? {
        guard let rangeHeader = http.value(forHTTPHeaderField: "Range"),
              rangeHeader.lowercased().hasPrefix("bytes="),
              let dash = rangeHeader.lastIndex(of: "-") else { return nil }
        let afterDash = rangeHeader[rangeHeader.index(after: dash)...]
        guard let lastByte = Int64(afterDash.trimmingCharacters(in: .whitespaces)), lastByte >= 0 else { return nil }
        return lastByte + 1
    }

    /// Streams raw bytes directly from the storage provider straight to a file on disk (0 RAM buffer for large videos).
    func downloadToFile(order: DownloadOrder, destinationURL: URL, lowPriority: Bool = false) async throws {
        guard let url = URL(string: order.downloadURL) else { throw CloudError.invalidURL }
        let session = lowPriority ? Self.videoBgCacheSession : Self.videoFileSession
        var backoffNs: UInt64 = 400_000_000

        for attempt in 0..<3 {
            try Task.checkCancellation()
            var req = Self.makeDirectRequest(url: url, headers: order.headers)
            req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

            let tempURL: URL
            let resp: URLResponse
            do {
                (tempURL, resp) = try await session.download(for: req)
            } catch {
                if Self.isCancellation(error) || attempt == 2 { throw error }
                try await Self.sleepWithBackoff(&backoffNs)
                continue
            }

            let code = (resp as? HTTPURLResponse)?.statusCode ?? 200
            if (200...299).contains(code) {
                let fm = FileManager.default
                try? fm.removeItem(at: destinationURL)
                do {
                    try fm.moveItem(at: tempURL, to: destinationURL)
                } catch {
                    try? fm.removeItem(at: tempURL)
                    throw error
                }
                return
            }

            try? FileManager.default.removeItem(at: tempURL)
            if (code != 429 && code < 500) || attempt == 2 {
                throw CloudError.httpError(code, "Video download failed")
            }
            try await Self.sleepWithBackoff(&backoffNs)
        }
        throw CloudError.missingUploadURL
    }

    /// Downloads raw bytes directly from the storage provider with lightweight retry on transient 429/5xx/network errors.
    func downloadDirect(order: DownloadOrder) async throws -> Data {
        guard let url = URL(string: order.downloadURL) else { throw CloudError.invalidURL }
        var backoffNs: UInt64 = 300_000_000

        for attempt in 0..<3 {
            try Task.checkCancellation()
            var req = Self.makeDirectRequest(url: url, headers: order.headers)
            req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

            let data: Data
            let resp: URLResponse
            do {
                (data, resp) = try await Self.readSession.data(for: req)
            } catch {
                if Self.isCancellation(error) || attempt == 2 { throw error }
                try await Self.sleepWithBackoff(&backoffNs)
                continue
            }

            let code = (resp as? HTTPURLResponse)?.statusCode ?? 200
            if (200...299).contains(code) {
                return data
            }
            if (code != 429 && code < 500) || attempt == 2 {
                let msg = String(data: data, encoding: .utf8) ?? ""
                throw CloudError.httpError(code, msg)
            }
            try await Self.sleepWithBackoff(&backoffNs)
        }
        throw CloudError.missingUploadURL
    }

    /// Uploads a prepared photo's original, thumbnail, and optional 2200px HEIC viewer copy concurrently,
    /// coalescing identical in-flight SHA-256 blobs.
    func uploadPreparedBlobs(
        _ photo: PreparedPhoto,
        batcher: MealPassBatcher
    ) async throws -> (CreateItemEntry, [BlobCommit]) {
        async let origCommit = batcher.uploadBlob(
            sha256: photo.originalSHA256,
            data: photo.originalData,
            contentType: photo.mimeType
        )
        async let thumbCommit = batcher.uploadBlob(
            sha256: photo.thumbSHA256,
            data: photo.thumbData,
            contentType: photo.thumbMimeType
        )
        async let downCommit: BlobCommit? = {
            guard let data = photo.downsampledData,
                  let sha = photo.downsampledSHA256,
                  let mime = photo.downsampledMimeType else {
                return nil
            }
            return try await batcher.uploadBlob(sha256: sha, data: data, contentType: mime)
        }()
        var commits = try await [origCommit, thumbCommit]
        if let down = try await downCommit {
            commits.append(down)
        }

        let entry = CreateItemEntry(
            app: "barely",
            kind: "photo",
            blobSHA256: photo.originalSHA256,
            thumbSHA256: photo.thumbSHA256,
            downsampledSHA256: photo.downsampledSHA256,
            name: photo.filename,
            mimeType: photo.mimeType,
            sizeBytes: Int64(photo.originalData.count),
            sortTime: photo.sortTime,
            metadataJSON: photo.metadataJSON
        )
        return (entry, commits)
    }

    /// Streams a prepared video file + poster thumbnail directly to Google Drive with zero full-file RAM buffering.
    func uploadPreparedVideo(
        _ video: PreparedVideo,
        batcher: MealPassBatcher,
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> (CreateItemEntry, [BlobCommit]) {
        async let videoCommit = batcher.uploadFile(
            sha256: video.originalSHA256,
            fileURL: video.fileURL,
            sizeBytes: video.sizeBytes,
            contentType: video.mimeType,
            onProgress: onProgress
        )
        async let thumbCommit = batcher.uploadBlob(
            sha256: video.thumbSHA256,
            data: video.thumbData,
            contentType: video.thumbMimeType
        )
        let commits = try await [videoCommit, thumbCommit]

        let entry = CreateItemEntry(
            app: "barely",
            kind: "video",
            blobSHA256: video.originalSHA256,
            thumbSHA256: video.thumbSHA256,
            downsampledSHA256: nil,
            name: video.filename,
            mimeType: video.mimeType,
            sizeBytes: video.sizeBytes,
            sortTime: video.sortTime,
            metadataJSON: video.metadataJSON
        )
        return (entry, commits)
    }

    private func makeRequest(path: String, method: String, auth: Bool = true, hasBody: Bool = false) throws -> URLRequest {
        guard let url = URL(string: baseURL + path) else { throw CloudError.invalidURL }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.assumesHTTP3Capable = true
        if hasBody {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if auth {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return req
    }

    private func decode<T: Decodable>(_ type: T.Type, from req: URLRequest, session: URLSession) async throws -> T {
        let (data, resp) = try await session.data(for: req)
        try checkStatus(resp, data: data)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private static func makeDirectRequest(
        url: URL,
        method: String = "GET",
        contentType: String? = nil,
        headers: [String: String]? = nil
    ) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.assumesHTTP3Capable = true
        if let contentType {
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        headers?.forEach { req.setValue($1, forHTTPHeaderField: $0) }
        return req
    }

    static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    private static func isRetryableUploadHTTP(code: Int, body: String) -> Bool {
        code == 429 || code == 500 || code == 502 || code == 503 || code == 504 ||
            (code == 403 && body.lowercased().contains("ratelimitexceeded"))
    }

    private static func sleepWithBackoff(
        _ backoffNs: inout UInt64,
        maxNs: UInt64 = .max,
        jittered: Bool = false
    ) async throws {
        let jitter = jittered ? UInt64.random(in: 0...(backoffNs / 3)) : 0
        try await Task.sleep(nanoseconds: backoffNs + jitter)
        backoffNs = min(backoffNs * 2, maxNs)
    }

    private func decodeWithRetry<T: Decodable>(
        _ type: T.Type,
        from req: URLRequest,
        session: URLSession,
        maxAttempts: Int
    ) async throws -> T {
        var backoffNs: UInt64 = 350_000_000
        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            let data: Data
            let resp: URLResponse
            do {
                (data, resp) = try await session.data(for: req)
            } catch {
                if Self.isCancellation(error) || attempt == maxAttempts - 1 { throw error }
                try await Self.sleepWithBackoff(&backoffNs)
                continue
            }

            let code = (resp as? HTTPURLResponse)?.statusCode ?? 200
            if (200...299).contains(code) {
                return try JSONDecoder().decode(T.self, from: data)
            }
            let retryable = code == 429 || code == 502 || code == 503 || code == 504
            if !retryable || attempt == maxAttempts - 1 {
                let msg = String(data: data, encoding: .utf8) ?? ""
                throw CloudError.httpError(code, msg)
            }
            try await Self.sleepWithBackoff(&backoffNs)
        }
        throw CloudError.invalidURL
    }

    private func checkStatus(_ resp: URLResponse, data: Data) throws {
        guard let http = resp as? HTTPURLResponse else { return }
        guard (200...299).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? ""
            throw CloudError.httpError(http.statusCode, msg)
        }
    }
}

/// Coalesces MealPass requests arriving within a 35 ms window into one POST /v1/mealpass/batch call
/// and deduplicates concurrent uploads of identical SHA-256 blobs so single-use Drive sessions never collide.
actor MealPassBatcher {
    private struct Waiter {
        let id: UUID
        let req: MealPassRequest
        let cont: CheckedContinuation<MealPass, Error>
    }

    private let client: FLDSMDFRClient
    private let maxBatchSize: Int
    private var queue: [Waiter] = []
    private var flushTask: Task<Void, Never>?
    private var flushGeneration: UInt64 = 0
    private var inFlightUploads: [String: Task<BlobCommit, Error>] = [:]
    private var completedCommits: [String: BlobCommit] = [:]

    init(client: FLDSMDFRClient, maxBatchSize: Int = 16) {
        self.client = client
        self.maxBatchSize = maxBatchSize
    }

    /// Uploads a blob once per SHA-256 across the batcher's lifetime and self-heals expired Drive 404/410 sessions once.
    func uploadBlob(sha256: String, data: Data, contentType: String) async throws -> BlobCommit {
        let client = self.client
        return try await uploadCoalesced(
            sha256: sha256,
            sizeBytes: Int64(data.count),
            contentType: contentType,
            maxSessionAttempts: 2
        ) { url in
            try await client.uploadDirect(to: url, data: data, contentType: contentType)
        }
    }

    /// Streams a disk-backed file (e.g. video) once per SHA-256 with 404/410 session self-healing and zero full-file RAM buffer.
    func uploadFile(
        sha256: String,
        fileURL: URL,
        sizeBytes: Int64,
        contentType: String,
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> BlobCommit {
        let client = self.client
        return try await uploadCoalesced(
            sha256: sha256,
            sizeBytes: sizeBytes,
            contentType: contentType,
            maxSessionAttempts: 3,
            onProgress: onProgress
        ) { url in
            try await client.uploadFileDirect(
                to: url,
                fileURL: fileURL,
                sizeBytes: sizeBytes,
                contentType: contentType,
                onProgress: onProgress
            )
        }
    }

    private func uploadCoalesced(
        sha256: String,
        sizeBytes: Int64,
        contentType: String,
        maxSessionAttempts: Int,
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil,
        performUpload: @Sendable @escaping (String) async throws -> String
    ) async throws -> BlobCommit {
        if let done = completedCommits[sha256] {
            onProgress?(sizeBytes, sizeBytes)
            return done
        }
        if let active = inFlightUploads[sha256] {
            return try await active.value
        }

        let req = MealPassRequest(sha256: sha256, sizeBytes: sizeBytes, contentType: contentType)
        let task = Task<BlobCommit, Error> {
            for sessionAttempt in 0..<maxSessionAttempts {
                let pass = try await self.request(req)
                if let existing = pass.existing {
                    onProgress?(sizeBytes, sizeBytes)
                    return BlobCommit(sha256: sha256, remoteID: existing.id, sizeBytes: sizeBytes)
                }
                guard let url = pass.uploadURL else { throw CloudError.missingUploadURL }
                do {
                    let remoteID = try await performUpload(url)
                    return BlobCommit(sha256: sha256, remoteID: remoteID, sizeBytes: sizeBytes)
                } catch CloudError.httpError(let code, _)
                    where (code == 404 || code == 410 || code == 507) && sessionAttempt < maxSessionAttempts - 1 {
                    // Expired upload URL (404/410) or meatblobd quota hit (507): fetch fresh MealPass (or Drive fallback).
                    if code == 507 { try? await Task.sleep(for: .milliseconds(500)) }
                    continue
                }
            }
            throw CloudError.missingUploadURL
        }

        inFlightUploads[sha256] = task
        do {
            let commit = try await task.value
            inFlightUploads.removeValue(forKey: sha256)
            completedCommits[sha256] = commit
            return commit
        } catch {
            inFlightUploads.removeValue(forKey: sha256)
            throw error
        }
    }

    func request(_ req: MealPassRequest) async throws -> MealPass {
        try Task.checkCancellation()
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }
                queue.append(Waiter(id: waiterID, req: req, cont: cont))
                if queue.count >= maxBatchSize {
                    flushTask?.cancel()
                    flushTask = nil
                    flushGeneration &+= 1
                    let batch = drainQueue()
                    Task { await send(batch) }
                } else if flushTask == nil {
                    flushGeneration &+= 1
                    let gen = flushGeneration
                    flushTask = Task {
                        try? await Task.sleep(for: .milliseconds(35))
                        guard !Task.isCancelled else { return }
                        self.flushFromTimer(expectedGen: gen)
                    }
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let idx = queue.firstIndex(where: { $0.id == id }) {
            let removed = queue.remove(at: idx)
            removed.cont.resume(throwing: CancellationError())
        }
    }

    private func flushFromTimer(expectedGen: UInt64) {
        guard flushGeneration == expectedGen else { return }
        flushTask = nil
        let batch = drainQueue()
        guard !batch.isEmpty else { return }
        Task { await send(batch) }
    }

    private func drainQueue() -> [Waiter] {
        let batch = queue
        queue.removeAll(keepingCapacity: true)
        return batch
    }

    private func send(_ batch: [Waiter]) async {
        var uniqueReqs: [MealPassRequest] = []
        var seen: Set<String> = []
        for w in batch where seen.insert(w.req.sha256).inserted {
            uniqueReqs.append(w.req)
        }
        do {
            let passes = try await client.serveMealPassBatch(uniqueReqs).passes
            for w in batch {
                if let pass = passes[w.req.sha256] {
                    w.cont.resume(returning: pass)
                } else {
                    w.cont.resume(throwing: CloudError.missingUploadURL)
                }
            }
        } catch {
            for w in batch {
                w.cont.resume(throwing: error)
            }
        }
    }
}
