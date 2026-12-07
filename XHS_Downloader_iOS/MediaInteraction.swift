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
    static let defaultMinDisplayWidth: CGFloat = 1080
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
        guard let cg = image.cgImage else { return false }
        if cg.bitsPerComponent > 8 { return true }
        if let space = cg.colorSpace, CGColorSpaceUsesITUR_2100TF(space) { return true }
        return false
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
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        let decoded: UIImage?
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let cg = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary) {
            decoded = UIImage(cgImage: cg)
        } else {
            decoded = UIImage(data: data)?.preparingForDisplay()
        }
        guard let decoded else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return decoded
    }

    func store(_ image: UIImage, for id: String) {
        guard !id.isEmpty,
              image.size.width > 0,
              image.size.height > 0,
              !MediaThumbnailSizing.isHighDynamicRange(image),
              let data = image.jpegData(compressionQuality: 0.88) else {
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

    init() {
        images.countLimit = 120
        images.totalCostLimit = 96 * 1024 * 1024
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

    func remove(identifiers: [String]) {
        identifiers.forEach { images.removeObject(forKey: $0 as NSString) }
        Task(priority: .utility) {
            await MediaDiskThumbnailCache.shared.remove(identifiers: identifiers)
        }
    }

    func removeAll() {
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
    private var inFlightPreloads: [String: Task<Void, Never>] = [:]

    init() {
        images.totalCostLimit = 96 * 1024 * 1024
        images.countLimit = 8
    }

    func image(for id: String) -> UIImage? { images.object(forKey: id as NSString) }

    func remove(identifiers: [String]) {
        identifiers.forEach {
            inFlightPreloads.removeValue(forKey: $0)?.cancel()
            images.removeObject(forKey: $0 as NSString)
        }
    }

    func removeAll() {
        inFlightPreloads.values.forEach { $0.cancel() }
        inFlightPreloads.removeAll()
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
            guard image(for: id) == nil, inFlightPreloads[id] == nil else { continue }
            inFlightPreloads[id] = Task(priority: .userInitiated) { [weak self] in
                defer { self?.inFlightPreloads.removeValue(forKey: id) }
                let loaded = await Self.decodeFullResolution(identifier: id)
                guard !Task.isCancelled, let loaded else { return }
                self?.insert(loaded, for: id)
            }
        }
    }

    private nonisolated static func decodeFullResolution(identifier: String) async -> UIImage? {
        if identifier.hasPrefix("file:") {
            guard let raw = try? await ArchiveMediaLoader.shared.image(identifier: identifier, thumbnail: false) else {
                return nil
            }
            return await raw.byPreparingForDisplay() ?? raw
        }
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
                    options.isNetworkAccessAllowed = false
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
}

@MainActor
final class MediaPresentation: ObservableObject {
    @Published var selection: MediaViewerSelection?
    @Published private(set) var loadingIdentifier: String?
    @Published private(set) var loadingSourceKey: String?
    @Published var errorMessage: String?
    var loadingIndicatorDelay: Duration = .milliseconds(150)

    private var request: PHImageRequestID?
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
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
            errorMessage = L10n.text("viewer.unavailable")
            AppFeedback.play(.error)
            return
        }
        let token = generation
        scheduleLoadingIndicator(id: id, sourceKey: sourceKey, token: token)
        let options = PHImageRequestOptions()
        options.preferHDR = true
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        request = PHImageManager.default().requestImage(
            for: asset, targetSize: PHImageManagerMaximumSize, contentMode: .aspectFit, options: options
        ) { [weak self] image, info in
            let degraded = info?[PHImageResultIsDegradedKey] as? Bool == true
            let cancelled = info?[PHImageCancelledKey] as? Bool == true
            Task { @MainActor in
                guard let self, self.generation == token else { return }
                if cancelled {
                    self.request = nil
                    self.clearLoadingIndicator()
                    return
                }
                if degraded { return }
                self.request = nil
                self.clearLoadingIndicator()
                guard let image else {
                    self.errorMessage = L10n.text("viewer.unavailable")
                    AppFeedback.play(.error)
                    return
                }
                MediaPreviewImages.shared.insert(image, for: id)
                // The destination must have a sharp first frame before zooming in.
                self.selection = MediaViewerSelection(id: id, identifiers: identifiers, image: image)
            }
        }
    }

    func cancel() {
        generation = UUID()
        fileLoad?.cancel()
        fileLoad = nil
        if let request { PHImageManager.default().cancelImageRequest(request) }
        request = nil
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
