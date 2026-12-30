import Foundation
import UniformTypeIdentifiers
import UIKit
import CoreLocation
import Photos
import SwiftUI

struct PreparedPhoto: Sendable {
    let filename: String
    let mimeType: String
    let originalData: Data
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
    let metadataJSON: String
}

struct PreparedVideo: Sendable {
    let filename: String
    let mimeType: String
    let fileExtension: String
    let fileURL: URL
    let sizeBytes: Int64
    let originalSHA256: String
    let thumbData: Data
    let thumbSHA256: String
    let thumbMimeType: String
    let width: Int
    let height: Int
    let duration: Double
    let fps: Double?
    let sortTime: String
    let metadataJSON: String
}

/// Zero-RAM PhotosPicker file importer for videos (copies/links to a temp URL instead of loading Data in memory).
struct VideoFileTransferable: Transferable, Sendable {
    let fileURL: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension.lowercased()
            let dst = FileManager.default.temporaryDirectory
                .appendingPathComponent("barely-video-pick-\(UUID().uuidString).\(ext)")
            try FileManager.default.copyItem(at: received.file, to: dst)
            return VideoFileTransferable(fileURL: dst)
        }
    }
}
