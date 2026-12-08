import SwiftUI
import Combine
import Photos
import PhotosUI
import AVKit
import UniformTypeIdentifiers

extension Color {
    static let coral = Color(red: 0.94, green: 0.28, blue: 0.36)
}

/// Ambient page backdrop. Soft coloured light pools near the top give the
/// floating glass something to refract, then fade into the grouped background
/// so cards and text keep their normal contrast.
struct GlassBackdrop: View {
    let color: Color
    var intensity: Double = 1
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            Color(uiColor: .systemGroupedBackground)
            if !reduceTransparency {
                let strength = (colorScheme == .dark ? 0.55 : 1) * intensity
                ZStack {
                    RadialGradient(colors: [color.opacity(0.26 * strength), .clear],
                                   center: UnitPoint(x: 0.08, y: 0.0),
                                   startRadius: 0, endRadius: 380)
                    RadialGradient(colors: [Color.coralWarm.opacity(0.18 * strength), .clear],
                                   center: UnitPoint(x: 0.95, y: 0.06),
                                   startRadius: 0, endRadius: 320)
                    RadialGradient(colors: [color.opacity(0.08 * strength), .clear],
                                   center: UnitPoint(x: 0.7, y: 1.0),
                                   startRadius: 0, endRadius: 420)
                }
                .allowsHitTesting(false)
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

private struct FetchedAssetsBox: @unchecked Sendable {
    let assets: [PHAsset]
}

@MainActor
final class MediaLibraryModel: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    private struct OrphanReconcileSignature: Equatable {
        let orphanIDs: Set<String>
        let libraryRevision: Int
    }

    @Published var assets: [PHAsset] = []
    @Published var authorized: Bool
    @Published private(set) var hasLoaded = false
    @Published private(set) var revision: Int = 0
    private var legacyIdentifiers: [String] = []
    private var isObserving = false
    private var lastAuthorizationStatus: PHAuthorizationStatus?
    private var debounceTask: Task<Void, Never>?
    private var fetchTask: Task<Void, Never>?
    private var prewarmThumbnailsTask: Task<Void, Never>?
    private var reloadGeneration: UInt64 = 0
    private var lastReconciledSignature: OrphanReconcileSignature?
    private let authorizationStatusProvider: @Sendable () -> PHAuthorizationStatus

    init(
        authorizationStatusProvider: @escaping @Sendable () -> PHAuthorizationStatus = {
            PHPhotoLibrary.authorizationStatus(for: .readWrite)
        }
    ) {
        self.authorizationStatusProvider = authorizationStatusProvider
        let status = authorizationStatusProvider()
        lastAuthorizationStatus = status
        authorized = status == .authorized || status == .limited
        super.init()
    }

    deinit {
        debounceTask?.cancel()
        fetchTask?.cancel()
        prewarmThumbnailsTask?.cancel()
        if isObserving { PHPhotoLibrary.shared().unregisterChangeObserver(self) }
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor [weak self] in
            self?.scheduleDebouncedReload()
        }
    }

    /// Silently warms top `file:` cover thumbnails even before Photos access is
    /// granted, and loads Photos assets, reconciles orphan photos, and warms top
    /// cover thumbnails after startup when Photos access is already granted.
    /// Never prompts for permission.
    func prewarmIfAuthorized(coordinator: DownloadCoordinator) async {
        let status = authorizationStatusProvider()
        lastAuthorizationStatus = status
        let isAuthorized = status == .authorized || status == .limited
        if authorized != isAuthorized {
            authorized = isAuthorized
            revision &+= 1
        }

        let sortRaw = UserDefaults.standard.string(forKey: "library.sortOrder") ?? NoteSortOrder.savedNewest.rawValue
        let sortOrder = NoteSortOrder(rawValue: sortRaw) ?? .savedNewest

        // Phase 1: Immediately hydrate top cover thumbnails from the local disk
        // cache in parallel with `PHAsset` fetching (~20ms total) so frame 0 of
        // the Notes tab is already retina-sharp on cold launch.
        let predictedCoverIDs = Self.predictedCoverIdentifiers(
            notes: coordinator.notes,
            hiddenMediaIDs: coordinator.hiddenMediaIDs,
            sortOrder: sortOrder,
            limit: 14
        )
        guard isAuthorized else {
            let fileCoverIDs = predictedCoverIDs.filter { $0.hasPrefix("file:") }
            guard !fileCoverIDs.isEmpty else { return }
            await Self.warmDiskThumbnails(for: fileCoverIDs)
            guard !Task.isCancelled else { return }
            startThumbnailPrewarm(for: fileCoverIDs)
            return
        }

        let diskWarmTask = Task(priority: .userInitiated) {
            await Self.warmDiskThumbnails(for: predictedCoverIDs)
        }

        let legacyIDs = coordinator.notes.flatMap(\.mediaAssets).map(\.localIdentifier)
        await load(legacyIdentifiers: legacyIDs, requestPermission: false)
        await diskWarmTask.value
        guard !Task.isCancelled else { return }

        await reconcileOrphanPhotosIfNeeded(coordinator: coordinator)
        guard !Task.isCancelled else { return }

        // Phase 2: Warm any remaining top covers that missed the disk cache
        // (such as freshly downloaded notes) in bounded parallel via the shared
        // deduplicated thumbnail cache.
        let coverIDs = Self.initialCoverAssetIDs(
            notes: coordinator.notes,
            assets: assets,
            hiddenMediaIDs: coordinator.hiddenMediaIDs,
            sortOrder: sortOrder,
            limit: 14
        )
        startThumbnailPrewarm(for: coverIDs)
    }

    func load(legacyIdentifiers: [String], requestPermission: Bool = false) async {
        let previousLegacy = self.legacyIdentifiers
        self.legacyIdentifiers = legacyIdentifiers
        if requestPermission { _ = await PhotoLibraryService.shared.requestWriteAuthorization() }
        let currentStatus = authorizationStatusProvider()
        let statusUnchanged = lastAuthorizationStatus == currentStatus
        if !requestPermission && statusUnchanged && previousLegacy == legacyIdentifiers {
            if hasLoaded { return }
            if let activeFetch = fetchTask {
                await activeFetch.value
                return
            }
        }
        debounceTask?.cancel()
        debounceTask = nil
        await performReload()
    }

    func reloadIfNeededOnForeground(legacyIdentifiers: [String]) async {
        let previousLegacy = self.legacyIdentifiers
        self.legacyIdentifiers = legacyIdentifiers
        let currentStatus = authorizationStatusProvider()
        let statusChanged = lastAuthorizationStatus != currentStatus
        guard !hasLoaded || !authorized || statusChanged || previousLegacy != legacyIdentifiers else { return }
        if !statusChanged && previousLegacy == legacyIdentifiers, let activeFetch = fetchTask {
            await activeFetch.value
            return
        }
        debounceTask?.cancel()
        debounceTask = nil
        await performReload()
    }

    func reconcileOrphanPhotosIfNeeded(coordinator: DownloadCoordinator) async {
        guard coordinator.isLoaded, authorized,
              !assets.isEmpty, !coordinator.notes.isEmpty else { return }
        let boundIDs = Set(coordinator.notes.flatMap(\.mediaAssets).map(\.localIdentifier))
        let hidden = coordinator.hiddenMediaIDs
        let orphans = assets.filter { !boundIDs.contains($0.localIdentifier) && !hidden.contains($0.localIdentifier) }
        guard !orphans.isEmpty else { return }
        let signature = OrphanReconcileSignature(
            orphanIDs: Set(orphans.map(\.localIdentifier)),
            libraryRevision: coordinator.libraryRevision
        )
        guard lastReconciledSignature != signature else { return }
        lastReconciledSignature = signature

        var presentPhotoIDs = Set(assets.map(\.localIdentifier))
        let missingBoundPhotoIDs = Array(boundIDs.filter {
            !$0.isEmpty && !$0.hasPrefix("file:") && !presentPhotoIDs.contains($0)
        })
        let box = FetchedAssetsBox(assets: orphans)
        let (candidates, verifiedPresentIDs) = await Task.detached(priority: .utility) {
            let candidates = MediaLibraryModel.orphanCandidates(from: box.assets)
            var verified = Set<String>()
            if !missingBoundPhotoIDs.isEmpty {
                PHAsset.fetchAssets(withLocalIdentifiers: missingBoundPhotoIDs, options: nil)
                    .enumerateObjects { asset, _, _ in
                        verified.insert(asset.localIdentifier)
                    }
            }
            return (candidates, verified)
        }.value
        guard !Task.isCancelled, coordinator.libraryRevision == signature.libraryRevision else {
            lastReconciledSignature = nil
            return
        }
        presentPhotoIDs.formUnion(verifiedPresentIDs)
        presentPhotoIDs.formUnion(assets.map(\.localIdentifier))
        _ = coordinator.reconcileOrphanPhotos(candidates, presentPhotoIDs: presentPhotoIDs)
    }

    private func startThumbnailPrewarm(for coverIDs: [String]) {
        let targets = coverIDs.filter { id in
            !id.isEmpty &&
            MediaPreviewImages.shared.image(for: id) == nil &&
            MediaThumbnailCache.shared.image(for: id) == nil
        }
        guard !targets.isEmpty else { return }

        prewarmThumbnailsTask?.cancel()
        prewarmThumbnailsTask = Task(priority: .userInitiated) { [weak self] in
            let maxConcurrent = 4
            var nextIndex = 0
            await withTaskGroup(of: Void.self) { group in
                func enqueueNext() {
                    guard nextIndex < targets.count else { return }
                    let id = targets[nextIndex]
                    nextIndex += 1
                    group.addTask(priority: .userInitiated) {
                        guard !Task.isCancelled else { return }
                        _ = await MediaThumbnailCache.shared.loadThumbnail(
                            for: id,
                            isNetworkAccessAllowed: false
                        )
                    }
                }
                for _ in 0..<min(maxConcurrent, targets.count) { enqueueNext() }
                for await _ in group {
                    if !Task.isCancelled { enqueueNext() }
                }
            }
            self?.prewarmThumbnailsTask = nil
        }
    }

    private static func warmDiskThumbnails(for coverIDs: [String]) async {
        let missing = coverIDs.filter { id in
            !id.isEmpty &&
            MediaPreviewImages.shared.image(for: id) == nil &&
            MediaThumbnailCache.shared.image(for: id) == nil
        }
        guard !missing.isEmpty else { return }
        let maxConcurrent = 4
        var nextIndex = 0
        await withTaskGroup(of: (String, UIImage?)?.self) { group in
            func enqueueNext() {
                guard nextIndex < missing.count else { return }
                let id = missing[nextIndex]
                nextIndex += 1
                group.addTask(priority: .userInitiated) {
                    guard !Task.isCancelled else { return nil }
                    let image = await MediaDiskThumbnailCache.shared.image(for: id)
                    return (id, image)
                }
            }
            for _ in 0..<min(maxConcurrent, missing.count) { enqueueNext() }
            for await result in group {
                if let (id, image) = result, let image, !Task.isCancelled {
                    MediaThumbnailCache.shared.insert(image, for: id)
                }
                if !Task.isCancelled { enqueueNext() }
            }
        }
    }

    static func predictedCoverIdentifiers(
        notes: [StoredNote],
        hiddenMediaIDs: Set<String>,
        sortOrder: NoteSortOrder,
        limit: Int = 14
    ) -> [String] {
        guard limit > 0, !notes.isEmpty else { return [] }
        let ordered: [StoredNote]
        switch sortOrder {
        case .savedNewest:
            ordered = notes.sorted { $0.createdAt > $1.createdAt }
        case .savedOldest:
            ordered = notes.sorted { $0.createdAt < $1.createdAt }
        case .publishedNewest:
            ordered = notes.sorted { ($0.metadata.publishedAt ?? $0.createdAt) > ($1.metadata.publishedAt ?? $1.createdAt) }
        }
        var seen = Set<String>()
        var result: [String] = []
        for note in ordered {
            for record in note.mediaAssets {
                let id: String
                if !record.localIdentifier.isEmpty && !hiddenMediaIDs.contains(record.localIdentifier) {
                    id = record.localIdentifier
                } else if !record.archivePaths.isEmpty {
                    let fileID = "file:" + record.archivePaths.joined(separator: "\n")
                    guard !hiddenMediaIDs.contains(fileID) else { continue }
                    id = fileID
                } else {
                    continue
                }
                if seen.insert(id).inserted {
                    result.append(id)
                }
                break
            }
            if result.count >= limit { break }
        }
        return result
    }

    static func initialCoverAssetIDs(
        notes: [StoredNote],
        assets: [PHAsset],
        hiddenMediaIDs: Set<String>,
        sortOrder: NoteSortOrder,
        limit: Int = 14
    ) -> [String] {
        guard limit > 0, (!assets.isEmpty || !notes.isEmpty) else { return [] }
        let media = assets.map(LibraryMedia.init)
        let all = NoteLibrary.notes(stored: notes, media: media, hiddenMediaIDs: hiddenMediaIDs)
        let sorted = NoteLibrary.sorted(all, by: sortOrder)
        var seen = Set<String>()
        var result: [String] = []
        for note in sorted {
            guard let coverID = note.cover?.id,
                  !coverID.isEmpty,
                  seen.insert(coverID).inserted else { continue }
            result.append(coverID)
            if result.count >= limit { break }
        }
        return result
    }

    private func scheduleDebouncedReload() {
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, !Task.isCancelled else { return }
            self.debounceTask = nil
            await self.performReload()
        }
    }

    private func performReload() async {
        let status = authorizationStatusProvider()
        lastAuthorizationStatus = status
        let isAuthorized = status == .authorized || status == .limited
        let authChanged = authorized != isAuthorized
        authorized = isAuthorized

        guard isAuthorized else {
            fetchTask?.cancel()
            fetchTask = nil
            hasLoaded = true
            let hadAssets = !assets.isEmpty
            if hadAssets { assets = [] }
            if authChanged || hadAssets { revision &+= 1 }
            return
        }

        if authChanged { revision &+= 1 }

        // Registering a Photos observer can request access. Do it only after
        // authorization, never while constructing an inactive Library tab.
        if !isObserving {
            PHPhotoLibrary.shared().register(self)
            isObserving = true
        }

        reloadGeneration &+= 1
        let generation = reloadGeneration
        fetchTask?.cancel()

        let legacyIDs = legacyIdentifiers
        let albumID = UserDefaults.standard.string(forKey: "photos.albumIdentifier")
        #if DEBUG
        let fixture = ProcessInfo.processInfo.arguments.contains { ["-ui-test-task-center", "-ui-test-note-feed", "-ui-test-text-notes"].contains($0) }
        #else
        let fixture = false
        #endif

        let task = Task<Void, Never> { [weak self] in
            let fetched = await Task.detached(priority: .userInitiated) {
                Self.fetchAssetsSnapshot(legacyIdentifiers: legacyIDs, albumID: albumID, fixture: fixture)
            }.value
            guard let self, !Task.isCancelled, self.reloadGeneration == generation else { return }
            self.fetchTask = nil
            let previousIDs = self.assets.map(\.localIdentifier)
            let nextIDs = fetched.assets.map(\.localIdentifier)
            if previousIDs != nextIDs {
                self.assets = fetched.assets
                self.revision &+= 1
            }
            self.hasLoaded = true
        }
        fetchTask = task
        await task.value
    }

    private nonisolated static func fetchAssetsSnapshot(
        legacyIdentifiers: [String],
        albumID: String?,
        fixture: Bool
    ) -> FetchedAssetsBox {
        var result: [PHAsset] = []
        if !fixture {
            if let albumID,
               let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil).firstObject {
                PHAsset.fetchAssets(in: album, options: nil).enumerateObjects { asset, _, _ in result.append(asset) }
            } else {
                let fallbackAlbums = PhotoLibraryService.findExistingAppAlbums()
                if let primary = fallbackAlbums.first {
                    UserDefaults.standard.set(primary.localIdentifier, forKey: "photos.albumIdentifier")
                }
                for album in fallbackAlbums {
                    PHAsset.fetchAssets(in: album, options: nil).enumerateObjects { asset, _, _ in result.append(asset) }
                }
            }
        }
        // Old versions saved without an album. Keep those Photos references visible.
        let photoIDs = legacyIdentifiers.filter { !$0.isEmpty && !$0.hasPrefix("file:") }
        if !photoIDs.isEmpty {
            PHAsset.fetchAssets(withLocalIdentifiers: photoIDs, options: nil)
                .enumerateObjects { asset, _, _ in result.append(asset) }
        }
        var seen = Set<String>()
        let deduplicated = result
            .filter { seen.insert($0.localIdentifier).inserted }
            .sorted { ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast) }
        return FetchedAssetsBox(assets: deduplicated)
    }

    nonisolated static func orphanCandidates(from assets: [PHAsset]) -> [OrphanPhotoCandidate] {
        let preferredTypes: [PHAssetResourceType] = [.fullSizePhoto, .photo, .fullSizeVideo, .video]
        return assets.map { asset in
            let resources = PHAssetResource.assetResources(for: asset)
            let primary = preferredTypes.lazy.compactMap { type in
                resources.first(where: { $0.type == type && !$0.originalFilename.isEmpty })
            }.first ?? resources.first(where: { !$0.originalFilename.isEmpty })
            return OrphanPhotoCandidate(
                localIdentifier: asset.localIdentifier,
                originalFilename: primary?.originalFilename,
                pixelWidth: asset.pixelWidth,
                pixelHeight: asset.pixelHeight,
                isVideo: asset.mediaType == .video,
                isLive: asset.mediaSubtypes.contains(.photoLive),
                creationDate: asset.creationDate
            )
        }
    }
}

private struct NoteLibrarySnapshotKey: Hashable, Sendable {
    let libraryRevision: Int
    let assetsRevision: Int
    let sortOrder: NoteSortOrder
    let scope: Int
    let filter: Int
    let authorFilter: String?
    let collectionFilter: UUID?
    let search: String
}

private struct MasonryContentKey: Hashable, Sendable {
    let snapshotKey: NoteLibrarySnapshotKey
    let dynamicTypeSize: DynamicTypeSize
}

private struct NoteLibrarySnapshot {
    let sortedNotes: [LibraryNote]
    let visible: [LibraryNote]
    let visibleIDs: Set<String>
    let authors: [(key: String, name: String, count: Int)]
}

@MainActor
private final class NoteLibrarySnapshotCache: ObservableObject {
    private struct RangesKey: Equatable {
        let snapshotKey: NoteLibrarySnapshotKey
        let widthPoints: Int
        let columns: Int
        let dynamicTypeSize: DynamicTypeSize
        let topOffsetPoints: Int
    }

    private var cachedKey: NoteLibrarySnapshotKey?
    private var cachedSnapshot: NoteLibrarySnapshot?
    private var cachedRangesKey: RangesKey?
    private var cachedRanges: [String: ClosedRange<CGFloat>] = [:]

    func snapshot(for key: NoteLibrarySnapshotKey, build: () -> NoteLibrarySnapshot) -> NoteLibrarySnapshot {
        if cachedKey == key, let cachedSnapshot {
            return cachedSnapshot
        }
        let built = build()
        cachedKey = key
        cachedSnapshot = built
        cachedRangesKey = nil
        cachedRanges = [:]
        return built
    }

    func verticalRanges(
        for key: NoteLibrarySnapshotKey,
        width: CGFloat,
        columns: Int,
        dynamicTypeSize: DynamicTypeSize,
        topOffset: CGFloat,
        build: () -> [String: ClosedRange<CGFloat>]
    ) -> [String: ClosedRange<CGFloat>] {
        let rangesKey = RangesKey(
            snapshotKey: key,
            widthPoints: Int(width.rounded()),
            columns: columns,
            dynamicTypeSize: dynamicTypeSize,
            topOffsetPoints: Int(topOffset.rounded())
        )
        if cachedRangesKey == rangesKey {
            return cachedRanges
        }
        let built = build()
        cachedRangesKey = rangesKey
        cachedRanges = built
        return built
    }
}

struct MediaLibraryView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var coordinator: DownloadCoordinator
    @ObservedObject var model: MediaLibraryModel
    @Binding var pendingOpenNoteKey: String?
    @Binding var pendingSearchTopic: String?
    @Binding var pendingAuthorFilter: String?
    @StateObject private var snapshotCache = NoteLibrarySnapshotCache()
    @AppStorage("library.sortOrder") private var sortOrderRaw: String = NoteSortOrder.savedNewest.rawValue
    @StateObject private var presentation = MediaPresentation()
    @Namespace private var previewTransition
    @StateObject private var feedGeometry = NoteHeroGeometry()
    @StateObject private var readerGeometry = NoteHeroGeometry()
    @State private var filter = 0
    @State private var scope = 0
    @State private var search = ""
    @State private var showsSearch = false
    @FocusState private var searchFocused: Bool
    @State private var openedNote: LibraryNote?
    @State private var isSelecting = false
    @State private var selection = Set<String>()
    @State private var deletion = Set<String>()
    @State private var showsDeletion = false
    @State private var notesToDelete = Set<String>()
    @State private var showsNoteDeletion = false
    @State private var reauthorizeNote: String?
    @State private var showsArchivePicker = false
    @State private var busy = false
    @State private var errorMessage: String?
    @State private var share: MediaShareFiles?
    @State private var shareDirectory: URL?
    @State private var authorFilter: String?
    @State private var collectionFilter: UUID?
    @State private var showsNewCollection = false
    @State private var newCollectionName = ""
    @State private var pendingCollectionNoteIDs = Set<String>()
    @State private var collectionToRename: NoteCollection?
    @State private var renameText = ""
    @State private var collectionToDelete: NoteCollection?
    @State private var authorToRemark: AuthorTarget?
    @State private var remarkText = ""
    @State private var browserCapturePrompt: BrowserCaptureTarget?
    @State private var browserCaptureSheet: BrowserCaptureTarget?
    @State private var pendingMetadataNotice: String?
    @State private var pendingTopicAfterDismiss: String?
    @State private var pendingAuthorAfterDismiss: String?
    @State private var pendingDeleteNoteIDAfterDismiss: String?
    @State private var scrollBucket: Int = 0
    @State private var lastViewportHeight: CGFloat = 0
    @State private var hasSettledInitialFeed = false

    private struct OrphanReconcileTrigger: Equatable {
        let isLoaded: Bool
        let authorized: Bool
        let hasLoadedPhotos: Bool
        let libraryRevision: Int
        let assetsRevision: Int
    }

    private struct PendingOpenNoteTrigger: Equatable {
        let key: String?
        let isFeedReady: Bool
        let libraryRevision: Int
        let assetsRevision: Int
    }

    struct AuthorTarget: Identifiable {
        let id: String
        let name: String
    }

    struct BrowserCaptureTarget: Identifiable {
        let id: String
        let url: URL
    }

    private var sortOrder: NoteSortOrder {
        NoteSortOrder(rawValue: sortOrderRaw) ?? .savedNewest
    }

    private var sortOrderBinding: Binding<NoteSortOrder> {
        Binding(
            get: { NoteSortOrder(rawValue: sortOrderRaw) ?? .savedNewest },
            set: { sortOrderRaw = $0.rawValue }
        )
    }

    private var identifiers: [String] { coordinator.notes.flatMap(\.mediaAssets).map(\.localIdentifier) }

    /// Computes note merging, sorting, filtering and author grouping only when
    /// the library, Photos snapshot, or active query parameters actually change.
    private func makeSnapshot() -> NoteLibrarySnapshot {
        let all = NoteLibrary.notes(stored: coordinator.notes,
                                    media: model.assets.map(LibraryMedia.init),
                                    hiddenMediaIDs: coordinator.hiddenMediaIDs)
        let sorted = NoteLibrary.sorted(all, by: sortOrder)
        let activeCollection = collectionFilter.flatMap { coordinator.collection($0) }
        let visible = sorted.filter { note in
            guard note.matches(query: search, filter: filter,
                               remark: coordinator.remark(for: note.authorKey)) else { return false }
            if scope == 1, !coordinator.likedNotes.contains(note.id) { return false }
            if let authorFilter, note.authorKey != authorFilter { return false }
            if collectionFilter != nil, !(activeCollection?.noteIDs.contains(note.id) ?? false) { return false }
            return true
        }
        var authorMap: [String: (name: String, count: Int)] = [:]
        for note in all {
            guard let key = note.authorKey else { continue }
            var entry = authorMap[key] ?? (note.author, 0)
            entry.count += 1
            entry.name = note.displayAuthor(remark: coordinator.remark(for: key))
            authorMap[key] = entry
        }
        let authors = authorMap.map { (key: $0.key, name: $0.value.name, count: $0.value.count) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let visibleIDs = Set(visible.map(\.id))
        return NoteLibrarySnapshot(
            sortedNotes: sorted,
            visible: visible,
            visibleIDs: visibleIDs,
            authors: authors
        )
    }

    var body: some View {
        let isLoadingAuthorizedPhotos = model.authorized && !model.hasLoaded
        let isFeedReady = !isLoadingAuthorizedPhotos
        let snapshotKey = NoteLibrarySnapshotKey(
            libraryRevision: coordinator.libraryRevision,
            assetsRevision: model.revision,
            sortOrder: sortOrder,
            scope: scope,
            filter: filter,
            authorFilter: authorFilter,
            collectionFilter: collectionFilter,
            search: search
        )
        let snapshot = isLoadingAuthorizedPhotos
            ? NoteLibrarySnapshot(sortedNotes: [], visible: [], visibleIDs: [], authors: [])
            : snapshotCache.snapshot(for: snapshotKey) {
                makeSnapshot()
            }
        NavigationStack {
            GeometryReader { geometry in
                let count = dynamicTypeSize.isAccessibilitySize && geometry.size.width < 520
                    ? 1
                    : max(2, Int(geometry.size.width / 260))
                let width = (geometry.size.width - 16 - CGFloat(count - 1) * 8) / CGFloat(count)
                let currentViewportHeight = geometry.size.height
                let viewportH = max(currentViewportHeight > 0 ? currentViewportHeight : lastViewportHeight, 600)
                let step = max(120, viewportH * 0.4)
                let approxScrollY = CGFloat(scrollBucket) * step
                let bannerOffset: CGFloat = model.authorized ? 0 : Self.estimatedPermissionBannerHeight(for: dynamicTypeSize)
                let activeRange = (approxScrollY - viewportH * 2.0)...(approxScrollY + viewportH * 3.0)
                let ranges = snapshot.visible.count > 24
                    ? snapshotCache.verticalRanges(
                        for: snapshotKey,
                        width: width,
                        columns: count,
                        dynamicTypeSize: dynamicTypeSize,
                        topOffset: bannerOffset
                    ) {
                        Self.estimatedVerticalRanges(
                            for: snapshot.visible,
                            width: width,
                            columns: count,
                            horizontalSpacing: 8,
                            verticalSpacing: 10,
                            dynamicTypeSize: dynamicTypeSize,
                            topOffset: bannerOffset
                        )
                    }
                    : [:]
                let masonryAnimation = XHSDesign.animation(reduceMotion, .spring(response: 0.42, dampingFraction: 0.84))
                let allowMasonryAnimation = hasSettledInitialFeed && !reduceMotion
                let activeMasonryAnimation: Animation? = allowMasonryAnimation ? masonryAnimation : nil
                let visibleOrderKey = snapshot.visible.map(\.id)
                let masonryContentKey = MasonryContentKey(snapshotKey: snapshotKey, dynamicTypeSize: dynamicTypeSize)
                ScrollView {
                    if isLoadingAuthorizedPhotos {
                        VStack(spacing: 12) {
                            ProgressView()
                            Text(L10n.text("library.loading"))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 120)
                        .accessibilityIdentifier("library-loading")
                    } else {
                        // Without photo access the feed still shows text notes and
                        // Files-saved media, with a compact prompt above them.
                        if !model.authorized {
                            permissionBanner
                        }
                        ZStack(alignment: .top) {
                            MasonryLayout(
                                columns: count,
                                horizontalSpacing: 8,
                                verticalSpacing: 10,
                                contentKey: masonryContentKey
                            ) {
                                ForEach(snapshot.visible) { note in
                                    let isNearViewport = snapshot.visible.count <= 24 || (ranges[note.id]?.overlaps(activeRange) ?? true)
                                    let displayedAuthor = note.displayAuthor(remark: coordinator.remark(for: note.authorKey))
                                    NoteFeedCard(note: note, width: width,
                                                 selected: selection.contains(note.id),
                                                 isSelecting: isSelecting, liked: coordinator.likedNotes.contains(note.id),
                                                 loading: presentation.loadingSourceKey == note.id,
                                                 previewRevision: coordinator.archiveRevision,
                                                 isNearViewport: isNearViewport,
                                                 displayAuthor: displayedAuthor,
                                                 namespace: previewTransition,
                                                 heroGeometry: feedGeometry,
                                                 onOpen: { if isSelecting { toggle(note) } else { open(note) } },
                                                 onLike: {
                                                     hasSettledInitialFeed = true
                                                     withAnimation(masonryAnimation) {
                                                         coordinator.toggleLike(noteID: note.id)
                                                     }
                                                 })
                                        .task(id: isNearViewport ? note.id : "") {
                                            guard isNearViewport else { return }
                                            coordinator.enqueueMetadataRepair(noteKey: note.id)
                                        }
                                        .contextMenu {
                                            Button { open(note) } label: { Label(L10n.text("library.open"), systemImage: "arrow.up.left.and.arrow.down.right") }
                                            Button {
                                                withAnimation(XHSDesign.animation(reduceMotion)) {
                                                    isSelecting = true
                                                    selection.insert(note.id)
                                                }
                                                AppFeedback.play(.selection)
                                            } label: {
                                                Label(L10n.text("library.select"), systemImage: "checkmark.circle")
                                            }
                                            let liked = coordinator.likedNotes.contains(note.id)
                                            Button {
                                                hasSettledInitialFeed = true
                                                withAnimation(masonryAnimation) {
                                                    coordinator.toggleLike(noteID: note.id)
                                                }
                                            } label: {
                                                Label(L10n.text(liked ? "feed.bookmark.remove" : "feed.bookmark"),
                                                      systemImage: liked ? "heart.slash" : "heart")
                                            }
                                            Button { exportNotes([note]) } label: { Label(L10n.text("library.notes.share"), systemImage: "square.and.arrow.up") }
                                            if note.sourceURL != nil && !note.id.hasPrefix("asset:") {
                                                Button {
                                                    refreshMetadata(for: note)
                                                } label: {
                                                    Label(L10n.text("library.note.refresh_metadata"), systemImage: "arrow.clockwise")
                                                }
                                            }
                                            if let authorKey = note.authorKey {
                                                if authorFilter != authorKey {
                                                    Button {
                                                        hasSettledInitialFeed = true
                                                        withAnimation(masonryAnimation) {
                                                            authorFilter = authorKey
                                                        }
                                                        AppFeedback.play(.selection)
                                                    } label: {
                                                        Label(L10n.text("library.author.view_notes"), systemImage: "person.text.rectangle")
                                                    }
                                                }
                                                Button {
                                                    remarkText = coordinator.remark(for: authorKey) ?? ""
                                                    authorToRemark = AuthorTarget(id: authorKey, name: note.author)
                                                } label: {
                                                    Label(L10n.text("library.author.remark"), systemImage: "pencil")
                                                }
                                            }
                                            Menu {
                                                ForEach(coordinator.collections) { collection in
                                                    let inside = coordinator.collection(collection.id)?.noteIDs.contains(note.id) ?? false
                                                    Button {
                                                        let ids: Set<String> = [note.id]
                                                        hasSettledInitialFeed = true
                                                        withAnimation(masonryAnimation) {
                                                            coordinator.setMembership(ids, in: collection.id, included: !inside)
                                                        }
                                                    } label: {
                                                        Label(collection.name,
                                                              systemImage: inside ? "checkmark" : "folder")
                                                    }
                                                }
                                                if !coordinator.collections.isEmpty {
                                                    Divider()
                                                }
                                                Button {
                                                    pendingCollectionNoteIDs = [note.id]
                                                    newCollectionName = ""
                                                    showsNewCollection = true
                                                } label: {
                                                    Label(L10n.text("library.collection.new"), systemImage: "plus")
                                                }
                                            } label: {
                                                Label(L10n.text("library.collection.add"), systemImage: "folder.badge.plus")
                                            }
                                            if let collectionFilter,
                                               let collection = coordinator.collection(collectionFilter) {
                                                Button(role: .destructive) {
                                                    hasSettledInitialFeed = true
                                                    withAnimation(masonryAnimation) {
                                                        coordinator.setMembership([note.id], in: collection.id, included: false)
                                                    }
                                                } label: {
                                                    Label(L10n.text("library.collection.remove_note"), systemImage: "folder.badge.minus")
                                                }
                                            }
                                            if coordinator.note(forKey: note.id)?.archivePaths.isEmpty == false {
                                                Button {
                                                    reauthorizeNote = note.id
                                                    showsArchivePicker = true
                                                } label: {
                                                    Label(L10n.text("library.archive.reauthorize"), systemImage: "folder.badge.gearshape")
                                                }
                                            }
                                            Button(role: .destructive) { confirmNoteDeletion([note.id]) } label: {
                                                Label(L10n.text("library.notes.delete"), systemImage: "trash")
                                            }
                                        }
                                        .transition(MasonryCardTransition(reduceMotion: reduceMotion, enabled: allowMasonryAnimation))
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.top, 4)
                            .padding(.bottom, 12)
                            .onGeometryChange(for: Int.self) { proxy in
                                let minY = proxy.frame(in: .named("feed-scroll")).minY
                                let scrollOffset = max(0, bannerOffset - minY)
                                return Int((scrollOffset / step).rounded(.down))
                            } action: { newBucket in
                                if scrollBucket != newBucket { scrollBucket = newBucket }
                                if currentViewportHeight > 0, abs(lastViewportHeight - currentViewportHeight) > 1 {
                                    lastViewportHeight = currentViewportHeight
                                }
                            }

                            if snapshot.visible.isEmpty {
                                let empty = emptyStateDescriptor
                                GlassEmptyState(
                                    title: empty.title,
                                    systemImage: empty.systemImage
                                )
                                .padding(.top, model.authorized ? 64 : 24)
                                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                            }
                        }
                        .animation(activeMasonryAnimation, value: visibleOrderKey)
                    }
                }
                .coordinateSpace(name: "feed-scroll")
                .accessibilityIdentifier("library-note-feed")
                .xhsScrollEdgeEffectHiddenTop()
                .background {
                    ZStack {
                        GlassBackdrop(color: .coral, intensity: 0.75)
                        Color.clear
                            .modifier(NoteHeroFrame(geometry: feedGeometry, role: "scroll", id: "feed"))
                    }
                    .ignoresSafeArea(edges: [.top, .bottom])
                }
            }
            .navigationTitle(L10n.text("tab.library"))
            .toolbar(.hidden, for: .navigationBar)
            .xhsSafeAreaBar(edge: .top, spacing: 0) {
                feedHeaderBar(snapshot: snapshot, bindFocus: true)
                    .opacity(feedGeometry.concealingHeader ? 0 : 1)
                    .animation(nil, value: feedGeometry.concealingHeader)
            }
            .xhsSafeAreaBar(edge: .bottom, spacing: 0) {
                if isSelecting {
                    selectionBar(snapshot: snapshot)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .task(id: identifiers) { await model.load(legacyIdentifiers: identifiers) }
            .task(id: OrphanReconcileTrigger(
                isLoaded: coordinator.isLoaded,
                authorized: model.authorized,
                hasLoadedPhotos: model.hasLoaded,
                libraryRevision: coordinator.libraryRevision,
                assetsRevision: model.revision
            )) {
                guard model.hasLoaded else { return }
                await model.reconcileOrphanPhotosIfNeeded(coordinator: coordinator)
            }
            .task(id: isFeedReady) {
                guard isFeedReady, !hasSettledInitialFeed else { return }
                // Let the initial hydrated layout frame settle without spring
                // scrambling before enabling interactive masonry animations.
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                hasSettledInitialFeed = true
            }
            .task(id: PendingOpenNoteTrigger(
                key: pendingOpenNoteKey,
                isFeedReady: isFeedReady,
                libraryRevision: coordinator.libraryRevision,
                assetsRevision: model.revision
            )) {
                guard isFeedReady, let key = pendingOpenNoteKey else { return }
                if let target = snapshot.sortedNotes.first(where: { $0.id == key }) {
                    pendingOpenNoteKey = nil
                    if !snapshot.visibleIDs.contains(target.id) {
                        search = ""
                        showsSearch = false
                        scope = 0
                        filter = 0
                        authorFilter = nil
                        collectionFilter = nil
                    }
                    open(target)
                } else if coordinator.note(forKey: key) == nil {
                    pendingOpenNoteKey = nil
                }
            }
            .onChange(of: scope) { _, _ in hasSettledInitialFeed = true }
            .onChange(of: filter) { _, _ in hasSettledInitialFeed = true }
            .onChange(of: sortOrderRaw) { _, _ in hasSettledInitialFeed = true }
            .onChange(of: pendingSearchTopic, initial: true) { _, topic in
                guard let topic, !topic.isEmpty else { return }
                pendingSearchTopic = nil
                hasSettledInitialFeed = true
                withAnimation(XHSDesign.animation(reduceMotion)) {
                    search = topic
                    showsSearch = true
                    scope = 0
                    filter = 0
                    authorFilter = nil
                    collectionFilter = nil
                }
            }
            .onChange(of: pendingAuthorFilter, initial: true) { _, authorKey in
                guard let authorKey, !authorKey.isEmpty else { return }
                pendingAuthorFilter = nil
                hasSettledInitialFeed = true
                withAnimation(XHSDesign.animation(reduceMotion)) {
                    authorFilter = authorKey
                    scope = 0
                    filter = 0
                    collectionFilter = nil
                    search = ""
                    showsSearch = false
                    searchFocused = false
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                Task { await model.reloadIfNeededOnForeground(legacyIdentifiers: identifiers) }
            }
            .onChange(of: snapshot.visibleIDs) { _, ids in
                selection.formIntersection(ids)
                feedGeometry.pruneCards(keeping: ids)
            }
            .background {
                let currentOpened = snapshot.sortedNotes.first(where: { $0.id == openedNote?.id }) ?? openedNote
                NoteHeroPresentation(item: $presentation.selection, card: true, source: feedGeometry, destination: readerGeometry,
                                     preview: { $0.id.hasPrefix("text:") ? nil : $0.image },
                                     foregroundHeader: { AnyView(feedHeaderBar(snapshot: snapshot, bindFocus: false)) },
                                     cardFooter: currentOpened.map { note in
                                         let displayedAuthor = note.displayAuthor(remark: coordinator.remark(for: note.authorKey))
                                         return {
                                             AnyView(
                                                 NoteFeedCardFooter(
                                                     author: displayedAuthor,
                                                     avatarURL: note.avatarURL,
                                                     liked: coordinator.likedNotes.contains(note.id),
                                                     isSelecting: isSelecting
                                                 )
                                             )
                                         }
                                     },
                                     contentRevision: AnyHashable(currentOpened),
                                     onDismiss: {
                                         if let topic = pendingTopicAfterDismiss {
                                             pendingTopicAfterDismiss = nil
                                             hasSettledInitialFeed = true
                                             withAnimation(XHSDesign.animation(reduceMotion)) {
                                                 search = topic
                                                 showsSearch = true
                                                 scope = 0
                                                 filter = 0
                                                 authorFilter = nil
                                                 collectionFilter = nil
                                             }
                                         } else if let authorKey = pendingAuthorAfterDismiss {
                                             pendingAuthorAfterDismiss = nil
                                             hasSettledInitialFeed = true
                                             withAnimation(XHSDesign.animation(reduceMotion)) {
                                                 authorFilter = authorKey
                                                 scope = 0
                                                 filter = 0
                                                 collectionFilter = nil
                                                 search = ""
                                                 showsSearch = false
                                                 searchFocused = false
                                             }
                                         } else if let noteID = pendingDeleteNoteIDAfterDismiss {
                                             pendingDeleteNoteIDAfterDismiss = nil
                                             confirmNoteDeletion([noteID])
                                         }
                                     }) { selected, close in
                    if let note = currentOpened {
                        NoteReaderView(note: note, initialImage: selected.image, coordinator: coordinator,
                                       namespace: previewTransition, heroGeometry: readerGeometry, onClose: close,
                                       onDelete: { ids in try await delete(ids, fromNoteID: note.id) },
                                       onCopy: coordinator.copyToClipboard,
                                       onTopic: { topic in
                                           pendingTopicAfterDismiss = topic
                                       },
                                       onDeleteNote: {
                                           pendingDeleteNoteIDAfterDismiss = note.id
                                           close()
                                       },
                                       onFilterAuthor: { authorKey in
                                           pendingAuthorAfterDismiss = authorKey
                                           close()
                                       })
                    }
                }
            }
            .onChange(of: presentation.errorMessage) { _, message in
                if let message { errorMessage = message; presentation.errorMessage = nil }
            }
            .onDisappear { presentation.cancel() }
            .alert(showsDeletion ? L10n.format("library.delete.title", deletion.count) : L10n.text("common.notice"),
                   isPresented: Binding(get: { showsDeletion || errorMessage != nil }, set: {
                       if !$0 { showsDeletion = false; errorMessage = nil }
                   })) {
                if showsDeletion {
                    Button(L10n.text("library.delete.confirm"), role: .destructive) {
                        let ids = deletion
                        busy = true
                        Task {
                            defer { busy = false }
                            do { try await delete(ids); AppFeedback.play(.success) }
                            catch { if !isPhotosCancellation(error) { errorMessage = error.localizedDescription; AppFeedback.play(.error) } }
                        }
                    }
                    Button(L10n.text("common.cancel"), role: .cancel) {}
                } else { Button(L10n.text("common.ok"), role: .cancel) {} }
            } message: { Text(showsDeletion ? L10n.text("library.delete.message") : errorMessage ?? "") }
            .fileImporter(isPresented: $showsArchivePicker, allowedContentTypes: [.folder]) { result in
                guard let noteID = reauthorizeNote else { return }
                reauthorizeNote = nil
                Task {
                    do {
                        let url = try result.get()
                        try await coordinator.reauthorizeNoteArchive(noteID, directory: url)
                    } catch let error as CocoaError where error.code == .userCancelled {
                        // Cancelling the directory picker leaves the grant intact.
                    } catch { errorMessage = error.localizedDescription; AppFeedback.play(.error) }
                }
            }
            .confirmationDialog(L10n.format("library.notes.delete_count", notesToDelete.count),
                                isPresented: $showsNoteDeletion, titleVisibility: .visible) {
                Button(L10n.text("library.notes.delete_keep_media"), role: .destructive) {
                    deleteSelectedNotes(deleteMedia: false)
                }
                Button(L10n.text("library.notes.delete_with_media"), role: .destructive) {
                    deleteSelectedNotes(deleteMedia: true)
                }
                Button(L10n.text("common.cancel"), role: .cancel) { notesToDelete.removeAll() }
            } message: { Text(L10n.text("library.notes.delete_message")) }
            .sheet(item: $share, onDismiss: {
                if let shareDirectory { try? FileManager.default.removeItem(at: shareDirectory) }
                shareDirectory = nil
            }) { MediaShareSheet(urls: $0.urls) }
            .alert(L10n.text("library.collection.new"), isPresented: $showsNewCollection) {
                TextField(L10n.text("library.collection.name"), text: $newCollectionName)
                Button(L10n.text("common.cancel"), role: .cancel) {
                    pendingCollectionNoteIDs.removeAll()
                }
                Button(L10n.text("common.done")) {
                    let noteIDsToAdd = pendingCollectionNoteIDs
                    pendingCollectionNoteIDs.removeAll()
                    if let collection = coordinator.createCollection(named: newCollectionName) {
                        if !noteIDsToAdd.isEmpty {
                            hasSettledInitialFeed = true
                            withAnimation(XHSDesign.animation(reduceMotion, .spring(response: 0.42, dampingFraction: 0.84))) {
                                coordinator.setMembership(noteIDsToAdd, in: collection.id, included: true)
                            }
                            if isSelecting {
                                withAnimation(XHSDesign.animation(reduceMotion)) {
                                    isSelecting = false
                                    selection.removeAll()
                                }
                            }
                        } else {
                            collectionFilter = collection.id
                        }
                    }
                }
            }
            .alert(L10n.text("library.collection.rename"), isPresented: Binding(
                get: { collectionToRename != nil },
                set: { if !$0 { collectionToRename = nil } }
            )) {
                TextField(L10n.text("library.collection.name"), text: $renameText)
                Button(L10n.text("common.cancel"), role: .cancel) { collectionToRename = nil }
                Button(L10n.text("common.done")) {
                    if let collection = collectionToRename {
                        coordinator.renameCollection(collection.id, to: renameText)
                    }
                    collectionToRename = nil
                }
            }
            .confirmationDialog(L10n.text("library.collection.delete"), isPresented: Binding(
                get: { collectionToDelete != nil },
                set: { if !$0 { collectionToDelete = nil } }
            ), titleVisibility: .visible) {
                Button(L10n.text("library.collection.delete"), role: .destructive) {
                    if let collection = collectionToDelete {
                        coordinator.deleteCollection(collection.id)
                        if collectionFilter == collection.id { collectionFilter = nil }
                    }
                    collectionToDelete = nil
                }
                Button(L10n.text("common.cancel"), role: .cancel) { collectionToDelete = nil }
            } message: {
                Text(L10n.text("library.collection.delete.message"))
            }
            .alert(L10n.text("library.author.remark"), isPresented: Binding(
                get: { authorToRemark != nil },
                set: { if !$0 { authorToRemark = nil } }
            )) {
                TextField(L10n.text("library.author.remark"), text: $remarkText)
                Button(L10n.text("common.cancel"), role: .cancel) { authorToRemark = nil }
                Button(L10n.text("common.done")) {
                    if let target = authorToRemark {
                        coordinator.setRemark(remarkText, for: target.id)
                    }
                    authorToRemark = nil
                }
            } message: {
                Text(L10n.text("library.author.remark.hint"))
            }
            .alert(L10n.text("common.notice"), isPresented: Binding(
                get: { browserCapturePrompt != nil },
                set: { if !$0 { browserCapturePrompt = nil } }
            )) {
                Button(L10n.text("library.metadata.open_browser")) {
                    if let target = browserCapturePrompt {
                        browserCapturePrompt = nil
                        browserCaptureSheet = target
                        AppFeedback.play(.navigation)
                    }
                }
                Button(L10n.text("common.cancel"), role: .cancel) { browserCapturePrompt = nil }
            } message: {
                Text(L10n.text("library.metadata.needs_browser"))
            }
            .sheet(item: $browserCaptureSheet, onDismiss: {
                if let notice = pendingMetadataNotice {
                    pendingMetadataNotice = nil
                    errorMessage = notice
                }
            }) { target in
                BrowserView(
                    settings: coordinator.settings,
                    initialURL: target.url,
                    onImport: { _, _ in },
                    onCaptureMetadata: { payload in
                        let applied = coordinator.applyBrowserNoteMetadata(payload, toNoteKey: target.id)
                        browserCaptureSheet = nil
                        if applied {
                            AppFeedback.play(.success)
                            pendingMetadataNotice = L10n.text("library.metadata.updated")
                        } else {
                            AppFeedback.play(.warning)
                            pendingMetadataNotice = L10n.text("library.metadata.up_to_date")
                        }
                    }
                )
            }
            .disabled(busy)
            .tint(.coral)
        }
    }

    private var emptyStateDescriptor: (title: String, systemImage: String) {
        if !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (L10n.text("feed.search.empty"), "magnifyingglass")
        }
        if collectionFilter != nil {
            return (L10n.text("library.collection.empty"), "folder")
        }
        if authorFilter != nil || filter != 0 {
            let icon = authorFilter != nil
                ? "person.crop.circle.badge.questionmark"
                : (filter == 4 ? "text.alignleft" : "line.3.horizontal.decrease.circle")
            return (L10n.text("library.filter.empty"), icon)
        }
        if scope == 1 {
            return (L10n.text("feed.bookmarks.empty"), "heart")
        }
        return (L10n.text("library.empty"), "photo.on.rectangle.angled")
    }

    private func feedHeaderBar(snapshot: NoteLibrarySnapshot, bindFocus: Bool) -> some View {
        VStack(spacing: 4) {
            XHSGlassContainer(spacing: 10) {
                HStack(spacing: 10) {
                    if isSelecting {
                        Button {
                            if snapshot.visibleIDs.isSubset(of: selection) { selection.subtract(snapshot.visibleIDs) } else { selection.formUnion(snapshot.visibleIDs) }
                            AppFeedback.play(.selection)
                        } label: {
                            Text(L10n.text(snapshot.visibleIDs.isSubset(of: selection) ? "library.deselect_all" : "library.select_all"))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 16)
                                .frame(minHeight: 44)
                                .contentShape(Capsule())
                                .xhsGlass(interactive: true, in: Capsule())
                        }
                        .buttonStyle(.xhsGlass)
                        .accessibilityIdentifier("library-select-all")
                        .disabled(snapshot.visibleIDs.isEmpty)
                    } else {
                        feedMenu(authors: snapshot.authors)
                    }
                    Spacer(minLength: 0)
                    if !isSelecting {
                        GlassSegmentedScope(items: [
                            GlassChipItem(value: 0, title: L10n.text("feed.discover"), accessibilityID: "feed-discover"),
                            GlassChipItem(value: 1, title: L10n.text("feed.bookmarks"), accessibilityID: "feed-bookmarks")
                        ], selection: $scope)
                        Spacer(minLength: 0)
                    }
                    if isSelecting {
                        Button {
                            withAnimation(XHSDesign.animation(reduceMotion)) { isSelecting = false; selection.removeAll() }
                            AppFeedback.play(.selection)
                        } label: {
                            Text(L10n.text("common.done"))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .frame(minHeight: 44)
                                .contentShape(Capsule())
                                .xhsGlass(tint: .coral, prominent: true, interactive: true, in: Capsule())
                        }
                        .buttonStyle(.xhsGlass)
                        .accessibilityIdentifier("library-select-done")
                    } else {
                        Button {
                            AppFeedback.play(.navigation)
                            let next = !showsSearch
                            withAnimation(XHSDesign.animation(reduceMotion)) { showsSearch = next }
                            if !next {
                                search = ""
                                searchFocused = false
                            } else {
                                Task { @MainActor in searchFocused = true }
                            }
                        } label: {
                            Image(systemName: showsSearch ? "xmark" : "magnifyingglass")
                                .font(.system(size: 18, weight: .medium))
                                .contentTransition(.symbolEffect(.replace))
                                .frame(width: 44, height: 44)
                                .contentShape(Circle())
                                .xhsGlass(interactive: true, in: Circle())
                        }
                        .buttonStyle(.xhsGlass)
                        .accessibilityLabel(L10n.text("library.search"))
                        .accessibilityIdentifier("feed-search")
                    }
                }
                .foregroundStyle(.primary)
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)

            if showsSearch {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    if bindFocus {
                        TextField(L10n.text("library.search"), text: $search)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .focused($searchFocused)
                            .submitLabel(.search).accessibilityIdentifier("feed-search-field")
                    } else {
                        TextField(L10n.text("library.search"), text: $search)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .submitLabel(.search)
                    }
                    if !search.isEmpty {
                        Button { search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .buttonStyle(.plain)
                            .accessibilityLabel(L10n.text("feed.search.clear"))
                    }
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .xhsGlass(interactive: true, in: Capsule())
                .padding(.horizontal, 12)
                .padding(.top, 4)
                .clipped()
                .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            }

            GlassChipBar(items: [
                GlassChipItem(value: 0, title: L10n.text("filter.all"), accessibilityID: "feed-filter-0"),
                GlassChipItem(value: 1, title: L10n.text("note.type.image"), accessibilityID: "feed-filter-1"),
                GlassChipItem(value: 2, title: L10n.text("note.type.video"), accessibilityID: "feed-filter-2"),
                GlassChipItem(value: 3, title: L10n.text("note.type.live_photo"), accessibilityID: "feed-filter-3"),
                GlassChipItem(value: 4, title: L10n.text("library.text_only"), accessibilityID: "feed-filter-4")
            ], selection: $filter, horizontalPadding: 12)

            if authorFilter != nil || collectionFilter != nil {
                activeFilterTokens(authors: snapshot.authors)
                    .clipped()
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            }
            if let progress = coordinator.metadataRepairProgress, progress.isRunning {
                metadataRepairBanner(progress)
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            }
            if busy { ProgressView().padding(4) }
        }
        .padding(.bottom, 8)
        .modifier(OptionalNoteHeroFrame(enabled: bindFocus, geometry: feedGeometry, role: "header", id: "feed"))
        .background {
            Group {
                if reduceTransparency {
                    Color(uiColor: .systemGroupedBackground)
                } else {
                    GlassBackdrop(color: .coral, intensity: 0.75)
                        .mask {
                            LinearGradient(stops: [
                                .init(color: .white.opacity(0.95), location: 0.0),
                                .init(color: .white.opacity(0.76), location: 0.44),
                                .init(color: .white.opacity(0.28), location: 0.78),
                                .init(color: .clear, location: 1.0)
                            ], startPoint: .top, endPoint: .bottom)
                        }
                }
            }
            .ignoresSafeArea(edges: .top)
            .allowsHitTesting(false)
        }
        .animation(XHSDesign.animation(reduceMotion), value: authorFilter)
        .animation(XHSDesign.animation(reduceMotion), value: collectionFilter)
        .animation(XHSDesign.animation(reduceMotion), value: isSelecting)
        .animation(XHSDesign.animation(reduceMotion), value: coordinator.metadataRepairProgress?.isRunning == true)
        .selectionFeedback(scope)
        .selectionFeedback(filter)
        .selectionFeedback(sortOrder)
    }

    private func metadataRepairBanner(_ progress: MetadataRepairProgress) -> some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
                .tint(.coral)
            Text(L10n.format("library.metadata.repairing", progress.completed, progress.total))
                .font(.caption.weight(.medium).monospacedDigit())
                .foregroundStyle(.primary)
                .contentTransition(.numericText())
                .lineLimit(1)
            Spacer(minLength: 4)
            Button {
                coordinator.cancelMetadataRepair()
                AppFeedback.play(.deactivation)
            } label: {
                Text(L10n.text("common.cancel"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.coral)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 28)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("feed-metadata-repair-cancel")
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .xhsGlass(tint: .coral.opacity(0.08), interactive: false, in: Capsule())
        .padding(.horizontal, 12)
        .padding(.top, 2)
        .accessibilityIdentifier("feed-metadata-repair-banner")
    }

    /// Author and collection filters live in the menu; once chosen they show
    /// here as removable tokens, so a narrowed feed never looks mysteriously
    /// empty.
    private func activeFilterTokens(authors: [(key: String, name: String, count: Int)]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            XHSGlassContainer(spacing: 8) {
                HStack(spacing: 8) {
                    if let authorFilter {
                        filterToken(authors.first { $0.key == authorFilter }?.name ?? L10n.text("library.authors"),
                                    systemImage: "person.fill") { self.authorFilter = nil }
                            .accessibilityIdentifier("feed-author-filter-token")
                    }
                    if let collectionFilter {
                        let activeCollection = coordinator.collection(collectionFilter)
                        filterToken(activeCollection?.name ?? L10n.text("library.collections"),
                                    systemImage: "folder.fill") { self.collectionFilter = nil }
                            .accessibilityIdentifier("feed-collection-filter-token")
                        if let activeCollection {
                            Menu {
                                Button {
                                    renameText = activeCollection.name
                                    collectionToRename = activeCollection
                                } label: {
                                    Label(L10n.text("library.collection.rename"), systemImage: "pencil")
                                }
                                Button(role: .destructive) {
                                    collectionToDelete = activeCollection
                                } label: {
                                    Label(L10n.text("library.collection.delete"), systemImage: "trash")
                                }
                            } label: {
                                Image(systemName: "ellipsis")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(Color.coral)
                                    .frame(width: 32, height: 32)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.xhsGlass)
                            .xhsGlass(tint: .coral.opacity(0.14), prominent: false, interactive: true, in: Circle())
                            .accessibilityLabel(L10n.text("library.collection.manage"))
                            .accessibilityIdentifier("feed-collection-manage")
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 2)
            }
        }
        .scrollClipDisabled()
    }

    private func filterToken(_ title: String, systemImage: String, clear: @escaping () -> Void) -> some View {
        Button {
            withAnimation(XHSDesign.animation(reduceMotion)) { clear() }
            AppFeedback.play(.selection)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: systemImage).font(.caption)
                Text(title).lineLimit(1)
                Image(systemName: "xmark").font(.caption2.weight(.bold)).opacity(0.7)
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(Color.coral)
            .padding(.horizontal, 12)
            .frame(minHeight: 32)
            .contentShape(Capsule())
            .xhsGlass(tint: .coral.opacity(0.14), prominent: false, interactive: true, in: Capsule())
        }
        .buttonStyle(.xhsGlass)
        .accessibilityHint(L10n.text("feed.filter.clear"))
    }

    private func feedMenu(authors: [(key: String, name: String, count: Int)]) -> some View {
        Menu {
            Button {
                withAnimation(XHSDesign.animation(reduceMotion)) { isSelecting = true }
                AppFeedback.play(.selection)
            } label: {
                Label(L10n.text("library.select"), systemImage: "checkmark.circle")
            }
            .accessibilityIdentifier("library-enter-selection")
            Divider()
            Picker(L10n.text("library.sort"), selection: sortOrderBinding.animation(XHSDesign.animation(reduceMotion, .spring(response: 0.42, dampingFraction: 0.84)))) {
                ForEach(NoteSortOrder.allCases) { order in
                    Text(L10n.text(order.localizationKey)).tag(order)
                }
            }
            Menu {
                Button {
                    guard authorFilter != nil else { return }
                    withAnimation(XHSDesign.animation(reduceMotion, .spring(response: 0.42, dampingFraction: 0.84))) {
                        authorFilter = nil
                    }
                    AppFeedback.play(.selection)
                } label: {
                    Label(L10n.text("library.filter.all"), systemImage: authorFilter == nil ? "checkmark" : "")
                }
                ForEach(authors, id: \.key) { author in
                    Button {
                        guard authorFilter != author.key else { return }
                        withAnimation(XHSDesign.animation(reduceMotion, .spring(response: 0.42, dampingFraction: 0.84))) {
                            authorFilter = author.key
                        }
                        AppFeedback.play(.selection)
                    } label: {
                        Label("\(author.name) (\(author.count))",
                              systemImage: authorFilter == author.key ? "checkmark" : "person")
                    }
                }
            } label: {
                Label(L10n.text("library.authors"), systemImage: "person.2")
            }
            Menu {
                Button {
                    guard collectionFilter != nil else { return }
                    withAnimation(XHSDesign.animation(reduceMotion, .spring(response: 0.42, dampingFraction: 0.84))) {
                        collectionFilter = nil
                    }
                    AppFeedback.play(.selection)
                } label: {
                    Label(L10n.text("library.filter.all"), systemImage: collectionFilter == nil ? "checkmark" : "")
                }
                ForEach(coordinator.collections) { collection in
                    Button {
                        guard collectionFilter != collection.id else { return }
                        withAnimation(XHSDesign.animation(reduceMotion, .spring(response: 0.42, dampingFraction: 0.84))) {
                            collectionFilter = collection.id
                        }
                        AppFeedback.play(.selection)
                    } label: {
                        Label("\(collection.name) (\(collection.noteIDs.count))",
                              systemImage: collectionFilter == collection.id ? "checkmark" : "folder")
                    }
                }
                if !coordinator.collections.isEmpty {
                    Divider()
                    Menu {
                        ForEach(coordinator.collections) { collection in
                            Menu {
                                Button {
                                    renameText = collection.name
                                    collectionToRename = collection
                                } label: {
                                    Label(L10n.text("library.collection.rename"), systemImage: "pencil")
                                }
                                Button(role: .destructive) {
                                    collectionToDelete = collection
                                } label: {
                                    Label(L10n.text("library.collection.delete"), systemImage: "trash")
                                }
                            } label: {
                                Label("\(collection.name) (\(collection.noteIDs.count))", systemImage: "folder")
                            }
                        }
                    } label: {
                        Label(L10n.text("library.collection.manage"), systemImage: "slider.horizontal.3")
                    }
                }
                Divider()
                Button {
                    pendingCollectionNoteIDs = []
                    newCollectionName = ""
                    showsNewCollection = true
                } label: {
                    Label(L10n.text("library.collection.new"), systemImage: "plus")
                }
            } label: {
                Label(L10n.text("library.collections"), systemImage: "folder")
            }
            let repairRunning = coordinator.metadataRepairProgress?.isRunning == true
            let repairableCount = coordinator.repairableMetadataCount
            if repairRunning || repairableCount > 0 {
                Divider()
                if repairRunning {
                    Button(role: .destructive) {
                        coordinator.cancelMetadataRepair()
                        AppFeedback.play(.deactivation)
                    } label: {
                        Label(L10n.text("library.metadata.repair_cancel"), systemImage: "xmark.circle")
                    }
                    .accessibilityIdentifier("library-metadata-repair-cancel")
                } else {
                    Button {
                        coordinator.repairAllMissingMetadata()
                        AppFeedback.play(.confirmation)
                    } label: {
                        Label("\(L10n.text("library.metadata.repair_all")) (\(repairableCount))", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .accessibilityIdentifier("library-metadata-repair-all")
                }
            }
        } label: {
            Image(systemName: authorFilter != nil || collectionFilter != nil
                  ? "line.3.horizontal.decrease" : "line.3.horizontal")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(authorFilter != nil || collectionFilter != nil ? Color.coral : Color.primary)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.xhsGlass)
        .xhsGlass(interactive: true, in: Circle())
        .accessibilityLabel(L10n.text("common.more"))
        .accessibilityIdentifier("library-select")
    }

    /// Floating glass selection toolbar: the count on the left, actions grouped
    /// in one capsule on the right, both above the system tab bar.
    private func selectionBar(snapshot: NoteLibrarySnapshot) -> some View {
        let selectedNotes = selection.isEmpty ? [] : snapshot.visible.filter { selection.contains($0.id) }
        let selectedLinks = selection.isEmpty ? [] : NoteLibrary.selectedLinks(in: snapshot.sortedNotes, noteIDs: selection)
        let allSelectedLiked = !selection.isEmpty && selection.isSubset(of: coordinator.likedNotes)
        let masonryAnimation = XHSDesign.animation(reduceMotion, .spring(response: 0.42, dampingFraction: 0.84))
        return XHSGlassContainer(spacing: 10) {
            HStack(spacing: 10) {
                Text(L10n.format("library.notes.selection_count", selection.count))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .contentTransition(.numericText(value: Double(selection.count)))
                    .padding(.horizontal, 14)
                    .frame(minHeight: 50)
                    .xhsGlass(in: Capsule())
                    .accessibilityIdentifier("library-selection-count")
                Spacer(minLength: 0)
                HStack(spacing: 0) {
                    Menu {
                        ForEach(coordinator.collections) { collection in
                            let allIncluded = !selection.isEmpty && selection.isSubset(of: collection.noteIDs)
                            Button {
                                let ids = selection
                                hasSettledInitialFeed = true
                                withAnimation(masonryAnimation) {
                                    coordinator.setMembership(ids, in: collection.id, included: !allIncluded)
                                }
                            } label: {
                                Label(collection.name, systemImage: allIncluded ? "checkmark" : "folder")
                            }
                        }
                        if !coordinator.collections.isEmpty {
                            Divider()
                        }
                        Button {
                            pendingCollectionNoteIDs = selection
                            newCollectionName = ""
                            showsNewCollection = true
                        } label: {
                            Label(L10n.text("library.collection.new"), systemImage: "plus")
                        }
                    } label: {
                        Image(systemName: "folder.badge.plus")
                            .foregroundStyle(.primary)
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.xhsGlass)
                    .accessibilityLabel(L10n.text("library.collection.batch_add"))
                    .accessibilityIdentifier("library-selection-collection")

                    Button {
                        let ids = selection
                        hasSettledInitialFeed = true
                        withAnimation(masonryAnimation) {
                            coordinator.setLiked(ids, liked: !allSelectedLiked)
                        }
                    } label: {
                        Image(systemName: allSelectedLiked ? "heart.fill" : "heart")
                            .foregroundStyle(allSelectedLiked ? Color.coral : Color.primary)
                            .contentTransition(.symbolEffect(.replace))
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.xhsGlass)
                    .accessibilityLabel(L10n.text(allSelectedLiked ? "feed.bookmark.remove" : "feed.bookmark"))
                    .accessibilityIdentifier("library-selection-like")

                    Menu {
                        Button {
                            coordinator.copyToClipboard(selectedLinks.joined(separator: "\n"))
                            errorMessage = L10n.format("library.links.copied", selectedLinks.count)
                        } label: {
                            Label(L10n.format("library.links.copy_selected", selectedLinks.count),
                                  systemImage: "link")
                        }
                        .disabled(selectedLinks.isEmpty)
                    } label: {
                        Image(systemName: "ellipsis")
                            .foregroundStyle(.primary)
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.xhsGlass)
                    .accessibilityLabel(L10n.text("library.more"))
                    .accessibilityIdentifier("library-selection-more")

                    Button { exportNotes(selectedNotes) } label: {
                        Image(systemName: "square.and.arrow.up")
                            .foregroundStyle(.primary)
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.xhsGlass)
                    .accessibilityLabel(L10n.text("library.notes.share"))
                    .accessibilityIdentifier("library-share")

                    Button(role: .destructive) { confirmNoteDeletion(selection) } label: {
                        Image(systemName: "trash")
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.xhsGlass)
                    .accessibilityLabel(L10n.text("common.delete"))
                    .accessibilityIdentifier("library-delete")
                }
                .font(.system(size: 18, weight: .medium))
                .padding(.horizontal, 4)
                .xhsGlass(interactive: true, in: Capsule())
            }
        }
        .disabled(selection.isEmpty || busy)
        .opacity(selection.isEmpty ? 0.85 : 1)
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .xhsBarBackdrop(edge: .bottom)
    }

    /// A compact banner instead of a full-screen block: text-only and Files notes
    /// stay usable without photo permission.
    private var permissionBanner: some View {
        HStack(spacing: 12) {
            IconTile(systemImage: "photo.badge.exclamationmark", color: .orange, size: 34)
            Text(L10n.text("library.permission.body"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button {
                let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
                if status == .denied || status == .restricted {
                    UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
                } else { Task { await model.load(legacyIdentifiers: identifiers, requestPermission: true) } }
            } label: {
                Text(L10n.text("library.permission.action"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 32)
                    .contentShape(Capsule())
                    .xhsGlass(tint: .coral, prominent: true, interactive: true, in: Capsule())
            }
            .buttonStyle(.xhsGlass)
        }
        .padding(12)
        .xhsGlass(tint: .orange.opacity(0.08), prominent: false, interactive: false, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }

    private func refreshMetadata(for note: LibraryNote) {
        guard !busy else { return }
        busy = true
        AppFeedback.play(.navigation)
        let noteKey = note.id
        Task {
            defer { busy = false }
            let outcome = await coordinator.refreshNoteMetadata(noteKey: noteKey)
            switch outcome {
            case .updated:
                AppFeedback.play(.success)
                errorMessage = L10n.text("library.metadata.updated")
            case .unchanged:
                AppFeedback.play(.confirmation)
                errorMessage = L10n.text("library.metadata.up_to_date")
            case .needsBrowser(let url):
                AppFeedback.play(.warning)
                browserCapturePrompt = BrowserCaptureTarget(id: noteKey, url: url)
            case .failed(let message):
                AppFeedback.play(.error)
                errorMessage = message
            }
        }
    }

    /// Opening must work for every note, including text-only ones. A note with a
    /// cover goes through the media presentation so the hero transition runs; a
    /// note without one opens the reader directly with a stand-in first frame.
    private func open(_ note: LibraryNote) {
        pendingTopicAfterDismiss = nil
        pendingAuthorAfterDismiss = nil
        pendingDeleteNoteIDAfterDismiss = nil
        openedNote = note
        feedGeometry.selectedID = note.id
        feedGeometry.title = note.title
        feedGeometry.coverRatio = note.coverRatio
        readerGeometry.selectedID = note.id
        guard let cover = note.cover else {
            openTextOnly(note)
            return
        }
        presentation.open(cover.id, identifiers: note.identifiers, sourceKey: note.id)
    }

    private func openTextOnly(_ note: LibraryNote) {
        AppFeedback.play(.navigation)
        presentation.selection = MediaViewerSelection(id: "text:" + note.id, identifiers: [], image: UIImage())
    }
    private func toggle(_ note: LibraryNote) {
        if !selection.insert(note.id).inserted { selection.remove(note.id) }
        AppFeedback.play(.selection)
    }

    private func confirmNoteDeletion(_ ids: Set<String>) {
        notesToDelete = ids
        showsNoteDeletion = true
        AppFeedback.play(.warning)
    }

    private func deleteSelectedNotes(deleteMedia: Bool) {
        let ids = notesToDelete
        let all = NoteLibrary.notes(stored: coordinator.notes,
                                    media: model.assets.map(LibraryMedia.init),
                                    hiddenMediaIDs: coordinator.hiddenMediaIDs)
        let standalone = all.filter { ids.contains($0.id) && coordinator.note(forKey: $0.id) == nil }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await coordinator.deleteNotes(ids, deleteMedia: deleteMedia,
                                                  additionalMedia: Set(standalone.flatMap(\.identifiers)))
                selection.subtract(ids)
                await model.load(legacyIdentifiers: identifiers)
            } catch { if !isPhotosCancellation(error) { errorMessage = error.localizedDescription; AppFeedback.play(.error) } }
        }
    }

    private func exportNotes(_ notes: [LibraryNote]) {
        guard !notes.isEmpty else { return }
        busy = true
        AppFeedback.play(.navigation)
        Task {
            defer { busy = false }
            do {
                let files = try await MediaExporter.shared.export(notes: notes)
                shareDirectory = files.directory
                share = files
            } catch { errorMessage = error.localizedDescription; AppFeedback.play(.error) }
        }
    }
    private func confirmDelete(_ ids: Set<String>) { deletion = ids; showsDeletion = true; AppFeedback.play(.warning) }
    private func delete(_ ids: Set<String>, fromNoteID: String? = nil) async throws {
        do {
            try await coordinator.deleteMedia(ids, fromNoteID: fromNoteID)
        } catch {
            await model.load(legacyIdentifiers: identifiers)
            throw error
        }
        await model.load(legacyIdentifiers: identifiers)
    }

    private static func contentSizeCategory(for dynamicTypeSize: DynamicTypeSize) -> UIContentSizeCategory {
        switch dynamicTypeSize {
        case .xSmall: return .extraSmall
        case .small: return .small
        case .medium: return .medium
        case .large: return .large
        case .xLarge: return .extraLarge
        case .xxLarge: return .extraExtraLarge
        case .xxxLarge: return .extraExtraExtraLarge
        case .accessibility1: return .accessibilityMedium
        case .accessibility2: return .accessibilityLarge
        case .accessibility3: return .accessibilityExtraLarge
        case .accessibility4: return .accessibilityExtraExtraLarge
        case .accessibility5: return .accessibilityExtraExtraExtraLarge
        @unknown default: return .large
        }
    }

    private static func estimatedPermissionBannerHeight(for dynamicTypeSize: DynamicTypeSize) -> CGFloat {
        let traits = UITraitCollection(preferredContentSizeCategory: contentSizeCategory(for: dynamicTypeSize))
        let captionSize = UIFontMetrics(forTextStyle: .caption1).scaledValue(for: 12, compatibleWith: traits)
        let lines: CGFloat = dynamicTypeSize.isAccessibilitySize ? 4 : 2
        return max(68, ceil(captionSize * 1.35 * lines) + 36)
    }

    private static func estimatedVerticalRanges(
        for notes: [LibraryNote],
        width: CGFloat,
        columns: Int,
        horizontalSpacing: CGFloat,
        verticalSpacing: CGFloat,
        dynamicTypeSize: DynamicTypeSize,
        topOffset: CGFloat = 0
    ) -> [String: ClosedRange<CGFloat>] {
        let count = max(1, columns)
        var columnHeights = Array(repeating: topOffset, count: count)
        var ranges: [String: ClosedRange<CGFloat>] = [:]
        ranges.reserveCapacity(notes.count)
        let safeWidth = max(1, width)
        let traits = UITraitCollection(preferredContentSizeCategory: contentSizeCategory(for: dynamicTypeSize))
        let titleFontSize = UIFontMetrics(forTextStyle: .subheadline).scaledValue(for: 15, compatibleWith: traits)
        let authorFontSize = UIFontMetrics(forTextStyle: .caption2).scaledValue(for: 11, compatibleWith: traits)
        let titleLineHeight = ceil(titleFontSize * 1.24)
        let footerHeight = max(44, ceil(authorFontSize * 1.35) + 8)
        let availableTitleWidth = max(1, safeWidth - 20)
        for note in notes {
            let column = columnHeights.indices.min(by: { columnHeights[$0] < columnHeights[$1] }) ?? 0
            let top = columnHeights[column]
            let titleHeight: CGFloat
            if note.title.isEmpty {
                titleHeight = 0
            } else {
                let estimatedLines: CGFloat
                if note.title.contains("\n") {
                    estimatedLines = 2
                } else {
                    var estimatedWidth: CGFloat = 0
                    for scalar in note.title.unicodeScalars {
                        estimatedWidth += scalar.isASCII ? titleFontSize * 0.56 : titleFontSize * 1.02
                        if estimatedWidth > availableTitleWidth { break }
                    }
                    estimatedLines = estimatedWidth > availableTitleWidth ? 2 : 1
                }
                titleHeight = 9 + estimatedLines * titleLineHeight + (estimatedLines > 1 ? 3 : 0)
            }
            let estimatedHeight = safeWidth / note.coverRatio + titleHeight + footerHeight
            let bottom = top + estimatedHeight
            ranges[note.id] = top...bottom
            columnHeights[column] = bottom + verticalSpacing
        }
        return ranges
    }
    private func export(_ ids: [String]) {
        busy = true; AppFeedback.play(.navigation)
        Task {
            defer { busy = false }
            do {
                let files = try await MediaExporter.shared.export(identifiers: ids)
                shareDirectory = files.directory; share = files
            } catch { if !isPhotosCancellation(error) { errorMessage = error.localizedDescription; AppFeedback.play(.error) } }
        }
    }
}

/// Single-container shortest-column-first masonry layout. Keeping every visible
/// card in one `ForEach` lets SwiftUI preserve view identity (`note.id`) and
/// smoothly spring-interpolate cross-column moves across Discover/Bookmarks,
/// filters, and sort changes.
private struct MasonryLayout: Layout {
    var columns: Int
    var horizontalSpacing: CGFloat = 8
    var verticalSpacing: CGFloat = 10
    var contentKey: MasonryContentKey

    struct Cache {
        var width: CGFloat = -1
        var columnCount: Int = 0
        var horizontalSpacing: CGFloat = -1
        var verticalSpacing: CGFloat = -1
        var contentKey: MasonryContentKey?
        var subviewCount: Int = -1
        var frames: [CGRect] = []
        var totalHeight: CGFloat = 0
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        let count = max(1, columns)
        if cache.columnCount != count
            || cache.horizontalSpacing != horizontalSpacing
            || cache.verticalSpacing != verticalSpacing
            || cache.subviewCount != subviews.count
            || cache.contentKey != contentKey {
            cache.width = -1
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let width = max(0, proposal.width ?? 320)
        computeLayout(width: width, subviews: subviews, cache: &cache)
        return CGSize(width: width, height: cache.totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        computeLayout(width: bounds.width, subviews: subviews, cache: &cache)
        for (index, subview) in subviews.enumerated() where index < cache.frames.count {
            let frame = cache.frames[index]
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: frame.width, height: frame.height)
            )
        }
    }

    private func computeLayout(width: CGFloat, subviews: Subviews, cache: inout Cache) {
        let count = max(1, columns)
        if cache.width == width,
           cache.columnCount == count,
           cache.horizontalSpacing == horizontalSpacing,
           cache.verticalSpacing == verticalSpacing,
           cache.contentKey == contentKey,
           cache.subviewCount == subviews.count,
           cache.frames.count == subviews.count {
            return
        }
        cache.width = width
        cache.columnCount = count
        cache.horizontalSpacing = horizontalSpacing
        cache.verticalSpacing = verticalSpacing
        cache.contentKey = contentKey
        cache.subviewCount = subviews.count
        cache.frames.removeAll(keepingCapacity: true)
        guard !subviews.isEmpty, width > 0 else {
            cache.totalHeight = 0
            return
        }
        let columnWidth = max(1, (width - CGFloat(count - 1) * horizontalSpacing) / CGFloat(count))
        var columnHeights = Array(repeating: CGFloat.zero, count: count)
        let itemProposal = ProposedViewSize(width: columnWidth, height: nil)
        for subview in subviews {
            let measured = subview.sizeThatFits(itemProposal)
            let column = columnHeights.indices.min(by: { columnHeights[$0] < columnHeights[$1] }) ?? 0
            let x = CGFloat(column) * (columnWidth + horizontalSpacing)
            let y = columnHeights[column]
            cache.frames.append(CGRect(x: x, y: y, width: columnWidth, height: measured.height))
            columnHeights[column] = y + measured.height + verticalSpacing
        }
        cache.totalHeight = max(0, (columnHeights.max() ?? 0) - verticalSpacing)
    }
}

/// Asymmetric masonry card transition:
/// - Entering cards glide smoothly upward from below with subtle scale & fade.
/// - Surviving/repositioning cards stay on top (`zIndex(2)`) so cross-column
///   moves never pass underneath departing cards.
/// - Exiting cards scale down gently (`0.92`) and fade out behind (`zIndex(0)`).
private struct MasonryCardTransition: Transition {
    let reduceMotion: Bool
    var enabled: Bool = true

    func body(content: Content, phase: TransitionPhase) -> some View {
        guard enabled else { return content.opacity(1).scaleEffect(1).offset(y: 0).zIndex(2) }
        let scale: CGFloat = reduceMotion ? 1 : (phase == .willAppear ? 0.93 : (phase == .didDisappear ? 0.92 : 1))
        let yOffset: CGFloat = (!reduceMotion && phase == .willAppear) ? 84 : 0
        let zOrder: Double = phase == .identity ? 2 : (phase == .willAppear ? 1 : 0)
        return content
            .opacity(phase.isIdentity ? 1 : 0)
            .scaleEffect(scale)
            .offset(y: yOffset)
            .zIndex(zOrder)
    }
}

private struct OptionalNoteHeroFrame: ViewModifier {
    let enabled: Bool
    let geometry: NoteHeroGeometry
    let role: String
    let id: String

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.modifier(NoteHeroFrame(geometry: geometry, role: role, id: id))
        } else {
            content
        }
    }
}

private extension View {
    func mediaBadge() -> some View {
        font(.caption2.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 4)
            .foregroundStyle(.white)
            .background(.black.opacity(0.55), in: Capsule())
            .padding(6)
    }

    @ViewBuilder
    func xhsScrollEdgeEffectHiddenTop() -> some View {
        if #available(iOS 26.0, *) {
            self.scrollEdgeEffectHidden(true, for: .top)
        } else {
            self
        }
    }

    @ViewBuilder
    func xhsViewerGlassControl(tint: Color) -> some View {
        if #available(iOS 26.0, *) {
            self.buttonStyle(.glass).tint(tint)
        } else {
            self.buttonStyle(.xhsGlass)
                .foregroundStyle(tint)
                .contentShape(Circle())
                .xhsGlass(interactive: true, darkOverlay: true, in: Circle())
        }
    }
}

struct HDRImage: UIViewRepresentable {
    let image: UIImage
    var range: UIImage.DynamicRange = .high

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView()
        view.contentMode = .scaleAspectFill
        view.clipsToBounds = true
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .vertical)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return view
    }
    func updateUIView(_ view: UIImageView, context: Context) {
        view.preferredImageDynamicRange = range
        if view.image !== image { view.image = image }
    }
}

struct MediaViewer: View {
    @State private var identifiers: [String]
    @State private var selected: String
    @State private var resolvedVideoStates: [String: Bool] = [:]
    @State private var zoomTrigger = 0
    @State private var showsDeletion = false
    @State private var busy = false
    @State private var errorMessage: String?
    @State private var share: MediaShareFiles?
    @State private var shareDirectory: URL?
    private let onDelete: ((Set<String>) async throws -> Void)?
    private let onSelect: ((String) -> Void)?
    private let heroGeometry: NoteHeroGeometry?
    private let onClose: (() -> Void)?
    private let initialIdentifier: String
    private let initialImage: UIImage
    private let transition: Namespace.ID
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(identifiers: [String], initialIdentifier: String, initialImage: UIImage,
         transition: Namespace.ID, onDelete: ((Set<String>) async throws -> Void)? = nil,
         onSelect: ((String) -> Void)? = nil, heroGeometry: NoteHeroGeometry? = nil, onClose: (() -> Void)? = nil) {
        _identifiers = State(initialValue: identifiers)
        _selected = State(initialValue: initialIdentifier)
        self.onDelete = onDelete
        self.onSelect = onSelect
        self.heroGeometry = heroGeometry
        self.onClose = onClose
        self.initialIdentifier = initialIdentifier
        self.initialImage = initialImage
        self.transition = transition
    }

    private static func isFileVideo(_ id: String) -> Bool {
        guard id.hasPrefix("file:") else { return false }
        let paths = id.dropFirst("file:".count).split(separator: "\n").map(String.init)
        return !paths.isEmpty && paths.allSatisfy { MediaFileValidator.isVideoFile(URL(fileURLWithPath: $0)) }
    }

    private var isCurrentVideo: Bool {
        if selected.hasPrefix("file:") {
            return Self.isFileVideo(selected)
        }
        return resolvedVideoStates[selected] ?? false
    }

    private var pageTitle: String { "\((identifiers.firstIndex(of: selected) ?? 0) + 1) / \(identifiers.count)" }

    private var pages: some View {
        TabView(selection: $selected) {
            ForEach(identifiers, id: \.self) { id in
                PhotosMediaView(identifier: id, initialImage: id == initialIdentifier ? initialImage : nil,
                                active: selected == id, zoomTrigger: selected == id ? zoomTrigger : 0,
                                backgroundColor: heroGeometry == nil ? .black : .clear,
                                heroGeometry: heroGeometry).tag(id)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
    }

    var body: some View {
        Group {
            if heroGeometry != nil { floatingViewer }
            else { systemViewer }
        }
        .disabled(busy)
        .task(id: identifiers) {
            let photoIDs = identifiers.filter { !$0.hasPrefix("file:") && resolvedVideoStates[$0] == nil }
            guard !photoIDs.isEmpty else { return }
            let resolved = await Task.detached(priority: .userInitiated) {
                var states: [String: Bool] = [:]
                PHAsset.fetchAssets(withLocalIdentifiers: photoIDs, options: nil)
                    .enumerateObjects { asset, _, _ in
                        states[asset.localIdentifier] = asset.mediaType == .video
                    }
                for id in photoIDs where states[id] == nil {
                    states[id] = false
                }
                return states
            }.value
            guard !Task.isCancelled else { return }
            resolvedVideoStates.merge(resolved) { _, new in new }
        }
        .task(id: selected) {
            let id = selected
            guard !id.hasPrefix("file:"), resolvedVideoStates[id] == nil else { return }
            let isVideo = await Task.detached(priority: .userInitiated) {
                PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject?.mediaType == .video
            }.value
            guard !Task.isCancelled else { return }
            resolvedVideoStates[id] = isVideo
        }
        .onChange(of: selected) { _, id in zoomTrigger = 0; heroGeometry?.selectedID = id; onSelect?(id); AppFeedback.play(.selection) }
        .alert(showsDeletion ? L10n.format("library.delete.title", 1) : L10n.text("common.notice"),
               isPresented: Binding(get: { showsDeletion || errorMessage != nil }, set: {
                   if !$0 { showsDeletion = false; errorMessage = nil }
               })) {
            if showsDeletion {
                Button(L10n.text("library.delete.confirm"), role: .destructive) { deleteCurrent() }
                Button(L10n.text("common.cancel"), role: .cancel) {}
            } else { Button(L10n.text("common.ok"), role: .cancel) {} }
        } message: { Text(showsDeletion ? L10n.text("library.delete.message") : errorMessage ?? "") }
        .sheet(item: $share, onDismiss: {
            if let shareDirectory { try? FileManager.default.removeItem(at: shareDirectory) }
            shareDirectory = nil
        }) { MediaShareSheet(urls: $0.urls) }
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
        .modifier(OptionalSystemMediaZoom(enabled: heroGeometry == nil, id: selected, namespace: transition))
    }

    private var floatingViewer: some View {
        let video = isCurrentVideo
        return pages
            .ignoresSafeArea()
            .overlay(alignment: .top) {
                XHSGlassContainer(spacing: 12) {
                    HStack(spacing: 8) {
                        closeControl
                        Spacer(minLength: 8)
                        Text(pageTitle)
                            .font(.system(size: 13, weight: .semibold).monospacedDigit())
                            .contentTransition(.numericText())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .xhsGlass(tint: .black.opacity(0.28), prominent: false, interactive: false, darkOverlay: true, in: Capsule())
                            .accessibilityIdentifier("viewer-page-count")
                        Spacer(minLength: 8)
                        if video {
                            HStack(spacing: 8) {
                                if busy { ProgressView().tint(.white) }
                                shareControl
                                if onDelete != nil { deleteControl }
                            }
                        } else {
                            Color.clear.frame(width: 48, height: 48)
                        }
                    }
                }
                .padding(.horizontal, 16).padding(.top, 12)
                .animation(XHSDesign.animation(reduceMotion, XHSDesign.snappy), value: selected)
            }
            .overlay(alignment: .bottom) {
                if !video {
                    XHSGlassContainer(spacing: 12) {
                        HStack {
                            shareControl
                            Spacer()
                            zoomControl
                            Spacer()
                            if busy { ProgressView().tint(.white) }
                            if onDelete != nil { deleteControl }
                        }
                    }
                    .padding(.horizontal, 16).padding(.bottom, 12)
                }
            }
            .background(.clear)
    }

    private var closeControl: some View {
        Button { AppFeedback.play(.navigation); close() } label: {
            Image(systemName: "xmark").font(.system(size: 19)).frame(width: 48, height: 48)
        }.xhsViewerGlassControl(tint: .white).accessibilityLabel(L10n.text("common.done")).accessibilityIdentifier("viewer-close")
    }
    private var shareControl: some View {
        Button { export() } label: {
            Image(systemName: "square.and.arrow.up").font(.system(size: 21)).frame(width: 48, height: 48)
        }.xhsViewerGlassControl(tint: .white).accessibilityLabel(L10n.text("library.share")).accessibilityIdentifier("viewer-share")
    }
    private var zoomControl: some View {
        Button { zoomTrigger += 1 } label: {
            Image(systemName: "plus.magnifyingglass").font(.system(size: 21)).frame(width: 48, height: 48)
        }.xhsViewerGlassControl(tint: .white).accessibilityLabel(L10n.text("viewer.zoom")).accessibilityIdentifier("viewer-zoom")
    }
    private var deleteControl: some View {
        Button(role: .destructive) { AppFeedback.play(.warning); showsDeletion = true } label: {
            Image(systemName: "trash").font(.system(size: 21)).frame(width: 48, height: 48)
        }.xhsViewerGlassControl(tint: .red).accessibilityLabel(L10n.text("common.delete")).accessibilityIdentifier("viewer-delete")
    }

    @ViewBuilder
    private var systemViewerBottomItems: some View {
        shareControl
        Spacer()
        if !isCurrentVideo { zoomControl; Spacer() }
        if busy { ProgressView().tint(.white) }
        if onDelete != nil { deleteControl }
    }

    @ViewBuilder
    private func systemViewerToolbar<Content: View>(for content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.toolbar {
                ToolbarItem(placement: .topBarLeading) { closeControl }
                    .sharedBackgroundVisibility(.hidden)
                ToolbarItemGroup(placement: .bottomBar) {
                    systemViewerBottomItems
                }
                .sharedBackgroundVisibility(.hidden)
            }
        } else {
            content.toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { AppFeedback.play(.navigation); close() } label: {
                        Image(systemName: "xmark")
                    }
                    .tint(.white)
                    .accessibilityLabel(L10n.text("common.done"))
                    .accessibilityIdentifier("viewer-close")
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button { export() } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .tint(.white)
                    .accessibilityLabel(L10n.text("library.share"))
                    .accessibilityIdentifier("viewer-share")
                    Spacer()
                    if !isCurrentVideo {
                        Button { zoomTrigger += 1 } label: {
                            Image(systemName: "plus.magnifyingglass")
                        }
                        .tint(.white)
                        .accessibilityLabel(L10n.text("viewer.zoom"))
                        .accessibilityIdentifier("viewer-zoom")
                        Spacer()
                    }
                    if busy { ProgressView().tint(.white) }
                    if onDelete != nil {
                        Button(role: .destructive) { AppFeedback.play(.warning); showsDeletion = true } label: {
                            Image(systemName: "trash")
                        }
                        .tint(.red)
                        .accessibilityLabel(L10n.text("common.delete"))
                        .accessibilityIdentifier("viewer-delete")
                    }
                }
            }
        }
    }

    private var systemViewer: some View {
        NavigationStack {
            systemViewerToolbar(for:
                pages.background(.black).ignoresSafeArea(edges: .bottom)
                    .navigationTitle(pageTitle).navigationBarTitleDisplayMode(.inline)
            )
            .toolbarColorScheme(.dark, for: .navigationBar, .bottomBar)
            .toolbarBackground(.black, for: .navigationBar, .bottomBar)
            .toolbarBackground(.visible, for: .navigationBar, .bottomBar)
        }.background(.black)
    }

    private func close() { if let onClose { onClose() } else { dismiss() } }
    private func deleteCurrent() {
        guard let onDelete else { return }
        let id = selected
        let index = identifiers.firstIndex(of: id) ?? 0
        busy = true
        Task {
            defer { busy = false }
            do {
                try await onDelete([id])
                identifiers.removeAll { $0 == id }
                AppFeedback.play(.success)
                if identifiers.isEmpty { close() }
                else { selected = identifiers[min(index, identifiers.count - 1)] }
            } catch {
                if !isPhotosCancellation(error) { errorMessage = error.localizedDescription; AppFeedback.play(.error) }
            }
        }
    }

    private func export() {
        busy = true
        AppFeedback.play(.navigation)
        Task {
            defer { busy = false }
            do {
                let files = try await MediaExporter.shared.export(identifiers: [selected])
                shareDirectory = files.directory
                share = files
            } catch { errorMessage = error.localizedDescription; AppFeedback.play(.error) }
        }
    }
}

struct PhotosMediaView: UIViewControllerRepresentable {
    let identifier: String
    let initialImage: UIImage?
    let active: Bool
    let zoomTrigger: Int
    var backgroundColor: UIColor = .black
    var onOpen: (() -> Void)? = nil
    var canvasIdentifier: String = "viewer-zoom-canvas"
    var heroGeometry: NoteHeroGeometry? = nil
    var cardGeometry: NoteHeroGeometry? = nil
    var cardID: String? = nil
    func makeUIViewController(context: Context) -> PhotosMediaController {
        PhotosMediaController(identifier: identifier, initialImage: initialImage, backgroundColor: backgroundColor,
                              onOpen: onOpen, canvasIdentifier: canvasIdentifier, heroGeometry: heroGeometry,
                              cardGeometry: cardGeometry, cardID: cardID)
    }
    func updateUIViewController(_ controller: PhotosMediaController, context: Context) {
        controller.setActive(active)
        controller.updateZoomTrigger(zoomTrigger)
    }
    static func dismantleUIViewController(_ controller: PhotosMediaController, coordinator: ()) { controller.stop() }
}

private final class PhotoZoomScrollView: UIScrollView {
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        // At fit size there is nothing to pan. Let the enclosing media pager
        // and the presentation's pull-to-dismiss gesture own one-finger drags.
        if gestureRecognizer === panGestureRecognizer, zoomScale <= minimumZoomScale + 0.01 { return false }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}

final class PhotosMediaController: UIViewController, UIScrollViewDelegate, PHLivePhotoViewDelegate {
    private let identifier: String
    private let imageView = UIImageView()
    private let scroll = PhotoZoomScrollView()
    private let canvas = UIView()
    private let liveView = PHLivePhotoView()
    private let playerController = AVPlayerViewController()
    private let message = UILabel()
    private let spinner = UIActivityIndicatorView(style: .large)
    private var request: PHImageRequestID?
    private var active = false
    private var pixelSize = CGSize(width: 1, height: 1)
    private var lastZoomTrigger = 0
    private var pinchStartScale: CGFloat?
    private let initialImage: UIImage?
    private let backgroundColor: UIColor
    private var controlColor: UIColor { backgroundColor == .black ? .white : .label }
    private var isFloatingViewer: Bool { heroGeometry != nil && cardGeometry == nil && backgroundColor == .clear }
    private var stillLoadTask: Task<Void, Never>?
    private var videoReady: NSKeyValueObservation?
    private var stopped = false
    private var fileLoad: Task<Void, Never>?
    private var fileLease: ArchiveLease?
    private var fileLivePlayer: AVPlayer?
    private var fileLiveLayer: AVPlayerLayer?
    private var fileLiveEnd: NSObjectProtocol?
    private var viewportSize = CGSize.zero
    private var onOpen: (() -> Void)?
    private let canvasIdentifier: String
    private let heroGeometry: NoteHeroGeometry?
    private let cardGeometry: NoteHeroGeometry?
    private let cardID: String?

    init(identifier: String, initialImage: UIImage?, backgroundColor: UIColor, onOpen: (() -> Void)?, canvasIdentifier: String,
         heroGeometry: NoteHeroGeometry?, cardGeometry: NoteHeroGeometry?, cardID: String?) {
        self.identifier = identifier
        self.initialImage = initialImage
        self.backgroundColor = backgroundColor
        self.onOpen = onOpen
        self.canvasIdentifier = canvasIdentifier
        self.heroGeometry = heroGeometry
        self.cardGeometry = cardGeometry
        self.cardID = cardID
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { nil }

    deinit {
        if let fileLiveEnd { NotificationCenter.default.removeObserver(fileLiveEnd) }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = backgroundColor
        view.traitOverrides.imageDynamicRange = .high
        message.textColor = controlColor
        message.numberOfLines = 0
        message.textAlignment = .center
        spinner.color = controlColor
        spinner.startAnimating()
        view.addSubview(message)
        view.addSubview(spinner)
        // A Files-only save has no PHAsset; render the archived file directly so
        // the note's media stays browsable. Video and Live Photo still need their
        // own player, so they are not treated as a plain image.
        if identifier.hasPrefix("file:") {
            configureFileMedia(identifier)
            return
        }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject else {
            fail(); return
        }
        pixelSize = CGSize(width: max(1, asset.pixelWidth), height: max(1, asset.pixelHeight))
        imageView.contentMode = .scaleAspectFit
        imageView.preferredImageDynamicRange = .high
        imageView.image = MediaPreviewImages.shared.image(for: identifier)
            ?? initialImage
            ?? MediaThumbnailCache.shared.image(for: identifier)
        heroGeometry?.register(imageView, role: "image", id: identifier)
        if active, let cardID { cardGeometry?.register(imageView, role: "image", id: cardID) }
        if imageView.image != nil { spinner.stopAnimating() }
        if asset.mediaType == .image {
            configureZoom()
            canvas.addSubview(imageView)
        } else {
            view.insertSubview(imageView, at: 0)
        }
        if let image = imageView.image,
           image.size.width * image.scale >= pixelSize.width,
           image.size.height * image.scale >= pixelSize.height {
            // Already prepared at the asset's full resolution.
        } else { loadImage() }
        if asset.mediaSubtypes.contains(.photoLive) { loadLivePhoto(asset) }
        else if asset.mediaType == .video { loadVideo(asset) }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if scroll.superview != nil, viewportSize != view.bounds.size {
            viewportSize = view.bounds.size
            scroll.setZoomScale(1, animated: false)
            scroll.frame = view.bounds
            let w = max(1, pixelSize.width), h = max(1, pixelSize.height)
            let scale = min(scroll.bounds.width / w, scroll.bounds.height / h)
            canvas.frame = CGRect(origin: .zero, size: CGSize(width: w * scale, height: h * scale))
            imageView.frame = canvas.bounds
            liveView.frame = canvas.bounds
            fileLiveLayer?.frame = canvas.bounds
            scroll.contentSize = canvas.bounds.size
            centerCanvas()
        }
        playerController.view.frame = view.bounds
        if scroll.superview == nil {
            let w = max(1, pixelSize.width), h = max(1, pixelSize.height)
            let scale = min(view.bounds.width / w, view.bounds.height / h)
            let fitted = CGSize(width: w * scale, height: h * scale)
            imageView.frame = CGRect(
                x: (view.bounds.width - fitted.width) / 2,
                y: (view.bounds.height - fitted.height) / 2,
                width: fitted.width, height: fitted.height
            )
        }
        message.frame = view.bounds.insetBy(dx: 30, dy: 50)
        spinner.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if scroll.superview != nil, !view.bounds.isEmpty { centerCanvas() }
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        if scroll.superview != nil, !view.bounds.isEmpty { centerCanvas() }
    }

    private func registerHeroViews() {
        heroGeometry?.register(imageView, role: "image", id: identifier)
        if playerController.viewIfLoaded?.superview != nil {
            heroGeometry?.register(playerController.view, role: "player", id: identifier)
        }
        if liveView.superview != nil {
            heroGeometry?.register(liveView, role: "live", id: identifier)
        }
        if active, let cardID {
            cardGeometry?.register(imageView, role: "image", id: cardID)
            if playerController.viewIfLoaded?.superview != nil {
                cardGeometry?.register(playerController.view, role: "player", id: cardID)
            }
            if liveView.superview != nil {
                cardGeometry?.register(liveView, role: "live", id: cardID)
            }
        }
    }

    func setActive(_ value: Bool) {
        active = value
        if value {
            registerHeroViews()
            if playerController.parent != nil && playerController.isReadyForDisplay {
                imageView.isHidden = true
            }
        }
        if !value { playerController.player?.pause(); stopLivePlayback() }
    }

    func updateZoomTrigger(_ value: Int) {
        guard value != lastZoomTrigger else { return }
        lastZoomTrigger = value
        if value == 0 { scroll.setZoomScale(1, animated: false) }
        else if active { toggleZoom(at: CGPoint(x: canvas.bounds.midX, y: canvas.bounds.midY)) }
    }

    func stop() {
        stopped = true
        fileLoad?.cancel()
        fileLoad = nil
        stopLivePlayback()
        fileLiveLayer?.player = nil
        fileLivePlayer = nil
        if let fileLiveEnd { NotificationCenter.default.removeObserver(fileLiveEnd) }
        fileLiveEnd = nil
        playerController.player = nil
        fileLease = nil
        onOpen = nil
        if let request { PHImageManager.default().cancelImageRequest(request) }
        stillLoadTask?.cancel()
        stillLoadTask = nil
        videoReady = nil
        playerController.player?.pause()
        liveView.stopPlayback()
    }

    private func configureZoom() {
        scroll.delegate = self
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 6
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.delaysContentTouches = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.accessibilityIdentifier = canvasIdentifier
        scroll.accessibilityValue = "100%"
        scroll.addSubview(canvas)
        view.insertSubview(scroll, at: 0)
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(zoom(_:)))
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)
        if onOpen != nil {
            let tap = UITapGestureRecognizer(target: self, action: #selector(openMedia))
            tap.require(toFail: doubleTap)
            scroll.addGestureRecognizer(tap)
        }
    }

    private func loadImage() {
        let id = identifier
        stillLoadTask?.cancel()
        stillLoadTask = Task(priority: .userInitiated) { [weak self] in
            let prepared = await MediaPreviewImages.shared.fullResolutionImage(for: id, isNetworkAccessAllowed: true)
            guard let self, !self.stopped, !Task.isCancelled else { return }
            self.stillLoadTask = nil
            if let prepared {
                let shouldCrossfade = self.imageView.image != nil && self.view.window != nil
                if shouldCrossfade {
                    let transition = CATransition()
                    transition.type = .fade
                    transition.duration = 0.12
                    self.imageView.layer.add(transition, forKey: "xhs.fullres.upgrade")
                }
                self.imageView.image = prepared
                self.spinner.stopAnimating()
            } else if self.imageView.image == nil {
                self.fail()
            }
        }
    }

    /// Files images share the Photos zoom canvas. Paired files stay still until
    /// held; a standalone video uses the standard player controls.
    private func configureFileMedia(_ identifier: String) {
        let fullRes = MediaPreviewImages.shared.image(for: identifier)
        let preview = fullRes ?? initialImage ?? MediaThumbnailCache.shared.image(for: identifier)
        let hasPreview = preview.map { $0.size.width > 0 && $0.size.height > 0 } ?? false
        if let preview, hasPreview {
            // Mount the prepared still synchronously so the hero transition
            // reads the exact destination frame on frame 0 instead of falling
            // back to a centered screen box.
            pixelSize = CGSize(width: max(1, preview.size.width), height: max(1, preview.size.height))
            imageView.contentMode = .scaleAspectFit
            imageView.preferredImageDynamicRange = .high
            imageView.image = preview
            configureZoom()
            canvas.addSubview(imageView)
            registerHeroViews()
            spinner.stopAnimating()
            view.setNeedsLayout()
        }
        fileLoad = Task { [weak self] in
            do {
                let lease = try await ArchiveMediaLoader.shared.lease(identifier: identifier)
                let decodedFullRes: UIImage?
                if let fullRes {
                    decodedFullRes = fullRes
                } else if let preloaded = await MediaPreviewImages.shared.fullResolutionImage(for: identifier, isNetworkAccessAllowed: true) {
                    decodedFullRes = preloaded
                } else {
                    do {
                        decodedFullRes = try await ArchiveMediaLoader.shared.image(identifier: identifier, thumbnail: false)
                    } catch {
                        if hasPreview {
                            decodedFullRes = nil
                        } else {
                            throw error
                        }
                    }
                }
                guard let image = decodedFullRes ?? preview else {
                    throw PhotoLibraryError.saveFailed
                }
                guard let self, !self.stopped, !Task.isCancelled else { return }
                self.fileLease = lease
                guard !lease.urls.isEmpty else {
                    if !hasPreview { self.fail() }
                    return
                }
                self.pixelSize = CGSize(width: max(1, image.size.width), height: max(1, image.size.height))
                if lease.urls.allSatisfy({ MediaFileValidator.isVideoFile($0) }), let video = lease.urls.first {
                    if self.scroll.superview != nil {
                        self.imageView.removeFromSuperview()
                        self.scroll.removeFromSuperview()
                    }
                    self.imageView.image = image
                    self.imageView.contentMode = .scaleAspectFit
                    self.view.insertSubview(self.imageView, at: 0)
                    self.playFileVideo(video)
                    self.registerHeroViews()
                    self.view.setNeedsLayout()
                    return
                }
                self.imageView.contentMode = .scaleAspectFit
                self.imageView.preferredImageDynamicRange = .high
                self.imageView.image = image
                if let decodedFullRes {
                    MediaPreviewImages.shared.insert(decodedFullRes, for: identifier)
                }
                if self.scroll.superview == nil {
                    self.configureZoom()
                    self.canvas.addSubview(self.imageView)
                }
                if self.scroll.zoomScale <= self.scroll.minimumZoomScale + 0.01 {
                    self.viewportSize = .zero
                    self.view.setNeedsLayout()
                }
                self.registerHeroViews()
                if let motion = lease.urls.first(where: { MediaFileValidator.isVideoFile($0) }) {
                    self.liveView.isMuted = true
                    let player = AVPlayer(url: motion)
                    player.isMuted = true
                    let layer = AVPlayerLayer(player: player)
                    layer.videoGravity = .resizeAspect
                    layer.isHidden = true
                    self.canvas.layer.addSublayer(layer)
                    self.fileLivePlayer = player
                    self.fileLiveLayer = layer
                    self.fileLiveEnd = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime,
                        object: player.currentItem, queue: .main) { [weak self] _ in
                            Task { @MainActor [weak self] in self?.stopLivePlayback() }
                        }
                    self.configureLiveControls()
                }
                self.spinner.stopAnimating()
            } catch {
                guard let self, !self.stopped, !Task.isCancelled else { return }
                self.spinner.stopAnimating()
                if !hasPreview {
                    self.message.text = error.localizedDescription
                }
            }
        }
    }

    private func playFileVideo(_ url: URL) {
        addChild(playerController)
        view.insertSubview(playerController.view, at: 0)
        playerController.didMove(toParent: self)
        registerHeroViews()
        view.bringSubviewToFront(imageView)
        view.bringSubviewToFront(spinner)
        videoReady = playerController.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] controller, _ in
            let ready = controller.isReadyForDisplay
            Task { @MainActor [weak self] in
                guard let self, !self.stopped else { return }
                self.imageView.isHidden = ready
            }
        }
        playerController.player = AVPlayer(url: url)
        spinner.stopAnimating()
    }

    private func loadVideo(_ asset: PHAsset) {
        addChild(playerController)
        view.insertSubview(playerController.view, at: 0)
        playerController.didMove(toParent: self)
        registerHeroViews()
        // Keep the poster above the player until its first video frame exists.
        view.bringSubviewToFront(imageView)
        view.bringSubviewToFront(spinner)
        videoReady = playerController.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] controller, _ in
            let ready = controller.isReadyForDisplay
            Task { @MainActor [weak self] in
                guard let self, !self.stopped else { return }
                self.imageView.isHidden = ready
            }
        }
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        request = PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, !self.stopped else { return }
                guard let item else { self.fail(); return }
                self.playerController.player = AVPlayer(playerItem: item)
                self.spinner.stopAnimating()
            }
        }
    }

    private func loadLivePhoto(_ asset: PHAsset) {
        liveView.contentMode = .scaleAspectFit
        liveView.isMuted = true
        liveView.backgroundColor = .clear
        liveView.delegate = self
        liveView.isHidden = true
        canvas.addSubview(liveView)
        registerHeroViews()
        // Keep the prepared full-resolution still visible until playback starts.
        // The hidden Live Photo view cannot receive touches, so the zoom canvas
        // owns the long press and reveals it through its playback delegate.
        canvas.bringSubviewToFront(imageView)
        let options = PHLivePhotoRequestOptions()
        options.preferHDR = true
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        request = PHImageManager.default().requestLivePhoto(
            for: asset, targetSize: PHImageManagerMaximumSize, contentMode: .aspectFit, options: options
        ) { [weak self] photo, info in
            Task { @MainActor in
                guard let self, !self.stopped,
                      info?[PHLivePhotoInfoIsDegradedKey] as? Bool != true,
                      info?[PHLivePhotoInfoCancelledKey] as? Bool != true else { return }
                if let photo {
                    self.liveView.livePhoto = photo
                    self.spinner.stopAnimating()
                } else { self.fail() }
            }
        }
        configureLiveControls()
    }

    private final class LiveHintPillLabel: UILabel {
        private let insets = UIEdgeInsets(top: 5, left: 10, bottom: 5, right: 10)

        override func drawText(in rect: CGRect) {
            super.drawText(in: rect.inset(by: insets))
        }

        override var intrinsicContentSize: CGSize {
            let size = super.intrinsicContentSize
            return CGSize(width: size.width + insets.left + insets.right,
                          height: size.height + insets.top + insets.bottom)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            layer.cornerRadius = bounds.height / 2
        }
    }

    private func configureLiveControls() {
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(playLivePhoto(_:)))
        hold.minimumPressDuration = 0.35
        scroll.addGestureRecognizer(hold)
        let isFloatingViewer = self.isFloatingViewer
        let isReaderCarousel = cardGeometry != nil || (!isFloatingViewer && backgroundColor != .black)
        let hint = LiveHintPillLabel()
        hint.text = L10n.text("viewer.live.hint")
        hint.accessibilityIdentifier = "media-live-hint"
        hint.textColor = .white
        hint.backgroundColor = UIColor.black.withAlphaComponent(0.56)
        hint.clipsToBounds = true
        hint.layer.cornerCurve = .continuous
        hint.layer.borderWidth = 0.5
        hint.layer.borderColor = UIColor.white.withAlphaComponent(0.22).cgColor
        hint.font = .preferredFont(forTextStyle: .caption1)
        hint.adjustsFontForContentSizeCategory = true
        hint.lineBreakMode = .byTruncatingTail
        hint.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hint)
        if isReaderCarousel {
            NSLayoutConstraint.activate([
                hint.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
                hint.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
                hint.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -68)
            ])
        } else {
            NSLayoutConstraint.activate([
                hint.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor,
                                          constant: isFloatingViewer ? 68 : 12),
                hint.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                hint.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
                hint.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16)
            ])
        }
        let sound = UIButton(type: .system)
        let symbolConfig = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        sound.setPreferredSymbolConfiguration(symbolConfig, forImageIn: .normal)
        sound.setImage(UIImage(systemName: "speaker.slash.fill"), for: .normal)
        sound.tintColor = .white
        sound.backgroundColor = UIColor.black.withAlphaComponent(0.56)
        sound.layer.cornerRadius = 18
        sound.layer.cornerCurve = .continuous
        sound.layer.borderWidth = 0.5
        sound.layer.borderColor = UIColor.white.withAlphaComponent(0.22).cgColor
        sound.accessibilityLabel = L10n.text("viewer.live.sound")
        sound.accessibilityIdentifier = "media-live-sound"
        sound.accessibilityValue = L10n.text("viewer.live.muted")
        sound.addAction(UIAction { [weak self, weak sound] _ in
            guard let self else { return }
            self.liveView.isMuted.toggle()
            self.fileLivePlayer?.isMuted = self.liveView.isMuted
            AppFeedback.play(.selection)
            sound?.accessibilityValue = L10n.text(self.liveView.isMuted ? "viewer.live.muted" : "viewer.live.audible")
            sound?.setImage(UIImage(systemName: self.liveView.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill"), for: .normal)
        }, for: .touchUpInside)
        sound.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(sound)
        let soundTrailing: CGFloat = isFloatingViewer ? -22 : -16
        let soundBottom: CGFloat = isFloatingViewer ? -76 : (isReaderCarousel ? -64 : -68)
        NSLayoutConstraint.activate([
            sound.widthAnchor.constraint(equalToConstant: 36), sound.heightAnchor.constraint(equalToConstant: 36),
            sound.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: soundTrailing),
            sound.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: soundBottom)
        ])
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { canvas }
    func livePhotoView(_ livePhotoView: PHLivePhotoView, willBeginPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
        liveView.isHidden = false
        imageView.isHidden = true
    }
    func livePhotoView(_ livePhotoView: PHLivePhotoView, didEndPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
        imageView.isHidden = false
        liveView.isHidden = true
    }
    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerCanvas()
        scroll.accessibilityValue = "\(Int(scroll.zoomScale * 100))%"
    }
    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        stopLivePlayback()
        if scrollView.pinchGestureRecognizer?.state == .began {
            pinchStartScale = scrollView.zoomScale
            AppFeedback.prepareForGesture()
        }
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        defer { pinchStartScale = nil }
        guard let start = pinchStartScale else { return }
        if (start > scrollView.minimumZoomScale + 0.01 && scale <= scrollView.minimumZoomScale + 0.01)
            || (start < scrollView.maximumZoomScale - 0.01 && scale >= scrollView.maximumZoomScale - 0.01) {
            AppFeedback.play(.boundary)
        }
    }

    private func centerCanvas() {
        // bounds.origin changes while panning and during zoom rubber-banding.
        // Feeding it into contentInset moves the origin again and produces a
        // jump at minimum zoom. Center the canvas in a stable viewport instead.
        var center = CGPoint(x: scroll.bounds.width / 2, y: scroll.bounds.height / 2)
        if isFloatingViewer, let window = view.window {
            // The pager may include an extra bottom safe-area region. Center
            // floating media in the actual screen rather than that region.
            center = view.convert(CGPoint(x: window.bounds.midX, y: window.bounds.midY), from: window)
        }
        canvas.center = CGPoint(x: max(center.x, scroll.contentSize.width / 2),
                                y: max(center.y, scroll.contentSize.height / 2))
    }

    @objc private func zoom(_ gesture: UITapGestureRecognizer) { toggleZoom(at: gesture.location(in: canvas)) }
    @objc private func openMedia() { onOpen?() }

    @objc private func playLivePhoto(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            guard active, liveView.livePhoto != nil || fileLivePlayer != nil, scroll.zoomScale <= 1.01 else { return }
            AppFeedback.play(.activation)
            if let player = fileLivePlayer {
                player.seek(to: .zero)
                fileLiveLayer?.isHidden = false
                // Keep the still underneath until the first movie frame arrives.
                player.play()
            } else { liveView.startPlayback(with: .full) }
        case .ended, .cancelled, .failed:
            stopLivePlayback()
        default: break
        }
    }

    private func stopLivePlayback() {
        liveView.stopPlayback()
        fileLivePlayer?.pause()
        fileLiveLayer?.isHidden = true
        if playerController.parent == nil || !playerController.isReadyForDisplay {
            imageView.isHidden = false
        }
    }

    private func toggleZoom(at point: CGPoint) {
        guard scroll.superview != nil else { return }
        AppFeedback.play(scroll.zoomScale > 1.01 ? .deactivation : .activation)
        stopLivePlayback()
        let animated = !UIAccessibility.isReduceMotionEnabled
        if scroll.zoomScale > 1.01 { scroll.setZoomScale(1, animated: animated) }
        else {
            let size = CGSize(width: scroll.bounds.width / 2.5, height: scroll.bounds.height / 2.5)
            scroll.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                  width: size.width, height: size.height), animated: animated)
        }
    }
    private func fail() { spinner.stopAnimating(); message.text = L10n.text("viewer.unavailable") }
}
