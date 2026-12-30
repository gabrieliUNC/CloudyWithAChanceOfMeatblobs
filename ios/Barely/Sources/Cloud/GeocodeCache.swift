import Foundation
import CoreLocation

/// Rate-limited, debounced-disk reverse-geocode cache (~5.5 km integer grid cells, <=38 req/min,
/// 60s throttle cooldown, negative-caches empty cells, cancels cleanly on task cancellation).
actor GeocodeCache {
    static let shared = GeocodeCache()
    private static let legacyDefaultsKey = "barely_geocode_cache_v1"
    private static let maxEntries = 4000

    private let fileURL: URL
    private var cache: [String: String] = [:]
    private var loaded = false
    private var inflight: [String: Task<String?, Never>] = [:]
    private var throttleUntil: Date = .distantPast
    private var lastRequestAt: Date = .distantPast
    private var saveTask: Task<Void, Never>?

    init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        self.fileURL = caches.appendingPathComponent("barely_geocode_cache.json")
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            cache = decoded
            return
        }
        // One-time migration out of UserDefaults so cfprefsd isn't bloated.
        if let legacy = UserDefaults.standard.dictionary(forKey: Self.legacyDefaultsKey) as? [String: String] {
            cache = legacy
            UserDefaults.standard.removeObject(forKey: Self.legacyDefaultsKey)
            scheduleSave()
        }
    }

    func lookup(lat: Double, lon: Double) async -> String? {
        loadIfNeeded()
        let qLat = Int((lat * 20.0).rounded())
        let qLon = Int((lon * 20.0).rounded())
        let key = "\(qLat),\(qLon)"

        if let hit = cache[key] {
            return hit.isEmpty ? nil : hit
        }
        if let existingTask = inflight[key] {
            return await existingTask.value
        }
        if Date() < throttleUntil {
            return nil
        }

        // Smoothly pace CLGeocoder below Apple's ~50 req/min throttle ceiling (~1.6s spacing).
        let minInterval: TimeInterval = 1.6
        let elapsed = Date().timeIntervalSince(lastRequestAt)
        if elapsed < minInterval {
            let waitNs = UInt64((minInterval - elapsed) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: waitNs)
            guard !Task.isCancelled else { return nil }
        }
        lastRequestAt = Date()

        let task = Task<String?, Never> {
            await self.performReverseGeocode(lat: lat, lon: lon, key: key)
        }
        inflight[key] = task
        let result = await task.value
        inflight.removeValue(forKey: key)
        return result
    }

    private func performReverseGeocode(lat: Double, lon: Double, key: String) async -> String? {
        let loc = CLLocation(latitude: lat, longitude: lon)
        let box = GeocoderBox()
        let outcome: Result<String?, Error> = await withTaskCancellationHandler {
            do {
                let placemarks = try await box.geocoder.reverseGeocodeLocation(loc)
                guard let placemark = placemarks.first else { return .success(nil) }
                let parts = [placemark.locality, placemark.administrativeArea ?? placemark.country].compactMap { $0 }
                let label = parts.isEmpty ? (placemark.name ?? "") : parts.joined(separator: ", ")
                return .success(label.isEmpty ? nil : label)
            } catch {
                return .failure(error)
            }
        } onCancel: {
            box.geocoder.cancelGeocode()
        }

        switch outcome {
        case .success(let label):
            if let label {
                store(key: key, value: label)
                return label
            } else {
                store(key: key, value: "")
                return nil
            }
        case .failure(let err):
            let ns = err as NSError
            if ns.domain == kCLErrorDomain {
                if ns.code == CLError.Code.network.rawValue {
                    throttleUntil = Date().addingTimeInterval(60)
                } else if ns.code == CLError.Code.geocodeFoundNoResult.rawValue {
                    store(key: key, value: "")
                }
            }
            return nil
        }
    }

    private final class GeocoderBox: @unchecked Sendable {
        let geocoder = CLGeocoder()
    }

    private func store(key: String, value: String) {
        if cache.count >= Self.maxEntries {
            // Drop ~10% arbitrarily to keep cache bounded.
            for k in cache.keys.prefix(Self.maxEntries / 10) {
                cache.removeValue(forKey: k)
            }
        }
        cache[key] = value
        scheduleSave()
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self.flushNow()
        }
    }

    func flushNow() {
        saveTask?.cancel()
        saveTask = nil
        let snapshot = cache
        let url = fileURL
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }
}
