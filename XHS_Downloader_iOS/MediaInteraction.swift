import UIKit
import SwiftUI
import Photos
import AVFoundation
import Combine
import CryptoKit
import ImageIO

struct MediaViewerSelection: Identifiable {
    let id: String
    let identifiers: [String]
    let image: UIImage
}

/// Computes aspect-aware pixel targets so portrait Xiaohongshu notes (3:4,
/// 9:16, long comics) keep full retina width on 3x feed cards and remain
/// visually indistinguishable during hero zoom into the full-width reader.
enum MediaThumbnailSizing {
    static let defaultMinDisplayWidth: CGFloat = 768
    static let defaultMaxLongEdge: CGFloat = 2160

    static func targetSize(
        pixelWidth: Int,
        pixelHeight: Int,
        minDisplayWidth: CGFloat = defaultMinDisplayWidth,
        maxLongEdge: CGFloat = defaultMaxLongEdge
    ) -> CGSize {
        guard pixelWidth > 0, pixelHeight > 0 else {
            return CGSize(width: minDisplayWidth, height: maxLongEdge)
        }
        let w = CGFloat(pixelWidth)
        let h = CGFloat(pixelHeight)
        let aspect = w / h
        var outW = min(w, max(minDisplayWidth, 720))
        var outH = outW / aspect
        if aspect > 1.25 {
            let minH = min(h, 960)
            if outH < minH {
                outH = minH
                outW = outH * aspect
            }
        }
        let longest = max(outW, outH)
        if longest > maxLongEdge {
            let scale = maxLongEdge / longest
            outW *= scale
            outH *= scale
        }
        if outW > w || outH > h {
            let scale = min(w / outW, h / outH)
            outW *= scale
            outH *= scale
        }
        return CGSize(width: max(1, outW.rounded()), height: max(1, outH.rounded()))
    }

    static func maxPixelSize(
        pixelWidth: Int,
        pixelHeight: Int,
        minDisplayWidth: CGFloat = defaultMinDisplayWidth,
        maxLongEdge: CGFloat = defaultMaxLongEdge
    ) -> CGFloat {
        let size = targetSize(
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            minDisplayWidth: minDisplayWidth,
            maxLongEdge: maxLongEdge
        )
        return max(size.width, size.height)
    }

    static func isHighDynamicRange(_ image: UIImage) -> Bool {
        if image.isHighDynamicRange { return true }
        guard let cg = image.cgImage else { return false }
        if cg.bitsPerComponent > 8 { return true }
        if #available(iOS 18.0, *), cg.contentHeadroom > 1.0 { return true }
        if let space = cg.colorSpace,
           CGColorSpaceUsesITUR_2100TF(space) || CGColorSpaceUsesExtendedRange(space) {
            return true
        }
        return false
    }
}

private extension UIImage.Orientation {
    init(cgOrientation: CGImagePropertyOrientation) {
        switch cgOrientation {
        case .up: self = .up
        case .upMirrored: self = .upMirrored
        case .down: self = .down
        case .downMirrored: self = .downMirrored
        case .left: self = .left
        case .leftMirrored: self = .leftMirrored
        case .right: self = .right
        case .rightMirrored: self = .rightMirrored
        }
    }
}

/// Persistent off-main disk cache for decoded-ready retina thumbnails so cold
/// launches render the Notes feed sharply on frame 0 without waiting for
/// `PHImageManager` IPC or flashing degraded micro-thumbnails.
actor MediaDiskThumbnailCache {
    static let shared = MediaDiskThumbnailCache()
    static let defaultDirectory: URL = {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("XHSNoteThumbnails", isDirectory: true)
    }()

    let directory: URL
    private let maxBytes: Int64
    private var writesSincePrune = 0

    init(directory: URL = MediaDiskThumbnailCache.defaultDirectory, maxBytes: Int64 = 96 * 1024 * 1024) {
        self.directory = directory
        self.maxBytes = maxBytes
    }

    func image(for id: String) -> UIImage? {
        let url = fileURL(for: id)
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        let decoded: UIImage?
        if let source = CGImageSourceCreateWithData(data as CFData, nil) {
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let pixelWidth = props?[kCGImagePropertyPixelWidth] as? Int ?? 0
            let pixelHeight = props?[kCGImagePropertyPixelHeight] as? Int ?? 0
            let maxEdge = max(pixelWidth, pixelHeight)
            let orientationRaw = props?[kCGImagePropertyOrientation] as? UInt32
            if let orientationRaw, orientationRaw != CGImagePropertyOrientation.up.rawValue, maxEdge > 0 {
                let thumbOptions: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCache: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxEdge
                ]
                if let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
                    decoded = UIImage(cgImage: cg)
                } else if let cg = CGImageSourceCreateImageAtIndex(source, 0, [
                    kCGImageSourceShouldCache: true,
                    kCGImageSourceShouldCacheImmediately: true
                ] as CFDictionary) {
                    let cgOrientation = CGImagePropertyOrientation(rawValue: orientationRaw) ?? .up
                    decoded = UIImage(cgImage: cg, scale: 1, orientation: UIImage.Orientation(cgOrientation: cgOrientation))
                } else {
                    decoded = nil
                }
            } else if let cg = CGImageSourceCreateImageAtIndex(source, 0, [
                kCGImageSourceShouldCache: true,
                kCGImageSourceShouldCacheImmediately: true
            ] as CFDictionary) {
                decoded = UIImage(cgImage: cg)
            } else {
                decoded = nil
            }
        } else {
            decoded = UIImage(data: data)?.preparingForDisplay()
        }
        guard let decoded else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return decoded
    }

    func store(_ image: UIImage, for id: String, isHDR: Bool = false) {
        guard !id.isEmpty,
              image.size.width > 0,
              image.size.height > 0,
              !isHDR,
              !MediaThumbnailSizing.isHighDynamicRange(image) else {
            return
        }
        let upright = Self.normalizedUpImage(image)
        guard let data = upright.jpegData(compressionQuality: 0.88) else {
            return
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = fileURL(for: id)
        try? data.write(to: url, options: .atomic)
        writesSincePrune += 1
        if writesSincePrune >= 20 {
            writesSincePrune = 0
            pruneIfNeeded()
        }
    }

    private nonisolated static func normalizedUpImage(_ image: UIImage) -> UIImage {
        guard image.imageOrientation != .up else { return image }
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: image.size, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
    }

    func remove(identifiers: [String]) {
        for id in identifiers {
            try? FileManager.default.removeItem(at: fileURL(for: id))
        }
    }

    func removeAll() {
        try? FileManager.default.removeItem(at: directory)
        writesSincePrune = 0
    }

    func pruneIfNeeded() {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        struct Entry {
            let url: URL
            let date: Date
            let size: Int64
        }

        var entries: [Entry] = []
        var total: Int64 = 0
        for url in urls {
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            let size = Int64(values?.fileSize ?? 0)
            total += size
            entries.append(Entry(url: url, date: values?.contentModificationDate ?? .distantPast, size: size))
        }
        guard total > maxBytes else { return }
        entries.sort { $0.date < $1.date }
        let target = Int64(Double(maxBytes) * 0.8)
        for entry in entries {
            try? FileManager.default.removeItem(at: entry.url)
            total -= entry.size
            if total <= target { break }
        }
    }

    nonisolated func fileURL(for id: String) -> URL {
        let digest = SHA256.hash(data: Data(id.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("\(hex)-v2.jpg")
    }
}

/// Grid/card thumbnails only; never ObservableObject so inserts do not invalidate SwiftUI views.
@MainActor
final class MediaThumbnailCache {
    static let shared = MediaThumbnailCache()
    private let images = NSCache<NSString, UIImage>()

    private final class InFlightLoad {
        let token: UUID
        let isNetworkAccessAllowed: Bool
        let task: Task<UIImage?, Never>
        var waiters = Set<UUID>()

        init(token: UUID, isNetworkAccessAllowed: Bool, task: Task<UIImage?, Never>) {
            self.token = token
            self.isNetworkAccessAllowed = isNetworkAccessAllowed
            self.task = task
        }
    }

    private struct DecodedThumbnail: Sendable {
        let displayImage: UIImage
        let rawImage: UIImage?
        let isHDR: Bool
        let fromDisk: Bool
    }

    private var inFlightLoads: [String: InFlightLoad] = [:]

    init() {
        images.countLimit = 140
        images.totalCostLimit = 120 * 1024 * 1024
    }

    func image(for id: String) -> UIImage? {
        images.object(forKey: id as NSString)
    }

    func insert(_ image: UIImage, for id: String) {
        let pixels = image.cgImage
        let cost = (pixels?.bytesPerRow ?? Int(image.size.width * image.scale) * 4) *
            (pixels?.height ?? Int(image.size.height * image.scale))
        images.setObject(image, forKey: id as NSString, cost: max(0, cost))
    }

    /// Deduplicated off-main thumbnail pipeline: RAM -> Disk -> ArchiveMediaLoader
    /// or PHImageManager with `byPreparingForDisplay()`, inserting into RAM & Disk.
    func loadThumbnail(
        for id: String,
        targetWidth: CGFloat = MediaThumbnailSizing.defaultMinDisplayWidth,
        isNetworkAccessAllowed: Bool = true
    ) async -> UIImage? {
        guard !id.isEmpty, !id.hasPrefix("text:"), !Task.isCancelled else { return nil }
        if self === Self.shared, let preview = MediaPreviewImages.shared.image(for: id) {
            return preview
        }
        if let cached = image(for: id) {
            return cached
        }

        if let existing = inFlightLoads[id] {
            let waiterID = UUID()
            existing.waiters.insert(waiterID)
            let joined = await awaitLoad(existing, for: id, waiterID: waiterID)
            if let joined { return joined }
            guard !Task.isCancelled else { return nil }
            // If we joined a local-only prewarm that missed an iCloud asset,
            // fall through and perform a single network-enabled load.
            guard !existing.isNetworkAccessAllowed && isNetworkAccessAllowed else { return nil }
            if let cached = image(for: id) { return cached }
            if let active = inFlightLoads[id] {
                let retryWaiter = UUID()
                active.waiters.insert(retryWaiter)
                return await awaitLoad(active, for: id, waiterID: retryWaiter)
            }
        }

        let token = UUID()
        let waiterID = UUID()
        let task = Task<UIImage?, Never>(priority: .userInitiated) { [weak self] in
            let decoded = await Self.decodeThumbnailOffMain(
                id: id,
                targetWidth: targetWidth,
                isNetworkAccessAllowed: isNetworkAccessAllowed
            )
            guard let self else { return decoded?.displayImage }
            let stillActive = self.inFlightLoads[id]?.token == token
            if stillActive {
                self.inFlightLoads.removeValue(forKey: id)
            }
            guard !Task.isCancelled, stillActive, let decoded else { return nil }
            self.insert(decoded.displayImage, for: id)
            if !decoded.fromDisk, let raw = decoded.rawImage {
                let isHDR = decoded.isHDR
                Task(priority: .utility) {
                    await MediaDiskThumbnailCache.shared.store(raw, for: id, isHDR: isHDR)
                }
            }
            return decoded.displayImage
        }
        let entry = InFlightLoad(token: token, isNetworkAccessAllowed: isNetworkAccessAllowed, task: task)
        entry.waiters.insert(waiterID)
        inFlightLoads[id] = entry
        return await awaitLoad(entry, for: id, waiterID: waiterID)
    }

    private func awaitLoad(_ entry: InFlightLoad, for id: String, waiterID: UUID) async -> UIImage? {
        let task = entry.task
        let entryToken = entry.token
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self,
                      let current = self.inFlightLoads[id],
                      current.token == entryToken else { return }
                current.waiters.remove(waiterID)
                if current.waiters.isEmpty {
                    self.inFlightLoads.removeValue(forKey: id)
                    current.task.cancel()
                }
            }
        }
        if let current = inFlightLoads[id], current.token == entryToken {
            current.waiters.remove(waiterID)
        }
        return Task.isCancelled ? nil : result
    }

    private nonisolated static func decodeThumbnailOffMain(
        id: String,
        targetWidth: CGFloat,
        isNetworkAccessAllowed: Bool
    ) async -> DecodedThumbnail? {
        if let disk = await MediaDiskThumbnailCache.shared.image(for: id) {
            return DecodedThumbnail(displayImage: disk, rawImage: nil, isHDR: false, fromDisk: true)
        }
        guard !Task.isCancelled else { return nil }

        if id.hasPrefix("file:") {
            guard let raw = try? await ArchiveMediaLoader.shared.image(identifier: id, thumbnail: true),
                  !Task.isCancelled else {
                return nil
            }
            let isHDR = MediaThumbnailSizing.isHighDynamicRange(raw)
            let prepared = await raw.byPreparingForDisplay() ?? raw
            return DecodedThumbnail(displayImage: prepared, rawImage: raw, isHDR: isHDR, fromDisk: false)
        }

        let detached = Task.detached(priority: .userInitiated) { () -> DecodedThumbnail? in
            guard !Task.isCancelled else { return nil }
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            guard status == .authorized || status == .limited,
                  let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
                return nil
            }
            let targetSize = MediaThumbnailSizing.targetSize(
                pixelWidth: asset.pixelWidth,
                pixelHeight: asset.pixelHeight,
                minDisplayWidth: targetWidth
            )
            let assetIsHDR = asset.mediaSubtypes.contains(.photoHDR)
            let box = FullResPreloadRequestBox()
            let raw = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    box.start(continuation: continuation) {
                        let options = PHImageRequestOptions()
                        options.deliveryMode = .highQualityFormat
                        options.resizeMode = .exact
                        options.preferHDR = true
                        options.isNetworkAccessAllowed = isNetworkAccessAllowed
                        return PHImageManager.default().requestImage(
                            for: asset,
                            targetSize: targetSize,
                            contentMode: .aspectFit,
                            options: options
                        ) { image, info in
                            let degraded = info?[PHImageResultIsDegradedKey] as? Bool == true
                            let cancelled = info?[PHImageCancelledKey] as? Bool == true
                            if cancelled {
                                box.finish(with: nil)
                                return
                            }
                            if degraded { return }
                            box.finish(with: image)
                        }
                    }
                }
            } onCancel: {
                box.cancel()
            }
            guard let raw, !Task.isCancelled else { return nil }
            let isHDR = assetIsHDR || MediaThumbnailSizing.isHighDynamicRange(raw)
            let prepared = await raw.byPreparingForDisplay() ?? raw
            return DecodedThumbnail(displayImage: prepared, rawImage: raw, isHDR: isHDR, fromDisk: false)
        }

        return await withTaskCancellationHandler {
            await detached.value
        } onCancel: {
            detached.cancel()
        }
    }

    func remove(identifiers: [String]) {
        for id in identifiers {
            inFlightLoads.removeValue(forKey: id)?.task.cancel()
            images.removeObject(forKey: id as NSString)
        }
        Task(priority: .utility) {
            await MediaDiskThumbnailCache.shared.remove(identifiers: identifiers)
        }
    }

    func removeAll() {
        inFlightLoads.values.forEach { $0.task.cancel() }
        inFlightLoads.removeAll()
        images.removeAllObjects()
        Task(priority: .utility) {
            await MediaDiskThumbnailCache.shared.removeAll()
        }
    }
}

private final class FullResPreloadRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var requestID: PHImageRequestID = PHInvalidImageRequestID
    private var continuation: CheckedContinuation<UIImage?, Never>?
    private var finished = false
    private var cancelled = false

    func start(
        continuation: CheckedContinuation<UIImage?, Never>,
        request: () -> PHImageRequestID
    ) {
        lock.lock()
        if finished {
            lock.unlock()
            continuation.resume(returning: nil)
            return
        }
        self.continuation = continuation
        lock.unlock()

        let id = request()

        lock.lock()
        if cancelled {
            lock.unlock()
            if id != PHInvalidImageRequestID {
                PHImageManager.default().cancelImageRequest(id)
            }
            return
        }
        if !finished {
            requestID = id
        }
        lock.unlock()
    }

    func finish(with image: UIImage?) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let cont = continuation
        continuation = nil
        requestID = PHInvalidImageRequestID
        lock.unlock()
        cont?.resume(returning: image)
    }

    func cancel() {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        cancelled = true
        let id = requestID
        let cont = continuation
        continuation = nil
        requestID = PHInvalidImageRequestID
        lock.unlock()
        if id != PHInvalidImageRequestID {
            PHImageManager.default().cancelImageRequest(id)
        }
        cont?.resume(returning: nil)
    }
}

/// Only full-quality stills belong here, never grid thumbnails.
@MainActor
final class MediaPreviewImages {
    static let shared = MediaPreviewImages()
    private let images = NSCache<NSString, UIImage>()

    private final class InFlightLoad {
        let token: UUID
        let isNetworkAccessAllowed: Bool
        let isPreload: Bool
        let task: Task<UIImage?, Never>
        var waiters = Set<UUID>()

        init(token: UUID, isNetworkAccessAllowed: Bool, isPreload: Bool, task: Task<UIImage?, Never>) {
            self.token = token
            self.isNetworkAccessAllowed = isNetworkAccessAllowed
            self.isPreload = isPreload
            self.task = task
        }
    }

    private var inFlightLoads: [String: InFlightLoad] = [:]

    init() {
        images.totalCostLimit = 96 * 1024 * 1024
        images.countLimit = 8
    }

    func image(for id: String) -> UIImage? { images.object(forKey: id as NSString) }

    func remove(identifiers: [String]) {
        identifiers.forEach {
            inFlightLoads.removeValue(forKey: $0)?.task.cancel()
            images.removeObject(forKey: $0 as NSString)
        }
    }

    func removeAll() {
        inFlightLoads.values.forEach { $0.task.cancel() }
        inFlightLoads.removeAll()
        images.removeAllObjects()
    }

    func insert(_ image: UIImage, for id: String) {
        if let existing = self.image(for: id),
           existing.size.width * existing.scale >= image.size.width * image.scale,
           existing.size.height * existing.scale >= image.size.height * image.scale { return }
        let pixels = image.cgImage
        let cost = (pixels?.bytesPerRow ?? Int(image.size.width * image.scale) * 4) *
            (pixels?.height ?? Int(image.size.height * image.scale))
        images.setObject(image, forKey: id as NSString, cost: max(0, cost))
    }

    /// Warms a full-resolution decoded still off-main (for example during a
    /// hero zoom flight or for adjacent reader pages) so the reader never pops
    /// in sharpness after landing.
    func preload(identifiers: [String]) {
        for id in identifiers where !id.isEmpty && !id.hasPrefix("text:") {
            guard image(for: id) == nil, inFlightLoads[id] == nil else { continue }
            let token = UUID()
            let task = Task<UIImage?, Never>(priority: .userInitiated) { [weak self] in
                let loaded = await Self.decodeFullResolution(identifier: id, isNetworkAccessAllowed: false)
                guard let self else { return loaded }
                let stillActive = self.inFlightLoads[id]?.token == token
                if stillActive {
                    self.inFlightLoads.removeValue(forKey: id)
                }
                guard !Task.isCancelled, stillActive, let loaded else { return nil }
                self.insert(loaded, for: id)
                return loaded
            }
            inFlightLoads[id] = InFlightLoad(token: token, isNetworkAccessAllowed: false, isPreload: true, task: task)
        }
    }

    /// Deduplicated off-main full-resolution loader joining any in-flight
    /// `preload(identifiers:)` task so opening and reader upgrade never decode
    /// the same full-res image twice.
    func fullResolutionImage(for id: String, isNetworkAccessAllowed: Bool = true) async -> UIImage? {
        guard !id.isEmpty, !id.hasPrefix("text:"), !Task.isCancelled else { return nil }
        if let cached = image(for: id) {
            return cached
        }

        if let existing = inFlightLoads[id] {
            let waiterID = UUID()
            existing.waiters.insert(waiterID)
            let joined = await awaitLoad(existing, for: id, waiterID: waiterID)
            if let joined { return joined }
            guard !Task.isCancelled else { return nil }
            guard !existing.isNetworkAccessAllowed && isNetworkAccessAllowed else { return nil }
            if let cached = image(for: id) { return cached }
            if let active = inFlightLoads[id] {
                let retryWaiter = UUID()
                active.waiters.insert(retryWaiter)
                return await awaitLoad(active, for: id, waiterID: retryWaiter)
            }
        }

        let token = UUID()
        let waiterID = UUID()
        let task = Task<UIImage?, Never>(priority: .userInitiated) { [weak self] in
            let loaded = await Self.decodeFullResolution(identifier: id, isNetworkAccessAllowed: isNetworkAccessAllowed)
            guard let self else { return loaded }
            let stillActive = self.inFlightLoads[id]?.token == token
            if stillActive {
                self.inFlightLoads.removeValue(forKey: id)
            }
            guard !Task.isCancelled, stillActive, let loaded else { return nil }
            self.insert(loaded, for: id)
            return loaded
        }
        let entry = InFlightLoad(token: token, isNetworkAccessAllowed: isNetworkAccessAllowed, isPreload: false, task: task)
        entry.waiters.insert(waiterID)
        inFlightLoads[id] = entry
        return await awaitLoad(entry, for: id, waiterID: waiterID)
    }

    private func awaitLoad(_ entry: InFlightLoad, for id: String, waiterID: UUID) async -> UIImage? {
        let task = entry.task
        let entryToken = entry.token
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self,
                      let current = self.inFlightLoads[id],
                      current.token == entryToken else { return }
                current.waiters.remove(waiterID)
                if !current.isPreload && current.waiters.isEmpty {
                    self.inFlightLoads.removeValue(forKey: id)
                    current.task.cancel()
                }
            }
        }
        if let current = inFlightLoads[id], current.token == entryToken {
            current.waiters.remove(waiterID)
        }
        return Task.isCancelled ? nil : result
    }

    private nonisolated static func decodeFullResolution(
        identifier: String,
        isNetworkAccessAllowed: Bool
    ) async -> UIImage? {
        if identifier.hasPrefix("file:") {
            guard let raw = try? await ArchiveMediaLoader.shared.image(identifier: identifier, thumbnail: false),
                  !Task.isCancelled else {
                return nil
            }
            return await raw.byPreparingForDisplay() ?? raw
        }

        let detached = Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard !Task.isCancelled else { return nil }
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            guard status == .authorized || status == .limited,
                  let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject else {
                return nil
            }
            let box = FullResPreloadRequestBox()
            let fetched = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    box.start(continuation: continuation) {
                        let options = PHImageRequestOptions()
                        options.preferHDR = true
                        options.deliveryMode = .highQualityFormat
                        options.isNetworkAccessAllowed = isNetworkAccessAllowed
                        return PHImageManager.default().requestImage(
                            for: asset,
                            targetSize: PHImageManagerMaximumSize,
                            contentMode: .aspectFit,
                            options: options
                        ) { image, info in
                            let degraded = info?[PHImageResultIsDegradedKey] as? Bool == true
                            let cancelled = info?[PHImageCancelledKey] as? Bool == true
                            if cancelled {
                                box.finish(with: nil)
                                return
                            }
                            if degraded { return }
                            box.finish(with: image)
                        }
                    }
                }
            } onCancel: {
                box.cancel()
            }
            guard let fetched, !Task.isCancelled else { return nil }
            return await fetched.byPreparingForDisplay() ?? fetched
        }

        return await withTaskCancellationHandler {
            await detached.value
        } onCancel: {
            detached.cancel()
        }
    }
}

@MainActor
final class MediaPresentation: ObservableObject {
    @Published var selection: MediaViewerSelection?
    @Published private(set) var loadingIdentifier: String?
    @Published private(set) var loadingSourceKey: String?
    @Published var errorMessage: String?
    var loadingIndicatorDelay: Duration = .milliseconds(150)

    private var generation = UUID()
    private var fileLoad: Task<Void, Never>?
    private var loadingDelayTask: Task<Void, Never>?
    private let fileImageLoader: @Sendable (String) async throws -> UIImage

    init(
        loadingIndicatorDelay: Duration = .milliseconds(150),
        fileImageLoader: @escaping @Sendable (String) async throws -> UIImage = { id in
            try await ArchiveMediaLoader.shared.image(identifier: id, thumbnail: false)
        }
    ) {
        self.loadingIndicatorDelay = loadingIndicatorDelay
        self.fileImageLoader = fileImageLoader
    }

    func open(_ id: String, identifiers: [String], sourceKey: String? = nil, fallbackImage: UIImage? = nil) {
        cancel()
        AppFeedback.play(.navigation)
        if let image = MediaPreviewImages.shared.image(for: id) {
            preloadAdjacent(around: id, in: identifiers)
            selection = MediaViewerSelection(id: id, identifiers: identifiers, image: image)
            return
        }
        if let thumbnail = fallbackImage ?? MediaThumbnailCache.shared.image(for: id) {
            preloadAdjacent(around: id, in: identifiers, includeCurrent: true)
            selection = MediaViewerSelection(id: id, identifiers: identifiers, image: thumbnail)
            return
        }
        if id.hasPrefix("file:") {
            let token = generation
            let loader = fileImageLoader
            scheduleLoadingIndicator(id: id, sourceKey: sourceKey, token: token)
            fileLoad = Task { [weak self] in
                do {
                    let image = try await loader(id)
                    guard let self, self.generation == token, !Task.isCancelled else { return }
                    self.fileLoad = nil
                    self.clearLoadingIndicator()
                    MediaPreviewImages.shared.insert(image, for: id)
                    self.selection = MediaViewerSelection(id: id, identifiers: identifiers, image: image)
                } catch {
                    guard let self, self.generation == token, !Task.isCancelled else { return }
                    self.fileLoad = nil
                    self.clearLoadingIndicator()
                    if error is CancellationError { return }
                    self.errorMessage = error.localizedDescription
                    AppFeedback.play(.error)
                }
            }
            return
        }
        let token = generation
        scheduleLoadingIndicator(id: id, sourceKey: sourceKey, token: token)
        fileLoad = Task { [weak self] in
            let image = await MediaPreviewImages.shared.fullResolutionImage(for: id, isNetworkAccessAllowed: true)
            guard let self, self.generation == token, !Task.isCancelled else { return }
            self.fileLoad = nil
            self.clearLoadingIndicator()
            guard let image else {
                self.errorMessage = L10n.text("viewer.unavailable")
                AppFeedback.play(.error)
                return
            }
            self.preloadAdjacent(around: id, in: identifiers)
            // The destination must have a sharp first frame before zooming in.
            self.selection = MediaViewerSelection(id: id, identifiers: identifiers, image: image)
        }
    }

    func cancel() {
        generation = UUID()
        fileLoad?.cancel()
        fileLoad = nil
        clearLoadingIndicator()
    }

    private func scheduleLoadingIndicator(id: String, sourceKey: String?, token: UUID) {
        loadingDelayTask?.cancel()
        loadingDelayTask = nil
        let resolvedSourceKey = sourceKey ?? id
        if loadingIndicatorDelay <= .zero {
            loadingIdentifier = id
            loadingSourceKey = resolvedSourceKey
            return
        }
        let delay = loadingIndicatorDelay
        loadingDelayTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, self.generation == token, !Task.isCancelled else { return }
            self.loadingDelayTask = nil
            self.loadingIdentifier = id
            self.loadingSourceKey = resolvedSourceKey
        }
    }

    private func preloadAdjacent(around id: String, in identifiers: [String], includeCurrent: Bool = false) {
        var targets: [String] = []
        if includeCurrent { targets.append(id) }
        if let index = identifiers.firstIndex(of: id) {
            if index + 1 < identifiers.count { targets.append(identifiers[index + 1]) }
            if index - 1 >= 0 { targets.append(identifiers[index - 1]) }
        }
        if !targets.isEmpty {
            MediaPreviewImages.shared.preload(identifiers: targets)
        }
    }

    private func clearLoadingIndicator() {
        loadingDelayTask?.cancel()
        loadingDelayTask = nil
        loadingIdentifier = nil
        loadingSourceKey = nil
    }
}

func isPhotosCancellation(_ error: Error) -> Bool {
    let error = error as NSError
    return error.domain == PHPhotosErrorDomain && error.code == PHPhotosError.Code.userCancelled.rawValue
}

struct MediaShareFiles: Identifiable, Sendable {
    let id = UUID()
    let directory: URL
    let urls: [URL]
}

actor MediaExporter {
    static let shared = MediaExporter()

    func export(notes: [LibraryNote]) async throws -> MediaShareFiles {
        var seen = Set<String>()
        let identifiers = notes.flatMap(\.identifiers).filter { seen.insert($0).inserted }
        let files = try await export(identifiers: identifiers)
        do {
            var urls = files.urls
            for (index, note) in notes.enumerated() {
                let text = [note.title, note.body, note.sourceURL?.absoluteString ?? ""]
                    .filter { !$0.isEmpty }.joined(separator: "\n\n")
                guard !text.isEmpty else { continue }
                let url = files.directory.appendingPathComponent("note-\(index + 1).txt")
                try text.write(to: url, atomically: true, encoding: .utf8)
                urls.append(url)
            }
            return MediaShareFiles(directory: files.directory, urls: urls)
        } catch {
            try? FileManager.default.removeItem(at: files.directory)
            throw error
        }
    }

    func export(identifiers: [String]) async throws -> MediaShareFiles {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Share-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            var urls: [URL] = []
            for (index, id) in identifiers.enumerated() {
                try Task.checkCancellation()
                // Files-only media is shared by copying the archived files; asking
                // Photos for it would fail and would needlessly request access.
                if id.hasPrefix("file:") {
                    // Share every component: a Live Photo's still and motion.
                    let paths = ArchiveAccess.paths(in: id)
                    let lease = try ArchiveAccess.shared.lease(paths: paths)
                    defer { withExtendedLifetime(lease) {} }
                    var copied = 0
                    for source in lease.urls {
                        let target = directory.appendingPathComponent("\(index + 1)-\(copied)-\(source.lastPathComponent)")
                        try FileManager.default.copyItem(at: source, to: target)
                        urls.append(target)
                        copied += 1
                    }
                    guard copied > 0 else { throw PhotoLibraryError.saveFailed }
                    continue
                }
                guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
                    throw PhotoLibraryError.permissionDenied
                }
                let resources = PHAssetResource.assetResources(for: asset)
                // A Live Photo is exported as its unchanged still and motion
                // components. Never flatten it to a JPEG for the share sheet.
                let types: [PHAssetResourceType] = asset.mediaType == .video ? [.video] :
                    asset.mediaSubtypes.contains(.photoLive) ? [.photo, .pairedVideo] : [.photo]
                for type in types {
                    guard let resource = resources.first(where: { $0.type == type }) else {
                        throw PhotoLibraryError.saveFailed
                    }
                    let filename = (resource.originalFilename as NSString).lastPathComponent
                    let url = directory.appendingPathComponent("\(index + 1)-\(filename)")
                    let options = PHAssetResourceRequestOptions()
                    options.isNetworkAccessAllowed = true
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options) { error in
                            if let error { continuation.resume(throwing: error) }
                            else { continuation.resume() }
                        }
                    }
                    urls.append(url)
                }
            }
            return MediaShareFiles(directory: directory, urls: urls)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }
}

struct MediaShareSheet: UIViewControllerRepresentable {
    let urls: [URL]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: urls, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
