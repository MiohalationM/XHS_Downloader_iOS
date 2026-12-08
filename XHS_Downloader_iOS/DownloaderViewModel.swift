import Foundation
import Combine
import Photos
import UIKit
import UserNotifications
import AVFoundation
import ImageIO

private final class IdentifierBox: @unchecked Sendable {
    var value: String?
}

private final class BackgroundKeysTimeoutBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Set<String>, Never>?

    func attach(_ continuation: CheckedContinuation<Set<String>, Never>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    func resume(with value: Set<String>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: value)
    }
}

enum PhotoLibraryError: LocalizedError {
    case permissionDenied
    case saveFailed

    var errorDescription: String? {
        switch self {
        case .permissionDenied: return L10n.text("error.photo_permission")
        case .saveFailed: return L10n.text("error.photo_save")
        }
    }
}

protocol PhotoLibraryServing: Sendable {
    func saveMedia(at fileURL: URL, isVideo: Bool, originalFilename: String?, creationDate: Date?) async throws -> String
    func saveLivePhoto(photoURL: URL, pairedVideoURL: URL, originalFilename: String?, creationDate: Date?) async throws -> String
    func deleteAssets(localIdentifiers: [String]) async throws
    func removeAssetsFromAppAlbum(localIdentifiers: [String]) async
    func assetExistsLocally(_ localIdentifier: String) async -> Bool
}

extension PhotoLibraryServing {
    func removeAssetsFromAppAlbum(localIdentifiers: [String]) async {}
    func assetExistsLocally(_ localIdentifier: String) async -> Bool { true }
}

actor PhotoLibraryService: PhotoLibraryServing {
    static let shared = PhotoLibraryService()
    static let albumName = "小红书下载器"
    private var albumCreation: Task<String, Error>?

    func requestWriteAuthorization() async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        return status == .authorized || status == .limited
    }

    nonisolated static func findExistingAppAlbums() -> [PHAssetCollection] {
        var matches: [PHAssetCollection] = []
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
            .enumerateObjects { collection, _, _ in
                if collection.localizedTitle == Self.albumName {
                    matches.append(collection)
                }
            }
        return matches
    }

    func albumIdentifier() async throws -> String {
        if let id = UserDefaults.standard.string(forKey: "photos.albumIdentifier"),
           PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject != nil { return id }
        if let existing = Self.findExistingAppAlbums().first {
            UserDefaults.standard.set(existing.localIdentifier, forKey: "photos.albumIdentifier")
            return existing.localIdentifier
        }
        if let task = albumCreation { return try await task.value }
        let task = Task<String, Error> {
            let box = IdentifierBox()
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: Self.albumName)
                box.value = request.placeholderForCreatedAssetCollection.localIdentifier
            }
            guard let id = box.value else { throw PhotoLibraryError.saveFailed }
            UserDefaults.standard.set(id, forKey: "photos.albumIdentifier")
            return id
        }
        albumCreation = task
        defer { albumCreation = nil }
        return try await task.value
    }

    func saveMedia(at fileURL: URL, isVideo: Bool, originalFilename: String? = nil,
                   creationDate: Date? = nil) async throws -> String {
        try await save(resources: [(isVideo ? .video : .photo, fileURL)], originalFilename: originalFilename,
                       creationDate: creationDate)
    }

    func saveLivePhoto(photoURL: URL, pairedVideoURL: URL, originalFilename: String? = nil,
                       creationDate: Date? = nil) async throws -> String {
        try await save(resources: [(.photo, photoURL), (.pairedVideo, pairedVideoURL)], originalFilename: originalFilename,
                       creationDate: creationDate)
    }

    private func save(resources: [(PHAssetResourceType, URL)], originalFilename: String?,
                      creationDate: Date? = nil) async throws -> String {
        guard await requestWriteAuthorization() else { throw PhotoLibraryError.permissionDenied }
        let albumID = try await albumIdentifier()
        guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil).firstObject else {
            throw PhotoLibraryError.saveFailed
        }
        var importResources: [(PHAssetResourceType, URL)] = []
        var temporaryPhotos: [URL] = []
        defer { for url in temporaryPhotos { try? FileManager.default.removeItem(at: url) } }
        for (type, url) in resources {
            // Optional telemetry cleanup must never block saving a valid photo
            // (for example PNG/WebP/AVIF containers unsupported by CopyImageSource).
            let prepared = type == .photo ? ((try? PhotoImportMetadata.prepare(url)) ?? url) : url
            if prepared != url { temporaryPhotos.append(prepared) }
            importResources.append((type, prepared))
        }
        let preparedResources = importResources
        let identifier = IdentifierBox()
        try await PHPhotoLibrary.shared().performChanges {
            guard let albumRequest = PHAssetCollectionChangeRequest(for: album) else { return }
            let request = PHAssetCreationRequest.forAsset()
            for (type, url) in preparedResources {
                let options = PHAssetResourceCreationOptions()
                if let originalFilename {
                    options.originalFilename = type == .pairedVideo
                        ? (originalFilename as NSString).deletingPathExtension + "." + url.pathExtension : originalFilename
                }
                request.addResource(with: type, fileURL: url, options: options)
            }
            // A note's publish date is the meaningful date in the library; only
            // applied when the user asked for it.
            if let creationDate { request.creationDate = creationDate }
            guard let placeholder = request.placeholderForCreatedAsset else { return }
            identifier.value = placeholder.localIdentifier
            albumRequest.addAssets([placeholder] as NSArray)
        }
        guard let value = identifier.value else { throw PhotoLibraryError.saveFailed }
        return value
    }

    func deleteAssets(localIdentifiers: [String]) async throws {
        guard await requestWriteAuthorization() else { throw PhotoLibraryError.permissionDenied }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: localIdentifiers, options: nil)
        // Limited access may hide assets; don't silently erase their records.
        // Under full access, an asset already deleted in Apple Photos should not
        // block deleting the remaining assets or the note.
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited {
            guard assets.count == Set(localIdentifiers).count else { throw PhotoLibraryError.permissionDenied }
        }
        guard assets.count > 0 else { return }
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(assets) }
    }

    func assetExistsLocally(_ localIdentifier: String) async -> Bool {
        guard !localIdentifier.isEmpty, !localIdentifier.hasPrefix("file:") else { return false }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return false }
        return PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject != nil
    }

    func removeAssetsFromAppAlbum(localIdentifiers: [String]) async {
        guard !localIdentifiers.isEmpty else { return }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited,
              let albumID = UserDefaults.standard.string(forKey: "photos.albumIdentifier"),
              let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil).firstObject else {
            return
        }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: localIdentifiers, options: nil)
        guard assets.count > 0 else { return }
        try? await PHPhotoLibrary.shared().performChanges {
            PHAssetCollectionChangeRequest(for: album)?.removeAssets(assets)
        }
    }
}

struct MetadataRepairProgress: Equatable, Sendable {
    var total: Int
    var completed: Int
    var updated: Int
    var failed: Int
    var isRunning: Bool
}

enum MetadataRefreshOutcome: Equatable, Sendable {
    case updated
    case unchanged
    case needsBrowser(URL)
    case failed(String)
}

@MainActor
final class DownloadCoordinator: ObservableObject {
    @Published private(set) var tasks: [DownloadTaskRecord]
    /// The note library is the durable output. It is stored separately from the
    /// task list so removing history never removes note text, authors or links.
    @Published private(set) var notes: [StoredNote]
    /// Library preferences live beside notes so a backup can carry them and a
    /// history cleanup cannot reset them.
    @Published private(set) var collections: [NoteCollection]
    @Published private(set) var likedNotes: Set<String>
    @Published private(set) var bookmarkedNotes: Set<String>
    @Published private(set) var authorRemarks: [String: String]
    @Published private(set) var hiddenMediaIDs: Set<String>
    @Published var selectionState: SelectiveDownloadState?
    @Published var alertMessage: String?
    @Published private(set) var lastLogMessage: String = ""
    /// Set when the user taps a completion notification, so the task opens
    /// instead of dropping the user on an unfiltered list.
    @Published var focusedTask: TaskFocus?

    let settings: AppSettings

    private let store: any DownloadTaskStoring
    private let isDefaultStore: Bool
    private let noteStore: NoteStore
    /// Used only when a task carries no snapshot (very old records) and by
    /// callers that need an ad-hoc resolver. Per-task work builds its own
    /// downloader from the snapshot so network settings apply immediately.
    private let downloader: XHSDownloader
    /// Preserved so per-task downloaders keep an injected session (tests and
    /// previews) instead of silently falling back to the network stack.
    private let injectedSession: URLSession?
    /// One pacer per coordinator: the request interval must hold between
    /// consecutive tasks, not restart for every task.
    private let pacer = RequestPacer()
    private let photoLibrary: any PhotoLibraryServing
    /// Kept so the settings screen can explain a failed migration instead of
    /// showing an empty library with no reason.
    @Published private(set) var loadError: String?
    @Published private(set) var isLoaded = false
    @Published private(set) var archiveRevision = 0
    @Published private(set) var libraryRevision: Int = 0
    @Published private(set) var metadataRepairProgress: MetadataRepairProgress?
    var metadataRepairCooldown: TimeInterval = 300
    var repairableMetadataCount: Int { notes.filter(\.needsMetadataRepair).count }

    private enum MetadataRepairState {
        case queued
        case running
        case succeeded
        case cooldown(until: Date)
    }

    private struct MetadataRepairJob {
        let noteKey: String
        let force: Bool
        let trackBatchProgress: Bool
    }

    private let repairPacer = RequestPacer()
    private var repairDownloader: XHSDownloader?
    private var repairDownloaderPolicy: DownloadPolicy?
    private var repairStates: [String: MetadataRepairState] = [:]
    private var repairRunTokens: [String: UUID] = [:]
    private var repairQueue: [MetadataRepairJob] = []
    private var repairWorkerTask: Task<Void, Never>?
    private var previousRepairWorker: Task<Void, Never>?
    private var repairWorkerID: UUID?
    private var activeWorkerNoteKey: String?
    private var activeWorkerRunToken: UUID?
    private var isBatchRepairRunning = false

    private var startup: Task<Void, Never>?
    private var writes: Task<Bool, Never>?
    private var noteRevision = 0
    private var savedNoteRevision = 0
    private var admissions: Task<Bool, Never>?
    private var consumingInbox = false
    private var needsInboxRescan = false
    private var pendingAdmissions = Set<UUID>()
    private var deletingTaskIDs = Set<UUID>()
    private var jobs: [UUID: Task<Void, Never>] = [:]
    private var componentProgress: [UUID: [String: (parentKey: String, received: Int64, expected: Int64, speed: Double)]] = [:]
    private let activeBackgroundKeys: @Sendable () async -> Set<String>
    private var isWritingClipboard = false
    private var authorRefreshes = Set<UUID>()
    /// Progress ticks land in memory only; a single coalesced write follows.
    private var persistTask: Task<Void, Never>?
    private var backgroundSaveToken: UIBackgroundTaskIdentifier = .invalid

    init(
        settings: AppSettings,
        store: (any DownloadTaskStoring)? = nil,
        noteStore: NoteStore? = nil,
        downloader: XHSDownloader? = nil,
        photoLibrary: (any PhotoLibraryServing)? = nil,
        initialTasks: [DownloadTaskRecord]? = nil,
        activeBackgroundKeys: (@Sendable () async -> Set<String>)? = nil
    ) {
        self.settings = settings
        self.isDefaultStore = (store == nil)
        self.store = store ?? DownloadTaskStore()
        let resolvedNoteStore = noteStore ?? NoteStore(fileURL: store.map { $0.fileURL.deletingLastPathComponent().appendingPathComponent("notes-v1.json") })
        self.noteStore = resolvedNoteStore
        self.downloader = downloader ?? XHSDownloader()
        self.injectedSession = downloader?.exposedSession
        self.photoLibrary = photoLibrary ?? PhotoLibraryService.shared
        self.activeBackgroundKeys = activeBackgroundKeys ?? { await BackgroundTransfers.shared.activeTransferKeys() }
        self.tasks = []
        self.notes = []
        let library = Self.loadLibraryPreferences(defaults: settings.defaults)
        self.collections = library.collections
        self.likedNotes = library.likes
        self.bookmarkedNotes = library.bookmarks
        self.authorRemarks = library.remarks
        self.hiddenMediaIDs = Set(settings.defaults.stringArray(forKey: "library.hidden_media_ids") ?? [])
        startup = Task { [weak self] in
            guard let self else { return }
            let startupDrain = self.injectedSession == nil ? BackgroundTransfers.shared.beginBackgroundDrain() : nil
            defer {
                if let startupDrain {
                    BackgroundTransfers.shared.endBackgroundDrain(startupDrain)
                }
            }
            if let initialTasks {
                do {
                    try await self.store.save(initialTasks)
                    try await self.noteStore.save([])
                } catch { self.alertMessage = error.localizedDescription }
            }
            let loadedTasks = await self.store.load().sorted { $0.createdAt > $1.createdAt }
            let loadedNotes = await self.noteStore.load()
            let taskError = await self.store.loadError
            let noteError = await self.noteStore.loadError
            self.loadError = taskError ?? noteError
            self.tasks = loadedTasks
            self.notes = loadedNotes
            self.migrateNotesFromTasksIfNeeded(loaded: loadedNotes)
            self.migrateLibraryIdentifiers()
            self.mergeLegacyBookmarksIntoLikesIfNeeded()
            self.restoreArchiveGrants()
            self.bumpLibraryRevision()
            let hasDownloading = self.tasks.contains { $0.status == .downloading }
            if hasDownloading {
                await self.recoverInterruptedTasks()
            } else {
                self.pauseResidualNonDownloadingTasks()
            }
            await self.flushPersistence()
            self.isLoaded = true
            self.schedule()
            if self.isDefaultStore {
                self.scheduleStartupOrphanCleanup()
            } else if !hasDownloading {
                Task { BackgroundTransfers.shared.cancelUnattachedTransfers() }
            }
            if let error = self.loadError { self.alertMessage = L10n.format("library.load.failed", error) }
        }
    }

    func waitUntilLoaded() async { await startup?.value }

    func flushForBackground() {
        guard backgroundSaveToken == .invalid else { return }
        backgroundSaveToken = UIApplication.shared.beginBackgroundTask(withName: "Save download state") { [weak self] in
            MainActor.assumeIsolated { self?.endBackgroundSave() }
        }
        let token = backgroundSaveToken
        Task {
            await waitUntilLoaded()
            await flushPersistence()
            if backgroundSaveToken == token { endBackgroundSave() }
        }
    }

    private func endBackgroundSave() {
        guard backgroundSaveToken != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundSaveToken)
        backgroundSaveToken = .invalid
    }

    /// The caller can await the exact durable boundary without blocking UIKit.
    func flushPersistence() async {
        persistTask?.cancel()
        if persistTask != nil { persistTask = nil; persist() }
        _ = await writes?.value
    }

    deinit {
        jobs.values.forEach { $0.cancel() }
        repairWorkerTask?.cancel()
        previousRepairWorker?.cancel()
    }

    private func bumpLibraryRevision() {
        libraryRevision &+= 1
    }

    // MARK: - Library preferences

    struct LibraryPreferences: Sendable {
        var collections: [NoteCollection] = []
        var likes: Set<String> = []
        var bookmarks: Set<String> = []
        var remarks: [String: String] = [:]
    }

    private static func loadLibraryPreferences(defaults: UserDefaults) -> LibraryPreferences {
        var result = LibraryPreferences()
        if let data = defaults.data(forKey: "library.collections"),
           let decoded = try? JSONDecoder().decode([NoteCollection].self, from: data) {
            result.collections = decoded
        }
        result.likes = Set(defaults.stringArray(forKey: "library.likedNotes") ?? [])
        result.bookmarks = Set(defaults.stringArray(forKey: "library.bookmarkedNotes") ?? [])
        if let data = defaults.data(forKey: "library.authorRemarks"),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            result.remarks = decoded
        }
        return result
    }

    private func persistLibraryPreferences() {
        let defaults = settings.defaults
        defaults.set(try? JSONEncoder().encode(collections), forKey: "library.collections")
        defaults.set(likedNotes.sorted(), forKey: "library.likedNotes")
        defaults.set(bookmarkedNotes.sorted(), forKey: "library.bookmarkedNotes")
        defaults.set(try? JSONEncoder().encode(authorRemarks), forKey: "library.authorRemarks")
    }

    func toggleLike(noteID: String) {
        if !likedNotes.insert(noteID).inserted { likedNotes.remove(noteID) }
        bumpLibraryRevision()
        persistLibraryPreferences()
        AppFeedback.play(likedNotes.contains(noteID) ? .activation : .deactivation)
    }

    func setLiked(_ noteIDs: Set<String>, liked: Bool) {
        guard !noteIDs.isEmpty else { return }
        let previous = likedNotes
        if liked { likedNotes.formUnion(noteIDs) }
        else { likedNotes.subtract(noteIDs) }
        guard previous != likedNotes else { return }
        bumpLibraryRevision()
        persistLibraryPreferences()
        AppFeedback.play(liked ? .activation : .deactivation)
    }

    func toggleBookmark(noteID: String) {
        if !bookmarkedNotes.insert(noteID).inserted { bookmarkedNotes.remove(noteID) }
        bumpLibraryRevision()
        persistLibraryPreferences()
        AppFeedback.play(bookmarkedNotes.contains(noteID) ? .activation : .deactivation)
    }

    @discardableResult
    func createCollection(named name: String) -> NoteCollection? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let collection = NoteCollection(name: trimmed)
        collections.append(collection)
        bumpLibraryRevision()
        persistLibraryPreferences()
        AppFeedback.play(.success)
        return collection
    }

    func renameCollection(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = collections.firstIndex(where: { $0.id == id }),
              collections[index].name != trimmed else { return }
        collections[index].name = trimmed
        bumpLibraryRevision()
        persistLibraryPreferences()
        AppFeedback.play(.confirmation)
    }

    func deleteCollection(_ id: UUID) {
        guard collections.contains(where: { $0.id == id }) else { return }
        collections.removeAll { $0.id == id }
        bumpLibraryRevision()
        persistLibraryPreferences()
        AppFeedback.play(.success)
    }

    func setMembership(_ noteIDs: Set<String>, in collectionID: UUID, included: Bool) {
        guard let index = collections.firstIndex(where: { $0.id == collectionID }) else { return }
        let previous = collections[index].noteIDs
        if included { collections[index].noteIDs.formUnion(noteIDs) }
        else { collections[index].noteIDs.subtract(noteIDs) }
        guard previous != collections[index].noteIDs else { return }
        bumpLibraryRevision()
        persistLibraryPreferences()
        AppFeedback.play(.selection)
    }

    func collection(_ id: UUID) -> NoteCollection? {
        collections.first { $0.id == id }
    }

    /// Snapshot of portable preferences for a backup. Credentials and the folder
    /// capability are intentionally excluded.
    func exportSettingsSnapshot() -> BackupSettings {
        var policy = settings.policy
        policy.filesBookmark = nil
        policy.proxy = ""
        let defaults = settings.defaults
        let namingEnabled = defaults.object(forKey: NamingPreferences.enableKey) as? Bool ?? policy.namingEnabled
        let rawTemplate = defaults.string(forKey: NamingPreferences.templateKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let namingTemplate = (rawTemplate?.isEmpty == false ? rawTemplate! : policy.namingTemplate)
        let rawZone = defaults.string(forKey: NamingPreferences.timezoneKey) ?? policy.namingTimezone
        let namingTimeZone = TimeZone(identifier: rawZone)?.identifier ?? TimeZone.current.identifier
        return BackupSettings(policy: policy,
                              livePhotoMode: settings.livePhotoMode,
                              selectiveDownload: settings.selectiveDownload,
                              notifications: settings.notifications,
                              debugNotifications: settings.debugNotifications,
                              haptics: settings.haptics,
                              appearance: settings.appearance,
                              keepScreenAwake: settings.keepScreenAwake,
                              clipboardSuggestions: settings.clipboardSuggestions,
                              namingEnabled: namingEnabled,
                              namingTemplate: namingTemplate,
                              namingTimeZone: namingTimeZone)
    }

    func setRemark(_ remark: String, for authorKey: String) {
        let trimmed = remark.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (authorRemarks[authorKey] ?? "") != trimmed else { return }
        if trimmed.isEmpty { authorRemarks.removeValue(forKey: authorKey) }
        else { authorRemarks[authorKey] = trimmed }
        bumpLibraryRevision()
        persistLibraryPreferences()
        AppFeedback.play(.confirmation)
    }

    func remark(for authorKey: String?) -> String? {
        guard let authorKey else { return nil }
        return authorRemarks[authorKey]
    }

    // MARK: - Note library

    private static func hasConflictingExplicitNoteKey(_ lhs: StoredNote, _ rhs: StoredNote) -> Bool {
        lhs.id.hasPrefix("note:") && rhs.id.hasPrefix("note:") && lhs.id != rhs.id
    }

    /// Matches two stored notes that represent the same Xiaohongshu post even
    /// when one was created under a legacy `"url:..."` key and the other under
    /// `"note:<noteID>"`. Two distinct explicit `"note:..."` keys are never
    /// cross-merged.
    private static func matchingNoteIndex(for candidate: StoredNote, in list: [StoredNote]) -> Int? {
        if let exact = list.firstIndex(where: { $0.id == candidate.id }) {
            return exact
        }
        if let candidateNoteID = NoteMediaReconciler.effectiveNoteID(of: candidate),
           let byNoteID = list.firstIndex(where: {
               !hasConflictingExplicitNoteKey($0, candidate)
                   && NoteMediaReconciler.effectiveNoteID(of: $0) == candidateNoteID
           }) {
            return byNoteID
        }
        let candidateLinks = [candidate.canonicalURL, candidate.sourceLink]
            .compactMap(nonEmptyTrimmed)
        guard !candidateLinks.isEmpty else { return nil }
        return list.firstIndex { existing in
            guard !hasConflictingExplicitNoteKey(existing, candidate) else { return false }
            let existingLinks = [existing.canonicalURL, existing.sourceLink]
                .compactMap(nonEmptyTrimmed)
            for left in candidateLinks {
                for right in existingLinks where XHSURLDetector.linksMatch(left, right) {
                    return true
                }
            }
            return false
        }
    }

    /// Merges supplementary fields (especially `mediaAssets` saved by tasks or
    /// split duplicate notes) into an existing `StoredNote` while keeping
    /// existing note text and metadata authoritative.
    private static func mergeSupplementaryNote(
        existing: StoredNote,
        incoming: StoredNote,
        hiddenMediaIDs: Set<String>
    ) -> StoredNote {
        var combined = existing
        if combined.id.hasPrefix("url:"), incoming.id.hasPrefix("note:") {
            combined.id = incoming.id
        }
        if combined.noteID == nil, let incomingNoteID = NoteMediaReconciler.effectiveNoteID(of: incoming) {
            combined.noteID = incomingNoteID
        }
        if combined.canonicalURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !incoming.canonicalURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            combined.canonicalURL = incoming.canonicalURL
        }
        if let incomingSource = nonEmptyTrimmed(incoming.sourceLink),
           Self.isShortLink(incomingSource) || !XHSURLDetector.linksMatch(combined.canonicalURL, incomingSource) {
            combined.sourceLink = mergeSourceLink(combined.sourceLink, incomingSource)
        }
        if combined.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !incoming.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            combined.title = incoming.title
        }
        if combined.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !incoming.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            combined.body = incoming.body
        }
        // Keep existing non-empty metadata fields authoritative; only fill gaps from incoming.
        if nonEmptyTrimmed(combined.metadata.userName) == nil, let v = nonEmptyTrimmed(incoming.metadata.userName) { combined.metadata.userName = v }
        if nonEmptyTrimmed(combined.metadata.userId) == nil, let v = nonEmptyTrimmed(incoming.metadata.userId) { combined.metadata.userId = v }
        if nonEmptyTrimmed(combined.metadata.title) == nil, let v = nonEmptyTrimmed(incoming.metadata.title) { combined.metadata.title = v }
        if nonEmptyTrimmed(combined.metadata.publishTime) == nil, let v = nonEmptyTrimmed(incoming.metadata.publishTime) { combined.metadata.publishTime = v }
        if nonEmptyTrimmed(combined.metadata.redId) == nil, let v = nonEmptyTrimmed(incoming.metadata.redId) { combined.metadata.redId = v }
        if combined.metadata.avatarURL == nil, let v = incoming.metadata.avatarURL { combined.metadata.avatarURL = v }
        if combined.metadata.topics?.isEmpty != false, let v = incoming.metadata.topics, !v.isEmpty { combined.metadata.topics = v }
        if combined.metadata.publishedAt == nil, let v = incoming.metadata.publishedAt { combined.metadata.publishedAt = v }
        if combined.metadata.profileURL == nil, let v = incoming.metadata.profileURL { combined.metadata.profileURL = v }
        let allowedIncomingAssets = incoming.mediaAssets.filter { !hiddenMediaIDs.contains($0.localIdentifier) }
        if !allowedIncomingAssets.isEmpty {
            combined.mediaAssets = mergeAssets(combined.mediaAssets, allowedIncomingAssets)
        }
        if let incomingGrants = incoming.archiveGrants, !incomingGrants.isEmpty {
            let mergedGrants = ArchiveGrant.merging(combined.archiveGrants ?? [], fallback: incomingGrants)
            if !mergedGrants.isEmpty { combined.archiveGrants = mergedGrants }
        }
        if !incoming.archiveTextPaths.isEmpty {
            combined.archiveTextPaths = Array(Set(combined.archiveTextPaths + incoming.archiveTextPaths)).sorted()
        }
        if let incomingReused = incoming.reusedArchiveTextPaths, !incomingReused.isEmpty {
            let mergedReusedCaptions = Array(Set((combined.reusedArchiveTextPaths ?? []) + incomingReused)).sorted()
            combined.reusedArchiveTextPaths = mergedReusedCaptions.isEmpty ? nil : mergedReusedCaptions
        }
        if !combined.mediaAssets.isEmpty && combined.informationOnly && !incoming.informationOnly {
            combined.informationOnly = false
        }
        return combined
    }

    internal static func resolveTransitiveIDRemap(_ raw: [String: String]) -> [String: String] {
        guard !raw.isEmpty else { return [:] }
        var resolved: [String: String] = [:]
        for key in raw.keys {
            var current = key
            var visited = Set<String>([current])
            while let next = raw[current], next != current, visited.insert(next).inserted {
                current = next
            }
            if current != key {
                resolved[key] = current
            }
        }
        return resolved
    }

    private func remapLibraryNoteIDs(_ mapping: [String: String]) {
        let resolved = Self.resolveTransitiveIDRemap(mapping)
        guard !resolved.isEmpty else { return }
        let remappedLikes = Set(likedNotes.map { resolved[$0] ?? $0 })
        let remappedBookmarks = Set(bookmarkedNotes.map { resolved[$0] ?? $0 })
        var collectionsChanged = false
        for index in collections.indices {
            let next = Set(collections[index].noteIDs.map { resolved[$0] ?? $0 })
            if next != collections[index].noteIDs {
                collections[index].noteIDs = next
                collectionsChanged = true
            }
        }
        let prefsChanged = remappedLikes != likedNotes || remappedBookmarks != bookmarkedNotes || collectionsChanged
        if prefsChanged {
            likedNotes = remappedLikes
            bookmarkedNotes = remappedBookmarks
            persistLibraryPreferences()
        }
    }

    /// Also fills notes missing after an interrupted write, folds legacy split
    /// `"url:"` / `"note:"` duplicates, and backfills media assets recorded on
    /// tasks before `finish(taskID:)` ran. Existing note text remains
    /// authoritative, and explicit note deletion removes its tasks too.
    private func migrateNotesFromTasksIfNeeded(loaded: [StoredNote]) {
        var reconciled: [StoredNote] = []
        var idRemap: [String: String] = [:]

        // 1. Fold any already-split notes inside `loaded` (preferring `note:` keys).
        let orderedLoaded = loaded.sorted { lhs, rhs in
            let lhsPreferred = lhs.id.hasPrefix("note:")
            let rhsPreferred = rhs.id.hasPrefix("note:")
            if lhsPreferred != rhsPreferred { return lhsPreferred }
            return lhs.createdAt == rhs.createdAt ? lhs.id < rhs.id : lhs.createdAt > rhs.createdAt
        }
        for note in orderedLoaded {
            if let index = Self.matchingNoteIndex(for: note, in: reconciled) {
                let previousID = reconciled[index].id
                var merged = Self.mergeSupplementaryNote(
                    existing: reconciled[index],
                    incoming: note,
                    hiddenMediaIDs: hiddenMediaIDs
                )
                merged.createdAt = min(reconciled[index].createdAt, note.createdAt)
                merged.updatedAt = max(reconciled[index].updatedAt, note.updatedAt)
                if merged.id != previousID { idRemap[previousID] = merged.id }
                if note.id != merged.id { idRemap[note.id] = merged.id }
                reconciled[index] = merged
            } else {
                reconciled.append(note)
            }
        }

        // 2. Project every task and either add missing notes or backfill missing
        //    media assets / archive paths / links into existing notes.
        var addedAnyNew = false
        for task in tasks {
            guard let projected = storedNote(from: task) else { continue }
            if let index = Self.matchingNoteIndex(for: projected, in: reconciled) {
                let before = reconciled[index]
                var merged = Self.mergeSupplementaryNote(
                    existing: before,
                    incoming: projected,
                    hiddenMediaIDs: hiddenMediaIDs
                )
                if merged != before {
                    if merged.id != before.id { idRemap[before.id] = merged.id }
                    if projected.id != merged.id { idRemap[projected.id] = merged.id }
                    merged.updatedAt = max(before.updatedAt, projected.updatedAt)
                    reconciled[index] = merged
                }
            } else {
                reconciled.append(projected)
                addedAnyNew = true
            }
        }

        let resolvedIDRemap = Self.resolveTransitiveIDRemap(idRemap)

        let sortedReconciled = reconciled.sorted {
            $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt
        }
        let sortedLoaded = loaded.sorted {
            $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt
        }

        var taskKeysChanged = false
        for index in tasks.indices {
            if let currentKey = tasks[index].noteKey, let mapped = resolvedIDRemap[currentKey], mapped != currentKey {
                tasks[index].noteKey = mapped
                taskKeysChanged = true
            } else if tasks[index].noteKey == nil, let projected = storedNote(from: tasks[index]) {
                let targetID = Self.matchingNoteIndex(for: projected, in: sortedReconciled)
                    .map { sortedReconciled[$0].id } ?? projected.id
                tasks[index].noteKey = targetID
                taskKeysChanged = true
            }
        }

        let notesChanged = sortedReconciled != sortedLoaded
        guard notesChanged || taskKeysChanged || !resolvedIDRemap.isEmpty else { return }
        if notesChanged {
            notes = sortedReconciled
        }
        if !resolvedIDRemap.isEmpty {
            remapLibraryNoteIDs(resolvedIDRemap)
        }
        bumpLibraryRevision()
        persistNotes()
        if addedAnyNew || taskKeysChanged {
            migrateLibraryIdentifiers()
        }
    }

    /// One-shot migration folding legacy `bookmarkedNotes` into `likedNotes` so
    /// the unified favorites surface never drops previously bookmarked notes.
    private func mergeLegacyBookmarksIntoLikesIfNeeded() {
        let marker = "library.mergeBookmarksIntoLikes.v1"
        guard !settings.defaults.bool(forKey: marker) else { return }
        settings.defaults.set(true, forKey: marker)
        guard !bookmarkedNotes.isEmpty else { return }
        let before = likedNotes
        likedNotes.formUnion(bookmarkedNotes)
        if likedNotes != before {
            bumpLibraryRevision()
            persistLibraryPreferences()
        }
    }

    /// Older builds keyed likes, bookmarks and collections by task UUID; the note
    /// store keys them by note identity. Without remapping, a user's saved
    /// preferences would silently stop matching after the upgrade.
    private func migrateLibraryIdentifiers() {
        // One-shot, so a later intentional change is never rewritten.
        let marker = "library.identifierMigration.v2"
        guard !settings.defaults.bool(forKey: marker) else { return }
        settings.defaults.set(true, forKey: marker)
        var mapping: [String: String] = [:]
        for task in tasks {
            guard let key = task.noteKey ?? storedNote(from: task)?.id else { continue }
            mapping[task.id.uuidString] = key
        }
        guard !mapping.isEmpty else { return }

        likedNotes = Set(likedNotes.map { mapping[$0] ?? $0 })
        bookmarkedNotes = Set(bookmarkedNotes.map { mapping[$0] ?? $0 })
        for index in collections.indices {
            collections[index].noteIDs = Set(collections[index].noteIDs.map { mapping[$0] ?? $0 })
        }
        bumpLibraryRevision()
        persistLibraryPreferences()
    }

    /// Merges by identifier (1-to-1 claiming initial slots, falling back to
    /// sourceMediaID or normalized filename when attaching restored ZIP files),
    /// deduplicating archive paths in original order (preserving Live Photo
    /// still-then-motion order) and collapsing rotated container paths.
    private static func mergeAssets(_ lhs: [MediaAssetRecord], _ rhs: [MediaAssetRecord]) -> [MediaAssetRecord] {
        var result = lhs
        let initialCount = result.count
        var claimed = Set<Int>()

        func deduplicatedPathsInOrder(_ paths: [String]) -> [String] {
            var seen = Set<String>()
            var ordered: [String] = []
            for raw in paths {
                let canonical = BackupService.canonicalArchivePath(raw)
                if seen.insert(canonical).inserted {
                    ordered.append(canonical)
                }
            }
            return ordered
        }

        func pathsAreAccessible(_ paths: [String]) -> Bool {
            guard !paths.isEmpty else { return false }
            guard let lease = try? ArchiveAccess.shared.lease(paths: paths) else { return false }
            defer { withExtendedLifetime(lease) {} }
            return lease.urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
        }

        for asset in rhs {
            var matchedIndex: Int?
            if !asset.localIdentifier.isEmpty && asset.localIdentifier != "file:" {
                matchedIndex = (0..<initialCount).first(where: {
                    !claimed.contains($0) && result[$0].localIdentifier == asset.localIdentifier
                })
            }
            if matchedIndex == nil, let sourceID = asset.sourceMediaID, !sourceID.isEmpty {
                matchedIndex = (0..<initialCount).first(where: {
                    !claimed.contains($0) && result[$0].sourceMediaID == sourceID && result[$0].isVideo == asset.isVideo
                })
            }
            if matchedIndex == nil, asset.localIdentifier.hasPrefix("file:"), !asset.fileName.isEmpty {
                matchedIndex = (0..<initialCount).first(where: {
                    !claimed.contains($0)
                        && result[$0].isVideo == asset.isVideo
                        && result[$0].fileName.caseInsensitiveCompare(asset.fileName) == .orderedSame
                        && (asset.sourceMediaID == nil || result[$0].sourceMediaID == nil || result[$0].sourceMediaID == asset.sourceMediaID)
                })
            }
            if let index = matchedIndex {
                claimed.insert(index)
                var merged = result[index]
                let incomingPaths = asset.filesPaths.map(deduplicatedPathsInOrder) ?? []
                if !incomingPaths.isEmpty {
                    let existingPaths = merged.filesPaths.map(deduplicatedPathsInOrder) ?? []
                    if !existingPaths.isEmpty && !pathsAreAccessible(existingPaths) && pathsAreAccessible(incomingPaths) {
                        // Replace dead external paths with newly restored working files.
                        merged.filesPaths = incomingPaths
                        if merged.localIdentifier.hasPrefix("file:") || merged.localIdentifier.isEmpty {
                            merged.localIdentifier = "file:" + incomingPaths.joined(separator: "\n")
                        }
                    } else {
                        let combined = deduplicatedPathsInOrder(existingPaths + incomingPaths)
                        merged.filesPaths = combined
                        if merged.localIdentifier.isEmpty || merged.localIdentifier == "file:" {
                            merged.localIdentifier = "file:" + combined.joined(separator: "\n")
                        }
                    }
                } else if (merged.localIdentifier.isEmpty || merged.localIdentifier == "file:"),
                          !asset.localIdentifier.isEmpty, asset.localIdentifier != "file:" {
                    merged.localIdentifier = asset.localIdentifier
                }
                if let reused = asset.reusedFilesPaths, !reused.isEmpty {
                    merged.reusedFilesPaths = deduplicatedPathsInOrder((merged.reusedFilesPaths ?? []) + reused)
                }
                if let sourceMediaID = asset.sourceMediaID, merged.sourceMediaID == nil {
                    merged.sourceMediaID = sourceMediaID
                }
                if let contentType = asset.contentType { merged.contentType = contentType }
                if let isLive = asset.isLive { merged.isLive = isLive }
                if let byteCount = asset.byteCount { merged.byteCount = byteCount }
                if let width = asset.pixelWidth { merged.pixelWidth = width }
                if let height = asset.pixelHeight { merged.pixelHeight = height }
                result[index] = merged
            } else {
                result.append(asset)
            }
        }
        return result
    }

    /// Projects a task into the durable note shape. Called after every save so
    /// the library never depends on the task row surviving.
    private func storedNote(from task: DownloadTaskRecord) -> StoredNote? {
        let sourceLink = task.normalizedURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? nil : task.normalizedURL
        guard let resolved = task.resolvedNote else {
            // A text-only or legacy media-only task still has enough to be kept
            // as a repairable note instead of becoming an orphan asset card.
            let body = task.noteText
            let title = task.title
            guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !task.mediaAssets.isEmpty else { return nil }
            let note = StoredNote(id: task.noteKey ?? StoredNote.key(noteID: nil, url: task.normalizedURL),
                                  noteID: nil, canonicalURL: task.normalizedURL, title: title, body: body,
                                  metadata: NoteMetadata(), createdAt: task.createdAt,
                                  mediaAssets: task.mediaAssets, archiveTextPaths: task.archiveTextPaths ?? [],
                                  informationOnly: task.informationOnly ?? false,
                                  reusedArchiveTextPaths: task.reusedArchiveTextPaths,
                                  sourceLink: sourceLink)
            return addingArchiveGrant(to: note, task: task)
        }
        let note = StoredNote(id: task.noteKey ?? StoredNote.key(noteID: resolved.noteID, url: task.normalizedURL),
                              noteID: resolved.noteID,
                              canonicalURL: resolved.canonicalURL.absoluteString,
                              title: task.title.isEmpty ? resolved.title : task.title,
                              body: task.noteText.isEmpty ? resolved.body : task.noteText,
                              metadata: resolved.metadata,
                              createdAt: task.createdAt,
                              mediaAssets: task.mediaAssets,
                              archiveTextPaths: task.archiveTextPaths ?? [],
                              informationOnly: task.informationOnly ?? false,
                              reusedArchiveTextPaths: task.reusedArchiveTextPaths,
                              sourceLink: sourceLink)
        return addingArchiveGrant(to: note, task: task)
    }

    private func addingArchiveGrant(to note: StoredNote, task: DownloadTaskRecord) -> StoredNote? {
        guard note.isMeaningful else { return nil }
        var note = note
        if let grant = ArchiveGrant(bookmark: task.policy?.filesBookmark) { note.archiveGrants = [grant] }
        return note
    }

    private func restoreArchiveGrants() {
        let available = ArchiveGrant.merging([ArchiveGrant(bookmark: settings.policy.filesBookmark)].compactMap { $0 },
            fallback: tasks.compactMap { ArchiveGrant(bookmark: $0.policy?.filesBookmark) })
        var changed = false
        for index in notes.indices {
            let paths = notes[index].archivePaths
            let grants = available.filter { grant in paths.contains { grant.relativePath(for: $0) != nil } }
            let merged = ArchiveGrant.merging(notes[index].archiveGrants ?? [], fallback: grants)
            if merged != notes[index].archiveGrants && !merged.isEmpty {
                notes[index].archiveGrants = merged
                changed = true
            }
        }
        ArchiveAccess.shared.register(available + notes.flatMap { $0.archiveGrants ?? [] })
        if changed {
            bumpLibraryRevision()
            persistNotes()
        }
    }

    /// Upserts the task's note. Media, captions and metadata are merged rather
    /// than replaced, so a partial retry cannot drop an earlier success.
    private func syncNote(for taskID: UUID, refreshContent: Bool = true) {
        guard let task = task(for: taskID), let note = storedNote(from: task) else { return }
        if let index = Self.matchingNoteIndex(for: note, in: notes) {
            var updated = notes[index]
            let previousID = updated.id
            if updated.id.hasPrefix("url:"), note.id.hasPrefix("note:") {
                updated.id = note.id
            }
            if updated.noteID == nil, let incomingNoteID = NoteMediaReconciler.effectiveNoteID(of: note) {
                updated.noteID = incomingNoteID
            }
            if refreshContent {
                if !note.title.isEmpty { updated.title = note.title }
                if !note.body.isEmpty { updated.body = note.body }
                updated.metadata = Self.mergeMetadata(updated.metadata, note.metadata)
                if !note.canonicalURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    updated.canonicalURL = note.canonicalURL
                }
            }
            updated.sourceLink = Self.mergeSourceLink(updated.sourceLink, note.sourceLink)
            updated.archiveGrants = ArchiveGrant.merging(updated.archiveGrants ?? [], fallback: note.archiveGrants ?? [])
            updated.mediaAssets = Self.mergeAssets(notes[index].mediaAssets, note.mediaAssets)
            updated.archiveTextPaths = Array(Set(notes[index].archiveTextPaths + note.archiveTextPaths)).sorted()
            let mergedReusedCaptions = Array(Set((notes[index].reusedArchiveTextPaths ?? []) + (note.reusedArchiveTextPaths ?? []))).sorted()
            updated.reusedArchiveTextPaths = mergedReusedCaptions.isEmpty ? nil : mergedReusedCaptions
            if !updated.mediaAssets.isEmpty && updated.informationOnly && !note.informationOnly {
                updated.informationOnly = false
            }
            updated.updatedAt = Date()
            notes[index] = updated
            if updated.id != previousID {
                remapLibraryNoteIDs([previousID: updated.id])
                for taskIndex in tasks.indices where tasks[taskIndex].noteKey == previousID {
                    tasks[taskIndex].noteKey = updated.id
                }
            }
            if let taskIndex = tasks.firstIndex(where: { $0.id == taskID }), tasks[taskIndex].noteKey != updated.id {
                tasks[taskIndex].noteKey = updated.id
            }
        } else {
            notes.insert(note, at: 0)
        }
        bumpLibraryRevision()
        persistNotes()
    }

    /// Deterministically re-attaches orphaned Photos album assets back to their
    /// owning stored notes (and matching task records) when legacy records have
    /// missing or stale `PHAsset.localIdentifier` references.
    @discardableResult
    func reconcileOrphanPhotos(_ candidates: [OrphanPhotoCandidate], presentPhotoIDs: Set<String>) -> Int {
        let result = NoteMediaReconciler.reconcile(
            notes: notes,
            candidates: candidates,
            presentPhotoIDs: presentPhotoIDs,
            hiddenMediaIDs: hiddenMediaIDs
        )
        guard !result.healedNoteIDs.isEmpty else { return 0 }
        notes = result.notes
        let healedByID = Dictionary(
            result.notes.filter { result.healedNoteIDs.contains($0.id) }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for taskIndex in tasks.indices {
            let task = tasks[taskIndex]
            let matchedNote: StoredNote? =
                (task.noteKey.flatMap { healedByID[$0] })
                ?? task.resolvedNote.flatMap { resolved in
                    healedByID.values.first { NoteMediaReconciler.effectiveNoteID(of: $0) == resolved.noteID }
                }
            guard let matchedNote else { continue }
            let healedSourceIDs = Set(matchedNote.mediaAssets.compactMap(\.sourceMediaID))
            let healedFileNames = Set(matchedNote.mediaAssets.map { $0.fileName.lowercased() }.filter { !$0.isEmpty })
            let prunedExisting = tasks[taskIndex].mediaAssets.filter { record in
                if record.localIdentifier.hasPrefix("file:") && !record.archivePaths.isEmpty { return true }
                if presentPhotoIDs.contains(record.localIdentifier) { return true }
                if let src = record.sourceMediaID, healedSourceIDs.contains(src) { return false }
                if !record.fileName.isEmpty, healedFileNames.contains(record.fileName.lowercased()) { return false }
                return true
            }
            let merged = Self.mergeAssets(prunedExisting, matchedNote.mediaAssets)
            if merged != tasks[taskIndex].mediaAssets {
                tasks[taskIndex].mediaAssets = merged
                tasks[taskIndex].updatedAt = Date()
            }
        }
        bumpLibraryRevision()
        persistNotes()
        return result.healedNoteIDs.count
    }

    @discardableResult
    private func persistNotes() -> Task<Bool, Never> {
        ArchiveAccess.shared.register(notes.flatMap { $0.archiveGrants ?? [] })
        return persist(includeNotes: true)
    }

    /// After the user re-authorizes a folder, tasks still holding the old (now
    /// invalid) bookmark are repointed so their retry can actually write.
    /// Successful archives keep their recorded paths.
    func reauthorizeArchiveDirectory(_ bookmark: Data) {
        settings.policy.filesBookmark = bookmark
        if let grant = ArchiveGrant(bookmark: bookmark) { ArchiveAccess.shared.register([grant]) }
        for index in tasks.indices {
            guard tasks[index].policy != nil, tasks[index].status != .completed else { continue }
            guard tasks[index].policy?.filesBookmark != bookmark else { continue }
            tasks[index].policy?.filesBookmark = bookmark
        }
        persist()
    }

    func note(forKey key: String) -> StoredNote? {
        notes.first { $0.id == key }
    }

    func reauthorizeNoteArchive(_ id: String, directory: URL) async throws {
        guard let note = note(forKey: id) else { return }
        let paths = note.archivePaths
        let grants = try await ArchiveMediaLoader.shared.reauthorize(grants: note.archiveGrants ?? [],
                                                                    paths: paths, directory: directory)
        guard let index = notes.firstIndex(where: { $0.id == id }) else { return }
        notes[index].archiveGrants = grants
        for index in notes.indices {
            notes[index].archiveGrants = notes[index].archiveGrants?.map { old in
                grants.first(where: { $0.rootPath == old.rootPath }) ?? old
            }
        }
        guard await persistNotes().value else { throw CocoaError(.fileWriteUnknown) }
        await ArchiveMediaLoader.shared.clearThumbnails()
        let affected = notes.filter { note in
            note.archiveGrants?.contains { candidate in grants.contains { $0.rootPath == candidate.rootPath } } == true
        }.flatMap(\.mediaAssets).map { "file:" + $0.archivePaths.joined(separator: "\n") }
        MediaPreviewImages.shared.remove(identifiers: affected)
        MediaThumbnailCache.shared.remove(identifiers: affected)
        archiveRevision += 1
        bumpLibraryRevision()
        AppFeedback.play(.success)
    }

    /// Deleting a note is explicit and separate from deleting its task history.
    func deleteNote(_ id: String, deletePhotos: Bool) async {
        do { try await deleteNotes([id], deleteMedia: deletePhotos) }
        catch { if !isPhotosCancellation(error) { alertMessage = error.localizedDescription } }
    }

    /// Aggregates all photo IDs and normalized archive paths that must NOT be
    /// physically deleted: references held by surviving notes/tasks, plus any
    /// pre-existing files reused via `skipExisting` across all notes and tasks.
    private func protectedReferences(
        excludingNotes excludedNoteIDs: Set<String> = [],
        excludingTasks excludedTaskIDs: Set<UUID> = [],
        additionalReusedPaths: Set<String> = []
    ) -> (photoIDs: Set<String>, paths: Set<String>) {
        var protectedPhotoIDs = Set<String>()
        var protectedPaths = Set<String>()
        for note in notes {
            let isExcluded = excludedNoteIDs.contains(note.id)
            for asset in note.mediaAssets {
                if !isExcluded {
                    if !asset.localIdentifier.hasPrefix("file:"), !asset.localIdentifier.isEmpty {
                        protectedPhotoIDs.insert(asset.localIdentifier)
                    }
                    for path in asset.archivePaths {
                        protectedPaths.insert(BackupService.canonicalArchivePath(path))
                    }
                }
                for path in asset.reusedFilesPaths ?? [] {
                    protectedPaths.insert(BackupService.canonicalArchivePath(path))
                }
            }
            if !isExcluded {
                for path in note.archiveTextPaths {
                    protectedPaths.insert(BackupService.canonicalArchivePath(path))
                }
            }
            for path in note.reusedArchiveTextPaths ?? [] {
                protectedPaths.insert(BackupService.canonicalArchivePath(path))
            }
        }
        for task in tasks {
            let isExcluded = excludedTaskIDs.contains(task.id)
            for asset in task.mediaAssets {
                if !isExcluded {
                    if !asset.localIdentifier.hasPrefix("file:"), !asset.localIdentifier.isEmpty {
                        protectedPhotoIDs.insert(asset.localIdentifier)
                    }
                    for path in asset.archivePaths {
                        protectedPaths.insert(BackupService.canonicalArchivePath(path))
                    }
                }
                for path in asset.reusedFilesPaths ?? [] {
                    protectedPaths.insert(BackupService.canonicalArchivePath(path))
                }
            }
            if !isExcluded {
                for path in task.archiveTextPaths ?? [] {
                    protectedPaths.insert(BackupService.canonicalArchivePath(path))
                }
            }
            for path in task.reusedArchiveTextPaths ?? [] {
                protectedPaths.insert(BackupService.canonicalArchivePath(path))
            }
        }
        for path in additionalReusedPaths {
            protectedPaths.insert(BackupService.canonicalArchivePath(path))
        }
        return (protectedPhotoIDs, protectedPaths)
    }

    /// Unified single-media or batch-media deletion entry point for the viewer
    /// and note reader. Protects originals referenced by other notes/tasks or
    /// reused via `skipExisting`; when physical deletion is skipped for a
    /// protected asset, still detaches the requested reference from `fromNoteID`.
    func deleteMedia(_ identifiers: Set<String>, fromNoteID: String? = nil) async throws {
        guard !identifiers.isEmpty else { return }
        let excludedNotes: Set<String> = fromNoteID.map { [$0] } ?? []
        let relatedTaskIDs: Set<UUID> = if let fromNoteID {
            Set(tasks.filter { ($0.noteKey ?? storedNote(from: $0)?.id) == fromNoteID }.map(\.id))
        } else {
            []
        }
        let protected = protectedReferences(excludingNotes: excludedNotes, excludingTasks: relatedTaskIDs)

        let requestedPhotoIDs = Set(identifiers.filter { !$0.hasPrefix("file:") && !$0.isEmpty })
        let requestedPaths = Set(
            identifiers
                .filter { $0.hasPrefix("file:") }
                .flatMap { ArchiveAccess.paths(in: $0) }
                .map(BackupService.canonicalArchivePath)
        )
        func matchesRequested(_ asset: MediaAssetRecord) -> Bool {
            if identifiers.contains(asset.localIdentifier) || requestedPhotoIDs.contains(asset.localIdentifier) {
                return true
            }
            if !requestedPaths.isEmpty {
                let assetPaths = Set(asset.archivePaths.map(BackupService.canonicalArchivePath))
                if !assetPaths.isEmpty && !assetPaths.isDisjoint(with: requestedPaths) {
                    return true
                }
            }
            return false
        }

        var deletableMedia = Set<String>()
        func appendDeletable(_ identifier: String) {
            guard !identifier.isEmpty else { return }
            if identifier.hasPrefix("file:") {
                let allowed = ArchiveAccess.paths(in: identifier)
                    .filter { !protected.paths.contains(BackupService.canonicalArchivePath($0)) }
                if !allowed.isEmpty { deletableMedia.insert("file:" + allowed.joined(separator: "\n")) }
            } else if !protected.photoIDs.contains(identifier) {
                deletableMedia.insert(identifier)
            }
        }

        for id in identifiers { appendDeletable(id) }
        var matchedAssetIDs = Set<UUID>()
        if let fromNoteID, let sourceNote = note(forKey: fromNoteID) {
            for asset in sourceNote.mediaAssets where matchesRequested(asset) {
                matchedAssetIDs.insert(asset.id)
                let hasLocalFiles = asset.filesPaths?.isEmpty == false
                if !asset.localIdentifier.hasPrefix("file:"), hasLocalFiles,
                   await !photoLibrary.assetExistsLocally(asset.localIdentifier) {
                    // Stale foreign Photos ID backed by restored local files: delete
                    // local files cleanly without failing on Photos permission.
                    deletableMedia.remove(asset.localIdentifier)
                    if let paths = asset.filesPaths {
                        appendDeletable("file:" + paths.joined(separator: "\n"))
                    }
                } else {
                    appendDeletable(asset.localIdentifier)
                    if !asset.localIdentifier.hasPrefix("file:"), let paths = asset.filesPaths, !paths.isEmpty {
                        appendDeletable("file:" + paths.joined(separator: "\n"))
                    }
                }
            }
        }

        if !deletableMedia.isEmpty {
            do {
                try await MediaDeletionService.shared.delete(deletableMedia, photos: photoLibrary)
                removeMediaReferences(deletableMedia)
            } catch let failure as MediaDeletionFailure {
                removeMediaReferences(failure.deleted)
                await flushPersistence()
                throw failure
            }
        }

        if let fromNoteID {
            var changed = false
            if let index = notes.firstIndex(where: { $0.id == fromNoteID }) {
                let before = notes[index].mediaAssets.count
                notes[index].mediaAssets.removeAll { matchesRequested($0) || matchedAssetIDs.contains($0.id) }
                if notes[index].mediaAssets.count != before {
                    notes[index].updatedAt = Date()
                    changed = true
                }
            }
            for index in tasks.indices where relatedTaskIDs.contains(tasks[index].id) {
                let before = tasks[index].mediaAssets.count
                tasks[index].mediaAssets.removeAll(where: matchesRequested)
                if tasks[index].mediaAssets.count != before { changed = true }
            }
            if changed {
                bumpLibraryRevision()
                persistNotes()
            }
        }
        await flushPersistence()
    }

    func deleteNotes(_ ids: Set<String>, deleteMedia: Bool, additionalMedia: Set<String> = []) async throws {
        let selected = notes.filter { ids.contains($0.id) }
        guard !selected.isEmpty || !additionalMedia.isEmpty else { return }
        let related = Set(tasks.filter { task in
            ids.contains(task.noteKey ?? storedNote(from: task)?.id ?? "")
        }.map(\.id))
        deletingTaskIDs.formUnion(related)
        defer { deletingTaskIDs.subtract(related) }
        for id in related { stop(taskID: id, feedback: false) }
        for id in related { await jobs[id]?.value }
        let current = notes.filter { ids.contains($0.id) }
        let protected = protectedReferences(excludingNotes: ids, excludingTasks: related)
        if deleteMedia {
            let protectedPhotoIDs = protected.photoIDs
            let protectedPaths = protected.paths
            var media = Set<String>()
            func appendDeletable(_ identifier: String) {
                guard !identifier.isEmpty else { return }
                if identifier.hasPrefix("file:") {
                    let allowed = ArchiveAccess.paths(in: identifier)
                        .filter { !protectedPaths.contains(BackupService.canonicalArchivePath($0)) }
                    if !allowed.isEmpty { media.insert("file:" + allowed.joined(separator: "\n")) }
                } else if !protectedPhotoIDs.contains(identifier) {
                    media.insert(identifier)
                }
            }
            for id in additionalMedia { appendDeletable(id) }
            for note in current {
                for asset in note.mediaAssets {
                    if !asset.localIdentifier.hasPrefix("file:"),
                       let paths = asset.filesPaths, !paths.isEmpty,
                       await !photoLibrary.assetExistsLocally(asset.localIdentifier) {
                        media.remove(asset.localIdentifier)
                        appendDeletable("file:" + paths.joined(separator: "\n"))
                    } else {
                        appendDeletable(asset.localIdentifier)
                        if !asset.localIdentifier.hasPrefix("file:"), let paths = asset.filesPaths, !paths.isEmpty {
                            appendDeletable("file:" + paths.joined(separator: "\n"))
                        }
                    }
                }
                for path in note.archiveTextPaths { appendDeletable("file:" + path) }
            }
            if !media.isEmpty {
                do {
                    try await MediaDeletionService.shared.delete(media, photos: photoLibrary)
                    removeMediaReferences(media)
                }
                catch let failure as MediaDeletionFailure {
                    removeMediaReferences(failure.deleted)
                    await flushPersistence()
                    throw failure
                }
            }
        } else {
            // Keep originals in Apple Photos, but remove them from the app's
            // dedicated album and record them as hidden so deleted notes never
            // immediately resurrect as standalone orphan cards in the feed.
            // Still exclude assets referenced by surviving notes/tasks.
            let keptPhotoIDs = Set(
                current.flatMap(\.mediaAssets).map(\.localIdentifier) + Array(additionalMedia)
            ).filter { !$0.hasPrefix("file:") && !$0.isEmpty && !protected.photoIDs.contains($0) }
            if !keptPhotoIDs.isEmpty {
                await photoLibrary.removeAssetsFromAppAlbum(localIdentifiers: Array(keptPhotoIDs))
                hiddenMediaIDs.formUnion(keptPhotoIDs)
                settings.defaults.set(Array(hiddenMediaIDs).sorted(), forKey: "library.hidden_media_ids")
            }
        }
        for task in tasks where related.contains(task.id) {
            for path in (task.stagedFiles ?? [:]).values {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
        tasks.removeAll { related.contains($0.id) }
        if let focused = focusedTask, related.contains(focused.id) {
            focusedTask = nil
        }
        if !related.isEmpty {
            let keepKeys = tasks.filter { $0.status == .queued || $0.status == .downloading }
                .reduce(into: Set<String>()) { $0.formUnion(expectedBackgroundTransferKeys(for: $1)) }
            BackgroundTransfers.shared.cancelUnattachedTransfers(preservingKeys: keepKeys, clearCache: true)
        }
        notes.removeAll { ids.contains($0.id) }
        for id in ids {
            repairStates.removeValue(forKey: id)
            repairRunTokens.removeValue(forKey: id)
        }
        repairQueue.removeAll { ids.contains($0.noteKey) && !$0.trackBatchProgress }
        likedNotes.subtract(ids)
        bookmarkedNotes.subtract(ids)
        for index in collections.indices { collections[index].noteIDs.subtract(ids) }
        bumpLibraryRevision()
        persistLibraryPreferences()
        guard await persistNotes().value else { throw CocoaError(.fileWriteUnknown) }
        AppFeedback.play(.success)
    }

    var waitingCount: Int { tasks.filter { $0.status == .waitingForUser }.count }
    var failedCount: Int { tasks.filter { $0.status == .failed || $0.status == .partial }.count }

    /// A duplicate share must land on the existing task instead of silently
    /// doing nothing: the UI focuses the running task so the user sees why.
    @discardableResult
    func focusExistingTask(for link: String) -> Bool {
        guard let task = tasks.first(where: {
            matches($0, link: link) && [.queued, .downloading, .waitingForUser, .paused].contains($0.status)
        }) else { return false }
        focusedTask = TaskFocus(id: task.id)
        return true
    }

    private func hasExistingTaskOrNote(for link: String) -> Bool {
        if tasks.contains(where: {
            ![.failed, .cancelled].contains($0.status) && matches($0, link: link)
        }) { return true }
        let candidateNoteID = URL(string: link).flatMap(XHSURLDetector.noteID(from:))
        return notes.contains { note in
            XHSURLDetector.linksMatch(note.canonicalURL, link)
                || (note.sourceLink.map { XHSURLDetector.linksMatch($0, link) } ?? false)
                || (candidateNoteID != nil && note.noteID == candidateNoteID)
        }
    }

    private func matches(_ task: DownloadTaskRecord, link: String) -> Bool {
        if XHSURLDetector.linksMatch(task.normalizedURL, link) { return true }
        guard let resolved = task.resolvedNote else { return false }
        if XHSURLDetector.linksMatch(resolved.canonicalURL.absoluteString, link) { return true }
        if let candidateID = URL(string: link).flatMap(XHSURLDetector.noteID(from:)) {
            return resolved.noteID == candidateID
        }
        return false
    }

    // MARK: - Metadata repair engine

    private func activeRepairDownloader() -> XHSDownloader {
        let currentPolicy = settings.policy
        if let existing = repairDownloader, repairDownloaderPolicy == currentPolicy {
            return existing
        }
        let created = XHSDownloader(session: injectedSession, policy: currentPolicy, pacer: repairPacer)
        repairDownloader = created
        repairDownloaderPolicy = currentPolicy
        return created
    }

    /// Synchronous non-blocking enqueue for background auto-repair. Ignores
    /// standalone asset cards, complete notes, and notes already queued,
    /// running, succeeded, or in active cooldown.
    func enqueueMetadataRepair(noteKey: String) {
        guard !noteKey.hasPrefix("asset:"),
              let note = note(forKey: noteKey),
              note.needsMetadataRepair else { return }
        let now = Date()
        if let state = repairStates[noteKey] {
            switch state {
            case .queued, .running, .succeeded:
                return
            case .cooldown(let until):
                if until > now { return }
            }
        }
        repairStates[noteKey] = .queued
        if !repairQueue.contains(where: { $0.noteKey == noteKey }) {
            repairQueue.append(MetadataRepairJob(noteKey: noteKey, force: false, trackBatchProgress: false))
        }
        startRepairWorkerIfNeeded()
    }

    /// Runs a serial batch repair across every stored note missing core
    /// metadata, clearing cooldowns so the user can retry immediately.
    func repairAllMissingMetadata() {
        guard !isBatchRepairRunning else { return }
        let targets = notes.filter(\.needsMetadataRepair).map(\.id)
        guard !targets.isEmpty else {
            metadataRepairProgress = MetadataRepairProgress(total: 0, completed: 0, updated: 0, failed: 0, isRunning: false)
            return
        }
        if let active = repairWorkerTask {
            active.cancel()
            previousRepairWorker = active
            repairWorkerTask = nil
            repairWorkerID = nil
        }
        if let runningKey = activeWorkerNoteKey,
           let runningToken = activeWorkerRunToken,
           repairRunTokens[runningKey] == runningToken {
            repairStates.removeValue(forKey: runningKey)
            repairRunTokens.removeValue(forKey: runningKey)
        }
        activeWorkerNoteKey = nil
        activeWorkerRunToken = nil
        for job in repairQueue {
            if case .queued = repairStates[job.noteKey] {
                repairStates.removeValue(forKey: job.noteKey)
            }
        }
        repairQueue.removeAll()
        for key in targets {
            repairStates[key] = .queued
            repairQueue.append(MetadataRepairJob(noteKey: key, force: true, trackBatchProgress: true))
        }
        isBatchRepairRunning = true
        metadataRepairProgress = MetadataRepairProgress(
            total: targets.count,
            completed: 0,
            updated: 0,
            failed: 0,
            isRunning: true
        )
        startRepairWorkerIfNeeded()
    }

    /// Cancels the active repair worker and returns pending/cancelled items
    /// to idle (never cooldown) so they remain retryable.
    func cancelMetadataRepair() {
        if let active = repairWorkerTask {
            active.cancel()
            previousRepairWorker = active
            repairWorkerTask = nil
            repairWorkerID = nil
        }
        if let runningKey = activeWorkerNoteKey,
           let runningToken = activeWorkerRunToken,
           repairRunTokens[runningKey] == runningToken {
            repairStates.removeValue(forKey: runningKey)
            repairRunTokens.removeValue(forKey: runningKey)
        }
        activeWorkerNoteKey = nil
        activeWorkerRunToken = nil
        for job in repairQueue {
            if case .queued = repairStates[job.noteKey] {
                repairStates.removeValue(forKey: job.noteKey)
            }
        }
        repairQueue.removeAll()
        isBatchRepairRunning = false
        if metadataRepairProgress?.isRunning == true {
            metadataRepairProgress?.isRunning = false
        }
    }

    private func startRepairWorkerIfNeeded() {
        guard repairWorkerTask == nil, !repairQueue.isEmpty else { return }
        let workerID = UUID()
        let prior = previousRepairWorker
        previousRepairWorker = nil
        repairWorkerID = workerID
        repairWorkerTask = Task { @MainActor [weak self] in
            await prior?.value
            guard let self, self.repairWorkerID == workerID, !Task.isCancelled else { return }
            await self.drainRepairQueue(workerID: workerID)
        }
    }

    private func drainRepairQueue(workerID: UUID) async {
        defer {
            if repairWorkerID == workerID {
                repairWorkerTask = nil
                repairWorkerID = nil
                if isBatchRepairRunning {
                    isBatchRepairRunning = false
                    metadataRepairProgress?.isRunning = false
                }
            }
        }
        while !repairQueue.isEmpty {
            if Task.isCancelled || repairWorkerID != workerID { break }
            let job = repairQueue.removeFirst()
            guard let current = note(forKey: job.noteKey) else {
                repairStates.removeValue(forKey: job.noteKey)
                if job.trackBatchProgress {
                    metadataRepairProgress?.completed += 1
                    if isBatchRepairRunning, !repairQueue.contains(where: \.trackBatchProgress) {
                        isBatchRepairRunning = false
                        metadataRepairProgress?.isRunning = false
                    }
                }
                continue
            }
            if !job.force, !current.needsMetadataRepair {
                repairStates[job.noteKey] = .succeeded
                continue
            }
            let outcome = await performMetadataRefresh(noteKey: job.noteKey, trackAsWorkerJob: true)
            if Task.isCancelled || repairWorkerID != workerID { break }
            if job.trackBatchProgress, var progress = metadataRepairProgress {
                progress.completed += 1
                switch outcome {
                case .updated:
                    progress.updated += 1
                case .unchanged:
                    break
                case .needsBrowser, .failed:
                    progress.failed += 1
                }
                if !repairQueue.contains(where: \.trackBatchProgress) {
                    progress.isRunning = false
                    isBatchRepairRunning = false
                }
                metadataRepairProgress = progress
            }
        }
    }

    /// Force-refreshes a single note's metadata across ordered candidate URLs
    /// (bypassing cooldown). Cancellation leaves the note idle for retry.
    func refreshNoteMetadata(noteKey: String) async -> MetadataRefreshOutcome {
        await performMetadataRefresh(noteKey: noteKey, trackAsWorkerJob: false)
    }

    private func performMetadataRefresh(noteKey: String, trackAsWorkerJob: Bool) async -> MetadataRefreshOutcome {
        if Task.isCancelled { return .unchanged }
        guard note(forKey: noteKey) != nil else {
            return .failed(XHSDownloaderError.missingLinks.localizedDescription)
        }
        let runToken = UUID()
        repairStates[noteKey] = .running
        repairRunTokens[noteKey] = runToken
        if trackAsWorkerJob {
            activeWorkerNoteKey = noteKey
            activeWorkerRunToken = runToken
        }
        defer {
            if trackAsWorkerJob, activeWorkerRunToken == runToken {
                activeWorkerNoteKey = nil
                activeWorkerRunToken = nil
            }
        }

        if injectedSession == nil {
            await WebSession.shared.ensureSynchronized()
        }
        if Task.isCancelled {
            clearRunningState(for: noteKey, token: runToken)
            return .unchanged
        }

        guard let currentNote = note(forKey: noteKey) else {
            clearRunningState(for: noteKey, token: runToken)
            return .failed(XHSDownloaderError.missingLinks.localizedDescription)
        }

        let active = activeRepairDownloader()
        let naming = XHSDownloader.NamingContext(
            preferences: NamingPreferences(enabled: false, template: NamingFormatter.defaultTemplate,
                                           timeZone: .current),
            downloadInstant: currentNote.createdAt
        )
        let (candidates, resolvedNoteID) = candidateMetadataURLs(for: currentNote, downloader: active)

        var bestResolved: ResolvedNote?
        var lastError: Error = XHSDownloaderError.invalidURL

        for candidate in candidates {
            if Task.isCancelled {
                clearRunningState(for: noteKey, token: runToken)
                return .unchanged
            }
            do {
                let refreshed = try await active.resolveNote(from: candidate, naming: naming)
                if Task.isCancelled {
                    clearRunningState(for: noteKey, token: runToken)
                    return .unchanged
                }
                guard (currentNote.noteID == nil || refreshed.noteID == currentNote.noteID),
                      Self.hasMeaningfulMetadataOrText(refreshed) else {
                    lastError = XHSDownloaderError.parsingFailed
                    continue
                }
                if bestResolved == nil {
                    bestResolved = refreshed
                }
                if !currentNote.needsMetadataRepair || Self.improvesCoreMetadata(of: currentNote, with: refreshed) {
                    bestResolved = refreshed
                    break
                }
            } catch is CancellationError {
                clearRunningState(for: noteKey, token: runToken)
                return .unchanged
            } catch {
                if Task.isCancelled {
                    clearRunningState(for: noteKey, token: runToken)
                    return .unchanged
                }
                lastError = error
            }
        }

        if Task.isCancelled {
            clearRunningState(for: noteKey, token: runToken)
            return .unchanged
        }

        if let bestResolved {
            if repairRunTokens[noteKey] == runToken {
                repairRunTokens.removeValue(forKey: noteKey)
            }
            return applyRefreshedMetadata(bestResolved, toNoteKey: noteKey)
        }

        if repairRunTokens[noteKey] == runToken {
            repairStates[noteKey] = .cooldown(until: Date().addingTimeInterval(max(0, metadataRepairCooldown)))
            repairRunTokens.removeValue(forKey: noteKey)
        }
        if let browserURL = Self.browserFallbackURL(for: currentNote, noteID: resolvedNoteID) {
            return .needsBrowser(browserURL)
        }
        return .failed(lastError.localizedDescription)
    }

    private func clearRunningState(for noteKey: String, token: UUID) {
        if repairRunTokens[noteKey] == token {
            repairStates.removeValue(forKey: noteKey)
            repairRunTokens.removeValue(forKey: noteKey)
        }
    }

    /// Applies structured note metadata captured from the built-in browser to an
    /// existing stored note without performing any network request or creating a
    /// duplicate task.
    @discardableResult
    func applyBrowserNoteMetadata(_ payload: BrowserNotePayload, toNoteKey noteKey: String) -> Bool {
        guard let existing = note(forKey: noteKey) else { return false }
        let naming = XHSDownloader.NamingContext(
            preferences: NamingPreferences(enabled: false, template: NamingFormatter.defaultTemplate,
                                           timeZone: .current),
            downloadInstant: existing.createdAt
        )
        guard let resolved = try? downloader.resolveNote(
            data: payload.note,
            noteID: payload.noteID,
            canonicalURL: payload.pageURL,
            comments: payload.comments,
            naming: naming
        ) else {
            return false
        }
        guard existing.noteID == nil || existing.noteID == resolved.noteID else {
            return false
        }
        repairQueue.removeAll { $0.noteKey == noteKey && !$0.trackBatchProgress }
        repairRunTokens.removeValue(forKey: noteKey)
        _ = applyRefreshedMetadata(resolved, toNoteKey: noteKey)
        return true
    }

    @discardableResult
    private func applyRefreshedMetadata(_ refreshed: ResolvedNote, toNoteKey noteKey: String) -> MetadataRefreshOutcome {
        guard let index = notes.firstIndex(where: { $0.id == noteKey }) else { return .unchanged }
        let existing = notes[index]

        let oldUserId = Self.nonEmptyTrimmed(existing.metadata.userId)
        let oldUserName = Self.nonEmptyTrimmed(existing.metadata.userName)

        var updated = existing
        updated.metadata = Self.mergeMetadata(existing.metadata, refreshed.metadata)
        if updated.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !refreshed.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            updated.title = refreshed.title
        }
        if updated.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !refreshed.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            updated.body = refreshed.body
        }
        if updated.noteID == nil, !refreshed.noteID.isEmpty {
            updated.noteID = refreshed.noteID
        }
        let incomingURL = refreshed.canonicalURL.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !incomingURL.isEmpty {
            let currentURL = updated.canonicalURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if Self.isShortLink(currentURL) {
                updated.sourceLink = Self.mergeSourceLink(updated.sourceLink, currentURL)
            }
            if currentURL.isEmpty
                || Self.isShortLink(currentURL)
                || Self.hasAccessToken(incomingURL)
                || (URL(string: currentURL).flatMap(XHSURLDetector.noteID(from:)) == nil
                    && XHSURLDetector.noteID(from: refreshed.canonicalURL) != nil) {
                updated.canonicalURL = incomingURL
            }
        }

        let noteChanged = updated.metadata != existing.metadata
            || updated.title != existing.title
            || updated.body != existing.body
            || updated.noteID != existing.noteID
            || updated.canonicalURL != existing.canonicalURL
            || updated.sourceLink != existing.sourceLink

        if noteChanged {
            updated.updatedAt = Date()
            notes[index] = updated
        }

        let targetNoteID = updated.noteID ?? refreshed.noteID
        var tasksChanged = false
        for taskIndex in tasks.indices {
            let task = tasks[taskIndex]
            let matchesKey = task.noteKey == noteKey
            let matchesNoteID = !targetNoteID.isEmpty && task.resolvedNote?.noteID == targetNoteID
            guard matchesKey || matchesNoteID else { continue }
            var record = task
            var recordChanged = false
            if record.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !updated.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                record.title = updated.title
                recordChanged = true
            }
            if record.noteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !updated.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                record.noteText = updated.body
                recordChanged = true
            }
            if let current = record.resolvedNote {
                let mergedMetadata = Self.mergeMetadata(current.metadata, refreshed.metadata)
                let newTitle = current.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? refreshed.title : current.title
                let newBody = current.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? refreshed.body : current.body
                let newResolved = ResolvedNote(
                    noteID: current.noteID,
                    canonicalURL: current.canonicalURL,
                    title: newTitle,
                    body: newBody,
                    metadata: mergedMetadata,
                    media: current.media
                )
                if newResolved != current {
                    record.resolvedNote = newResolved
                    recordChanged = true
                }
            }
            if recordChanged {
                record.updatedAt = Date()
                tasks[taskIndex] = record
                tasksChanged = true
            }
        }

        var remarksChanged = false
        if oldUserId == nil,
           let newUserId = Self.nonEmptyTrimmed(updated.metadata.userId),
           let oldName = oldUserName,
           oldName != newUserId,
           let existingRemark = authorRemarks[oldName],
           authorRemarks[newUserId] == nil {
            authorRemarks[newUserId] = existingRemark
            if !notes.contains(where: { Self.storedAuthorKey(for: $0) == oldName }) {
                authorRemarks.removeValue(forKey: oldName)
            }
            remarksChanged = true
            persistLibraryPreferences()
        }

        repairStates[noteKey] = .succeeded
        if noteChanged || remarksChanged {
            bumpLibraryRevision()
        }
        if noteChanged || tasksChanged {
            persistNotes()
        }
        if injectedSession == nil, let avatarURL = updated.metadata.avatarURL {
            Task { _ = await AuthorAvatarStore.shared.imageData(for: avatarURL) }
        }
        return (noteChanged || tasksChanged || remarksChanged) ? .updated : .unchanged
    }

    private func matchingTasks(for note: StoredNote) -> [DownloadTaskRecord] {
        tasks.filter { task in
            if task.noteKey == note.id { return true }
            if let noteID = note.noteID, !noteID.isEmpty, task.resolvedNote?.noteID == noteID { return true }
            if !note.canonicalURL.isEmpty, XHSURLDetector.linksMatch(task.normalizedURL, note.canonicalURL) { return true }
            return false
        }
    }

    private func candidateMetadataURLs(for note: StoredNote, downloader: XHSDownloader) -> (candidates: [String], noteID: String?) {
        var candidates: [String] = []
        var seen = Set<String>()
        func append(_ raw: String?) {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty,
                  let url = URL(string: trimmed),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else { return }
            if seen.insert(trimmed).inserted {
                candidates.append(trimmed)
            }
        }

        // 1. Short link from note.sourceLink or matching task's normalizedURL.
        if let sourceLink = note.sourceLink, Self.isShortLink(sourceLink) {
            append(sourceLink)
        }
        let linkedTasks = matchingTasks(for: note)
        for task in linkedTasks where Self.isShortLink(task.normalizedURL) {
            append(task.normalizedURL)
        }

        // 2. Canonical URL (plus non-short sourceLink if distinct).
        append(note.canonicalURL)
        if let sourceLink = note.sourceLink, !Self.isShortLink(sourceLink) {
            append(sourceLink)
        }

        // 3. Canonical discovery/explore fallbacks when a 24-char note ID is known.
        let resolvedNoteID = Self.extractRepairNoteID(for: note, linkedTasks: linkedTasks, downloader: downloader)
        if let resolvedNoteID {
            append("https://www.xiaohongshu.com/discovery/item/\(resolvedNoteID)")
            append("https://www.xiaohongshu.com/explore/\(resolvedNoteID)")
        }

        return (candidates, resolvedNoteID)
    }

    private static func isShortLink(_ value: String) -> Bool {
        guard let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = url.host?.lowercased() else { return false }
        return host == "xhslink.com" || host.hasSuffix(".xhslink.com")
            || host == "xhslink.cn" || host.hasSuffix(".xhslink.cn")
    }

    private static func mergeSourceLink(_ local: String?, _ incoming: String?) -> String? {
        let validLocal = nonEmptyTrimmed(local)
        let validIncoming = nonEmptyTrimmed(incoming)
        if let validIncoming, isShortLink(validIncoming) { return validIncoming }
        return validLocal ?? validIncoming
    }

    private static func hasAccessToken(_ raw: String) -> Bool {
        guard let comps = URLComponents(string: raw) else { return false }
        return comps.queryItems?.contains(where: { $0.name == "xsec_token" && !($0.value ?? "").isEmpty }) == true
    }

    private static func isValid24CharNoteID(_ value: String?) -> Bool {
        guard let value, value.count == 24 else { return false }
        return value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
    }

    private static func extractRepairNoteID(for note: StoredNote, linkedTasks: [DownloadTaskRecord], downloader: XHSDownloader) -> String? {
        if isValid24CharNoteID(note.noteID) { return note.noteID }
        let urlsToInspect = [note.canonicalURL, note.sourceLink].compactMap { $0 } + linkedTasks.map(\.normalizedURL)
        for raw in urlsToInspect {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let url = URL(string: trimmed), let id = XHSURLDetector.noteID(from: url), isValid24CharNoteID(id) {
                return id
            }
            if let id = downloader.extractPostId(from: trimmed), isValid24CharNoteID(id) {
                return id
            }
        }
        return nil
    }

    private static func hasMeaningfulMetadataOrText(_ resolved: ResolvedNote) -> Bool {
        let m = resolved.metadata
        return nonEmptyTrimmed(m.userName) != nil
            || nonEmptyTrimmed(m.userId) != nil
            || m.avatarURL != nil
            || m.publishedAt != nil
            || m.profileURL != nil
            || nonEmptyTrimmed(m.publishTime) != nil
            || nonEmptyTrimmed(m.redId) != nil
            || (m.topics?.isEmpty == false)
            || !resolved.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !resolved.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func improvesCoreMetadata(of note: StoredNote, with refreshed: ResolvedNote) -> Bool {
        let m = refreshed.metadata
        if nonEmptyTrimmed(note.metadata.userName) == nil, nonEmptyTrimmed(m.userName) != nil { return true }
        if nonEmptyTrimmed(note.metadata.userId) == nil, nonEmptyTrimmed(m.userId) != nil { return true }
        if note.metadata.avatarURL == nil, m.avatarURL != nil { return true }
        if note.metadata.publishedAt == nil, m.publishedAt != nil { return true }
        if note.metadata.profileURL == nil, m.profileURL != nil { return true }
        return false
    }

    private static func browserFallbackURL(for note: StoredNote, noteID: String?) -> URL? {
        let canonical = note.canonicalURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: canonical),
           let scheme = url.scheme?.lowercased(), (scheme == "http" || scheme == "https"),
           let host = url.host?.lowercased(),
           WebSession.trusted(host) || isShortLink(canonical) {
            return url
        }
        if let source = note.sourceLink?.trimmingCharacters(in: .whitespacesAndNewlines),
           let url = URL(string: source),
           let scheme = url.scheme?.lowercased(), (scheme == "http" || scheme == "https"),
           let host = url.host?.lowercased(),
           WebSession.trusted(host) || isShortLink(source) {
            return url
        }
        if let noteID, !noteID.isEmpty {
            return URL(string: "https://www.xiaohongshu.com/explore/\(noteID)")
        }
        return nil
    }

    /// Repair a note that is missing its author or metadata, keyed by note identity.
    func restoreMissingAuthor(noteKey: String) async {
        guard !noteKey.hasPrefix("asset:"),
              let note = note(forKey: noteKey),
              note.needsMetadataRepair else { return }
        let now = Date()
        if let state = repairStates[noteKey] {
            switch state {
            case .running, .succeeded:
                return
            case .cooldown(let until):
                if until > now { return }
            case .queued:
                break
            }
        }
        _ = await refreshNoteMetadata(noteKey: noteKey)
    }

    private func updateNote(id: String, mutation: (inout StoredNote) -> Void) {
        guard let index = notes.firstIndex(where: { $0.id == id }) else { return }
        mutation(&notes[index])
        notes[index].updatedAt = Date()
        bumpLibraryRevision()
        persistNotes()
    }

    /// Repair records created before mobile `nickName` was supported, without
    /// downloading media again or substituting a recommended/signed-in author.
    func restoreMissingAuthor(_ id: UUID) async {
        guard let source = task(for: id),
              let old = source.resolvedNote, old.metadata.userName?.isEmpty != false,
              old.noteID.count == 24, old.noteID.allSatisfy({ $0.isHexDigit }),
              authorRefreshes.insert(id).inserted else { return }
        if injectedSession == nil {
            await WebSession.shared.ensureSynchronized()
        }
        do {
            let active = source.policy != nil ? downloader(for: source) : activeRepairDownloader()
            let naming = namingContext(for: source, policy: source.policy ?? settings.policy)
            let refreshed = try await active.resolveNote(from: old.canonicalURL.absoluteString, naming: naming)
            try Task.checkCancellation()
            guard refreshed.noteID == old.noteID, refreshed.metadata.userName?.isEmpty == false else { return }
            update(id) { record in
                guard let current = record.resolvedNote, current.noteID == old.noteID else { return }
                let merged = Self.mergeMetadata(current.metadata, refreshed.metadata)
                record.resolvedNote = ResolvedNote(noteID: current.noteID, canonicalURL: current.canonicalURL,
                    title: current.title, body: current.body, metadata: merged, media: current.media)
            }
            if let noteKey = source.noteKey ?? notes.first(where: { $0.noteID == old.noteID })?.id {
                _ = applyRefreshedMetadata(refreshed, toNoteKey: noteKey)
            } else if injectedSession == nil, let avatarURL = refreshed.metadata.avatarURL {
                Task { _ = await AuthorAvatarStore.shared.imageData(for: avatarURL) }
            }
        } catch is CancellationError {
            authorRefreshes.remove(id)
        } catch {
            if Task.isCancelled {
                authorRefreshes.remove(id)
            }
            // Keep the offline record. A future app launch can retry.
        }
    }

    func filteredTasks(for filter: TaskFilter) -> [DownloadTaskRecord] {
        switch filter {
        case .all: return tasks.sorted { lhs, rhs in
            let active: Set<TaskStatus> = [.downloading, .queued, .waitingForUser]
            if active.contains(lhs.status) != active.contains(rhs.status) { return active.contains(lhs.status) }
            return lhs.createdAt > rhs.createdAt
        }
        case .waiting: return tasks.filter { $0.status == .waitingForUser }
        case .failed: return tasks.filter { $0.status == .failed || $0.status == .partial }
        }
    }

    @discardableResult
    func enqueue(_ input: String) -> Task<Bool, Never> {
        enqueue(input, behavior: .useSettings)
    }

    /// Entry actions from the manual sheet and the built-in browser all funnel
    /// into the same request pipeline, so behaviour is decided exactly once.
    @discardableResult
    func enqueue(_ input: String, behavior: ImportRequest.Behavior) -> Task<Bool, Never> {
        submit { await self.accept(ImportRequest(text: input, source: .manual, behavior: behavior)) }
    }

    @discardableResult
    func enqueueClipboard(_ input: String) -> Task<Bool, Never> {
        submit { await self.accept(ImportRequest(text: input, source: .clipboard, behavior: .useSettings)) }
    }

    private func submit(_ operation: @escaping @MainActor () async -> Bool) -> Task<Bool, Never> {
        let previous = admissions
        let task = Task { @MainActor in
            _ = await previous?.value
            await self.waitUntilLoaded()
            return await operation()
        }
        admissions = task
        return task
    }

    /// A note already parsed from the live page. It is turned into a real task
    /// with the page's own structured data, so no second request is made and the
    /// original access parameters stay with the record.
    @discardableResult
    func enqueue(_ payload: BrowserNotePayload, behavior: ImportRequest.Behavior) -> Task<Bool, Never> {
        submit { await self.accept(payload, behavior: behavior) }
    }

    private func accept(_ payload: BrowserNotePayload, behavior: ImportRequest.Behavior) async -> Bool {
        let link = payload.pageURL.absoluteString
        let naming = XHSDownloader.NamingContext(
            preferences: NamingPreferences(enabled: settings.policy.namingEnabled,
                                           template: settings.policy.namingTemplate,
                                           timeZone: TimeZone(identifier: settings.policy.namingTimezone) ?? .current),
            downloadInstant: Date())
        guard let note = try? downloader.resolveNote(data: payload.note, noteID: payload.noteID,
                                                     canonicalURL: payload.pageURL,
                                                     comments: payload.comments,
                                                     naming: naming) else {
            alertMessage = L10n.text("error.parsing")
            return false
        }
        if focusExistingTask(for: link) { return true }
        var task = DownloadTaskRecord(sourceText: payload.pageURL.absoluteString, normalizedURL: link)
        applyEntryBehavior(behavior, to: &task)
        task.resolvedNote = note
        task.title = note.title
        task.noteText = note.body
        task.noteType = inferNoteType(note.media)
        task.mediaCount = note.media.count
        task.noteKey = StoredNote.key(noteID: note.noteID, url: link)
        tasks.insert(task, at: 0)
        pendingAdmissions.insert(task.id)
        defer { pendingAdmissions.remove(task.id); schedule() }
        guard await persist().value else {
            tasks.removeAll { $0.id == task.id }
            _ = await persist().value
            return false
        }
        syncNote(for: task.id)
        AppFeedback.play(.confirmation)
        schedule()
        return true
    }

    @discardableResult
    private func accept(_ request: ImportRequest) async -> Bool {
        let links = XHSURLDetector.extract(from: request.text)
        guard !links.isEmpty else {
            alertMessage = L10n.text("error.no_link")
            return true
        }
        var added = false
        for link in links {
            // Request IDs make durable share replay idempotent. A manual repeat
            // after completion remains a deliberate new download, while passive
            // clipboard detection skips links already queued, active, or saved.
            if tasks.contains(where: { $0.importRequestID == request.id && $0.normalizedURL == link }) { continue }
            if request.source == .clipboard {
                if hasExistingTaskOrNote(for: link) { continue }
            } else if focusExistingTask(for: link) {
                continue
            }
            var task = DownloadTaskRecord(sourceText: request.text, normalizedURL: link)
            task.importRequestID = request.id
            applyEntryBehavior(request.behavior, to: &task)
            tasks.insert(task, at: 0)
            pendingAdmissions.insert(task.id)
            let saved = await persist().value
            pendingAdmissions.remove(task.id)
            guard saved else {
                tasks.removeAll { $0.id == task.id }
                _ = await persist().value
                return false
            }
            added = true
            schedule()
        }
        if added { AppFeedback.play(.confirmation) }
        return true
    }

    /// The entry action wins over the global default: "download now" must not be
    /// turned into a selection prompt by a setting. The policy, download instant
    /// and note key are snapshotted here, at submission time.
    private func applyEntryBehavior(_ behavior: ImportRequest.Behavior, to task: inout DownloadTaskRecord) {
        switch behavior {
        case .select: task.selectionRequired = true
        case .direct, .informationOnly: task.selectionRequired = false
        case .useSettings: task.selectionRequired = settings.selectiveDownload
        }
        task.informationOnly = behavior == .informationOnly
        task.livePhotoEnabled = settings.createLivePhotos
        task.livePhotoMode = settings.livePhotoMode
        task.policy = settings.policy
        task.downloadInstant = Date()
        task.noteKey = StoredNote.key(noteID: nil, url: task.normalizedURL)
    }

    func consumeSharedInbox() {
        guard let inbox = try? ImportInbox.shared() else { return }
        Task { await consume(inbox: inbox) }
    }

    func consume(inbox: ImportInbox) async {
        if consumingInbox {
            needsInboxRescan = true
            return
        }
        consumingInbox = true
        defer { consumingInbox = false }
        repeat {
            needsInboxRescan = false
            do {
                try inbox.migrateLegacyDefaults()
                for request in try inbox.pending() {
                    guard await submit({ await self.accept(request) }).value else { break }
                    try inbox.acknowledge(request.id)
                }
            } catch {
                alertMessage = error.localizedDescription
                break
            }
        } while needsInboxRescan
    }

    func checkClipboard() {
        guard settings.clipboardSuggestions, !isWritingClipboard,
              !ProcessInfo.processInfo.arguments.contains("-disable-automatic-clipboard"),
              // A background launch must not read the pasteboard: iOS would show
              // the paste banner while the user never asked for a download.
              UIApplication.shared.applicationState == .active else { return }
        let pasteboard = UIPasteboard.general
        let defaults = UserDefaults.standard
        let key = "clipboard.lastHandledChange"
        let linksKey = "clipboard.lastHandledLinks"
        let change = pasteboard.changeCount
        guard defaults.object(forKey: key) as? Int != change else { return }
        // Record the attempt before reading so a denied paste doesn't repeatedly
        // request access for an unchanged clipboard.
        defaults.set(change, forKey: key)
        guard pasteboard.hasStrings || pasteboard.hasURLs,
              let text = pasteboard.string ?? pasteboard.url?.absoluteString else { return }
        let links = XHSURLDetector.extract(from: text)
        guard !links.isEmpty else {
            defaults.removeObject(forKey: linksKey)
            return
        }
        // Universal Clipboard, app switches, or device reboot can bump or reset
        // changeCount while the pasteboard still holds the exact same handled links.
        guard defaults.stringArray(forKey: linksKey) != links else { return }
        defaults.set(links, forKey: linksKey)
        // The clipboard has no action picker, so it follows the user's default:
        // direct download unless "choose content" is enabled in settings.
        _ = submit { await self.accept(ImportRequest(text: text, source: .clipboard, behavior: .useSettings)) }
    }

    func copyToClipboard(_ text: String) {
        isWritingClipboard = true
        defer { isWritingClipboard = false }
        UIPasteboard.general.string = text
        let defaults = UserDefaults.standard
        defaults.set(UIPasteboard.general.changeCount, forKey: "clipboard.lastHandledChange")
        let links = XHSURLDetector.extract(from: text)
        if links.isEmpty {
            defaults.removeObject(forKey: "clipboard.lastHandledLinks")
        } else {
            defaults.set(links, forKey: "clipboard.lastHandledLinks")
        }
        AppFeedback.play(.copy)
    }

    @discardableResult
    func copySelectedNoteLinks(in notes: [LibraryNote], mediaIDs: Set<String>) -> Int {
        let links = NoteLibrary.selectedLinks(in: notes, mediaIDs: mediaIDs)
        guard !links.isEmpty else { return 0 }
        copyToClipboard(links.joined(separator: "\n"))
        return links.count
    }

    func stop(taskID: UUID, feedback: Bool = true) {
        guard let task = task(for: taskID),
              [.queued, .downloading, .waitingForUser].contains(task.status) else { return }
        jobs[taskID]?.cancel()
        update(taskID) { task in
            task.status = .paused
            task.errorMessage = nil
            task.bytesPerSecond = 0
            if var results = task.resourceResults {
                for key in results.keys {
                    results[key]?.speed = 0
                    if results[key]?.state == .downloading { results[key]?.state = .queued }
                }
                task.resourceResults = results
            }
        }
        if selectionState?.taskID == taskID { selectionState = nil }
        schedule()
        if feedback { AppFeedback.play(.deactivation) }
    }

    func retry(taskID: UUID, feedback: Bool = true) {
        guard !deletingTaskIDs.contains(taskID), let task = task(for: taskID),
              [.paused, .cancelled, .failed, .partial].contains(task.status) else { return }
        update(taskID) { task in
            if task.mediaCount > 0 && task.resolvedNote?.media.isEmpty == true {
                task.resolvedNote = nil
            }
            task.status = .queued
            task.failedCount = 0
            task.errorMessage = nil
            task.bytesPerSecond = 0
        }
        schedule()
        if feedback { AppFeedback.play(.confirmation) }
    }

    func retryTaskWithBrowserPayload(_ payload: BrowserNotePayload, taskID: UUID) {
        guard !deletingTaskIDs.contains(taskID), let existing = task(for: taskID) else { return }
        if jobs[taskID] != nil {
            jobs[taskID]?.cancel()
        }
        let policy = existing.policy ?? settings.policy
        let naming = namingContext(for: existing, policy: policy)
        guard let note = try? downloader.resolveNote(
            data: payload.note,
            noteID: payload.noteID,
            canonicalURL: payload.pageURL,
            comments: payload.comments,
            naming: naming
        ) else {
            alertMessage = L10n.text("error.parsing")
            return
        }
        update(taskID) { record in
            record.resolvedNote = note
            record.normalizedURL = payload.pageURL.absoluteString
            record.title = note.title
            record.noteText = note.body
            record.noteType = inferNoteType(note.media)
            record.mediaCount = note.media.count
            record.noteKey = StoredNote.key(noteID: note.noteID, url: payload.pageURL.absoluteString)
            if var results = record.resourceResults {
                for (key, value) in results where value.state == .failed {
                    var entry = value
                    entry.state = .queued
                    entry.error = nil
                    entry.received = 0
                    entry.expected = 0
                    entry.speed = 0
                    if entry.photos?.state == .failed { entry.photos = DestinationResult() }
                    if entry.files?.state == .failed { entry.files = DestinationResult() }
                    results[key] = entry
                }
                record.resourceResults = results
            }
            record.status = .queued
            record.failedCount = 0
            record.errorMessage = nil
            record.bytesPerSecond = 0
        }
        syncNote(for: taskID)
        schedule()
        AppFeedback.play(.confirmation)
    }

    func deleteTask(taskID: UUID, deletePhotos: Bool) async {
        deletingTaskIDs.insert(taskID)
        defer { deletingTaskIDs.remove(taskID) }
        stop(taskID: taskID, feedback: false)
        await jobs[taskID]?.value
        componentProgress[taskID] = nil
        guard let task = task(for: taskID) else { return }
        if deletePhotos {
            let ownNoteKey = task.noteKey ?? storedNote(from: task)?.id
            let protectedPhotoIDs = protectedReferences(
                excludingNotes: ownNoteKey.map { [$0] } ?? [],
                excludingTasks: [taskID]
            ).photoIDs
            let identifiers = task.mediaAssets.map(\.localIdentifier)
                .filter { !$0.hasPrefix("file:") && !protectedPhotoIDs.contains($0) }
            if !identifiers.isEmpty {
                do { try await photoLibrary.deleteAssets(localIdentifiers: identifiers) }
                catch {
                    if !isPhotosCancellation(error) { alertMessage = error.localizedDescription }
                    return
                }
                MediaThumbnailCache.shared.remove(identifiers: identifiers)
                MediaPreviewImages.shared.remove(identifiers: identifiers)
                removeMediaReferences(Set(identifiers))
            }
        }
        // The note survives deleting a task: only the work record is removed.
        syncNote(for: taskID, refreshContent: false)
        for path in (task.stagedFiles ?? [:]).values {
            try? FileManager.default.removeItem(atPath: path)
        }
        tasks.removeAll { $0.id == taskID }
        if focusedTask?.id == taskID {
            focusedTask = nil
        }
        let keepKeys = tasks.filter { $0.status == .queued || $0.status == .downloading }
            .reduce(into: Set<String>()) { $0.formUnion(expectedBackgroundTransferKeys(for: $1)) }
        BackgroundTransfers.shared.cancelUnattachedTransfers(preservingKeys: keepKeys, clearCache: true)
        if await persistNotes().value { AppFeedback.play(.success) }
    }

    func clearHistory() {
        let ids = Set(tasks.map(\.id))
        guard !ids.isEmpty else { return }
        deletingTaskIDs.formUnion(ids)
        for id in ids { stop(taskID: id, feedback: false) }
        Task {
            defer { deletingTaskIDs.subtract(ids) }
            for id in ids { await jobs[id]?.value }
            for id in ids { syncNote(for: id, refreshContent: false) }
            for task in tasks where ids.contains(task.id) {
                for path in task.stagedFiles?.values ?? Dictionary<String, String>().values {
                    try? FileManager.default.removeItem(atPath: path)
                }
            }
            tasks.removeAll { ids.contains($0.id) }
            if let focused = focusedTask, ids.contains(focused.id) {
                focusedTask = nil
            }
            BackgroundTransfers.shared.cancelUnattachedTransfers(clearCache: true)
            let saved = persistNotes()
            if await saved.value { AppFeedback.play(.success) }
        }
    }

    func clearPendingTransferCaches() async {
        await waitUntilLoaded()
        let activeStatuses: Set<TaskStatus> = [.queued, .downloading, .waitingForUser]
        let activeTasks = tasks.filter { activeStatuses.contains($0.status) || jobs[$0.id] != nil }
        let activeStagedPaths = Set(
            activeTasks.flatMap { ($0.stagedFiles ?? [:]).values }.map(ArchiveGrant.normalizedPath)
        )
        let activeTransferKeys = activeTasks.reduce(into: Set<String>()) {
            $0.formUnion(expectedBackgroundTransferKeys(for: $1))
        }
        await Self.removeUnreferencedTransferFiles(keepingPaths: activeStagedPaths)
        await BackgroundTransfers.shared.cancelUnattachedTransfersAndWait(
            preservingKeys: activeTransferKeys,
            clearCache: true
        )
        var changed = false
        for index in tasks.indices {
            guard var staged = tasks[index].stagedFiles, !staged.isEmpty else { continue }
            let beforeCount = staged.count
            staged = staged.filter { FileManager.default.fileExists(atPath: $0.value) }
            if staged.count != beforeCount {
                tasks[index].stagedFiles = staged.isEmpty ? nil : staged
                changed = true
            }
        }
        if changed {
            _ = await persist().value
        }
    }

    private func scheduleStartupOrphanCleanup() {
        let retainedTasks = tasks.filter { $0.status != .completed && $0.status != .cancelled }
        let retainedStagedPaths = Set(
            retainedTasks.flatMap { ($0.stagedFiles ?? [:]).values }.map(ArchiveGrant.normalizedPath)
        )
        let retainedKeys = retainedTasks.reduce(into: Set<String>()) {
            $0.formUnion(expectedBackgroundTransferKeys(for: $1))
        }
        Task(priority: .utility) {
            await Self.removeUnreferencedTransferFiles(keepingPaths: retainedStagedPaths)
            BackgroundTransfers.shared.cancelUnattachedTransfers(preservingKeys: retainedKeys, clearCache: true)
        }
    }

    private static func removeUnreferencedTransferFiles(keepingPaths: Set<String>) async {
        await Task.detached(priority: .utility) {
            let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Transfers", isDirectory: true)
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { return }
            for file in files {
                let normalized = ArchiveGrant.normalizedPath(file.path)
                if !keepingPaths.contains(normalized) {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }.value
    }

    /// Called after Photos or Files deletion. Both task rows and stored notes
    /// must forget deleted assets (including partial component deletions),
    /// otherwise the feed would render a dead identifier.
    func removeMediaReferences(_ identifiers: Set<String>) {
        guard !identifiers.isEmpty else { return }
        let deletedPhotoIDs = Set(identifiers.filter { !$0.hasPrefix("file:") && !$0.isEmpty })
        let deletedPaths = Set(
            identifiers
                .filter { $0.hasPrefix("file:") }
                .flatMap { ArchiveAccess.paths(in: $0) }
                .map(BackupService.canonicalArchivePath)
        )
        func remaining(_ assets: [MediaAssetRecord]) -> [MediaAssetRecord] {
            assets.compactMap { asset in
                var asset = asset
                let originalPaths = asset.archivePaths
                let survivingPaths = originalPaths.filter {
                    !deletedPaths.contains(BackupService.canonicalArchivePath($0))
                }
                if asset.localIdentifier.hasPrefix("file:") {
                    if identifiers.contains(asset.localIdentifier) || survivingPaths.isEmpty {
                        return nil
                    }
                    if survivingPaths.count != originalPaths.count {
                        asset.filesPaths = survivingPaths
                        asset.localIdentifier = "file:" + survivingPaths.joined(separator: "\n")
                        if let reused = asset.reusedFilesPaths {
                            let remainingReused = reused.filter { !deletedPaths.contains(BackupService.canonicalArchivePath($0)) }
                            asset.reusedFilesPaths = remainingReused.isEmpty ? nil : remainingReused
                        }
                    }
                    return asset
                }
                if let existingFiles = asset.filesPaths, !existingFiles.isEmpty {
                    let remainingFiles = existingFiles.filter { !deletedPaths.contains(BackupService.canonicalArchivePath($0)) }
                    asset.filesPaths = remainingFiles.isEmpty ? nil : remainingFiles
                    if let reused = asset.reusedFilesPaths {
                        let remainingReused = reused.filter { !deletedPaths.contains(BackupService.canonicalArchivePath($0)) }
                        asset.reusedFilesPaths = remainingReused.isEmpty ? nil : remainingReused
                    }
                }
                if deletedPhotoIDs.contains(asset.localIdentifier) {
                    guard let remainingFiles = asset.filesPaths, !remainingFiles.isEmpty else { return nil }
                    // The Photos copy is gone, but its archived original survives.
                    asset.localIdentifier = "file:" + remainingFiles.joined(separator: "\n")
                }
                return asset
            }
        }
        for index in tasks.indices {
            tasks[index].mediaAssets = remaining(tasks[index].mediaAssets)
            tasks[index].archiveTextPaths?.removeAll { deletedPaths.contains(ArchiveGrant.normalizedPath($0)) }
            tasks[index].reusedArchiveTextPaths?.removeAll { deletedPaths.contains(ArchiveGrant.normalizedPath($0)) }
            if tasks[index].reusedArchiveTextPaths?.isEmpty == true { tasks[index].reusedArchiveTextPaths = nil }
        }
        var notesChanged = false
        for index in notes.indices {
            let before = notes[index]
            notes[index].mediaAssets = remaining(notes[index].mediaAssets)
            notes[index].archiveTextPaths.removeAll { deletedPaths.contains(ArchiveGrant.normalizedPath($0)) }
            notes[index].reusedArchiveTextPaths?.removeAll { deletedPaths.contains(ArchiveGrant.normalizedPath($0)) }
            if notes[index].reusedArchiveTextPaths?.isEmpty == true { notes[index].reusedArchiveTextPaths = nil }
            if notes[index] != before { notesChanged = true }
        }
        if notesChanged { bumpLibraryRevision() }
        persistNotes()
    }

    func updateSelection(id: UUID, selected: Bool) {
        guard var state = selectionState, let index = state.items.firstIndex(where: { $0.id == id }),
              state.items[index].isSelected != selected else { return }
        state.items[index].isSelected = selected
        selectionState = state
        update(state.taskID) { $0.draftSelectionIDs = state.items.filter(\.isSelected).map { $0.remote.stableID } }
        AppFeedback.play(.selection)
    }

    func selectAll(_ selected: Bool) {
        guard var state = selectionState, state.items.contains(where: { $0.isSelected != selected }) else { return }
        for index in state.items.indices { state.items[index].isSelected = selected }
        selectionState = state
        update(state.taskID) { $0.draftSelectionIDs = state.items.filter(\.isSelected).map { $0.remote.stableID } }
        AppFeedback.play(.selection)
    }

    func showSelection(taskID: UUID) {
        guard let task = task(for: taskID), let allMedia = task.resolvedNote?.media else { return }
        let policy = task.policy ?? settings.policy
        let filtered = allMedia.filter { policy.includes($0) }
        let media = filtered.isEmpty ? allMedia : filtered
        guard !media.isEmpty else { return }
        selectionState = SelectiveDownloadState(taskID: taskID, phase: .ready, items: media.map {
            SelectiveMediaItem(id: $0.id, remote: $0, cachedURL: $0.previewURL ?? $0.url, isSelected: task.draftSelectionIDs?.contains($0.stableID) ?? true)
        })
    }

    private func showNextWaitingSelection() {
        guard selectionState == nil,
              let next = tasks.reversed().first(where: { $0.status == .waitingForUser }) else { return }
        showSelection(taskID: next.id)
    }

    func suspendSelection(taskID: UUID) {
        if selectionState?.taskID == taskID {
            selectionState = nil
        }
        schedule()
        AppFeedback.play(.navigation)
    }

    func cancelSelection() {
        guard let state = selectionState else { return }
        selectionState = nil
        update(state.taskID) { $0.status = .cancelled }
        schedule()
        showNextWaitingSelection()
        AppFeedback.play(.deactivation)
    }

    func saveSelection() {
        guard let state = selectionState, state.phase == .ready else { return }
        let ids = state.items.filter(\.isSelected).map { $0.remote.stableID }
        guard !ids.isEmpty else { alertMessage = L10n.text("error.selection_empty"); return }
        update(state.taskID) { task in
            task.selectedMediaIDs = ids
            // Freeze the chosen slot set: a later re-parse must not widen it.
            task.submittedMediaIDs = ids
            task.status = .queued
        }
        selectionState = nil
        schedule()
        showNextWaitingSelection()
        AppFeedback.play(.confirmation)
    }

    // MARK: - Batch actions

    /// Batch operations act on a whole group at once. They reuse the single-task
    /// paths so pause/cancel/retry keep their distinct meanings.
    func pauseAll() {
        let items = tasks.filter { $0.status == .downloading || $0.status == .queued }
        for task in items { stop(taskID: task.id, feedback: false) }
        if !items.isEmpty { AppFeedback.play(.deactivation) }
    }

    func resumeAll() {
        let items = tasks.filter { [.paused, .cancelled, .failed, .partial].contains($0.status) && jobs[$0.id] == nil }
        for task in items { retry(taskID: task.id, feedback: false) }
        if !items.isEmpty { AppFeedback.play(.confirmation) }
    }

    func retryAllFailed() {
        let items = tasks.filter { ($0.status == .failed || $0.status == .partial) && jobs[$0.id] == nil }
        for task in items { retry(taskID: task.id, feedback: false) }
        if !items.isEmpty { AppFeedback.play(.confirmation) }
    }

    /// Removing history removes only the work records. Notes, their media and
    /// their archive paths live in the note store and stay in the library.
    func removeFinished() {
        let finished = tasks.filter { $0.status == .completed || $0.status == .cancelled }
        guard !finished.isEmpty else { return }
        for task in finished { syncNote(for: task.id, refreshContent: false) }
        let ids = Set(finished.map(\.id))
        for task in finished {
            for path in task.stagedFiles?.values ?? Dictionary<String, String>().values {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
        tasks.removeAll { ids.contains($0.id) }
        if let focused = focusedTask, ids.contains(focused.id) {
            focusedTask = nil
        }
        let saved = persist()
        Task { if await saved.value { AppFeedback.play(.success) } }
    }

    /// Retrying only the failed slots keeps already saved media untouched: the
    /// completed identity set survives and every failed slot returns to queued.
    /// Existing `resolvedNote` is preserved so staged files or browser-captured
    /// payloads retry immediately without unnecessary network re-resolves; if
    /// CDN URLs have expired, `run(taskID:)` re-resolves automatically.
    func retryFailedResources(taskID: UUID) {
        guard jobs[taskID] == nil, let task = task(for: taskID) else { return }
        let failedKeys = (task.resourceResults ?? [:]).filter { $0.value.state == .failed }.map(\.key)
        guard !failedKeys.isEmpty else { retry(taskID: taskID); return }
        update(taskID) { record in
            var results = record.resourceResults ?? [:]
            for key in failedKeys {
                var entry = results[key] ?? ResourceResult()
                entry.state = .queued
                entry.error = nil
                entry.received = 0
                entry.expected = 0
                entry.speed = 0
                // Keep the Photos half when only the Files half failed: the
                // destination states decide what the next pass must do.
                if entry.photos?.state == .failed { entry.photos = DestinationResult() }
                if entry.files?.state == .failed { entry.files = DestinationResult() }
                results[key] = entry
            }
            record.resourceResults = results
            if record.mediaCount > 0 && record.resolvedNote?.media.isEmpty == true {
                record.resolvedNote = nil
            }
            record.status = .queued
            record.failedCount = 0
            record.errorMessage = nil
        }
        schedule()
        AppFeedback.play(.confirmation)
    }

    // MARK: - Backup

    /// Restore shares the ordered writer with downloads. Each store publishes
    /// only after its save succeeds; preferences apply after both stores. If the
    /// second store fails, the caller gets an explicit, retryable partial result.
    func applyBackup(_ document: BackupDocument) async throws -> BackupImportSummary {
        await waitUntilLoaded()
        flushPendingPersist()
        let previous = writes
        let restore = Task { @MainActor in
            _ = await previous?.value
            return try await self.restoreBackup(document)
        }
        writes = Task { (try? await restore.value) != nil }
        let outcome: (summary: BackupImportSummary, idRemap: [String: String])
        do {
            outcome = try await restore.value
            // A download or author repair may have advanced while either save was
            // suspended. Flush the reconciled state before declaring completion.
            guard await persist().value else {
                throw BackupError.partialImport(alertMessage ?? L10n.text("backup.error.finalize"))
            }
        } catch {
            // Sweep any freshly extracted ZIP files that were not adopted by live notes.
            if !document.verifiedRestoredPaths.isEmpty {
                let referenced = Set(notes.flatMap(\.mediaAssets).flatMap(\.archivePaths).map(BackupService.canonicalArchivePath))
                BackupService.cleanupOrphanRestoredFiles(document.verifiedRestoredPaths, keeping: referenced)
            }
            throw error
        }
        // Sweep any extracted files belonging to notes that were skipped (e.g. active downloads).
        if !document.verifiedRestoredPaths.isEmpty {
            let referenced = Set(notes.flatMap(\.mediaAssets).flatMap(\.archivePaths).map(BackupService.canonicalArchivePath))
            BackupService.cleanupOrphanRestoredFiles(document.verifiedRestoredPaths, keeping: referenced)
        }
        applyLibraryBackupPreferences(document, idRemap: outcome.idRemap)
        await BackupService.shared.restoreAvatars(document.avatars)
        return outcome.summary
    }

    private func restoreBackup(
        _ document: BackupDocument
    ) async throws -> (summary: BackupImportSummary, idRemap: [String: String]) {
        guard document.version <= BackupDocument.currentVersion else {
            throw BackupError.unsupportedVersion(document.version)
        }
        var summary = BackupImportSummary()
        var idRemap: [String: String] = [:]
        let originalTasks = tasks
        let originalNotes = notes
        var restoredTasks = tasks
        var restoredNotes = notes
        let activeNoteIDs = Set(tasks.filter {
            jobs[$0.id] != nil || pendingAdmissions.contains($0.id) || [.queued, .downloading, .waitingForUser].contains($0.status)
        }.compactMap { $0.noteKey ?? storedNote(from: $0)?.id }.map(BackupEntry.portableNoteKey))

        for value in document.notes {
            let incoming = BackupEntry.sanitizedNoteForImport(value, verifiedRestoredPaths: document.verifiedRestoredPaths)
            let incomingPortableKey = BackupEntry.portableNoteKey(incoming.id)
            guard !activeNoteIDs.contains(incomingPortableKey) else {
                summary.notesSkipped += 1
                continue
            }
            // A portable file cannot grant access to local paths. Existing local
            // grants and archive paths survive the merge independently.
            let matchedIndex = Self.matchingNoteIndex(for: incoming, in: restoredNotes)
                ?? restoredNotes.firstIndex(where: { BackupEntry.portableNoteKey($0.id) == incoming.id })
            if let index = matchedIndex {
                let existingPortableKey = BackupEntry.portableNoteKey(restoredNotes[index].id)
                guard !activeNoteIDs.contains(existingPortableKey) else {
                    summary.notesSkipped += 1
                    continue
                }
                var merged = restoredNotes[index]
                let previousID = merged.id
                if merged.id.hasPrefix("url:"), incoming.id.hasPrefix("note:") {
                    merged.id = incoming.id
                }
                if merged.noteID == nil, let incomingNoteID = NoteMediaReconciler.effectiveNoteID(of: incoming) {
                    merged.noteID = incomingNoteID
                }
                if document.isLegacyArchiveMetadata {
                    // Legacy media ZIPs infer titles/authors from truncated folder names:
                    // only backfill empty fields so richer existing metadata survives.
                    if merged.title.isEmpty && !incoming.title.isEmpty { merged.title = incoming.title }
                    if merged.body.isEmpty && !incoming.body.isEmpty { merged.body = incoming.body }
                    merged.metadata = Self.mergeMetadata(incoming.metadata, merged.metadata)
                } else {
                    if !incoming.title.isEmpty { merged.title = incoming.title }
                    if !incoming.body.isEmpty { merged.body = incoming.body }
                    merged.metadata = Self.mergeMetadata(merged.metadata, incoming.metadata)
                }
                merged.mediaAssets = Self.mergeAssets(merged.mediaAssets, incoming.mediaAssets.filter { $0.localIdentifier != "file:" })
                merged.sourceLink = Self.mergeSourceLink(merged.sourceLink, incoming.sourceLink)
                merged.updatedAt = Date()
                restoredNotes[index] = merged
                if merged.id != previousID {
                    idRemap[previousID] = merged.id
                }
                if incomingPortableKey != merged.id {
                    idRemap[incomingPortableKey] = merged.id
                }
                summary.notesMerged += 1
            } else {
                restoredNotes.insert(incoming, at: 0)
                summary.notesAdded += 1
            }
        }

        for value in document.tasks {
            let entry = BackupEntry.make(from: value.record)
            let identity = BackupEntry.identity(of: entry.record)
            if let index = restoredTasks.firstIndex(where: { BackupEntry.identity(of: $0) == identity }) {
                let local = restoredTasks[index]
                if jobs[local.id] != nil || pendingAdmissions.contains(local.id) || [.downloading, .queued, .waitingForUser].contains(local.status) {
                    summary.tasksSkipped += 1
                    continue
                }
                // Keep local progress, originals, destination grants and retry
                // state; the backup refreshes the durable text and metadata.
                var merged = local
                if !entry.record.title.isEmpty { merged.title = entry.record.title }
                if !entry.record.noteText.isEmpty { merged.noteText = entry.record.noteText }
                if let incoming = entry.record.resolvedNote {
                    let current = merged.resolvedNote ?? incoming
                    merged.resolvedNote = ResolvedNote(noteID: current.noteID, canonicalURL: current.canonicalURL,
                        title: merged.title, body: merged.noteText,
                        metadata: Self.mergeMetadata(current.metadata, incoming.metadata), media: current.media)
                }
                merged.updatedAt = Date()
                merged.historyHidden = nil
                merged.libraryHidden = nil
                restoredTasks[index] = merged
                summary.tasksMerged += 1
            } else {
                var record = entry.record
                record.id = UUID()
                record.updatedAt = Date()
                record.historyHidden = nil
                record.libraryHidden = nil
                restoredTasks.insert(record, at: 0)
                summary.tasksAdded += 1
            }
        }

        let resolvedRemap = Self.resolveTransitiveIDRemap(idRemap)
        let importedNoteIDs = Set(document.notes.map { BackupEntry.portableNoteKey($0.id) })
        let importedTaskIDs = Set(document.tasks.map { BackupEntry.identity(of: $0.record) })
        for index in restoredTasks.indices {
            if let key = restoredTasks[index].noteKey, let remapped = resolvedRemap[key], remapped != key {
                restoredTasks[index].noteKey = remapped
            }
            let task = restoredTasks[index]
            guard let projected = storedNote(from: task), !activeNoteIDs.contains(BackupEntry.portableNoteKey(projected.id)) else { continue }
            let projectedPortable = BackupEntry.portableNoteKey(projected.id)
            let matchedNoteIndex = Self.matchingNoteIndex(for: projected, in: restoredNotes)
                ?? restoredNotes.firstIndex(where: { BackupEntry.portableNoteKey($0.id) == projectedPortable })
            if importedNoteIDs.contains(projectedPortable) || resolvedRemap[projectedPortable] != nil,
               let noteIndex = matchedNoteIndex {
                let note = restoredNotes[noteIndex]
                // Later history cleanup must not project an older task body back
                // over a note that was just restored.
                restoredTasks[index].title = note.title
                restoredTasks[index].noteText = note.body
                restoredTasks[index].noteKey = note.id
                if let resolved = task.resolvedNote {
                    restoredTasks[index].resolvedNote = ResolvedNote(noteID: resolved.noteID, canonicalURL: resolved.canonicalURL,
                        title: note.title, body: note.body, metadata: note.metadata, media: resolved.media)
                }
            } else if importedTaskIDs.contains(BackupEntry.identity(of: task)) {
                // Version 1 backups carry their note inside the task record.
                if let noteIndex = matchedNoteIndex {
                    var note = restoredNotes[noteIndex]
                    if !projected.title.isEmpty { note.title = projected.title }
                    if !projected.body.isEmpty { note.body = projected.body }
                    note.metadata = Self.mergeMetadata(note.metadata, projected.metadata)
                    note.mediaAssets = Self.mergeAssets(note.mediaAssets, projected.mediaAssets)
                    note.sourceLink = Self.mergeSourceLink(note.sourceLink, projected.sourceLink)
                    restoredNotes[noteIndex] = note
                } else { restoredNotes.insert(projected, at: 0) }
            }
        }

        let savedNotes = restoredNotes != originalNotes
        if savedNotes {
            try await noteStore.save(restoredNotes)
            notes = Self.reconcileRestore(original: originalNotes, restored: restoredNotes, current: notes, remappedIDs: resolvedRemap)
            noteRevision += 1
            if notes == restoredNotes { savedNoteRevision = noteRevision }
            bumpLibraryRevision()
            ArchiveAccess.shared.register(notes.flatMap { $0.archiveGrants ?? [] })
        }
        do {
            if restoredTasks != originalTasks { try await store.save(restoredTasks) }
        } catch {
            if savedNotes { throw BackupError.partialImport(error.localizedDescription) }
            throw error
        }
        tasks = Self.reconcileRestore(original: originalTasks, restored: restoredTasks, current: tasks)
        return (summary, resolvedRemap)
    }

    // Apply preferences only after both durable stores accepted the restore.
    private func applyLibraryBackupPreferences(_ document: BackupDocument, idRemap: [String: String]) {
        if !idRemap.isEmpty {
            remapLibraryNoteIDs(idRemap)
        }
        let localIDs = Dictionary(notes.map { (BackupEntry.portableNoteKey($0.id), $0.id) }, uniquingKeysWith: { first, _ in first })
        func localID(_ id: String) -> String {
            let portable = BackupEntry.portableNoteKey(id)
            if let mapped = idRemap[portable] ?? idRemap[id] { return mapped }
            return localIDs[portable] ?? portable
        }
        for collection in document.collections {
            let members = Set(collection.noteIDs.map(localID))
            if let index = collections.firstIndex(where: { $0.id == collection.id }) {
                collections[index].noteIDs.formUnion(members)
            } else {
                var mapped = collection
                mapped.noteIDs = members
                collections.append(mapped)
            }
        }
        let importedLikes = document.likedNotes.map(localID)
        let importedBookmarks = document.bookmarkedNotes.map(localID)
        likedNotes.formUnion(importedLikes)
        // Unified favorites: fold legacy bookmarks into likedNotes while keeping
        // bookmarkedNotes populated for backward compatibility.
        likedNotes.formUnion(importedBookmarks)
        bookmarkedNotes.formUnion(importedBookmarks)
        for (key, value) in document.authorRemarks { authorRemarks[key] = value }

        if let importedHidden = document.hiddenMediaIDs {
            let valid = importedHidden.filter { !$0.isEmpty && !$0.hasPrefix("file:") }
            if !valid.isEmpty {
                hiddenMediaIDs.formUnion(valid)
                settings.defaults.set(Array(hiddenMediaIDs).sorted(), forKey: "library.hidden_media_ids")
            }
        }
        if let sortRaw = document.sortOrder, NoteSortOrder(rawValue: sortRaw) != nil {
            settings.defaults.set(sortRaw, forKey: "library.sortOrder")
        }

        if let settings = document.settings {
            applyBackupSettings(settings)
        }
        bumpLibraryRevision()
        persistLibraryPreferences()
    }

    /// Changes made while disk I/O suspends win over the older restore snapshot.
    /// Newly created and deleted items also keep their current state.
    private static func reconcileRestore<Item: Identifiable & Equatable>(
        original: [Item],
        restored: [Item],
        current: [Item],
        remappedIDs: [Item.ID: Item.ID] = [:]
    ) -> [Item] {
        let before = Dictionary(original.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let after = Dictionary(restored.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let present = Set(current.map(\.id))
        let additions = restored.filter { before[$0.id] == nil && !present.contains($0.id) }
        let kept = current.compactMap { item -> Item? in
            if before[item.id] == item {
                if let replacementID = remappedIDs[item.id], after[replacementID] != nil {
                    return nil
                }
                return after[item.id] ?? item
            }
            return item
        }
        return additions + kept
    }

    private static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func storedAuthorKey(for note: StoredNote) -> String? {
        if let uid = nonEmptyTrimmed(note.metadata.userId) { return uid }
        guard let name = nonEmptyTrimmed(note.metadata.userName),
              name != L10n.text("feed.author.unknown"),
              name != L10n.text("feed.author.saved") else { return nil }
        return name
    }

    private static func preferredString(_ incoming: String?, fallback local: String?) -> String? {
        if let value = incoming, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return value
        }
        if let value = local, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return value
        }
        return nil
    }

    private static func mergeMetadata(_ local: NoteMetadata, _ incoming: NoteMetadata) -> NoteMetadata {
        var result = local
        result.userName = preferredString(incoming.userName, fallback: local.userName)
        result.userId = preferredString(incoming.userId, fallback: local.userId)
        result.title = preferredString(incoming.title, fallback: local.title)
        result.publishTime = preferredString(incoming.publishTime, fallback: local.publishTime)
        result.redId = preferredString(incoming.redId, fallback: local.redId)
        result.avatarURL = incoming.avatarURL ?? local.avatarURL
        result.topics = (incoming.topics?.isEmpty == false ? incoming.topics : local.topics)
        result.publishedAt = incoming.publishedAt ?? local.publishedAt
        result.profileURL = incoming.profileURL ?? local.profileURL
        return result
    }

    private func applyBackupSettings(_ backup: BackupSettings) {
        var policy = backup.policy
        // Capabilities and credentials never come from a file.
        policy.filesBookmark = settings.policy.filesBookmark
        policy.proxy = settings.policy.proxy
        policy.namingEnabled = backup.namingEnabled
        policy.namingTemplate = backup.namingTemplate
        policy.namingTimezone = backup.namingTimeZone
        settings.policy = policy
        settings.livePhotoMode = backup.livePhotoMode
        settings.selectiveDownload = backup.selectiveDownload
        settings.notifications = backup.notifications
        settings.debugNotifications = backup.debugNotifications
        settings.haptics = backup.haptics
        if ["system", "light", "dark"].contains(backup.appearance) {
            settings.appearance = backup.appearance
        }
        settings.keepScreenAwake = backup.keepScreenAwake
        settings.clipboardSuggestions = backup.clipboardSuggestions
        settings.defaults.set(backup.namingEnabled, forKey: NamingPreferences.enableKey)
        settings.defaults.set(backup.namingTemplate, forKey: NamingPreferences.templateKey)
        settings.defaults.set(backup.namingTimeZone, forKey: NamingPreferences.timezoneKey)
    }

    private func schedule() {
        guard isLoaded, jobs.isEmpty,
              let task = tasks.reversed().first(where: {
                  $0.status == .queued && !pendingAdmissions.contains($0.id) && !deletingTaskIDs.contains($0.id)
              }) else { return }
        let id = task.id
        let drainToken = injectedSession == nil ? BackgroundTransfers.shared.beginBackgroundDrain() : nil
        jobs[id] = Task { [weak self] in
            defer {
                if let drainToken {
                    BackgroundTransfers.shared.endBackgroundDrain(drainToken)
                }
            }
            guard let self else { return }
            await self.run(taskID: id)
            self.componentProgress[id] = nil
            await self.flushPersistence()
            self.jobs[id] = nil
            self.schedule()
        }
    }

    /// A downloader bound to one task's snapshot. Editing timeout, retries,
    /// proxy or session reuse takes effect for the next task instead of waiting
    /// for an app restart.
    /// Naming snapshot: the policy the task was submitted with, plus the instant
    /// it was submitted. A retry therefore reproduces the same file names.
    private func namingContext(for task: DownloadTaskRecord, policy: DownloadPolicy) -> XHSDownloader.NamingContext {
        let preferences = NamingPreferences(
            enabled: policy.namingEnabled,
            template: policy.namingTemplate,
            timeZone: TimeZone(identifier: policy.namingTimezone) ?? .current)
        return XHSDownloader.NamingContext(preferences: preferences,
                                           downloadInstant: task.downloadInstant ?? task.createdAt)
    }

    private func downloader(for task: DownloadTaskRecord) -> XHSDownloader {
        guard let policy = task.policy else { return downloader }
        // Reuse the injected session when there is one: a per-task policy change
        // must not replace the transport a test or preview supplied.
        return XHSDownloader(session: injectedSession, policy: policy, pacer: pacer)
    }

    private func run(taskID: UUID) async {
        guard task(for: taskID) != nil else { return }
        if injectedSession == nil {
            await WebSession.shared.ensureSynchronized()
        }
        guard !Task.isCancelled, !deletingTaskIDs.contains(taskID),
              let task = task(for: taskID),
              task.status == .queued || task.status == .downloading else { return }
        let taskDownloader = downloader(for: task)
        update(taskID) { record in
            record.status = .downloading
            record.errorMessage = nil
            record.phase = TaskPhase.resolving.rawValue
        }
        do {
            let note: ResolvedNote
            let usedExistingNote: Bool
            let hasUsableResolvedNote = task.resolvedNote != nil
                && !(task.mediaCount > 0 && task.resolvedNote?.media.isEmpty == true)
            if hasUsableResolvedNote, let resolved = task.resolvedNote {
                note = resolved
                usedExistingNote = true
            } else {
                note = try await taskDownloader.resolveNote(from: task.normalizedURL,
                                                            naming: namingContext(for: task, policy: task.policy ?? settings.policy))
                usedExistingNote = false
            }
            try Task.checkCancellation()
            update(taskID) { record in
                record.resolvedNote = note
                record.mediaCount = note.media.count
                record.noteType = inferNoteType(note.media)
                record.noteText = note.body
                record.title = note.title
                record.noteKey = StoredNote.key(noteID: note.noteID, url: record.normalizedURL)
            }
            syncNote(for: taskID)
            if let avatarURL = note.metadata.avatarURL {
                Task { _ = await AuthorAvatarStore.shared.imageData(for: avatarURL) }
            }
            // The snapshot was written at submit time; older records fall back
            // once and then keep it, so a resumed task never picks up new settings.
            let policy = task.policy ?? settings.policy
            if task.policy == nil { update(taskID) { $0.policy = policy } }

            // "Note only" never touches media, so it must not request photo
            // library access or open a media transfer at all.
            if task.informationOnly == true {
                try await saveNoteOnly(note: note, taskID: taskID, policy: policy)
                return
            }

            let policyEligible = note.media.filter { policy.includes($0) }
            if (task.selectionRequired ?? settings.selectiveDownload) && task.selectedMediaIDs == nil {
                if policyEligible.isEmpty {
                    let filtered = !note.media.isEmpty
                    update(taskID) { record in
                        record.status = .completed
                        record.progress = 1
                        record.phase = TaskPhase.finished.rawValue
                        record.mediaCount = 0
                        record.bytesPerSecond = 0
                        record.errorMessage = L10n.text(filtered ? "error.no_media_filtered" : "error.no_media_selected")
                    }
                    return
                }
                update(taskID) {
                    $0.status = .waitingForUser
                    $0.phase = TaskPhase.waitingSelection.rawValue
                }
                if selectionState == nil { showSelection(taskID: taskID) }
                return
            }
            let selected = note.media.filter { media in
                if let explicit = task.selectedMediaIDs {
                    return explicit.contains(media.stableID)
                }
                return policy.includes(media)
            }
            let media = selected.map { $0.applying(policy, variantID: task.selectedVariants?[$0.stableID]) }
            update(taskID) { record in
                record.submittedMediaIDs = media.map(\.stableID)
                record.mediaCount = media.count
                var results = record.resourceResults ?? [:]
                for item in media where results[item.stableID] == nil {
                    results[item.stableID] = ResourceResult(state: .queued)
                }
                record.resourceResults = results
            }
            if media.isEmpty {
                let filtered = !note.media.isEmpty && task.selectedMediaIDs == nil
                update(taskID) { record in
                    record.status = .completed
                    record.progress = 1
                    record.phase = TaskPhase.finished.rawValue
                    record.bytesPerSecond = 0
                    record.errorMessage = L10n.text(filtered ? "error.no_media_filtered" : "error.no_media_selected")
                }
                return
            }
            update(taskID) { $0.phase = TaskPhase.transferring.rawValue }
            var finalMedia = media
            var outcome = try await downloadAndSave(
                finalMedia,
                taskID: taskID,
                taskDownloader: taskDownloader,
                allowDeferredCaptions: usedExistingNote
            )
            if usedExistingNote, outcome.hadDownloadFailure, outcome.failed > 0 {
                try Task.checkCancellation()
                let latestTask = self.task(for: taskID) ?? task
                if let refreshed = try? await taskDownloader.resolveNote(
                    from: latestTask.normalizedURL,
                    naming: namingContext(for: latestTask, policy: policy)
                ), !refreshed.media.isEmpty {
                    try Task.checkCancellation()
                    let refreshedSelected = refreshed.media.filter { item in
                        if let explicit = latestTask.selectedMediaIDs ?? latestTask.submittedMediaIDs {
                            return explicit.contains(item.stableID)
                        }
                        return policy.includes(item)
                    }
                    let refreshedMedia = refreshedSelected.map {
                        $0.applying(policy, variantID: latestTask.selectedVariants?[$0.stableID])
                    }
                    if !refreshedMedia.isEmpty {
                        update(taskID) { record in
                            record.resolvedNote = refreshed
                            record.mediaCount = refreshedMedia.count
                            if record.title.isEmpty { record.title = refreshed.title }
                            if record.noteText.isEmpty { record.noteText = refreshed.body }
                            var results = record.resourceResults ?? [:]
                            for item in refreshedMedia {
                                if results[item.stableID]?.state == .failed {
                                    var entry = results[item.stableID] ?? ResourceResult()
                                    entry.state = .queued
                                    entry.error = nil
                                    entry.received = 0
                                    entry.expected = 0
                                    entry.speed = 0
                                    results[item.stableID] = entry
                                } else if results[item.stableID] == nil {
                                    results[item.stableID] = ResourceResult(state: .queued)
                                }
                            }
                            record.resourceResults = results
                        }
                        syncNote(for: taskID)
                        finalMedia = refreshedMedia
                        outcome = try await downloadAndSave(
                            finalMedia,
                            taskID: taskID,
                            taskDownloader: taskDownloader,
                            allowDeferredCaptions: false
                        )
                    }
                }
                if !outcome.archivedCaptions,
                   (policy.destination == .files || policy.destination == .both),
                   policy.captionFormat != .none,
                   let latestNote = self.task(for: taskID)?.resolvedNote {
                    await archiveCaptionsIfPossible(note: latestNote, taskID: taskID, policy: policy)
                }
            }
            try Task.checkCancellation()
            finish(taskID: taskID, expected: finalMedia.count, saved: outcome.saved, failed: outcome.failed)
        } catch is CancellationError {
            // Pause/delete set the final state before cancellation. Persist any
            // media already saved before cancellation so the note never splits
            // from its Photos assets, and exit before retry launches a new job.
            if !deletingTaskIDs.contains(taskID), self.task(for: taskID)?.mediaAssets.isEmpty == false {
                syncNote(for: taskID, refreshContent: false)
            }
        } catch {
            guard self.task(for: taskID)?.status == .downloading else { return }
            update(taskID) { record in
                record.status = record.savedCount > 0 ? .partial : .failed
                record.errorMessage = error.localizedDescription
                record.failedCount = max(1, record.mediaCount - record.savedCount)
            }
            // Parsing already succeeded, so the text and author are worth keeping
            // even when the folder or the transfer failed. Without this a
            // Files-only task with an unusable folder left no note at all.
            syncNote(for: taskID)
            await postNotification(taskID: taskID, success: false)
        }
    }

    /// "Save note only" keeps the text, metadata and topics in the local
    /// library. It never downloads media, so it must not ask for photo
    /// permission; the optional caption file is the only thing written out.
    private func saveNoteOnly(note: ResolvedNote, taskID: UUID, policy: DownloadPolicy) async throws {
        update(taskID) { record in
            record.noteText = note.body
            record.title = note.title
            record.mediaCount = 0
            record.resourceResults = [:]
        }
        let wantsFiles = policy.destination == .files || policy.destination == .both
        if wantsFiles, policy.captionFormat != .none, policy.filesBookmark != nil {
            do {
                let directory = try await FileArchiver.shared.prepare(note: note, policy: policy)
                do {
                    let captions = try await FileArchiver.shared.archiveCaptions(note: note, in: directory, policy: policy)
                    await FileArchiver.shared.release(directory)
                    if !captions.written.isEmpty {
                        update(taskID) { record in
                            record.archiveTextPaths = captions.written
                            if !captions.reused.isEmpty {
                                record.reusedArchiveTextPaths = Array(Set((record.reusedArchiveTextPaths ?? []) + captions.reused)).sorted()
                            }
                        }
                    }
                } catch {
                    await FileArchiver.shared.release(directory)
                    throw error
                }
            } catch {
                // The note itself is already durable; a caption write failure is
                // surfaced without discarding the saved text.
                update(taskID) { $0.errorMessage = error.localizedDescription }
            }
        }
        try Task.checkCancellation()
        guard task(for: taskID)?.status == .downloading else { return }
        update(taskID) { record in
            record.status = .completed
            record.progress = 1
            record.savedCount = 0
            record.failedCount = 0
            record.bytesPerSecond = 0
            record.phase = nil
        }
        // "Save note only" must reach the library through the same path as any
        // other download; without this the task completes but no note appears.
        syncNote(for: taskID)
        await postNotification(taskID: taskID, success: true)
    }

    private func aggregateComponentProgress(taskID: UUID, parentKey: String) -> (received: Int64, expected: Int64, speed: Double) {
        let components = (componentProgress[taskID] ?? [:]).values.filter { $0.parentKey == parentKey }
        let received = components.reduce(Int64(0)) { $0 + $1.received }
        let expected = components.reduce(Int64(0)) { $0 + $1.expected }
        let speed = components.reduce(0.0) { $0 + $1.speed }
        return (received, expected, speed)
    }

    private func stagedFile(_ media: RemoteMedia, taskID: UUID, key: String,
                            progressKey: String? = nil, activeDownloader: XHSDownloader? = nil) async throws -> URL {
        let targetProgressKey = progressKey ?? key
        if let path = task(for: taskID)?.stagedFiles?[key], FileManager.default.fileExists(atPath: path) {
            let size = (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            if size > 0 {
                componentProgress[taskID, default: [:]][key] = (targetProgressKey, size, size, 0)
            }
            return URL(fileURLWithPath: path)
        }
        updateResource(taskID: taskID, key: targetProgressKey) { $0.state = .downloading }
        let downloaderToUse = activeDownloader ?? (task(for: taskID).map { downloader(for: $0) } ?? downloader)
        let file = try await downloaderToUse.download(media: media, sessionTimestamp: downloaderToUse.makeSessionTimestamp(),
            transferIdentity: taskID.uuidString + ":" + key) { [weak self] progress in
                guard let owner = self else { return }
                Task { @MainActor in
                    guard owner.task(for: taskID)?.status == .downloading else { return }
                    owner.componentProgress[taskID, default: [:]][key] = (
                        targetProgressKey, progress.received, progress.expected, progress.bytesPerSecond
                    )
                    let total = owner.aggregateComponentProgress(taskID: taskID, parentKey: targetProgressKey)
                    owner.updateResource(taskID: taskID, key: targetProgressKey, persist: .deferred) {
                        $0.received = total.received
                        $0.expected = total.expected
                        $0.speed = total.speed
                    }
                    // Sum across resources. Writing the last callback directly
                    // made the task total jump between concurrent files.
                    owner.update(taskID, persist: .deferred) { task in
                        guard task.status == .downloading else { return }
                        let values = (task.resourceResults ?? [:]).values
                        task.transferredBytes = values.reduce(Int64(0)) { $0 + $1.received }
                        let expected = values.reduce(Int64(0)) { $0 + $1.expected }
                        task.expectedBytes = expected > 0 ? expected : nil
                        task.bytesPerSecond = values.reduce(0) { $0 + $1.speed }
                    }
                }
            }
        let finalSize = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        let existing = componentProgress[taskID]?[key]
        componentProgress[taskID, default: [:]][key] = (
            targetProgressKey,
            max(existing?.received ?? 0, finalSize),
            max(existing?.expected ?? 0, finalSize),
            0
        )
        let settledTotal = aggregateComponentProgress(taskID: taskID, parentKey: targetProgressKey)
        updateResource(taskID: taskID, key: targetProgressKey, persist: .deferred) {
            $0.received = settledTotal.received
            $0.expected = settledTotal.expected
            $0.speed = settledTotal.speed
        }
        update(taskID) { task in
            if task.stagedFiles == nil { task.stagedFiles = [:] }
            task.stagedFiles?[key] = file.path
        }
        return file
    }

    /// Per-resource bookkeeping lives in the task record so the detail view can
    /// show every stable slot, including the ones that failed.
    private func updateResource(
        taskID: UUID,
        key: String,
        persist mode: PersistMode = .immediate,
        mutation: (inout ResourceResult) -> Void
    ) {
        update(taskID, persist: mode) { task in
            var results = task.resourceResults ?? [:]
            var entry = results[key] ?? ResourceResult()
            mutation(&entry)
            results[key] = entry
            task.resourceResults = results
        }
    }

    /// "Write publish time" is only meaningful with a real publish date. It sets
    /// the Photos creation date and the archived file's modification date, so a
    /// library sorted by date matches the note rather than the download.
    private func publishDate(for taskID: UUID) -> Date? {
        guard let policy = task(for: taskID)?.policy, policy.writePublishTime else { return nil }
        return task(for: taskID)?.resolvedNote?.metadata.publishedAt
    }

    private func recordAsset(file: URL, isVideo: Bool, key: String, taskID: UUID, paired: URL? = nil,
                             originalName: String? = nil, files: [String] = [],
                             reusedFiles: [String] = []) async throws {
        if task(for: taskID)?.mediaAssets.contains(where: { $0.sourceMediaID == key }) == true {
            if !files.isEmpty || !reusedFiles.isEmpty {
                update(taskID) { task in
                    guard let index = task.mediaAssets.firstIndex(where: { $0.sourceMediaID == key }) else { return }
                    if !files.isEmpty {
                        var merged = task.mediaAssets[index].filesPaths ?? []
                        for path in files where !merged.contains(path) { merged.append(path) }
                        task.mediaAssets[index].filesPaths = merged
                        if task.mediaAssets[index].localIdentifier.hasPrefix("file:") {
                            task.mediaAssets[index].localIdentifier = "file:" + merged.joined(separator: "\n")
                        }
                    }
                    if !reusedFiles.isEmpty {
                        var reused = Set(task.mediaAssets[index].reusedFilesPaths ?? [])
                        reused.formUnion(reusedFiles)
                        task.mediaAssets[index].reusedFilesPaths = Array(reused).sorted()
                    }
                }
                syncNote(for: taskID, refreshContent: false)
            }
            return
        }
        let metadata = await MediaFileMetadata.read(url: file, isVideo: isVideo)
        let stagedName = file.lastPathComponent
        let fileName = originalName ?? (UUID(uuidString: String(stagedName.prefix(36))) != nil && stagedName.dropFirst(36).first == "_"
            ? String(stagedName.dropFirst(37)) : stagedName)
        let identifier: String
        let creationDate = publishDate(for: taskID)
        if let paired {
            identifier = try await photoLibrary.saveLivePhoto(photoURL: file, pairedVideoURL: paired,
                                                              originalFilename: fileName, creationDate: creationDate)
        } else {
            identifier = try await photoLibrary.saveMedia(at: file, isVideo: isVideo,
                                                          originalFilename: fileName, creationDate: creationDate)
        }
        update(taskID) { task in
            var record = MediaAssetRecord(localIdentifier: identifier, fileName: fileName, isVideo: isVideo,
                pixelWidth: metadata.pixelWidth, pixelHeight: metadata.pixelHeight, byteCount: metadata.byteCount)
            record.sourceMediaID = key
            if paired != nil { record.isLive = true }
            if !files.isEmpty { record.filesPaths = files }
            if !reusedFiles.isEmpty { record.reusedFilesPaths = reusedFiles }
            task.mediaAssets.append(record)
        }
        syncNote(for: taskID, refreshContent: false)
    }

    /// Files-only saves have no Photos asset. The record keeps the archived
    /// path so the note feed, the detail view and deletion can still find it.
    private func recordArchivedAsset(paths: [String], reusedPaths: [String] = [],
                                     isVideo: Bool, isLive: Bool, key: String,
                                     taskID: UUID, fileName: String?) async throws {
        guard let first = paths.first else { return }
        if task(for: taskID)?.mediaAssets.contains(where: { $0.sourceMediaID == key }) == true {
            attachArchivedPaths(paths, reusedPaths: reusedPaths, key: key, taskID: taskID)
            return
        }
        let metadata = await MediaFileMetadata.read(url: URL(fileURLWithPath: first), isVideo: isVideo)
        let name = fileName ?? URL(fileURLWithPath: first).lastPathComponent
        // The identifier carries every component path so a Live Photo can play its
        // motion file instead of showing only the still.
        let identifier = "file:" + paths.joined(separator: "\n")
        update(taskID) { task in
            var record = MediaAssetRecord(localIdentifier: identifier, fileName: name, isVideo: isVideo,
                pixelWidth: metadata.pixelWidth, pixelHeight: metadata.pixelHeight, byteCount: metadata.byteCount)
            record.sourceMediaID = key
            record.filesPaths = paths
            if !reusedPaths.isEmpty { record.reusedFilesPaths = reusedPaths }
            record.isLive = isLive
            task.mediaAssets.append(record)
        }
        syncNote(for: taskID, refreshContent: false)
    }

    /// Writes archive paths onto an existing media record. Used when the Files
    /// destination is filled in after the Photos half already succeeded.
    private func attachArchivedPaths(_ paths: [String], reusedPaths: [String] = [], key: String, taskID: UUID) {
        guard !paths.isEmpty else { return }
        update(taskID) { task in
            guard let index = task.mediaAssets.firstIndex(where: { $0.sourceMediaID == key })
                ?? task.mediaAssets.firstIndex(where: { $0.sourceMediaID == key + ":still" }) else { return }
            var merged = task.mediaAssets[index].filesPaths ?? []
            for path in paths where !merged.contains(path) { merged.append(path) }
            task.mediaAssets[index].filesPaths = merged
            if task.mediaAssets[index].localIdentifier.hasPrefix("file:") {
                task.mediaAssets[index].localIdentifier = "file:" + merged.joined(separator: "\n")
            }
            if !reusedPaths.isEmpty {
                var reused = Set(task.mediaAssets[index].reusedFilesPaths ?? [])
                reused.formUnion(reusedPaths)
                task.mediaAssets[index].reusedFilesPaths = Array(reused).sorted()
            }
        }
        syncNote(for: taskID, refreshContent: false)
    }

    private func archiveCaptionsIfPossible(note: ResolvedNote, taskID: UUID, policy: DownloadPolicy) async {
        guard policy.filesBookmark != nil else { return }
        do {
            let directory = try await FileArchiver.shared.prepare(note: note, policy: policy)
            do {
                let captions = try await FileArchiver.shared.archiveCaptions(note: note, in: directory, policy: policy)
                await FileArchiver.shared.release(directory)
                if !captions.written.isEmpty {
                    update(taskID) { record in
                        record.archiveTextPaths = captions.written
                        if !captions.reused.isEmpty {
                            record.reusedArchiveTextPaths = Array(Set((record.reusedArchiveTextPaths ?? []) + captions.reused)).sorted()
                        }
                    }
                }
            } catch {
                await FileArchiver.shared.release(directory)
                throw error
            }
        } catch {
            update(taskID) { $0.errorMessage = error.localizedDescription }
        }
    }

    private func downloadAndSave(
        _ media: [RemoteMedia],
        taskID: UUID,
        taskDownloader: XHSDownloader,
        allowDeferredCaptions: Bool
    ) async throws -> (saved: Int, failed: Int, hadDownloadFailure: Bool, archivedCaptions: Bool) {
        let record = task(for: taskID)
        let policy = record?.policy ?? settings.policy
        let mode = record?.livePhotoMode ?? ((record?.livePhotoEnabled ?? settings.createLivePhotos) ? .merged : .separate)
        let wantsPhotos = policy.destination == .photos || policy.destination == .both
        let wantsFiles = policy.destination == .files || policy.destination == .both

        // The archive folder is resolved once per task so a long batch keeps one
        // security scope instead of re-acquiring it for every resource.
        var archiveDirectory: FileArchiver.ResolvedDirectory?
        var archiveError: Error?
        if wantsFiles, let note = record?.resolvedNote {
            do {
                archiveDirectory = try await FileArchiver.shared.prepare(note: note, policy: policy)
            } catch {
                // A Photos-only task still completes when the folder is missing.
                // With "Photos and Files" the Files half is recorded as failed per
                // resource, so the task cannot be reported as fully complete and a
                // retry can fill in the archive later.
                archiveError = error
                if !wantsPhotos { throw error }
                alertMessage = error.localizedDescription
            }
        }

        let counts: (saved: Int, failed: Int, hadDownloadFailure: Bool)
        var archivedCaptions = false
        do {
            counts = try await transfer(media, taskID: taskID, policy: policy, mode: mode,
                                        wantsPhotos: wantsPhotos, wantsFiles: wantsFiles,
                                        archive: archiveDirectory, archiveError: archiveError,
                                        taskDownloader: taskDownloader)
            let willDeferCaptions = allowDeferredCaptions && counts.hadDownloadFailure && counts.failed > 0
            if !willDeferCaptions, wantsFiles, let archiveDirectory, let note = record?.resolvedNote,
               policy.captionFormat != .none {
                archivedCaptions = true
                do {
                    let captions = try await FileArchiver.shared.archiveCaptions(note: note, in: archiveDirectory, policy: policy)
                    if !captions.written.isEmpty {
                        update(taskID) { record in
                            record.archiveTextPaths = captions.written
                            if !captions.reused.isEmpty {
                                record.reusedArchiveTextPaths = Array(Set((record.reusedArchiveTextPaths ?? []) + captions.reused)).sorted()
                            }
                        }
                    }
                } catch {
                    // Captions are a side artifact: media already landed, so the
                    // failure is reported without demoting the whole task.
                    update(taskID) { $0.errorMessage = error.localizedDescription }
                }
            }
        } catch {
            if let archiveDirectory { await FileArchiver.shared.release(archiveDirectory) }
            throw error
        }
        if let archiveDirectory { await FileArchiver.shared.release(archiveDirectory) }
        return (counts.saved, counts.failed, counts.hadDownloadFailure, archivedCaptions)
    }

    private func transfer(
        _ media: [RemoteMedia],
        taskID: UUID,
        policy: DownloadPolicy,
        mode: LivePhotoMode,
        wantsPhotos: Bool,
        wantsFiles: Bool,
        archive: FileArchiver.ResolvedDirectory?,
        archiveError: Error?,
        taskDownloader: XHSDownloader
    ) async throws -> (saved: Int, failed: Int, hadDownloadFailure: Bool) {
        var completed = Set(task(for: taskID)?.completedMediaIDs ?? [])
        var failed = 0
        var saved = media.filter { completed.contains($0.stableID) }.count
        var hadDownloadFailure = false
        for start in stride(from: 0, to: media.count, by: 4) {
            let batch = Array(media.enumerated()).dropFirst(start).prefix(4)
            let errors = await withTaskGroup(of: (String, Error?).self, returning: [String: Error].self) { group in
                for (_, item) in batch where !completed.contains(item.stableID) {
                    group.addTask { [self] in
                        do {
                            _ = try await stagedFile(item, taskID: taskID, key: item.stableID,
                                                     progressKey: item.stableID, activeDownloader: taskDownloader)
                            if item.type == .livePhoto, mode != .still, let url = item.pairedVideoURLs.first {
                                let motion = RemoteMedia(stableID: item.stableID + ":motion", url: url, type: .video,
                                    fileBaseName: item.fileBaseName + "_motion", originalURLString: url.absoluteString,
                                    candidates: item.pairedVideoURLs)
                                _ = try await stagedFile(motion, taskID: taskID, key: motion.stableID,
                                                         progressKey: item.stableID, activeDownloader: taskDownloader)
                            }
                            return (item.stableID, nil)
                        } catch { return (item.stableID, error) }
                    }
                }
                var failures: [String: Error] = [:]
                for await (id, error) in group { failures[id] = error }
                return failures
            }
            try Task.checkCancellation()
            for (_, item) in batch {
                try Task.checkCancellation()
                if completed.contains(item.stableID) { continue }
                do {
                    // A Live Photo keeps its motion component under one stable
                    // key so a resumed task can reuse the staged file.
                    let motionKey = item.stableID + ":motion"
                    let photo: URL
                    var motion: URL?
                    do {
                        if let error = errors[item.stableID] { throw error }
                        photo = try await stagedFile(item, taskID: taskID, key: item.stableID,
                                                     progressKey: item.stableID, activeDownloader: taskDownloader)
                        try Task.checkCancellation()
                        if item.type == .livePhoto, mode != .still, let videoURL = item.pairedVideoURLs.first {
                            let video = RemoteMedia(stableID: motionKey, url: videoURL, type: .video,
                                fileBaseName: item.fileBaseName + "_motion", originalURLString: videoURL.absoluteString,
                                candidates: item.pairedVideoURLs)
                            motion = try await stagedFile(video, taskID: taskID, key: motionKey,
                                                          progressKey: item.stableID, activeDownloader: taskDownloader)
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        hadDownloadFailure = true
                        throw error
                    }

                    // Files and Photos are independent destinations. Each one is
                    // recorded on its own so a missing folder cannot masquerade as
                    // a completed save, and a retry can fill in only the missing
                    // half without re-downloading what already landed.
                    // A destination that already succeeded must not be redone:
                    // re-archiving would create "_2" duplicates when smart skip
                    // is off.
                    let previous = task(for: taskID)?.resourceResults?[item.stableID]
                    // A merge can only be produced when Photos is a destination.
                    // Files-only Live Photos keep both components by design.
                    let mergeRequired = item.type == .livePhoto && mode == .merged && wantsPhotos
                    let mergeAlreadyDone = previous?.livePhotoOutcome == .merged
                    // "The photo is saved" is not the same as "the Live Photo is
                    // saved": when a merge was requested and did not happen, the
                    // Photos half must run again instead of being skipped.
                    let photosAlreadySaved = previous?.photos?.state == .saved
                        && (!mergeRequired || mergeAlreadyDone)
                    let expectedCount = (motion != nil) ? 2 : 1
                    let existingPaths = previous?.files?.allReferences ?? []
                    let survivingExistingPaths = existingPaths.filter { FileManager.default.fileExists(atPath: $0) }
                    let existingOnDisk = survivingExistingPaths.count == existingPaths.count
                    let filesAlreadyComplete = previous?.files?.isSettled == true
                        && existingPaths.count >= expectedCount
                        && (archive == nil || existingOnDisk)

                    var archived: [String] = filesAlreadyComplete ? existingPaths : []
                    var reusedArchived: [String] = previous?.files?.reusedReferences ?? []
                    var filesResult = DestinationResult()
                    var skippedFile = false
                    if filesAlreadyComplete {
                        filesResult = previous?.files ?? DestinationResult(state: .saved)
                    } else if previous?.files?.isSettled == true,
                              let archive,
                              let motion,
                              survivingExistingPaths.count == 1,
                              !MediaFileValidator.isVideoFile(URL(fileURLWithPath: survivingExistingPaths[0])) {
                        // Legacy single-path or missing-motion Live Photo healing:
                        // keep the surviving still untouched (avoiding `_2` duplicates)
                        // and archive only the missing motion component.
                        let stillPath = survivingExistingPaths[0]
                        let entries = [FileArchiver.Entry(file: motion, baseName: item.fileBaseName + "_motion",
                                                          key: motionKey)]
                        let result = try await FileArchiver.shared.archive(entries: entries, in: archive, policy: policy)
                        if let motionPath = result.paths[motionKey] {
                            archived = [stillPath, motionPath]
                            if let reusedMotion = result.reused[motionKey], !reusedArchived.contains(reusedMotion) {
                                reusedArchived.append(reusedMotion)
                            }
                            if policy.writePublishTime, let published = task(for: taskID)?.resolvedNote?.metadata.publishedAt {
                                try? FileManager.default.setAttributes([.modificationDate: published],
                                                                       ofItemAtPath: motionPath)
                            }
                            filesResult = previous?.files ?? DestinationResult(state: .saved)
                            if filesResult.state != .saved && filesResult.state != .skipped {
                                filesResult.state = result.skipped.contains(motionKey) ? .skipped : .saved
                            }
                            filesResult.error = nil
                        } else {
                            archived = [stillPath]
                            filesResult.state = .failed
                            filesResult.error = result.failed[motionKey] ?? L10n.text("archive.error.nodirectory")
                        }
                        filesResult.reference = archived.first
                        filesResult.references = archived
                        filesResult.reusedReferences = reusedArchived.isEmpty ? nil : reusedArchived
                    } else if let archive {
                        reusedArchived = []
                        var entries = [FileArchiver.Entry(file: photo, baseName: item.fileBaseName, key: item.stableID)]
                        if let motion {
                            entries.append(FileArchiver.Entry(file: motion, baseName: item.fileBaseName + "_motion",
                                                              key: motionKey))
                        }
                        let result = try await FileArchiver.shared.archive(entries: entries, in: archive, policy: policy)
                        // One path per requested component, taken from the result
                        // by resource key. Matching by file name lost the real
                        // path whenever de-duplication produced "name_2.heic".
                        archived = entries.compactMap { result.paths[$0.key] }
                        reusedArchived = entries.compactMap { result.reused[$0.key] }
                        skippedFile = result.skipped.contains(item.stableID)
                        let failure = result.failed[item.stableID] ?? result.failed[motionKey]
                        // "Write publish time" also applies to the archived copy.
                        if policy.writePublishTime, let published = task(for: taskID)?.resolvedNote?.metadata.publishedAt {
                            for path in archived {
                                try? FileManager.default.setAttributes([.modificationDate: published],
                                                                       ofItemAtPath: path)
                            }
                        }
                        if let failure {
                            filesResult.state = .failed
                            filesResult.error = failure
                        } else if archived.isEmpty {
                            filesResult.state = .failed
                            filesResult.error = L10n.text("archive.error.nodirectory")
                        } else {
                            filesResult.state = skippedFile ? .skipped : .saved
                        }
                        filesResult.reference = archived.first
                        filesResult.references = archived.isEmpty ? nil : archived
                        filesResult.reusedReferences = reusedArchived.isEmpty ? nil : reusedArchived
                    } else if archiveError != nil {
                        filesResult.state = .failed
                        filesResult.error = archiveError?.localizedDescription
                    } else if wantsFiles {
                        filesResult.state = .failed
                        filesResult.error = L10n.text("archive.error.nodirectory")
                    }

                    var photosResult = DestinationResult()
                    if wantsPhotos, photosAlreadySaved {
                        photosResult = previous?.photos ?? DestinationResult(state: .saved)
                    } else if wantsPhotos {
                        do {
                            let outcome = try await saveToPhotos(
                                item, photo: photo, motion: motion, motionKey: motionKey, mode: mode,
                                archived: archived, reusedArchived: reusedArchived, taskID: taskID)
                            photosResult.state = .saved
                            photosResult.reference = task(for: taskID)?.mediaAssets
                                .last { $0.sourceMediaID == item.stableID || $0.sourceMediaID == item.stableID + ":still" }?
                                .localIdentifier
                            if let outcome {
                                updateResource(taskID: taskID, key: item.stableID) { $0.livePhotoOutcome = outcome }
                            }
                        } catch is CancellationError { throw CancellationError() }
                        catch {
                            photosResult.state = .failed
                            photosResult.error = error.localizedDescription
                        }
                    }

                    // A retry that only filled in the Files half must attach those
                    // paths to the media record the Photos half created earlier.
                    if wantsPhotos, photosAlreadySaved, !archived.isEmpty,
                       filesResult.state == .saved || filesResult.state == .skipped {
                        if item.type == .livePhoto, mode == .separate, motion != nil {
                            let stillArchived = archived.first.map { [$0] } ?? []
                            let motionArchived = archived.count > 1 ? Array(archived.dropFirst()) : []
                            let stillReused = reusedArchived.filter { stillArchived.contains($0) }
                            let motionReused = reusedArchived.filter { motionArchived.contains($0) }
                            attachArchivedPaths(stillArchived, reusedPaths: stillReused, key: item.stableID + ":still", taskID: taskID)
                            attachArchivedPaths(motionArchived, reusedPaths: motionReused, key: motionKey, taskID: taskID)
                        } else {
                            attachArchivedPaths(archived, reusedPaths: reusedArchived, key: item.stableID, taskID: taskID)
                        }
                    }

                    // Files-only saves still need a media record, otherwise the
                    // note has no media to browse and the archive looks empty.
                    if !wantsPhotos, filesResult.state == .saved || filesResult.state == .skipped,
                       !archived.isEmpty {
                        try await recordArchivedAsset(paths: archived, reusedPaths: reusedArchived,
                                                      isVideo: item.isVideo,
                                                      isLive: item.type == .livePhoto && mode != .still,
                                                      key: item.stableID, taskID: taskID,
                                                      fileName: item.fileBaseName + "." + photo.pathExtension)
                        filesResult.reference = archived.first
                        filesResult.references = archived
                        filesResult.reusedReferences = reusedArchived.isEmpty ? nil : reusedArchived
                    }

                    let outcome = mergeRequired
                        ? (task(for: taskID)?.resourceResults?[item.stableID]?.livePhotoOutcome)
                        : nil
                    let settled = ResourceResult(
                        state: .saved,
                        photos: wantsPhotos ? photosResult : nil,
                        files: wantsFiles ? filesResult : nil,
                        livePhotoOutcome: outcome)
                    // Completion is decided by what the user asked for, never by
                    // whether the folder happened to be available: a failed Files
                    // destination must keep the task incomplete.
                    let satisfied = settled.isSatisfied(
                        photosRequired: wantsPhotos,
                        filesRequired: wantsFiles,
                        mergeRequired: mergeRequired)

                    if satisfied {
                        completed.insert(item.stableID)
                        saved += 1
                    } else {
                        failed += 1
                    }
                    update(taskID) { task in
                        task.completedMediaIDs = Array(completed)
                        task.savedCount = saved
                        task.failedCount = failed
                        task.progress = Double(saved + failed) / Double(max(1, media.count))
                        // Keep staged originals when a destination is still
                        // missing, so a retry does not download them again.
                        if satisfied {
                            task.stagedFiles?[item.stableID] = nil
                            task.stagedFiles?[motionKey] = nil
                        }
                        if !satisfied {
                            task.errorMessage = settled.files?.error ?? settled.photos?.error
                                ?? L10n.text("error.live_pair")
                        }
                    }
                    updateResource(taskID: taskID, key: item.stableID) { entry in
                        entry.state = satisfied ? .saved : .failed
                        entry.speed = 0
                        entry.photos = wantsPhotos ? photosResult : nil
                        entry.files = wantsFiles ? filesResult : nil
                        entry.error = satisfied ? nil : (settled.files?.error ?? settled.photos?.error
                            ?? L10n.text("error.live_pair"))
                        if mergeRequired, outcome != .merged {
                            entry.livePhotoOutcome = outcome ?? .componentsOnly
                        }
                    }
                    if satisfied {
                        try? FileManager.default.removeItem(at: photo)
                        if let motion { try? FileManager.default.removeItem(at: motion) }
                    }
                } catch is CancellationError { throw CancellationError() }
                catch {
                    if Task.isCancelled { throw CancellationError() }
                    failed += 1
                    update(taskID) { task in
                        task.failedCount = failed
                        task.progress = Double(saved + failed) / Double(max(1, media.count))
                        task.errorMessage = error.localizedDescription
                    }
                    let message = error.localizedDescription
                    updateResource(taskID: taskID, key: item.stableID) {
                        $0.state = .failed
                        $0.speed = 0
                        $0.error = message
                    }
                }
            }
        }
        return (saved, failed, hadDownloadFailure)
    }

    /// Photos import keeps the Live Photo pairing contract. It reports what
    /// actually happened: `.merged` when a native Live Photo was created, and
    /// `.componentsOnly` when the still and motion were stored separately. The
    /// caller decides completion from that outcome, so a failed merge stays
    /// retryable instead of being counted as saved twice.
    @discardableResult
    private func saveToPhotos(_ item: RemoteMedia, photo: URL, motion: URL?, motionKey: String,
                              mode: LivePhotoMode, archived: [String], reusedArchived: [String] = [],
                              taskID: UUID) async throws -> LivePhotoOutcome? {
        guard item.type == .livePhoto, mode != .still, let motion else {
            try await recordAsset(file: photo, isVideo: item.isVideo, key: item.stableID, taskID: taskID,
                                  files: archived, reusedFiles: reusedArchived)
            return item.type == .livePhoto ? .componentsOnly : nil
        }
        let stillArchived = archived.first.map { [$0] } ?? []
        let motionArchived = archived.count > 1 ? Array(archived.dropFirst()) : []
        let stillReused = reusedArchived.filter { stillArchived.contains($0) }
        let motionReused = reusedArchived.filter { motionArchived.contains($0) }
        if mode == .merged {
            do {
                let pair = try await LivePhotoPairer.pair(photo: photo, video: motion)
                defer {
                    if pair.photo != photo { try? FileManager.default.removeItem(at: pair.photo) }
                    try? FileManager.default.removeItem(at: pair.video)
                }
                try Task.checkCancellation()
                try await recordAsset(file: pair.photo, isVideo: false, key: item.stableID, taskID: taskID,
                                      paired: pair.video,
                                      originalName: item.fileBaseName + "." + pair.photo.pathExtension,
                                      files: archived, reusedFiles: reusedArchived)
                // Remove any prior `:still` / `:motion` fallback records from an
                // earlier failed merge attempt so the merged Live Photo replaces them.
                let fallbackKeys: Set<String> = [item.stableID + ":still", motionKey]
                var removedFallback = false
                update(taskID) { task in
                    let before = task.mediaAssets.count
                    task.mediaAssets.removeAll { asset in
                        guard let src = asset.sourceMediaID else { return false }
                        return fallbackKeys.contains(src)
                    }
                    if task.mediaAssets.count != before { removedFallback = true }
                }
                if let currentTask = task(for: taskID),
                   let projected = storedNote(from: currentTask),
                   let noteIndex = Self.matchingNoteIndex(for: projected, in: notes) {
                    let before = notes[noteIndex].mediaAssets.count
                    notes[noteIndex].mediaAssets.removeAll { asset in
                        guard let src = asset.sourceMediaID else { return false }
                        return fallbackKeys.contains(src)
                    }
                    if notes[noteIndex].mediaAssets.count != before {
                        notes[noteIndex].updatedAt = Date()
                        removedFallback = true
                    }
                }
                if removedFallback {
                    bumpLibraryRevision()
                    persistNotes()
                }
                return .merged
            } catch is CancellationError { throw CancellationError() }
            catch {
                // Preserve both originals and say so. The resource stays failed
                // so "retry failed items" can attempt the merge again.
                try Task.checkCancellation()
                try await recordAsset(file: photo, isVideo: false, key: item.stableID + ":still", taskID: taskID,
                                      files: stillArchived, reusedFiles: stillReused)
                try await recordAsset(file: motion, isVideo: true, key: motionKey, taskID: taskID,
                                      files: motionArchived, reusedFiles: motionReused)
                return .componentsOnly
            }
        }
        try await recordAsset(file: photo, isVideo: false, key: item.stableID + ":still", taskID: taskID,
                              files: stillArchived, reusedFiles: stillReused)
        try await recordAsset(file: motion, isVideo: true, key: motionKey, taskID: taskID,
                              files: motionArchived, reusedFiles: motionReused)
        return .componentsOnly
    }

    private func finish(taskID: UUID, expected: Int, saved: Int, failed: Int) {
        syncNote(for: taskID)
        update(taskID) { task in
            task.phase = TaskPhase.finished.rawValue
            task.savedCount = saved
            task.failedCount = failed
            task.progress = 1
            task.bytesPerSecond = 0
            if saved == expected && failed == 0 {
                task.status = .completed
            } else {
                let results = Array((task.resourceResults ?? [:]).values)
                let photosSaved = results.contains { $0.photos?.isSettled == true }
                let filesSaved = results.contains { $0.files?.isSettled == true }
                let photosFailed = results.contains { $0.photos?.state == .failed }
                let filesFailed = results.contains { $0.files?.state == .failed }
                task.status = (saved > 0 || (task.policy?.destination == .both && (photosSaved || filesSaved))) ? .partial : .failed
                if task.policy?.destination == .both {
                    if photosSaved && filesFailed && !photosFailed {
                        task.errorMessage = L10n.text("error.partial_photos_saved_files_failed")
                    } else if filesSaved && photosFailed && !filesFailed {
                        task.errorMessage = L10n.text("error.partial_files_saved_photos_failed")
                    } else {
                        task.errorMessage = task.errorMessage ?? L10n.format("error.partial_failure", saved, expected)
                    }
                } else {
                    task.errorMessage = task.errorMessage ?? L10n.format("error.partial_failure", saved, expected)
                }
            }
        }
        Task { await postNotification(taskID: taskID, success: failed == 0 && saved == expected) }
    }

    /// Completion alerts and diagnostic alerts are separate opt-ins: the normal
    /// switch asks for authorization, the diagnostic switch only records while
    /// the user already granted it.
    private func postNotification(taskID: UUID, success: Bool) async {
        guard settings.notifications || settings.debugNotifications,
              let task = task(for: taskID) else { return }
        let center = UNUserNotificationCenter.current()
        if settings.notifications {
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            guard granted else { return }
        } else {
            let status = await center.notificationSettings().authorizationStatus
            guard status == .authorized || status == .provisional else { return }
        }
        let content = UNMutableNotificationContent()
        content.title = success ? L10n.text("notification.completed") : L10n.text("notification.failed")
        content.body = task.title.isEmpty ? task.normalizedURL : task.title
        content.sound = .default
        content.userInfo = ["task": task.id.uuidString]
        try? await center.add(UNNotificationRequest(identifier: task.id.uuidString, content: content, trigger: nil))
    }

    /// Called by the notification delegate when the user taps an alert.
    func focus(taskID: UUID) {
        if !isLoaded {
            Task { await waitUntilLoaded(); focus(taskID: taskID) }
            return
        }
        guard task(for: taskID) != nil else { return }
        focusedTask = TaskFocus(id: taskID)
    }

    private func inferNoteType(_ media: [RemoteMedia]) -> NoteType {
        let primary = media.filter { ($0.role ?? .body) == .body }
        let items = primary.isEmpty ? media : primary
        let types = Set(items.map(\.type))
        if types.isEmpty { return .unknown }
        if types == [.image] { return .image }
        if types == [.video] { return .video }
        if types == [.livePhoto] { return .livePhoto }
        return .mixed
    }

    private func task(for id: UUID) -> DownloadTaskRecord? {
        tasks.first { $0.id == id }
    }

    /// Status changes, selection confirmations and save results must reach disk
    /// immediately. Byte counters arrive several times per second, so they only
    /// mutate memory and request one coalesced write.
    private enum PersistMode { case immediate, deferred }

    private func update(_ id: UUID, persist mode: PersistMode = .immediate, mutation: (inout DownloadTaskRecord) -> Void) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        let previousStatus = tasks[index].status
        mutation(&tasks[index])
        tasks[index].updatedAt = Date()
        var persisted: Task<Bool, Never>?
        switch mode {
        case .immediate:
            persistTask?.cancel()
            persistTask = nil
            persisted = persist()
        case .deferred:
            schedulePersist()
        }
        if previousStatus != tasks[index].status,
           let feedback = FeedbackEvent.result(for: tasks[index].status), AppFeedback.canPlay {
            let event = tasks[index].status == .completed && tasks[index].errorMessage != nil
                ? FeedbackEvent.taskResult(.partial) : feedback
            let status = tasks[index].status
            let generation = AppFeedback.deferredGeneration
            Task { [weak self] in
                guard await persisted?.value == true, self?.task(for: id)?.status == status else { return }
                AppFeedback.play(event, generation: generation)
            }
        }
    }

    private func schedulePersist() {
        guard persistTask == nil else { return }
        persistTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard let self, !Task.isCancelled else { return }
            self.persistTask = nil
            self.persist()
        }
    }

    /// Flush any coalesced progress write before the record leaves memory.
    private func flushPendingPersist() {
        guard persistTask != nil else { return }
        persistTask?.cancel()
        persistTask = nil
        persist()
    }

    @discardableResult
    private func persist(includeNotes: Bool = false) -> Task<Bool, Never> {
        if includeNotes { noteRevision += 1 }
        let previous = writes
        let store = store
        let noteStore = noteStore
        let write = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self else { return false }
            // Snapshot when this writer gets its turn. A restore or later user
            // action may have superseded a write that was waiting in the queue.
            let taskSnapshot = self.tasks
            let revision = self.noteRevision
            let noteSnapshot = revision > self.savedNoteRevision ? self.notes : nil
            do {
                if let noteSnapshot {
                    try await noteStore.save(noteSnapshot)
                    self.savedNoteRevision = revision
                }
                // A task may be the last recoverable copy of a note. Persist the
                // note before committing task removal or its final status.
                try await store.save(taskSnapshot)
                return true
            } catch {
                self.alertMessage = L10n.format("error.persistence", error.localizedDescription)
                return false
            }
        }
        writes = write
        return write
    }

    private func expectedBackgroundTransferKeys(for task: DownloadTaskRecord) -> Set<String> {
        guard let note = task.resolvedNote else { return [] }
        let policy = task.policy ?? settings.policy
        let completed = Set(task.completedMediaIDs ?? [])
        let mode = task.livePhotoMode ?? ((task.livePhotoEnabled ?? settings.createLivePhotos) ? .merged : .separate)
        var keys = Set<String>()
        for raw in note.media {
            if let explicit = task.selectedMediaIDs {
                guard explicit.contains(raw.stableID) else { continue }
            } else {
                guard policy.includes(raw) else { continue }
            }
            guard !completed.contains(raw.stableID) else { continue }
            let item = raw.applying(policy, variantID: task.selectedVariants?[raw.stableID])
            let stillID = task.id.uuidString + ":" + item.stableID
            for url in item.candidates {
                keys.insert(BackgroundTransfers.transferKey(identity: stillID, url: url))
            }
            if item.type == .livePhoto, mode != .still {
                let motionID = stillID + ":motion"
                for url in item.pairedVideoURLs {
                    keys.insert(BackgroundTransfers.transferKey(identity: motionID, url: url))
                }
            }
        }
        return keys
    }

    private func pauseResidualNonDownloadingTasks() {
        var changed = false
        for index in tasks.indices where tasks[index].status == .queued || tasks[index].status == .waitingForUser {
            if tasks[index].status == .waitingForUser, tasks[index].resolvedNote != nil { continue }
            tasks[index].status = .paused
            tasks[index].bytesPerSecond = 0
            tasks[index].errorMessage = L10n.text("error.interrupted")
            changed = true
        }
        if changed { persist() }
    }

    private func fetchActiveBackgroundKeys(timeout: Duration = .seconds(2)) async -> Set<String> {
        let fetcher = activeBackgroundKeys
        let box = BackgroundKeysTimeoutBox()
        return await withCheckedContinuation { continuation in
            box.attach(continuation)
            let timeoutTask = Task {
                try? await Task.sleep(for: timeout)
                box.resume(with: [])
            }
            Task {
                let keys = await fetcher()
                timeoutTask.cancel()
                box.resume(with: keys)
            }
        }
    }

    private func recoverInterruptedTasks() async {
        let liveKeys = await fetchActiveBackgroundKeys()
        var preservedKeys = Set<String>()
        var changed = false
        for index in tasks.indices where tasks[index].status == .queued || tasks[index].status == .downloading || tasks[index].status == .waitingForUser {
            if tasks[index].status == .waitingForUser, tasks[index].resolvedNote != nil { continue }
            if tasks[index].status == .downloading {
                let taskKeys = expectedBackgroundTransferKeys(for: tasks[index])
                if !taskKeys.isDisjoint(with: liveKeys) {
                    // System kept this transfer alive (or finished it while suspended).
                    // Re-queue so `schedule()` reattaches immediately instead of cancelling.
                    tasks[index].status = .queued
                    tasks[index].bytesPerSecond = 0
                    tasks[index].errorMessage = nil
                    preservedKeys.formUnion(taskKeys)
                    changed = true
                    continue
                }
            }
            tasks[index].status = .paused
            tasks[index].bytesPerSecond = 0
            tasks[index].errorMessage = L10n.text("error.interrupted")
            changed = true
        }
        if changed {
            BackgroundTransfers.shared.cancelUnattachedTransfers(preservingKeys: preservedKeys)
            persist()
        }
    }

    private func cleanupSelectionFiles(_ state: SelectiveDownloadState?) {
        state?.items.filter { $0.cachedURL.isFileURL }.forEach { try? FileManager.default.removeItem(at: $0.cachedURL) }
    }

    private func stopSilently(taskID: UUID) {
        jobs[taskID]?.cancel()
        if selectionState?.taskID == taskID {
            cleanupSelectionFiles(selectionState)
            selectionState = nil
        }
    }
}

private extension String {
    var firstNonemptyLine: String? {
        split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty })
    }
}


private struct MediaFileMetadata: Sendable {
    let pixelWidth: Int?
    let pixelHeight: Int?
    let byteCount: Int64?

    static func read(url: URL, isVideo: Bool) async -> MediaFileMetadata {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        if isVideo {
            let asset = AVURLAsset(url: url)
            if let track = try? await asset.loadTracks(withMediaType: .video).first,
               let dimensions = try? await track.load(.naturalSize), let transform = try? await track.load(.preferredTransform) {
                let transformed = dimensions.applying(transform)
                return MediaFileMetadata(pixelWidth: Int(abs(transformed.width)), pixelHeight: Int(abs(transformed.height)), byteCount: size)
            }
        } else if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            return MediaFileMetadata(pixelWidth: properties[kCGImagePropertyPixelWidth] as? Int,
                pixelHeight: properties[kCGImagePropertyPixelHeight] as? Int, byteCount: size)
        }
        return MediaFileMetadata(pixelWidth: nil, pixelHeight: nil, byteCount: size)
    }
}
