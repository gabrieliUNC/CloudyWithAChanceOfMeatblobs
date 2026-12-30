import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Config & CLI

struct Config: Sendable {
    var baseURL = "https://your-server.example.com"
    var token = ProcessInfo.processInfo.environment["FLDSMDFR_API_TOKEN"] ?? ""
    var app = "barely"
    var concurrency = 6
    var maxPixels = 1800
    var downsampledQuality: CGFloat = 0.72
    var thumbQuality: CGFloat = 0.72
    var reencodeThumbs = false
    var force = false
    var dryRun = false
    var limit = 0

    static func parse() -> Config {
        var cfg = Config()
        let args = Array(CommandLine.arguments.dropFirst())
        var i = 0
        while i < args.count {
            let a = args[i]
            func nextVal() -> String {
                guard i + 1 < args.count else {
                    fputs("missing value for \(a)\n", stderr)
                    exit(2)
                }
                i += 1
                return args[i]
            }
            switch a {
            case "-url": cfg.baseURL = nextVal().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            case "-token": cfg.token = nextVal()
            case "-app": cfg.app = nextVal()
            case "-concurrency": cfg.concurrency = max(1, Int(nextVal()) ?? 6)
            case "-max-dim": cfg.maxPixels = max(640, Int(nextVal()) ?? 1800)
            case "-quality": cfg.downsampledQuality = CGFloat(Double(nextVal()) ?? 0.72)
            case "-reencode-thumbs": cfg.reencodeThumbs = true
            case "-force": cfg.force = true
            case "-dry-run": cfg.dryRun = true
            case "-limit": cfg.limit = max(0, Int(nextVal()) ?? 0)
            case "-h", "--help":
                print("""
                Usage: meatbackfill [-url https://your-server.example.com] -token <FLDSMDFR_API_TOKEN> [options]
                  -concurrency N      Parallel worker count (default 6)
                  -max-dim N          Downsampled long edge px (default 1800)
                  -quality Q          HEIC quality 0..1 (default 0.72)
                  -reencode-thumbs    Also re-encode legacy JPEG thumbnails to 320px HEIC
                  -force              Re-downsample photos even if downsampled_sha256 is already set
                  -dry-run            Download & measure savings without uploading or mutating DB
                  -limit N            Stop after N candidate photos (0 = all)
                """)
                exit(0)
            default:
                fputs("unknown flag: \(a)\n", stderr)
                exit(2)
            }
            i += 1
        }
        guard !cfg.token.isEmpty else {
            fputs("FLDSMDFR API token required (-token or FLDSMDFR_API_TOKEN)\n", stderr)
            exit(2)
        }
        return cfg
    }
}

// MARK: - Wire Models

struct CloudItem: Decodable, Sendable {
    let id: String
    let kind: String
    let blobSHA256: String
    let thumbSHA256: String?
    let downsampledSHA256: String?
    let name: String
    let sizeBytes: Int64
    let metadataJSON: String

    enum CodingKeys: String, CodingKey {
        case id, kind, name
        case blobSHA256 = "blob_sha256"
        case thumbSHA256 = "thumb_sha256"
        case downsampledSHA256 = "downsampled_sha256"
        case sizeBytes = "size_bytes"
        case metadataJSON = "metadata_json"
    }

    var parsedDimensions: (width: Int, height: Int)? {
        guard let data = metadataJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let w = (obj["width"] as? NSNumber)?.intValue,
              let h = (obj["height"] as? NSNumber)?.intValue,
              w > 0, h > 0 else {
            return nil
        }
        return (w, h)
    }
}

struct ItemsPage: Decodable, Sendable {
    let items: [CloudItem]
    let nextCursor: String?

    enum CodingKeys: String, CodingKey {
        case items
        case nextCursor = "next_cursor"
    }
}

struct OrderResponse: Decodable, Sendable {
    let provider: String
    let downloadURL: String
    let headers: [String: String]?

    enum CodingKeys: String, CodingKey {
        case provider
        case downloadURL = "download_url"
        case headers
    }
}

struct MealPassReq: Encodable, Sendable {
    let sha256: String
    let sizeBytes: Int64
    let contentType: String

    enum CodingKeys: String, CodingKey {
        case sha256
        case sizeBytes = "size_bytes"
        case contentType = "content_type"
    }
}

struct MealPassResp: Decodable, Sendable {
    struct Existing: Decodable, Sendable {
        let provider: String
        let id: String
    }
    let provider: String
    let uploadURL: String?
    let existing: Existing?

    enum CodingKeys: String, CodingKey {
        case provider
        case uploadURL = "upload_url"
        case existing
    }
}

struct BatchMealPassResp: Decodable, Sendable {
    let passes: [String: MealPassResp]
}

struct TierUpdateReq: Encodable, Sendable {
    let id: String
    let thumbSHA256: String?
    let downsampledSHA256: String?

    enum CodingKeys: String, CodingKey {
        case id
        case thumbSHA256 = "thumb_sha256"
        case downsampledSHA256 = "downsampled_sha256"
    }
}

struct BlobCommitReq: Encodable, Sendable {
    let sha256: String
    let remoteID: String
    let sizeBytes: Int64

    enum CodingKeys: String, CodingKey {
        case sha256
        case remoteID = "remote_id"
        case sizeBytes = "size_bytes"
    }
}

struct UpdateTiersBody: Encodable, Sendable {
    let updates: [TierUpdateReq]
    let blobs: [BlobCommitReq]
}

// MARK: - HEIC Encoding Helpers (mirrors Barely's MediaPrep.swift)

func sha256Hex(_ data: Data) -> String {
    let hexTable = Array("0123456789abcdef".utf8)
    let digest = SHA256.hash(data: data)
    var out = [UInt8]()
    out.reserveCapacity(64)
    for b in digest {
        out.append(hexTable[Int(b >> 4)])
        out.append(hexTable[Int(b & 0x0f)])
    }
    return String(decoding: out, as: UTF8.self)
}

func isJPEGHeader(_ data: Data) -> Bool {
    data.count >= 3 && data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF
}

func stripAlphaIfNeeded(_ cgImage: CGImage) -> CGImage {
    switch cgImage.alphaInfo {
    case .none, .noneSkipFirst, .noneSkipLast:
        return cgImage
    default:
        let w = cgImage.width
        let h = cgImage.height
        let cs = (cgImage.colorSpace?.model == .rgb ? cgImage.colorSpace : nil)
            ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: bitmapInfo
        ) else {
            return cgImage
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? cgImage
    }
}

func encodeHEIC(_ cgImage: CGImage, quality: CGFloat, stripAlpha: Bool) -> Data? {
    let prepared = stripAlpha ? stripAlphaIfNeeded(cgImage) : cgImage
    let mutable = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(mutable, UTType.heic.identifier as CFString, 1, nil) else {
        return nil
    }
    let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
    CGImageDestinationAddImage(dest, prepared, opts as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return mutable as Data
}

private func makeThumbnail(from data: Data, maxPixels: Int, requireLargerThanSourceCheck: Bool = false) -> CGImage? {
    let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
    guard let source = CGImageSourceCreateWithData(data as CFData, srcOpts as CFDictionary) else {
        return nil
    }
    var limit = maxPixels
    if requireLargerThanSourceCheck {
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let naturalMax = max(w, h)
        if naturalMax <= maxPixels && data.count <= 300 * 1024 {
            return nil
        }
        if naturalMax > 0 { limit = min(maxPixels, naturalMax) }
    }
    let thumbOpts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCache: false,
        kCGImageSourceThumbnailMaxPixelSize: limit,
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary)
}

func encodeDownsampledHEIC(from originalData: Data, maxPixels: Int, quality: CGFloat) -> Data? {
    autoreleasepool {
        guard let cgImg = makeThumbnail(from: originalData, maxPixels: maxPixels, requireLargerThanSourceCheck: true),
              let heic = encodeHEIC(cgImg, quality: quality, stripAlpha: false),
              heic.count * 10 < originalData.count * 8 else {
            return nil
        }
        return heic
    }
}

func encodeThumbHEIC(from data: Data, quality: CGFloat) -> Data? {
    autoreleasepool {
        guard let cgImg = makeThumbnail(from: data, maxPixels: 320) else {
            return nil
        }
        return encodeHEIC(cgImg, quality: quality, stripAlpha: true)
    }
}

// MARK: - HTTP Client

final class BackfillClient: @unchecked Sendable {
    let config: Config
    let session: URLSession

    init(config: Config) {
        self.config = config
        let sc = URLSessionConfiguration.ephemeral
        sc.httpMaximumConnectionsPerHost = max(12, config.concurrency * 2)
        sc.timeoutIntervalForRequest = 120
        sc.timeoutIntervalForResource = 600
        self.session = URLSession(configuration: sc)
    }

    private func makeAPIRequest(url: URL, method: String = "GET", jsonBody: Data? = nil) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        if let jsonBody {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = jsonBody
        }
        req.assumesHTTP3Capable = true
        return req
    }

    private func send(_ req: URLRequest, context: String, allow404: Bool = false) async throws -> (Data, Int) {
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if (200...299).contains(code) || (allow404 && code == 404) {
            return (data, code)
        }
        let body = String(data: data, encoding: .utf8) ?? ""
        throw NSError(domain: "Backfill", code: code, userInfo: [NSLocalizedDescriptionKey: "\(context) HTTP \(code): \(body)"])
    }

    func fetchAllItems() async throws -> [CloudItem] {
        var all: [CloudItem] = []
        var cursor: String?
        while true {
            var comps = URLComponents(string: "\(config.baseURL)/v1/items")!
            var query = [
                URLQueryItem(name: "app", value: config.app),
                URLQueryItem(name: "limit", value: "500"),
            ]
            if let cursor, !cursor.isEmpty {
                query.append(URLQueryItem(name: "cursor", value: cursor))
            }
            comps.queryItems = query

            let (data, _) = try await send(makeAPIRequest(url: comps.url!), context: "GET /v1/items")
            let page = try JSONDecoder().decode(ItemsPage.self, from: data)
            all.append(contentsOf: page.items)
            guard let next = page.nextCursor, !next.isEmpty else { break }
            cursor = next
        }
        return all
    }

    func downloadBlob(sha256: String) async throws -> Data {
        let directURL = URL(string: "\(config.baseURL)/blobs/\(sha256)")!
        let (data, code) = try await send(makeAPIRequest(url: directURL), context: "GET /blobs/\(sha256)", allow404: true)
        if code == 200 { return data }

        // Fallback to /v1/orderup/{sha} for cold Drive-only blobs.
        let orderURL = URL(string: "\(config.baseURL)/v1/orderup/\(sha256)")!
        let (oData, _) = try await send(makeAPIRequest(url: orderURL), context: "orderup \(sha256)")
        let order = try JSONDecoder().decode(OrderResponse.self, from: oData)

        var dlReq = URLRequest(url: URL(string: order.downloadURL)!)
        for (k, v) in order.headers ?? [:] {
            dlReq.setValue(v, forHTTPHeaderField: k)
        }
        if order.downloadURL.hasPrefix(config.baseURL) {
            dlReq.assumesHTTP3Capable = true
        }
        let (fbData, _) = try await send(dlReq, context: "fallback download \(sha256)")
        return fbData
    }

    func uploadBlobs(_ blobs: [(sha: String, data: Data, contentType: String)]) async throws -> [BlobCommitReq] {
        guard !blobs.isEmpty else { return [] }
        let body = try JSONEncoder().encode(["blobs": blobs.map { MealPassReq(sha256: $0.sha, sizeBytes: Int64($0.data.count), contentType: $0.contentType) }])
        let mpURL = URL(string: "\(config.baseURL)/v1/mealpass/batch")!
        let (mpData, _) = try await send(makeAPIRequest(url: mpURL, method: "POST", jsonBody: body), context: "mealpass/batch")
        let decoded = try JSONDecoder().decode(BatchMealPassResp.self, from: mpData)

        var commits: [BlobCommitReq] = []
        commits.reserveCapacity(blobs.count)
        for item in blobs {
            guard let pass = decoded.passes[item.sha] else {
                throw NSError(domain: "Backfill", code: 500, userInfo: [NSLocalizedDescriptionKey: "missing mealpass for \(item.sha)"])
            }
            if let existing = pass.existing {
                commits.append(BlobCommitReq(sha256: item.sha, remoteID: existing.id, sizeBytes: Int64(item.data.count)))
                continue
            }
            guard let uploadURL = pass.uploadURL, let url = URL(string: uploadURL) else {
                throw NSError(domain: "Backfill", code: 500, userInfo: [NSLocalizedDescriptionKey: "missing upload_url for \(item.sha)"])
            }
            var put = URLRequest(url: url)
            put.httpMethod = "PUT"
            put.setValue(item.contentType, forHTTPHeaderField: "Content-Type")
            put.setValue("\(item.data.count)", forHTTPHeaderField: "Content-Length")
            if uploadURL.hasPrefix(config.baseURL) {
                put.assumesHTTP3Capable = true
            }
            let (uData, uResp) = try await session.upload(for: put, from: item.data)
            guard let uHTTP = uResp as? HTTPURLResponse, (200...299).contains(uHTTP.statusCode) else {
                let msg = String(data: uData, encoding: .utf8) ?? ""
                throw NSError(domain: "Backfill", code: 500, userInfo: [NSLocalizedDescriptionKey: "PUT \(item.sha) failed: \(msg)"])
            }
            let remoteID: String
            if pass.provider == "meatblob" {
                remoteID = item.sha
            } else if let obj = try? JSONSerialization.jsonObject(with: uData) as? [String: Any],
                      let fid = obj["id"] as? String {
                remoteID = fid
            } else {
                remoteID = item.sha
            }
            commits.append(BlobCommitReq(sha256: item.sha, remoteID: remoteID, sizeBytes: Int64(item.data.count)))
        }
        return commits
    }

    func commitMediaTiers(updates: [TierUpdateReq], blobs: [BlobCommitReq]) async throws {
        guard !updates.isEmpty else { return }
        let body = try JSONEncoder().encode(UpdateTiersBody(updates: updates, blobs: blobs))
        let url = URL(string: "\(config.baseURL)/v1/items/media-tiers")!
        _ = try await send(makeAPIRequest(url: url, method: "POST", jsonBody: body), context: "POST /v1/items/media-tiers")
    }
}

// MARK: - Main Runner

actor CommitQueue {
    private let client: BackfillClient
    private let dryRun: Bool
    private var updates: [TierUpdateReq] = []
    private var blobsBySHA: [String: BlobCommitReq] = [:]

    init(client: BackfillClient, dryRun: Bool) {
        self.client = client
        self.dryRun = dryRun
    }

    func enqueue(update: TierUpdateReq, blobs: [BlobCommitReq]) async throws {
        if dryRun { return }
        updates.append(update)
        for b in blobs {
            blobsBySHA[b.sha256] = b
        }
        if updates.count >= 25 {
            try await flush()
        }
    }

    func flush() async throws {
        if dryRun || updates.isEmpty { return }
        let batchUpdates = updates
        let batchBlobs = Array(blobsBySHA.values)
        updates.removeAll(keepingCapacity: true)
        blobsBySHA.removeAll(keepingCapacity: true)
        try await client.commitMediaTiers(updates: batchUpdates, blobs: batchBlobs)
    }
}

@main
struct MeatBackfill {
    static func main() async {
        let cfg = Config.parse()
        let client = BackfillClient(config: cfg)

        print("Fetching item catalog from \(cfg.baseURL)...")
        let allItems: [CloudItem]
        do {
            allItems = try await client.fetchAllItems()
        } catch {
            fputs("Error fetching items: \(error.localizedDescription)\n", stderr)
            exit(1)
        }

        let candidatesAll = allItems.filter { it in
            if it.kind == "photo" && (cfg.force || (it.downsampledSHA256 ?? "").isEmpty) {
                if let dims = it.parsedDimensions, max(dims.width, dims.height) <= cfg.maxPixels, it.sizeBytes <= 300 * 1024 {
                    return cfg.reencodeThumbs
                }
                return true
            }
            return cfg.reencodeThumbs && !(it.thumbSHA256 ?? "").isEmpty
        }
        let candidates = cfg.limit > 0 ? Array(candidatesAll.prefix(cfg.limit)) : candidatesAll

        print("Found \(allItems.count) total items; \(candidates.count) candidate(s) to check (maxDim=\(cfg.maxPixels), quality=\(cfg.downsampledQuality), force=\(cfg.force), concurrency=\(cfg.concurrency), dryRun=\(cfg.dryRun), reencodeThumbs=\(cfg.reencodeThumbs)).")
        if candidates.isEmpty {
            print("Nothing to backfill.")
            return
        }

        let commitQueue = CommitQueue(client: client, dryRun: cfg.dryRun)
        var done = 0
        var updatedCount = 0
        var skippedCount = 0
        var errorCount = 0
        var origBytesTotal: Int64 = 0
        var newBytesTotal: Int64 = 0
        let t0 = Date()

        await withTaskGroup(of: (Int64, Int64, Bool, Bool).self) { group in
            var nextIdx = 0
            func enqueueNext() {
                guard nextIdx < candidates.count else { return }
                let item = candidates[nextIdx]
                nextIdx += 1
                group.addTask {
                    do {
                        var toUpload: [(sha: String, data: Data, contentType: String)] = []
                        var newDownSHA: String?
                        var newThumbSHA: String?
                        var origMeasured: Int64 = 0
                        var newMeasured: Int64 = 0

                        if item.kind == "photo" && (cfg.force || (item.downsampledSHA256 ?? "").isEmpty) {
                            let needOrigDownload: Bool
                            if let dims = item.parsedDimensions, max(dims.width, dims.height) <= cfg.maxPixels, item.sizeBytes <= 300 * 1024 {
                                needOrigDownload = false
                            } else {
                                needOrigDownload = true
                            }
                            if needOrigDownload {
                                let origData = try await client.downloadBlob(sha256: item.blobSHA256)
                                if let heic = encodeDownsampledHEIC(from: origData, maxPixels: cfg.maxPixels, quality: cfg.downsampledQuality) {
                                    let sha = sha256Hex(heic)
                                    if sha != (item.downsampledSHA256 ?? "") {
                                        newDownSHA = sha
                                        toUpload.append((sha, heic, "image/heic"))
                                        origMeasured += Int64(origData.count)
                                        newMeasured += Int64(heic.count)
                                    }
                                }
                            }
                        }

                        if cfg.reencodeThumbs, let existingThumbSHA = item.thumbSHA256, !existingThumbSHA.isEmpty {
                            let oldThumb = try await client.downloadBlob(sha256: existingThumbSHA)
                            if isJPEGHeader(oldThumb),
                               let heicThumb = encodeThumbHEIC(from: oldThumb, quality: cfg.thumbQuality),
                               heicThumb.count < oldThumb.count {
                                let sha = sha256Hex(heicThumb)
                                newThumbSHA = sha
                                toUpload.append((sha, heicThumb, "image/heic"))
                                origMeasured += Int64(oldThumb.count)
                                newMeasured += Int64(heicThumb.count)
                            }
                        }

                        guard newDownSHA != nil || newThumbSHA != nil else {
                            return (0, 0, false, false)
                        }

                        if !cfg.dryRun {
                            let commits = try await client.uploadBlobs(toUpload)
                            try await commitQueue.enqueue(
                                update: TierUpdateReq(id: item.id, thumbSHA256: newThumbSHA, downsampledSHA256: newDownSHA),
                                blobs: commits
                            )
                        }
                        return (origMeasured, newMeasured, true, false)
                    } catch {
                        fputs("Error on \(item.name) (\(item.id)): \(error.localizedDescription)\n", stderr)
                        return (0, 0, false, true)
                    }
                }
            }

            for _ in 0..<min(cfg.concurrency, candidates.count) { enqueueNext() }
            for await (origB, newB, didUpdate, didErr) in group {
                done += 1
                if didErr {
                    errorCount += 1
                } else if didUpdate {
                    updatedCount += 1
                    origBytesTotal += origB
                    newBytesTotal += newB
                } else {
                    skippedCount += 1
                }
                if done % 25 == 0 || done == candidates.count {
                    let dt = max(0.1, Date().timeIntervalSince(t0))
                    let pct = origBytesTotal > 0 ? Int((1.0 - Double(newBytesTotal) / Double(origBytesTotal)) * 100.0) : 0
                    let origMB = Double(origBytesTotal) / 1e6
                    let newMB = Double(newBytesTotal) / 1e6
                    print(String(format: "[%d/%d] updated=%d skipped=%d err=%d | %.1f MB -> %.1f MB (%d%% smaller) | %.1f items/s",
                                 done, candidates.count, updatedCount, skippedCount, errorCount, origMB, newMB, pct, Double(done) / dt))
                }
                enqueueNext()
            }
        }

        do {
            try await commitQueue.flush()
        } catch {
            fputs("Error committing final batch: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
        print("Done in \(String(format: "%.1fs", Date().timeIntervalSince(t0))): updated=\(updatedCount), skipped=\(skippedCount), errors=\(errorCount)")
    }
}
