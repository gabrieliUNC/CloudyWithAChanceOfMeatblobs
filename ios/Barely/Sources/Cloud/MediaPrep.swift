import AVFoundation
import BackgroundTasks
import CoreLocation
import CoreTransferable
import CryptoKit
import Foundation
import ImageIO
import Network
import Observation
import Photos
import UIKit
import UniformTypeIdentifiers

/// Async concurrency limiter so upload workers never decode too many photos or stream too many videos concurrently.
actor DecodeLimiter {
    static let foreground = DecodeLimiter(maxConcurrent: 2)
    static let background = DecodeLimiter(maxConcurrent: 1)
    static let videoForeground = DecodeLimiter(maxConcurrent: 2) // max 2 video temp files on disk (pipelined)
    static let videoPrep = DecodeLimiter(maxConcurrent: 1)       // 1 video pulling from Photos/remuxing at a time
    static let videoUpload = DecodeLimiter(maxConcurrent: 1)     // 1 video uploading at 100% uplink bandwidth
    static let videoBackground = DecodeLimiter(maxConcurrent: 1)

    private let maxConcurrent: Int
    private var active = 0
    private var waiters: [(UUID, CheckedContinuation<Void, Error>)] = []

    init(maxConcurrent: Int) {
        self.maxConcurrent = maxConcurrent
    }

    func withAsyncPermit<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        try Task.checkCancellation()
        return try await work()
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        if active < maxConcurrent {
            active += 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                } else if active < maxConcurrent {
                    active += 1
                    cont.resume()
                } else {
                    waiters.append((id, cont))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        if let idx = waiters.firstIndex(where: { $0.0 == id }) {
            let (_, cont) = waiters.remove(at: idx)
            cont.resume(throwing: CancellationError())
        }
    }

    private func release() {
        if !waiters.isEmpty {
            let (_, next) = waiters.removeFirst()
            next.resume()
        } else {
            active = max(0, active - 1)
        }
    }
}

enum MediaPrep {
    enum PrepError: LocalizedError {
        case unreadableImage
        case thumbnailFailed

        var errorDescription: String? {
            switch self {
            case .unreadableImage: return "Could not decode image data"
            case .thumbnailFailed: return "Could not render 320px thumbnail"
            }
        }
    }

    private struct SyncPrepOutput: Sendable {
        let filename: String
        let mimeType: String
        let originalSHA256: String
        let thumbData: Data
        let thumbSHA256: String
        let thumbMimeType: String
        let downsampledData: Data?
        let downsampledSHA256: String?
        let downsampledMimeType: String?
        let width: Int
        let height: Int
        let sortTime: String
        let camera: String?
        let coord: (lat: Double, lon: Double)?
    }

    /// Extracts EXIF/dimensions/GPS location, renders an EXIF-oriented 320px HEIC thumbnail (with JPEG fallback)
    /// and an 1800px HEIC viewer tier when it saves bandwidth, and hashes blobs on-device.
    static func prepare(
        data: Data,
        suggestedFilename: String? = nil,
        contentType: UTType? = nil,
        fallbackDate: Date? = nil,
        fallbackLocation: CLLocation? = nil,
        isBackground: Bool = false
    ) async throws -> PreparedPhoto {
        let limiter = isBackground ? DecodeLimiter.background : DecodeLimiter.foreground
        let out = try await limiter.withAsyncPermit {
            try autoreleasepool {
                try prepareSync(
                    data: data,
                    suggestedFilename: suggestedFilename,
                    contentType: contentType,
                    fallbackDate: fallbackDate,
                    fallbackLocation: fallbackLocation
                )
            }
        }

        var meta: [String: Any] = ["width": out.width, "height": out.height]
        if let camera = out.camera {
            meta["camera"] = camera
        }
        if let coord = out.coord {
            meta["lat"] = coord.lat
            meta["lon"] = coord.lon
            if let place = await GeocodeCache.shared.lookup(lat: coord.lat, lon: coord.lon) {
                meta["location"] = place
            }
        }
        let metaBytes = (try? JSONSerialization.data(withJSONObject: meta, options: [.sortedKeys])) ?? Data("{}".utf8)
        let metaJSON = String(data: metaBytes, encoding: .utf8) ?? "{}"

        return PreparedPhoto(
            filename: out.filename,
            mimeType: out.mimeType,
            originalData: data,
            originalSHA256: out.originalSHA256,
            thumbData: out.thumbData,
            thumbSHA256: out.thumbSHA256,
            thumbMimeType: out.thumbMimeType,
            downsampledData: out.downsampledData,
            downsampledSHA256: out.downsampledSHA256,
            downsampledMimeType: out.downsampledMimeType,
            width: out.width,
            height: out.height,
            sortTime: out.sortTime,
            metadataJSON: metaJSON
        )
    }

    private static func diskFileSize(at url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// Extracts metadata, generates a 320px HEIC poster thumbnail (with JPEG fallback), losslessly moves tail `moov` atoms to front
    /// for 1-RTT HTTP streaming, and streams SHA-256 in 1 MB chunks (~1 MB peak RAM).
    static func prepareVideo(
        fileURL: URL,
        suggestedFilename: String? = nil,
        contentType: UTType? = nil,
        fallbackDate: Date? = nil,
        fallbackLocation: CLLocation? = nil
    ) async throws -> PreparedVideo {
        let initialSize = diskFileSize(at: fileURL)
        guard initialSize > 0 else { throw PrepError.unreadableImage }

        let asset = AVURLAsset(url: fileURL)
        let durationCM = (try? await asset.load(.duration)) ?? .zero
        let durationSec = durationCM.isNumeric && durationCM.seconds.isFinite ? max(0, durationCM.seconds) : 0

        var width = 0
        var height = 0
        var fps: Double?
        if let track = try? await asset.loadTracks(withMediaType: .video).first {
            let natural = (try? await track.load(.naturalSize)) ?? .zero
            let transform = (try? await track.load(.preferredTransform)) ?? .identity
            let rect = CGRect(origin: .zero, size: natural).applying(transform)
            width = Int(abs(rect.width).rounded())
            height = Int(abs(rect.height).rounded())
            if let rate = try? await track.load(.nominalFrameRate), rate > 0 {
                fps = Double((rate * 10).rounded() / 10)
            }
        }

        // Generate orientation-corrected 320px poster HEIC (or JPEG fallback) directly via AVAssetImageGenerator.
        let thumb = try await generateVideoPosterThumb(asset: asset, duration: durationSec)
        let thumbData = thumb.data
        let thumbSHA = sha256Hex(thumbData)

        var creationDate = fallbackDate
        if creationDate == nil, let metaDate = try? await asset.load(.creationDate) {
            creationDate = try? await metaDate.load(.dateValue)
        }
        let sortDate = creationDate ?? Date()
        let sortTime = RFC3339Date.format(sortDate)

        var coord: (lat: Double, lon: Double)?
        if let loc = fallbackLocation {
            coord = (loc.coordinate.latitude, loc.coordinate.longitude)
        } else if let commonMeta = try? await asset.load(.commonMetadata),
                  let locItem = commonMeta.first(where: { $0.commonKey == .commonKeyLocation }),
                  let iso6709 = try? await locItem.load(.stringValue) {
            coord = parseISO6709(iso6709)
        }

        let prepStart = Date()
        // Lossless passthrough fast-start remux (moov before mdat) so AVPlayer streams in 1 HTTP round trip.
        let fastStartT0 = Date()
        await optimizeFastStartInPlaceIfNeeded(fileURL: fileURL)
        let fastStartMs = Int(Date().timeIntervalSince(fastStartT0) * 1000)

        let sizeBytes = diskFileSize(at: fileURL)
        guard sizeBytes > 0 else { throw PrepError.unreadableImage }

        // Stream SHA-256 in 1 MB chunks off-actor (never loads multi-hundred-MB video into RAM).
        let shaT0 = Date()
        let fileSHA: String = try await Task.detached(priority: .utility) {
            try sha256Hex(fileURL: fileURL)
        }.value
        let shaMs = Int(Date().timeIntervalSince(shaT0) * 1000)
        print(String(format: "[Barely Video Prep] %.1f MB (fastStart: %dms, sha256: %dms, total: %dms)", Double(sizeBytes) / 1e6, fastStartMs, shaMs, Int(Date().timeIntervalSince(prepStart) * 1000)))

        let detectedType: UTType
        if let contentType, contentType.conforms(to: .movie) {
            detectedType = contentType
        } else {
            let ext = fileURL.pathExtension.lowercased()
            if ext == "mp4" {
                detectedType = .mpeg4Movie
            } else if ext == "m4v" {
                detectedType = .appleProtectedMPEG4Video
            } else {
                detectedType = .quickTimeMovie
            }
        }
        let mime = detectedType.preferredMIMEType ?? (fileURL.pathExtension.lowercased() == "mp4" ? "video/mp4" : "video/quicktime")
        let ext = detectedType.preferredFilenameExtension ?? (fileURL.pathExtension.isEmpty ? "mov" : fileURL.pathExtension.lowercased())
        let filename = suggestedFilename ?? "VID_\(Int(sortDate.timeIntervalSince1970)).\(ext.uppercased())"

        var meta: [String: Any] = [
            "width": width,
            "height": height,
            "duration": (durationSec * 100).rounded() / 100,
        ]
        if let fps {
            meta["fps"] = fps
        }
        if let coord {
            meta["lat"] = coord.lat
            meta["lon"] = coord.lon
            if let place = await GeocodeCache.shared.lookup(lat: coord.lat, lon: coord.lon) {
                meta["location"] = place
            }
        }
        let metaBytes = (try? JSONSerialization.data(withJSONObject: meta, options: [.sortedKeys])) ?? Data("{}".utf8)
        let metaJSON = String(data: metaBytes, encoding: .utf8) ?? "{}"

        return PreparedVideo(
            filename: filename,
            mimeType: mime,
            fileExtension: ext.lowercased(),
            fileURL: fileURL,
            sizeBytes: sizeBytes,
            originalSHA256: fileSHA,
            thumbData: thumbData,
            thumbSHA256: thumbSHA,
            thumbMimeType: thumb.mimeType,
            width: width,
            height: height,
            duration: durationSec,
            fps: fps,
            sortTime: sortTime,
            metadataJSON: metaJSON
        )
    }

    private static func generateVideoPosterThumb(asset: AVURLAsset, duration: Double) async throws -> (data: Data, mimeType: String) {
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 320, height: 320)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)

        let seekSec = duration > 1.0 ? min(0.5, duration * 0.1) : 0
        let times = seekSec > 0
            ? [CMTime(seconds: seekSec, preferredTimescale: 600), .zero]
            : [.zero]

        for t in times {
            if let (cgImg, _) = try? await gen.image(at: t),
               let encoded = encodeThumbnail(cgImg) {
                return encoded
            }
        }
        throw PrepError.thumbnailFailed
    }

    /// Scans top-level QuickTime/MP4 atoms in ~0.05 ms to check whether `moov` already precedes `mdat`.
    private static func isAlreadyFastStart(fileURL: URL) -> Bool {
        guard let fh = try? FileHandle(forReadingFrom: fileURL) else { return true }
        defer { try? fh.close() }

        var offset: UInt64 = 0
        for _ in 0..<24 {
            guard (try? fh.seek(toOffset: offset)) != nil,
                  let header = try? fh.read(upToCount: 8),
                  header.count == 8 else {
                return true
            }
            let size32 = UInt64(header[0]) << 24 | UInt64(header[1]) << 16 | UInt64(header[2]) << 8 | UInt64(header[3])
            let type = String(decoding: header[4..<8], as: UTF8.self)
            if type == "moov" { return true }
            if type == "mdat" { return false }

            let atomSize: UInt64
            if size32 == 1 {
                guard let extBytes = try? fh.read(upToCount: 8), extBytes.count == 8 else { return true }
                atomSize = extBytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                if atomSize < 16 { return true }
            } else if size32 == 0 {
                return true
            } else if size32 < 8 {
                return true
            } else {
                atomSize = size32
            }
            offset &+= atomSize
        }
        return true
    }

    /// Losslessly remuxes tail-`moov` videos via AVAssetExportPresetPassthrough so HTTP Range streaming
    /// starts in 1 round trip instead of 4–5. Skips files already fast-start and falls back safely on any error.
    private static func optimizeFastStartInPlaceIfNeeded(fileURL: URL) async {
        let alreadyFast: Bool = await Task.detached(priority: .utility) {
            isAlreadyFastStart(fileURL: fileURL)
        }.value
        guard !alreadyFast, !Task.isCancelled else { return }

        let asset = AVURLAsset(url: fileURL)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            return
        }
        let ext = fileURL.pathExtension.lowercased()
        let desiredType: AVFileType = (ext == "mp4") ? .mp4 : (ext == "m4v" ? .m4v : .mov)
        let compatible = await session.compatibleFileTypes
        guard compatible.contains(desiredType) else { return }

        session.shouldOptimizeForNetworkUse = true
        let tempOut = FileManager.default.temporaryDirectory
            .appendingPathComponent("barely-video-faststart-\(UUID().uuidString).\(ext.isEmpty ? "mov" : ext)")
        defer { try? FileManager.default.removeItem(at: tempOut) }

        do {
            try await session.export(to: tempOut, as: desiredType)
            guard !Task.isCancelled else { return }
            let outSize = diskFileSize(at: tempOut)
            guard outSize > 0 else { return }
            let fm = FileManager.default
            try fm.removeItem(at: fileURL)
            try fm.moveItem(at: tempOut, to: fileURL)
        } catch {
            // Preserve original untouched video file if passthrough remux isn't supported for this track.
        }
    }

    /// Parses Apple QuickTime ISO-6709 location strings like "+35.9132-079.0558+145.000/".
    private static func parseISO6709(_ raw: String) -> (lat: Double, lon: Double)? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        var signs: [String.Index] = []
        for idx in s.indices {
            if s[idx] == "+" || s[idx] == "-" {
                signs.append(idx)
            }
        }
        guard signs.count >= 2 else { return nil }
        let latStr = String(s[signs[0]..<signs[1]])
        let lonEnd = signs.count >= 3 ? signs[2] : (s.firstIndex(of: "/") ?? s.endIndex)
        let lonStr = String(s[signs[1]..<lonEnd])
        guard let lat = Double(latStr), let lon = Double(lonStr) else { return nil }
        return (lat, lon)
    }

    private static func prepareSync(
        data: Data,
        suggestedFilename: String?,
        contentType: UTType?,
        fallbackDate: Date?,
        fallbackLocation: CLLocation?
    ) throws -> SyncPrepOutput {
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOpts as CFDictionary) else {
            throw PrepError.unreadableImage
        }

        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let rawW = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        let rawH = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
        let swapped = orientation >= 5 && orientation <= 8
        let width = swapped ? rawH : rawW
        let height = swapped ? rawW : rawH

        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any] ?? [:]

        // Prefer PHAsset UTC creationDate when available (accurate across timezones); otherwise parse EXIF with OffsetTimeOriginal.
        let sortDate = fallbackDate
            ?? parseExifDate(
                exif[kCGImagePropertyExifDateTimeOriginal] as? String,
                offset: exif[kCGImagePropertyExifOffsetTimeOriginal] as? String
            )
            ?? parseExifDate(tiff[kCGImagePropertyTIFFDateTime] as? String, offset: nil)
            ?? Date()
        let sortTime = RFC3339Date.format(sortDate)

        let naturalMax = max(width, height)
        // Generate 320px EXIF-oriented HEIC thumbnail (with JPEG fallback) directly via ImageIO.
        guard let cgThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, makeThumbnailOptions(maxPixels: naturalMax, limit: 320) as CFDictionary),
              let encodedThumb = encodeThumbnail(cgThumb) else {
            throw PrepError.thumbnailFailed
        }

        // Generate an 1800px HEIC viewer copy for photos >1800px or >300 KB when it saves >=20% wire bytes.
        var downsampledData: Data?
        var downsampledSHA: String?
        var downsampledMime: String?
        if naturalMax > 1800 || data.count > 300 * 1024 {
            if let cgView = CGImageSourceCreateThumbnailAtIndex(source, 0, makeThumbnailOptions(maxPixels: naturalMax, limit: 1800) as CFDictionary),
               let heic = encodeImage(cgView, type: .heic, quality: 0.72, stripAlpha: false),
               heic.count * 10 < data.count * 8 {
                downsampledData = heic
                downsampledSHA = sha256Hex(heic)
                downsampledMime = UTType.heic.preferredMIMEType ?? "image/heic"
            }
        }

        let detectedType = contentType
            ?? (CGImageSourceGetType(source).flatMap { UTType($0 as String) })
            ?? .jpeg
        let mime = detectedType.preferredMIMEType ?? "image/jpeg"
        let ext = detectedType.preferredFilenameExtension ?? "jpg"
        let filename = suggestedFilename ?? "IMG_\(Int(sortDate.timeIntervalSince1970)).\(ext.uppercased())"
        let camera = (tiff[kCGImagePropertyTIFFModel] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let coord = parseGPS(gps) ?? fallbackLocation.map { ($0.coordinate.latitude, $0.coordinate.longitude) }

        return SyncPrepOutput(
            filename: filename,
            mimeType: mime,
            originalSHA256: sha256Hex(data),
            thumbData: encodedThumb.data,
            thumbSHA256: sha256Hex(encodedThumb.data),
            thumbMimeType: encodedThumb.mimeType,
            downsampledData: downsampledData,
            downsampledSHA256: downsampledSHA,
            downsampledMimeType: downsampledMime,
            width: width,
            height: height,
            sortTime: sortTime,
            camera: camera,
            coord: coord
        )
    }

    private static func encodeThumbnail(_ cgImage: CGImage) -> (data: Data, mimeType: String)? {
        if let heic = encodeImage(cgImage, type: .heic, quality: 0.72, stripAlpha: true) {
            return (heic, UTType.heic.preferredMIMEType ?? "image/heic")
        }
        if let jpeg = encodeImage(cgImage, type: .jpeg, quality: 0.78, stripAlpha: true) {
            return (jpeg, UTType.jpeg.preferredMIMEType ?? "image/jpeg")
        }
        return nil
    }

    private static func encodeImage(_ cgImage: CGImage, type: UTType, quality: CGFloat, stripAlpha: Bool = true) -> Data? {
        let prepared = stripAlpha ? stripAlphaIfNeeded(cgImage) : cgImage
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, type.identifier as CFString, 1, nil) else {
            return nil
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, prepared, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutable as Data
    }

    /// JPEG does not support alpha; strip alpha-bearing CGImages (e.g. AVAssetImageGenerator video frames
    /// or PNG screenshots) into an opaque BGRX8 bitmap so ImageIO never logs qwriteImageAtIndex warnings.
    private static func stripAlphaIfNeeded(_ cgImage: CGImage) -> CGImage {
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
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: cs,
                bitmapInfo: bitmapInfo
            ) else {
                return cgImage
            }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return ctx.makeImage() ?? cgImage
        }
    }

    private static func makeThumbnailOptions(maxPixels naturalMax: Int, limit: Int) -> [CFString: Any] {
        [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: false,
            kCGImageSourceThumbnailMaxPixelSize: naturalMax > 0 ? min(limit, naturalMax) : limit,
        ]
    }

    private static let hexTable: [UInt8] = Array("0123456789abcdef".utf8)

    private static func hexDigest(_ digest: some Sequence<UInt8>) -> String {
        var out = [UInt8]()
        out.reserveCapacity(64)
        for byte in digest {
            out.append(hexTable[Int(byte >> 4)])
            out.append(hexTable[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func sha256Hex(_ data: Data) -> String {
        hexDigest(SHA256.hash(data: data))
    }

    /// Streams SHA-256 from disk in 1 MB chunks so multi-GB videos hash with ~1 MB peak RAM.
    static func sha256Hex(fileURL: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: fileURL)
        defer { try? fh.close() }
        var hasher = SHA256()
        let chunkSize = 1024 * 1024
        while true {
            try Task.checkCancellation()
            let done: Bool = try autoreleasepool {
                guard let chunk = try fh.read(upToCount: chunkSize), !chunk.isEmpty else {
                    return true
                }
                hasher.update(data: chunk)
                return false
            }
            if done { break }
        }
        return hexDigest(hasher.finalize())
    }

    private static let exifDateLock = NSLock()
    private static let exifDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return df
    }()

    private static func parseExifDate(_ raw: String?, offset: String?) -> Date? {
        guard let raw else { return nil }
        exifDateLock.lock()
        defer { exifDateLock.unlock() }
        if let offset, let tz = parseTimeZoneOffset(offset) {
            exifDateFormatter.timeZone = tz
        } else {
            exifDateFormatter.timeZone = .current
        }
        return exifDateFormatter.date(from: raw)
    }

    private static func parseTimeZoneOffset(_ raw: String) -> TimeZone? {
        let bytes = Array(raw.trimmingCharacters(in: .whitespaces).utf8)
        guard bytes.count == 6, (bytes[0] == 43 || bytes[0] == 45), bytes[3] == 58 else { return nil }
        let sign = bytes[0] == 43 ? 1 : -1
        guard bytes[1] >= 48, bytes[1] <= 57, bytes[2] >= 48, bytes[2] <= 57,
              bytes[4] >= 48, bytes[4] <= 57, bytes[5] >= 48, bytes[5] <= 57 else { return nil }
        let h = Int(bytes[1] - 48) * 10 + Int(bytes[2] - 48)
        let m = Int(bytes[4] - 48) * 10 + Int(bytes[5] - 48)
        return TimeZone(secondsFromGMT: sign * (h * 3600 + m * 60))
    }

    private static func parseGPS(_ gps: [CFString: Any]) -> (lat: Double, lon: Double)? {
        guard var lat = gps[kCGImagePropertyGPSLatitude] as? Double,
              var lon = gps[kCGImagePropertyGPSLongitude] as? Double else { return nil }
        if (gps[kCGImagePropertyGPSLatitudeRef] as? String) == "S" { lat = -abs(lat) }
        if (gps[kCGImagePropertyGPSLongitudeRef] as? String) == "W" { lon = -abs(lon) }
        return (lat, lon)
    }
}
