import Foundation
import Compression
import CryptoKit
import ImageIO
import AVFoundation
import Photos

/// A backup never carries credentials (cookies, proxy passwords) or
/// device-specific capabilities (security-scoped bookmarks) or volatile state
/// (staged transfer paths, draft selections). Only durable note data travels.
struct BackupDocument: Codable {
    static let currentVersion = 2
    static let fileExtension = "xhsbackup"

    var version: Int
    var exportedAt: Date
    var tasks: [BackupEntry]
    /// Notes are exported independently of tasks so a history cleanup cannot
    /// shrink a backup.
    var notes: [StoredNote]
    var collections: [NoteCollection]
    var likedNotes: [String]
    var bookmarkedNotes: [String]
    var authorRemarks: [String: String]
    var settings: BackupSettings?
    var avatars: [BackupAvatar]
    var hiddenMediaIDs: [String]?
    var sortOrder: String?

    /// Runtime-only metadata (excluded from serialized JSON): exact restored
    /// archive paths extracted by `BackupService` during the current ZIP import.
    /// Untrusted JSON imports always leave this empty so they can never bind
    /// arbitrary or guessed paths on disk.
    var verifiedRestoredPaths: Set<String> = []
    /// Runtime-only flag set when notes were inferred from a legacy media-only
    /// ZIP (no `backup.json`), so merging onto richer existing JSON metadata
    /// does not overwrite full titles or author names with truncated folder names.
    var isLegacyArchiveMetadata: Bool = false

    private enum CodingKeys: String, CodingKey {
        case version, exportedAt, tasks, notes, collections, likedNotes,
             bookmarkedNotes, authorRemarks, settings, avatars, hiddenMediaIDs, sortOrder
    }

    init(version: Int = BackupDocument.currentVersion,
         exportedAt: Date = Date(),
         tasks: [BackupEntry] = [],
         notes: [StoredNote] = [],
         collections: [NoteCollection] = [],
         likedNotes: [String] = [],
         bookmarkedNotes: [String] = [],
         authorRemarks: [String: String] = [:],
         settings: BackupSettings? = nil,
         avatars: [BackupAvatar] = [],
         hiddenMediaIDs: [String]? = nil,
         sortOrder: String? = nil) {
        self.version = version
        self.exportedAt = exportedAt
        self.tasks = tasks
        self.notes = notes
        self.collections = collections
        self.likedNotes = likedNotes
        self.bookmarkedNotes = bookmarkedNotes
        self.authorRemarks = authorRemarks
        self.settings = settings
        self.avatars = avatars
        self.hiddenMediaIDs = hiddenMediaIDs
        self.sortOrder = sortOrder
    }

    /// Version 1 documents only had tasks. Decoding tolerates that so an older
    /// backup still imports.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        exportedAt = try container.decodeIfPresent(Date.self, forKey: .exportedAt) ?? Date()
        tasks = try container.decodeIfPresent([BackupEntry].self, forKey: .tasks) ?? []
        notes = try container.decodeIfPresent([StoredNote].self, forKey: .notes) ?? []
        collections = try container.decodeIfPresent([NoteCollection].self, forKey: .collections) ?? []
        likedNotes = try container.decodeIfPresent([String].self, forKey: .likedNotes) ?? []
        bookmarkedNotes = try container.decodeIfPresent([String].self, forKey: .bookmarkedNotes) ?? []
        authorRemarks = try container.decodeIfPresent([String: String].self, forKey: .authorRemarks) ?? [:]
        settings = try container.decodeIfPresent(BackupSettings.self, forKey: .settings)
        avatars = try container.decodeIfPresent([BackupAvatar].self, forKey: .avatars) ?? []
        hiddenMediaIDs = try container.decodeIfPresent([String].self, forKey: .hiddenMediaIDs)
        sortOrder = try container.decodeIfPresent(String.self, forKey: .sortOrder)
    }
}

/// Portable preferences. Credentials (cookies, proxy, folder bookmark) are
/// deliberately absent.
struct BackupSettings: Codable, Hashable {
    var policy: DownloadPolicy
    var livePhotoMode: LivePhotoMode
    var selectiveDownload: Bool
    var notifications: Bool
    var debugNotifications: Bool
    var haptics: Bool
    var appearance: String
    var keepScreenAwake: Bool
    var clipboardSuggestions: Bool
    var namingEnabled: Bool
    var namingTemplate: String
    var namingTimeZone: String

    init(policy: DownloadPolicy = DownloadPolicy(),
         livePhotoMode: LivePhotoMode = .merged,
         selectiveDownload: Bool = false,
         notifications: Bool = false,
         debugNotifications: Bool = false,
         haptics: Bool = true,
         appearance: String = "system",
         keepScreenAwake: Bool = false,
         clipboardSuggestions: Bool = false,
         namingEnabled: Bool = false,
         namingTemplate: String = NamingFormatter.defaultTemplate,
         namingTimeZone: String = TimeZone.current.identifier) {
        self.policy = policy
        self.livePhotoMode = livePhotoMode
        self.selectiveDownload = selectiveDownload
        self.notifications = notifications
        self.debugNotifications = debugNotifications
        self.haptics = haptics
        self.appearance = appearance
        self.keepScreenAwake = keepScreenAwake
        self.clipboardSuggestions = clipboardSuggestions
        self.namingEnabled = namingEnabled
        self.namingTemplate = namingTemplate
        self.namingTimeZone = namingTimeZone
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        policy = try c.decodeIfPresent(DownloadPolicy.self, forKey: .policy) ?? DownloadPolicy()
        livePhotoMode = try c.decodeIfPresent(LivePhotoMode.self, forKey: .livePhotoMode) ?? .merged
        selectiveDownload = try c.decodeIfPresent(Bool.self, forKey: .selectiveDownload) ?? false
        notifications = try c.decodeIfPresent(Bool.self, forKey: .notifications) ?? false
        debugNotifications = try c.decodeIfPresent(Bool.self, forKey: .debugNotifications) ?? false
        haptics = try c.decodeIfPresent(Bool.self, forKey: .haptics) ?? true
        appearance = try c.decodeIfPresent(String.self, forKey: .appearance) ?? "system"
        keepScreenAwake = try c.decodeIfPresent(Bool.self, forKey: .keepScreenAwake) ?? false
        clipboardSuggestions = try c.decodeIfPresent(Bool.self, forKey: .clipboardSuggestions) ?? false
        namingEnabled = try c.decodeIfPresent(Bool.self, forKey: .namingEnabled) ?? policy.namingEnabled
        namingTemplate = try c.decodeIfPresent(String.self, forKey: .namingTemplate) ?? policy.namingTemplate
        namingTimeZone = try c.decodeIfPresent(String.self, forKey: .namingTimeZone) ?? policy.namingTimezone
    }
}

/// Avatar bytes travel with the backup so a restored library still has author
/// images without hitting the network.
struct BackupAvatar: Codable, Hashable {
    var url: String
    var data: Data
}

struct BackupEntry: Codable {
    var identity: String
    var record: DownloadTaskRecord

    /// Notes are merged by their stable identity so importing the same backup
    /// twice cannot duplicate a note, and a renamed title still matches.
    static func identity(of record: DownloadTaskRecord) -> String {
        if let noteID = record.resolvedNote?.noteID, !noteID.isEmpty { return "note:" + noteID }
        return "url:" + redactedURL(record.normalizedURL)
    }

    static func make(from record: DownloadTaskRecord) -> BackupEntry {
        var copy = record
        copy.stagedFiles = nil
        copy.draftSelectionIDs = nil
        copy.importRequestID = nil
        copy.selectedMediaIDs = nil
        copy.resourceResults = nil
        copy.phase = nil
        copy.historyHidden = nil
        copy.libraryHidden = nil
        // Keep the media policy choices but drop the folder capability.
        if var policy = copy.policy {
            policy.filesBookmark = nil
            policy.proxy = ""
            copy.policy = policy
        }
        // Redaction: the raw share text, access tokens in URLs and archived
        // absolute paths are device-private. Only the canonical note identity and
        // user-visible text are exported.
        copy.sourceText = ""
        copy.normalizedURL = Self.redactedURL(copy.normalizedURL)
        copy.noteKey = copy.noteKey.map(Self.portableNoteKey)
        copy.archiveTextPaths = nil
        copy.reusedArchiveTextPaths = nil
        if let note = copy.resolvedNote {
            copy.resolvedNote = ResolvedNote(
                noteID: note.noteID,
                canonicalURL: URL(string: Self.redactedURL(note.canonicalURL.absoluteString)) ?? note.canonicalURL,
                title: note.title, body: note.body,
                metadata: Self.redactedMetadata(note.metadata), media: [])
        }
        copy.mediaAssets = copy.mediaAssets.map(Self.redactedAsset)
        if [.downloading, .queued, .waitingForUser].contains(copy.status) { copy.status = .paused }
        return BackupEntry(identity: identity(of: copy), record: copy)
    }

    /// Strips device-private detail from a stored note while keeping everything a
    /// restored library needs: identity, text, author and media descriptors.
    static func redactedNote(_ note: StoredNote) -> StoredNote {
        var copy = note
        copy.id = portableNoteKey(note.id)
        copy.canonicalURL = redactedURL(note.canonicalURL)
        copy.sourceLink = note.sourceLink.map(redactedURL)
        copy.archiveTextPaths = []
        copy.reusedArchiveTextPaths = nil
        copy.archiveGrants = nil
        copy.metadata = redactedMetadata(note.metadata)
        copy.mediaAssets = note.mediaAssets.map(redactedAsset)
        return copy
    }

    /// The author profile URL carries the same access token as the note URL, so it
    /// must be stripped too; otherwise a redacted note still leaks `xsec_token`.
    static func redactedMetadata(_ metadata: NoteMetadata) -> NoteMetadata {
        var clean = metadata
        if let profile = metadata.profileURL {
            clean.profileURL = URL(string: redactedURL(profile.absoluteString))
        }
        if let avatar = metadata.avatarURL, avatar.absoluteString.contains("?") {
            clean.avatarURL = URL(string: redactedURL(avatar.absoluteString))
        }
        return clean
    }

    /// A `file:` identifier embeds the absolute archive path; blank it to the
    /// scheme so the descriptor survives without revealing the location.
    static func redactedAsset(_ asset: MediaAssetRecord) -> MediaAssetRecord {
        var clean = asset
        clean.filesPaths = nil
        clean.reusedFilesPaths = nil
        if clean.localIdentifier.hasPrefix("file:") { clean.localIdentifier = "file:" }
        return clean
    }

    /// Sanitizes an incoming note during backup import. Arbitrary paths from
    /// untrusted JSON files are stripped just like `redactedNote`; only files
    /// explicitly verified and extracted by `BackupService` in `verifiedRestoredPaths`
    /// survive (checked in O(1) memory with zero disk syscalls on `@MainActor`).
    static func sanitizedNoteForImport(
        _ note: StoredNote,
        verifiedRestoredPaths: Set<String> = []
    ) -> StoredNote {
        var copy = redactedNote(note)
        guard !verifiedRestoredPaths.isEmpty else { return copy }
        copy.mediaAssets = note.mediaAssets.map { original in
            var clean = redactedAsset(original)
            let rawPaths = original.archivePaths
            let verified = rawPaths.map(BackupService.canonicalArchivePath)
            if !verified.isEmpty, verified.allSatisfy({ verifiedRestoredPaths.contains($0) }) {
                clean.filesPaths = verified
                if original.localIdentifier.isEmpty || original.localIdentifier.hasPrefix("file:") {
                    clean.localIdentifier = "file:" + verified.joined(separator: "\n")
                } else {
                    clean.localIdentifier = original.localIdentifier
                }
            }
            return clean
        }
        return copy
    }

    /// Drops query and fragment, which is where `xsec_token`, `xsec_source` and
    /// tracking parameters live.
    static func redactedURL(_ value: String) -> String {
        guard var components = URLComponents(string: value) else { return value }
        components.query = nil
        components.fragment = nil
        components.user = nil
        components.password = nil
        return components.url?.absoluteString ?? value
    }

    static func portableNoteKey(_ value: String) -> String {
        guard value.hasPrefix("url:") else { return value }
        return "url:" + redactedURL(String(value.dropFirst(4)))
    }
}

enum BackupError: LocalizedError {
    case unsupportedVersion(Int)
    case emptySelection
    case zipTooLarge(String)
    case partialImport(String)
    case invalidFormat

    var errorDescription: String? {
        switch self {
        case .unsupportedVersion(let version): return L10n.format("backup.error.version", version)
        case .emptySelection: return L10n.text("backup.error.empty")
        case .zipTooLarge(let name): return L10n.format("backup.error.zip", name)
        case .partialImport(let reason): return L10n.format("backup.error.partial_import", reason)
        case .invalidFormat: return L10n.text("backup.error.invalid_format")
        }
    }
}

struct BackupImportSummary: Sendable, Equatable {
    var notesAdded = 0
    var notesMerged = 0
    var notesSkipped = 0
    var tasksAdded = 0
    var tasksMerged = 0
    var tasksSkipped = 0

    var added: Int { notesAdded + tasksAdded }
    var merged: Int { notesMerged + tasksMerged }
    var skipped: Int { notesSkipped + tasksSkipped }

    var localizedSplitSummary: String {
        L10n.format("backup.import.summary_split", notesAdded, notesMerged, tasksAdded, tasksMerged)
    }
}

struct StorageUsage: Sendable {
    var previews: Int64 = 0
    var avatars: Int64 = 0
    var pending: Int64 = 0
    var restored: Int64 = 0

    var total: Int64 { previews + avatars + pending + restored }
}

actor BackupService {
    static let shared = BackupService()

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    private var exportDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Exports", isDirectory: true)
    }

    private func makeExportDirectory() throws -> URL {
        let directory = exportDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    // MARK: - Records

    static let restoredArchivesRelativeMarker = "/Library/Application Support/XHSDownloader/RestoredArchives/"

    nonisolated static var restoredArchivesRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("XHSDownloader", isDirectory: true)
            .appendingPathComponent("RestoredArchives", isDirectory: true)
    }

    /// Resolves a stored path inside `RestoredArchives` even if iOS rotated the
    /// application container UUID across reinstalls or re-signing.
    nonisolated static func rebasedRestoredArchiveURL(
        for path: String,
        restoredRoot: URL = BackupService.restoredArchivesRoot
    ) -> URL? {
        guard !path.isEmpty, !path.contains("\0") else { return nil }
        let rootPath = ArchiveGrant.normalizedPath(restoredRoot.path)
        let normalized = ArchiveGrant.normalizedPath(path)
        if normalized.hasPrefix(rootPath + "/") {
            return URL(fileURLWithPath: normalized)
        }
        let relative: String?
        if let range = path.range(of: restoredArchivesRelativeMarker) {
            relative = String(path[range.upperBound...])
        } else if path.hasPrefix("RestoredArchives/") {
            relative = String(path.dropFirst("RestoredArchives/".count))
        } else {
            relative = nil
        }
        guard let relative,
              let safeRelative = sanitizeRelativeArchivePath(relative) else { return nil }
        let candidate = restoredRoot.appendingPathComponent(safeRelative).standardizedFileURL
        let candidatePath = ArchiveGrant.normalizedPath(candidate.path)
        guard candidatePath.hasPrefix(rootPath + "/") else { return nil }
        return URL(fileURLWithPath: candidatePath)
    }

    nonisolated static func verifiedRestoredPaths(_ paths: [String], allowedRoots: [URL]) -> [String] {
        guard !paths.isEmpty else { return [] }
        let fm = FileManager.default
        var verified: [String] = []
        for path in paths {
            var matchedURL: URL?
            for root in allowedRoots {
                if let resolved = rebasedRestoredArchiveURL(for: path, restoredRoot: root) {
                    matchedURL = resolved
                    break
                }
            }
            guard let url = matchedURL,
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true,
                  values.isSymbolicLink != true,
                  fm.fileExists(atPath: url.path) else {
                return []
            }
            verified.append(url.path)
        }
        return verified
    }

    nonisolated static func canonicalArchivePath(_ path: String) -> String {
        rebasedRestoredArchiveURL(for: path)?.path ?? ArchiveGrant.normalizedPath(path)
    }

    nonisolated static func cleanupOrphanRestoredFiles(
        _ candidates: Set<String>,
        keeping referenced: Set<String>
    ) {
        guard !candidates.isEmpty else { return }
        let fm = FileManager.default
        var touchedDirs = Set<URL>()
        for raw in candidates {
            let canonical = canonicalArchivePath(raw)
            guard !referenced.contains(canonical) else { continue }
            let url = URL(fileURLWithPath: canonical)
            try? fm.removeItem(at: url)
            touchedDirs.insert(url.deletingLastPathComponent())
        }
        for dir in touchedDirs {
            if let contents = try? fm.contentsOfDirectory(atPath: dir.path), contents.isEmpty {
                try? fm.removeItem(at: dir)
            }
        }
    }

    nonisolated static func sanitizeRelativeArchivePath(_ raw: String) -> String? {
        let unified = raw.replacingOccurrences(of: "\\", with: "/")
        guard !unified.isEmpty, !unified.hasPrefix("/"), !unified.contains("\0") else { return nil }
        let rawParts = unified.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var clean: [String] = []
        for part in rawParts {
            if part.isEmpty || part == "." { continue }
            if part == ".." { return nil }
            if clean.isEmpty, part.contains(":") { return nil }
            clean.append(part)
        }
        guard !clean.isEmpty else { return nil }
        return clean.joined(separator: "/")
    }

    private func makeBackupDocument(tasks: [DownloadTaskRecord], library: BackupLibraryPayload) async -> BackupDocument {
        var document = BackupDocument(tasks: tasks.map(BackupEntry.make(from:)))
        // Notes go through the same redaction as task records: canonical URLs
        // lose their access tokens and archived absolute paths are dropped.
        document.notes = library.notes.map(BackupEntry.redactedNote)
        document.collections = library.collections.map { collection in
            var copy = collection
            copy.noteIDs = Set(collection.noteIDs.map(BackupEntry.portableNoteKey))
            return copy
        }
        document.likedNotes = library.likedNotes.map(BackupEntry.portableNoteKey).sorted()
        document.bookmarkedNotes = library.bookmarkedNotes.map(BackupEntry.portableNoteKey).sorted()
        document.authorRemarks = library.authorRemarks
        if !library.hiddenMediaIDs.isEmpty {
            document.hiddenMediaIDs = library.hiddenMediaIDs.sorted()
        }
        document.sortOrder = library.sortOrder
        if var sanitizedSettings = library.settings {
            // Defense in depth: never write proxy credentials or device bookmarks.
            sanitizedSettings.policy.proxy = ""
            sanitizedSettings.policy.filesBookmark = nil
            document.settings = sanitizedSettings
        }
        document.avatars = await Self.collectAvatars(library.notes)
        return document
    }

    func exportJSON(tasks: [DownloadTaskRecord], library: BackupLibraryPayload) async throws -> URL {
        let directory = try makeExportDirectory()
        var succeeded = false
        defer { if !succeeded { try? FileManager.default.removeItem(at: directory) } }
        let document = await makeBackupDocument(tasks: tasks, library: library)
        let data = try encoder.encode(document)
        let url = directory.appendingPathComponent("xhs-notes-\(Self.stamp()).json")
        try data.write(to: url, options: .atomic)
        succeeded = true
        return url
    }

    private static func collectAvatars(_ notes: [StoredNote]) async -> [BackupAvatar] {
        var seen = Set<String>()
        var result: [BackupAvatar] = []
        for note in notes {
            guard let url = note.metadata.avatarURL, seen.insert(url.absoluteString).inserted else { continue }
            if let data = await AuthorAvatarStore.shared.cachedData(for: url) {
                result.append(BackupAvatar(url: BackupEntry.redactedURL(url.absoluteString), data: data))
            }
        }
        return result
    }

    struct BackupLibraryPayload: Sendable {
        var notes: [StoredNote] = []
        var collections: [NoteCollection] = []
        var likedNotes: Set<String> = []
        var bookmarkedNotes: Set<String> = []
        var authorRemarks: [String: String] = [:]
        var hiddenMediaIDs: Set<String> = []
        var sortOrder: String?
        var settings: BackupSettings?
    }

    func exportCSV(_ tasks: [DownloadTaskRecord]) throws -> URL {
        let directory = try makeExportDirectory()
        var succeeded = false
        defer { if !succeeded { try? FileManager.default.removeItem(at: directory) } }
        let formatter = ISO8601DateFormatter()
        var rows = ["id,title,note_id,url,author,red_id,status,type,media,saved,failed,created_at,updated_at"]
        for task in tasks {
            let fields = [
                task.id.uuidString,
                task.title,
                task.resolvedNote?.noteID ?? "",
                BackupEntry.redactedURL(task.normalizedURL),
                task.resolvedNote?.metadata.userName ?? "",
                task.resolvedNote?.metadata.redId ?? "",
                task.status.rawValue,
                task.noteType.rawValue,
                String(task.mediaCount),
                String(task.savedCount),
                String(task.failedCount),
                formatter.string(from: task.createdAt),
                formatter.string(from: task.updatedAt)
            ]
            rows.append(fields.map(Self.escapeCSV).joined(separator: ","))
        }
        let url = directory.appendingPathComponent("xhs-notes-\(Self.stamp()).csv")
        // A BOM keeps Excel from mangling Chinese titles.
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(Data(rows.joined(separator: "\n").utf8))
        try data.write(to: url, options: .atomic)
        succeeded = true
        return url
    }

    /// Exports the durable note library as UTF-8 BOM CSV so history cleanup
    /// never prevents exporting saved notes.
    func exportCSV(notes: [StoredNote]) -> Data {
        let formatter = ISO8601DateFormatter()
        var rows = ["id,title,note_id,url,author,red_id,publish_time,saved_at,media_count,body"]
        for note in notes {
            let fields = [
                BackupEntry.portableNoteKey(note.id),
                note.title,
                note.noteID ?? "",
                BackupEntry.redactedURL(note.canonicalURL),
                note.metadata.userName ?? "",
                note.metadata.redId ?? "",
                note.metadata.publishTime ?? "",
                formatter.string(from: note.createdAt),
                String(note.mediaAssets.count),
                note.body
            ]
            rows.append(fields.map(Self.escapeCSV).joined(separator: ","))
        }
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(Data(rows.joined(separator: "\n").utf8))
        return data
    }

    /// Originals, captions and a manifest in one archive. Media that only exists
    /// in Photos is read back through `PhotoOriginalExporter`, so a default
    /// "Photos" library exports real originals rather than an empty archive.
    /// Live Photos keep both components and their pairing in the manifest.
    private struct ExportedComponent {
        let url: URL
        let isVideo: Bool
        let isPairedVideo: Bool
        let byteCount: Int64
    }

    /// The manifest must describe each file, not reuse the asset's byte count.
    private static func byteCount(of url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    struct ArchiveExport: Sendable {
        let url: URL
        /// Resources that could not be read. An archive with failures is still
        /// produced, but the caller must tell the user it is incomplete.
        let failures: [String]
    }

    struct ArchiveMediaIndexEntry: Codable, Sendable {
        var sourceMediaID: String?
        var fileName: String
        var isVideo: Bool
        var isLive: Bool
        var files: [String]
    }

    struct ArchiveNoteIndexEntry: Codable, Sendable {
        var noteKey: String
        var folder: String
        var media: [ArchiveMediaIndexEntry]
    }

    struct ArchiveBackupIndex: Codable, Sendable {
        var version: Int = 1
        var notes: [ArchiveNoteIndexEntry]
    }

    static let archiveBackupJSONName = "backup.json"
    static let archiveIndexJSONName = "archive-index.json"

    func exportArchive(
        _ notes: [StoredNote],
        tasks: [DownloadTaskRecord] = [],
        library: BackupLibraryPayload? = nil
    ) async throws -> ArchiveExport {
        let directory = try makeExportDirectory()
        var succeeded = false
        defer { if !succeeded { try? FileManager.default.removeItem(at: directory) } }
        let zipURL = directory.appendingPathComponent("xhs-notes-\(Self.stamp()).zip")
        let writer = try ZipWriter(url: zipURL)
        var manifest: [String] = ["file,note_id,source_media_id,is_video,is_live,component,bytes"]
        var used = Set<String>()
        var failures: [String] = []
        var indexEntries: [ArchiveNoteIndexEntry] = []

        for note in notes {
            let folder = Self.folderName(for: note)
            var noteMediaIndex: [ArchiveMediaIndexEntry] = []
            for asset in note.mediaAssets {
                var assetScratch: URL?
                defer {
                    if let assetScratch {
                        try? FileManager.default.removeItem(at: assetScratch)
                    }
                }
                var exported: [ExportedComponent] = []
                // Every recorded path is checked individually: a Live Photo with
                // only its still present used to pass as complete.
                let recorded = asset.archivePaths
                var missingPath = false
                let lease = try? ArchiveAccess.shared.lease(paths: recorded, grants: note.archiveGrants ?? [])
                defer { withExtendedLifetime(lease) {} }
                if lease == nil && !recorded.isEmpty { missingPath = true }
                for url in lease?.urls ?? [] {
                    guard FileManager.default.fileExists(atPath: url.path) else { missingPath = true; continue }
                    // The motion component is a video even though the asset is a photo.
                    let isVideo = asset.isVideo || MediaFileValidator.isVideoFile(url)
                    exported.append(ExportedComponent(url: url, isVideo: isVideo,
                                                      isPairedVideo: asset.isVideo == false && isVideo,
                                                      byteCount: Self.byteCount(of: url)))
                }

                // Photos is the remaining source. It is also consulted when a
                // recorded component is missing or a Live Photo only archived
                // one component, so a half-archived Live Photo can still be
                // completed from the library.
                let needsPhotos = exported.isEmpty || missingPath || ((asset.isLive ?? false) && exported.count < 2)
                if needsPhotos, !asset.localIdentifier.hasPrefix("file:"), !asset.localIdentifier.isEmpty {
                    let scratchDirectory = directory.appendingPathComponent("scratch-\(UUID().uuidString)", isDirectory: true)
                    assetScratch = scratchDirectory
                    do {
                        let originals = try await PhotoOriginalExporter.shared.export(
                            localIdentifier: asset.localIdentifier, into: scratchDirectory)
                        // Replace rather than append: the library copy is complete.
                        exported = originals.map {
                            ExportedComponent(url: $0.fileURL, isVideo: $0.isVideo,
                                              isPairedVideo: $0.isPairedVideo,
                                              byteCount: Self.byteCount(of: $0.fileURL))
                        }
                    } catch {
                        if exported.isEmpty {
                            failures.append(asset.fileName.isEmpty ? asset.localIdentifier : asset.fileName)
                        }
                    }
                } else if exported.isEmpty {
                    failures.append(asset.fileName.isEmpty ? asset.localIdentifier : asset.fileName)
                }

                // A Live Photo that ended up with only one component is incomplete.
                if (asset.isLive ?? false), !exported.isEmpty, exported.count < 2 {
                    failures.append(asset.fileName.isEmpty ? asset.localIdentifier : asset.fileName)
                }

                var writtenFiles: [String] = []
                for item in exported {
                    let rawLeaf = asset.fileName.isEmpty
                        ? item.url.lastPathComponent
                        : (asset.fileName as NSString).lastPathComponent
                    let safeLeaf = Self.sanitizeBaseFileNamePreservingExtension(rawLeaf, fallback: item.url.lastPathComponent)
                    let base = folder + "/" + safeLeaf
                    let name = Self.unique(base, in: &used, keepingExtensionOf: item.url)
                    try writer.add(file: item.url, name: name)
                    writtenFiles.append(name)
                    manifest.append([
                        Self.escapeCSV(name),
                        Self.escapeCSV(note.noteID ?? ""),
                        Self.escapeCSV(asset.sourceMediaID ?? ""),
                        item.isVideo ? "true" : "false",
                        (asset.isLive ?? false) ? "true" : "false",
                        item.isPairedVideo ? "pairedVideo" : (item.isVideo ? "video" : "photo"),
                        String(item.byteCount)
                    ].joined(separator: ","))
                }
                if !writtenFiles.isEmpty {
                    noteMediaIndex.append(ArchiveMediaIndexEntry(
                        sourceMediaID: asset.sourceMediaID,
                        fileName: asset.fileName,
                        isVideo: asset.isVideo,
                        isLive: asset.isLive ?? false,
                        files: writtenFiles
                    ))
                }
            }
            for path in note.archiveTextPaths {
                do {
                    let lease = try ArchiveAccess.shared.lease(paths: [path], grants: note.archiveGrants ?? [])
                    defer { withExtendedLifetime(lease) {} }
                    guard let fileURL = lease.urls.first else { throw CocoaError(.fileNoSuchFile) }
                    let base = folder + "/" + fileURL.lastPathComponent
                    let name = Self.unique(base, in: &used, keepingExtensionOf: fileURL)
                    try writer.add(file: fileURL, name: name)
                } catch { failures.append(URL(fileURLWithPath: path).lastPathComponent) }
            }
            if let text = note.body.nilIfEmpty {
                let name = folder + "/caption.txt"
                if used.insert(name).inserted {
                    try writer.add(data: Data(text.utf8), name: name)
                }
            }
            if !noteMediaIndex.isEmpty {
                indexEntries.append(ArchiveNoteIndexEntry(
                    noteKey: BackupEntry.portableNoteKey(note.id),
                    folder: folder,
                    media: noteMediaIndex
                ))
            }
        }

        // The manifest records what is actually inside, including omissions.
        if !failures.isEmpty {
            manifest.append("# missing," + failures.map(Self.escapeCSV).joined(separator: ","))
        }
        try writer.add(data: Data(manifest.joined(separator: "\n").utf8), name: "manifest.csv")
        if let library {
            let document = await makeBackupDocument(tasks: tasks, library: library)
            let backupData = try encoder.encode(document)
            try writer.add(data: backupData, name: Self.archiveBackupJSONName)
            let indexData = try encoder.encode(ArchiveBackupIndex(notes: indexEntries))
            try writer.add(data: indexData, name: Self.archiveIndexJSONName)
        }
        try writer.close()
        succeeded = true
        return ArchiveExport(url: zipURL, failures: failures)
    }

    func importBackup(
        from url: URL,
        restoredRoot: URL? = nil
    ) async throws -> BackupDocument {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let targetRoot = restoredRoot ?? Self.restoredArchivesRoot

        // Try direct local read first (instant for UIDocumentPicker `asCopy: true`
        // copies and local files, and avoids NSFileCoordinator hangs in LiveContainer).
        // Fall back to NSFileCoordinator ONLY if direct open fails (e.g., an
        // un-materialized cloud stub), copying inside the coordination block so
        // the coordinated URL never escapes its scope.
        var tempCopy: URL?
        defer {
            if let tempCopy { try? FileManager.default.removeItem(at: tempCopy) }
        }
        let readableURL: URL
        if let probe = try? FileHandle(forReadingFrom: url) {
            try? probe.close()
            readableURL = url
        } else {
            let stagingCopy = FileManager.default.temporaryDirectory
                .appendingPathComponent("xhs-import-\(UUID().uuidString).\(url.pathExtension.isEmpty ? "tmp" : url.pathExtension)")
            var coordinatorError: NSError?
            var copyError: Error?
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinatorError) { coordinated in
                do {
                    if FileManager.default.fileExists(atPath: stagingCopy.path) {
                        try FileManager.default.removeItem(at: stagingCopy)
                    }
                    try FileManager.default.copyItem(at: coordinated, to: stagingCopy)
                } catch {
                    copyError = error
                }
            }
            if let coordinatorError { throw coordinatorError }
            if let copyError { throw copyError }
            tempCopy = stagingCopy
            readableURL = stagingCopy
        }

        if try Self.isZipFile(readableURL) {
            return try await importZipBackup(from: readableURL, restoredRoot: targetRoot)
        }
        let data = try Data(contentsOf: readableURL)
        do {
            return try decodeBackupJSON(data)
        } catch let error as BackupError {
            throw error
        } catch {
            // If a ZIP has a leading preamble or unusual header, still attempt ZipReader
            // when the file carries a `.zip` extension before reporting invalid format.
            if readableURL.pathExtension.lowercased() == "zip" {
                return try await importZipBackup(from: readableURL, restoredRoot: targetRoot)
            }
            throw BackupError.invalidFormat
        }
    }

    private func decodeBackupJSON(_ data: Data) throws -> BackupDocument {
        guard let rawObject = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              !Set(rawObject.keys).isDisjoint(with: ["version", "tasks", "notes", "collections", "likedNotes", "settings"]) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let document = try decoder.decode(BackupDocument.self, from: data)
        guard (1...BackupDocument.currentVersion).contains(document.version) else {
            throw BackupError.unsupportedVersion(document.version)
        }
        return document
    }

    private static func isZipFile(_ url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let magic = try handle.read(upToCount: 4) ?? Data()
        if magic == Data([0x50, 0x4B, 0x03, 0x04]) || magic == Data([0x50, 0x4B, 0x05, 0x06]) {
            return true
        }
        return false
    }

    private struct ManifestRow {
        let file: String
        let noteID: String
        let sourceMediaID: String
        let isVideo: Bool
        let isLive: Bool
        let component: String
        let bytes: Int64
    }

    /// Restores either a full ZIP backup (`backup.json` + media originals) or a
    /// legacy media-only ZIP exported by earlier versions (`manifest.csv` +
    /// `<author>/<note>/caption.txt` + originals) so deleted-by-author notes
    /// recover with their local media intact.
    private func importZipBackup(from url: URL, restoredRoot: URL) async throws -> BackupDocument {
        let reader = try ZipReader(url: url)
        let fm = FileManager.default
        try fm.createDirectory(at: restoredRoot, withIntermediateDirectories: true)

        // Tolerate archives re-zipped inside a single wrapper directory on macOS/iOS Files.
        let (prefix, entriesByPath) = Self.normalizedZipEntryMap(reader.entries)
        _ = prefix

        let stagingRoot = restoredRoot.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingRoot) }

        var remainingBudget = ZipReader.maxTotalArchiveBytes

        // Path A: Full ZIP backup carrying `backup.json` (+ optional `archive-index.json` / `manifest.csv`).
        if let backupEntry = entriesByPath[Self.archiveBackupJSONName] {
            let backupData = try reader.readData(entry: backupEntry, maxBytes: ZipReader.maxMetadataBytes)
            var document = try decodeBackupJSON(backupData)

            var indexMap: [String: [ArchiveMediaIndexEntry]] = [:]
            if let indexEntry = entriesByPath[Self.archiveIndexJSONName],
               let indexData = try? reader.readData(entry: indexEntry, maxBytes: ZipReader.maxMetadataBytes),
               let index = try? decoder.decode(ArchiveBackupIndex.self, from: indexData) {
                for item in index.notes {
                    indexMap[BackupEntry.portableNoteKey(item.noteKey)] = item.media
                }
            }

            let manifestRows = try Self.readManifestRows(reader: reader, entriesByPath: entriesByPath)
            let rowsByNoteID = Dictionary(grouping: manifestRows.filter { !$0.noteID.isEmpty }, by: \.noteID)
            let rowsByFolder = Dictionary(grouping: manifestRows) { Self.parentDirectory(of: $0.file) }

            let presentPhotoIDs = Self.existingPhotoIdentifiers(
                for: document.notes.flatMap(\.mediaAssets).map(\.localIdentifier)
            )
            var usedNamesByFolder: [String: Set<String>] = [:]
            var stagedCommits: [(stagingDir: URL, targetDir: URL)] = []
            var committedDirs = Set<URL>()
            var allRestoredPaths = Set<String>()

            for noteIdx in document.notes.indices {
                var note = document.notes[noteIdx]
                let noteKey = BackupEntry.portableNoteKey(note.id)
                let folderHash = Self.stableFolderKey(for: noteKey)
                let noteStagingDir = stagingRoot.appendingPathComponent(folderHash, isDirectory: true)
                let noteTargetDir = restoredRoot.appendingPathComponent(folderHash, isDirectory: true)
                var usedNames = usedNamesByFolder[folderHash] ?? []
                var extractedAny = false

                if let indexedMedia = indexMap[noteKey], !indexedMedia.isEmpty {
                    var restoredAssets: [MediaAssetRecord] = []
                    var claimedOriginals = Set<Int>()
                    for mediaItem in indexedMedia {
                        let extracted = try Self.extractEntryPaths(
                            mediaItem.files,
                            from: reader,
                            entriesByPath: entriesByPath,
                            stagingDir: noteStagingDir,
                            targetDir: noteTargetDir,
                            usedNames: &usedNames,
                            remainingBudget: &remainingBudget
                        )
                        guard !extracted.isEmpty else { continue }
                        extractedAny = true
                        let finalPaths = extracted.map(\.targetPath)
                        let stagedURLs = extracted.map(\.stagingURL)
                        var record = await Self.makeRestoredMediaAsset(
                            sourceMediaID: mediaItem.sourceMediaID?.nilIfEmpty,
                            fileName: mediaItem.fileName,
                            isVideo: mediaItem.isVideo,
                            isLive: mediaItem.isLive,
                            finalPaths: finalPaths,
                            stagedURLs: stagedURLs,
                            createdAt: note.createdAt
                        )
                        // Only retain an existing Photos localIdentifier if that PHAsset
                        // actually exists on THIS device; otherwise keep the restored
                        // `file:` identifier so stale foreign IDs never block deletion.
                        if let existingIdx = Self.matchingOriginalAssetIndex(
                            for: mediaItem,
                            in: note.mediaAssets,
                            claimed: &claimedOriginals
                        ) {
                            let existing = note.mediaAssets[existingIdx]
                            if !existing.localIdentifier.isEmpty,
                               !existing.localIdentifier.hasPrefix("file:"),
                               presentPhotoIDs.contains(existing.localIdentifier) {
                                record.localIdentifier = existing.localIdentifier
                            }
                            if record.pixelWidth == nil { record.pixelWidth = existing.pixelWidth }
                            if record.pixelHeight == nil { record.pixelHeight = existing.pixelHeight }
                        }
                        restoredAssets.append(record)
                        allRestoredPaths.formUnion(finalPaths.map(Self.canonicalArchivePath))
                    }
                    if !restoredAssets.isEmpty {
                        note.mediaAssets = Self.mergeRestoredAssets(
                            existing: note.mediaAssets,
                            restored: restoredAssets,
                            presentPhotoIDs: presentPhotoIDs
                        )
                    }
                } else {
                    let expectedFolder = Self.folderName(for: note)
                    let matchingRows = (note.noteID.flatMap { rowsByNoteID[$0] }) ?? rowsByFolder[expectedFolder] ?? []
                    if !matchingRows.isEmpty {
                        let restoredAssets = try await Self.extractGroupedManifestAssets(
                            rows: matchingRows,
                            from: reader,
                            entriesByPath: entriesByPath,
                            stagingDir: noteStagingDir,
                            targetDir: noteTargetDir,
                            usedNames: &usedNames,
                            createdAt: note.createdAt,
                            remainingBudget: &remainingBudget
                        )
                        if !restoredAssets.isEmpty {
                            extractedAny = true
                            for asset in restoredAssets {
                                allRestoredPaths.formUnion(asset.archivePaths.map(Self.canonicalArchivePath))
                            }
                            note.mediaAssets = Self.mergeRestoredAssets(
                                existing: note.mediaAssets,
                                restored: restoredAssets,
                                presentPhotoIDs: presentPhotoIDs
                            )
                        }
                    }
                }

                usedNamesByFolder[folderHash] = usedNames
                if extractedAny, committedDirs.insert(noteTargetDir).inserted {
                    stagedCommits.append((noteStagingDir, noteTargetDir))
                }
                document.notes[noteIdx] = note
            }

            try Self.commitStagedDirectories(stagedCommits)
            document.verifiedRestoredPaths = allRestoredPaths
            document.isLegacyArchiveMetadata = false
            return document
        }

        // Path B: Legacy ZIP archive (`manifest.csv` + `<author>/<note>/media` + `<author>/<note>/caption.txt`).
        let manifestRows = try Self.readManifestRows(reader: reader, entriesByPath: entriesByPath)
        let rowsByFolder = Dictionary(grouping: manifestRows) { Self.parentDirectory(of: $0.file) }

        // Also discover text-only note folders containing `caption.txt` with no media rows.
        var allFolders = Set(rowsByFolder.keys).filter { !$0.isEmpty }
        for path in entriesByPath.keys where path.lowercased().hasSuffix("/caption.txt") {
            let folder = Self.parentDirectory(of: path)
            if !folder.isEmpty { allFolders.insert(folder) }
        }
        guard !allFolders.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }

        var restoredNotes: [StoredNote] = []
        var usedNamesByFolder: [String: Set<String>] = [:]
        var stagedCommits: [(stagingDir: URL, targetDir: URL)] = []
        var committedDirs = Set<URL>()
        var allRestoredPaths = Set<String>()

        for folder in allFolders.sorted() {
            let rows = rowsByFolder[folder] ?? []
            let inferred = Self.inferLegacyMetadata(folder: folder, rows: rows, reader: reader, entriesByPath: entriesByPath)
            let noteKey = inferred.noteID.map { "note:\($0)" } ?? "archive:\(Self.stableFolderKey(for: folder))"
            let folderHash = Self.stableFolderKey(for: noteKey)
            let noteStagingDir = stagingRoot.appendingPathComponent(folderHash, isDirectory: true)
            let noteTargetDir = restoredRoot.appendingPathComponent(folderHash, isDirectory: true)
            var usedNames = usedNamesByFolder[folderHash] ?? []

            let mediaAssets = try await Self.extractGroupedManifestAssets(
                rows: rows,
                from: reader,
                entriesByPath: entriesByPath,
                stagingDir: noteStagingDir,
                targetDir: noteTargetDir,
                usedNames: &usedNames,
                createdAt: inferred.createdAt,
                remainingBudget: &remainingBudget
            )
            usedNamesByFolder[folderHash] = usedNames
            if !mediaAssets.isEmpty {
                for asset in mediaAssets {
                    allRestoredPaths.formUnion(asset.archivePaths.map(Self.canonicalArchivePath))
                }
                if committedDirs.insert(noteTargetDir).inserted {
                    stagedCommits.append((noteStagingDir, noteTargetDir))
                }
            }
            guard !mediaAssets.isEmpty || !inferred.body.isEmpty || !inferred.title.isEmpty else { continue }

            let canonicalURL = inferred.noteID.map { "https://www.xiaohongshu.com/explore/\($0)" } ?? ""
            let note = StoredNote(
                id: noteKey,
                noteID: inferred.noteID,
                canonicalURL: canonicalURL,
                title: inferred.title,
                body: inferred.body,
                metadata: inferred.metadata,
                createdAt: inferred.createdAt,
                updatedAt: Date(),
                mediaAssets: mediaAssets,
                informationOnly: mediaAssets.isEmpty
            )
            restoredNotes.append(note)
        }

        guard !restoredNotes.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try Self.commitStagedDirectories(stagedCommits)
        var doc = BackupDocument(notes: restoredNotes)
        doc.verifiedRestoredPaths = allRestoredPaths
        doc.isLegacyArchiveMetadata = true
        return doc
    }

    private static func existingPhotoIdentifiers(for identifiers: [String]) -> Set<String> {
        let candidates = Array(Set(identifiers.filter { !$0.isEmpty && !$0.hasPrefix("file:") }))
        guard !candidates.isEmpty else { return [] }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return [] }
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: candidates, options: nil)
        var found = Set<String>()
        fetched.enumerateObjects { asset, _, _ in
            found.insert(asset.localIdentifier)
        }
        return found
    }

    private static func normalizedZipEntryMap(_ entries: [ZipReader.Entry]) -> (prefix: String, map: [String: ZipReader.Entry]) {
        var filtered: [(String, ZipReader.Entry)] = []
        for entry in entries {
            guard let clean = sanitizeRelativeArchivePath(entry.name) else { continue }
            if clean == "__MACOSX" || clean.hasPrefix("__MACOSX/") { continue }
            let last = (clean as NSString).lastPathComponent
            if last.hasPrefix("._") || last == ".DS_Store" { continue }
            filtered.append((clean, entry))
        }
        let map = Dictionary(filtered, uniquingKeysWith: { first, _ in first })
        if map[archiveBackupJSONName] != nil || map["manifest.csv"] != nil {
            return ("", map)
        }
        let firstComponents = Set(filtered.compactMap { $0.0.split(separator: "/").first.map(String.init) })
        if firstComponents.count == 1, let wrapper = firstComponents.first {
            let prefix = wrapper + "/"
            var unwrapped: [String: ZipReader.Entry] = [:]
            for (path, entry) in filtered where path.hasPrefix(prefix) {
                let tail = String(path.dropFirst(prefix.count))
                if !tail.isEmpty, unwrapped[tail] == nil {
                    unwrapped[tail] = entry
                }
            }
            if unwrapped[archiveBackupJSONName] != nil || unwrapped["manifest.csv"] != nil {
                return (prefix, unwrapped)
            }
        }
        return ("", map)
    }

    private static func readManifestRows(reader: ZipReader, entriesByPath: [String: ZipReader.Entry]) throws -> [ManifestRow] {
        guard let manifestEntry = entriesByPath["manifest.csv"] else {
            return []
        }
        let data = try reader.readData(entry: manifestEntry, maxBytes: ZipReader.maxMetadataBytes)
        guard let rawText = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let text = rawText.hasPrefix("\u{FEFF}") ? String(rawText.dropFirst()) : rawText
        let parsedRows = parseCSV(text)
        guard parsedRows.count > 1 else { return [] }
        var rows: [ManifestRow] = []
        for fields in parsedRows.dropFirst() {
            guard fields.count >= 7 else { continue }
            let rawFile = fields[0].trimmingCharacters(in: .whitespacesAndNewlines)
            if rawFile.isEmpty || rawFile == "# missing" { continue }
            // Preserve valid `#`-prefixed XHS author folders (e.g. `#穿搭博主/...`)
            // while still skipping actual comment rows that match no ZIP entry.
            let file = resolveManifestPath(rawFile, entriesByPath: entriesByPath)
            if rawFile.hasPrefix("#") && entriesByPath[file] == nil { continue }
            let noteID = unescapeCSVFormula(fields[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            let sourceMediaID = unescapeCSVFormula(fields[2]).trimmingCharacters(in: .whitespacesAndNewlines)
            let isVideo = fields[3].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true"
            let isLive = fields[4].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true"
            let component = fields[5].trimmingCharacters(in: .whitespacesAndNewlines)
            let bytes = Int64(fields[6].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            rows.append(ManifestRow(
                file: file,
                noteID: noteID,
                sourceMediaID: sourceMediaID,
                isVideo: isVideo,
                isLive: isLive,
                component: component,
                bytes: bytes
            ))
        }
        return rows
    }

    private static func resolveManifestPath(_ raw: String, entriesByPath: [String: ZipReader.Entry]) -> String {
        if let clean = sanitizeRelativeArchivePath(raw), entriesByPath[clean] != nil {
            return clean
        }
        let unescaped = unescapeCSVFormula(raw)
        if let clean = sanitizeRelativeArchivePath(unescaped), entriesByPath[clean] != nil {
            return clean
        }
        return sanitizeRelativeArchivePath(unescaped) ?? raw
    }

    private static func unescapeCSVFormula(_ value: String) -> String {
        if value.count >= 2, value.first == "'", let second = value.dropFirst().first, "=+-@\t\r".contains(second) {
            return String(value.dropFirst())
        }
        return value
    }

    internal static func parseCSV(_ input: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var inQuotes = false
        let chars = Array(input)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if inQuotes {
                if c == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" {
                        field.append("\"")
                        i += 2
                        continue
                    } else {
                        inQuotes = false
                    }
                } else {
                    field.append(c)
                }
            } else {
                if c == "\"" && field.isEmpty {
                    inQuotes = true
                } else if c == "," {
                    row.append(field)
                    field = ""
                } else if c == "\r" {
                    if i + 1 < chars.count && chars[i + 1] == "\n" { i += 1 }
                    row.append(field)
                    rows.append(row)
                    row = []
                    field = ""
                } else if c == "\n" {
                    row.append(field)
                    rows.append(row)
                    row = []
                    field = ""
                } else {
                    field.append(c)
                }
            }
            i += 1
        }
        if !field.isEmpty || !row.isEmpty {
            row.append(field)
            rows.append(row)
        }
        return rows
    }

    private static func parentDirectory(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }

    private static func stableFolderKey(for key: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private struct ExtractedFile {
        let stagingURL: URL
        let targetPath: String
    }

    private static func extractEntryPaths(
        _ paths: [String],
        from reader: ZipReader,
        entriesByPath: [String: ZipReader.Entry],
        stagingDir: URL,
        targetDir: URL,
        usedNames: inout Set<String>,
        remainingBudget: inout UInt64
    ) throws -> [ExtractedFile] {
        var result: [ExtractedFile] = []
        for rawPath in paths {
            let key = resolveManifestPath(rawPath, entriesByPath: entriesByPath)
            guard let entry = entriesByPath[key] else { continue }
            let rawName = (key as NSString).lastPathComponent
            let safeName = safeExtractedFilename(rawName, used: &usedNames)
            try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            let stagingURL = stagingDir.appendingPathComponent(safeName)
            try reader.extract(entry: entry, to: stagingURL, remainingBudget: &remainingBudget)
            let targetPath = targetDir.appendingPathComponent(safeName).path
            result.append(ExtractedFile(stagingURL: stagingURL, targetPath: targetPath))
        }
        return result
    }

    private static func sanitizeBaseFileNamePreservingExtension(_ raw: String, fallback: String) -> String {
        let leaf = (raw as NSString).lastPathComponent
        let rawExt = (leaf as NSString).pathExtension
        let safeExt = String(rawExt.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.prefix(10))
        let rawStem = rawExt.isEmpty ? leaf : (leaf as NSString).deletingPathExtension
        let sanitizedStem = FileArchiver.directoryComponent(rawStem, fallback: (fallback as NSString).deletingPathExtension.nilIfEmpty ?? "media")
        let maxStemChars = max(1, 70 - safeExt.count)
        let maxStemBytes = max(16, 165 - safeExt.utf8.count)
        var trimmedStem = String(sanitizedStem.prefix(maxStemChars))
        while trimmedStem.utf8.count > maxStemBytes && trimmedStem.count > 1 {
            trimmedStem.removeLast()
        }
        return safeExt.isEmpty ? trimmedStem : "\(trimmedStem).\(safeExt)"
    }

    private static func safeExtractedFilename(_ raw: String, used: inout Set<String>) -> String {
        let sanitized = sanitizeBaseFileNamePreservingExtension(raw, fallback: "media")
        let ext = (sanitized as NSString).pathExtension
        let stem = ext.isEmpty ? sanitized : (sanitized as NSString).deletingPathExtension
        var candidate = sanitized
        var counter = 2
        while !used.insert(candidate.lowercased()).inserted {
            candidate = ext.isEmpty ? "\(stem)_\(counter)" : "\(stem)_\(counter).\(ext)"
            counter += 1
        }
        return candidate
    }

    private static func normalizedLiveStem(of filePath: String) -> String {
        let leaf = (filePath as NSString).lastPathComponent
        var stem = (leaf as NSString).deletingPathExtension.lowercased()
        if stem.hasSuffix("_motion") {
            stem = String(stem.dropLast("_motion".count))
        }
        return stem
    }

    private static func extractGroupedManifestAssets(
        rows: [ManifestRow],
        from reader: ZipReader,
        entriesByPath: [String: ZipReader.Entry],
        stagingDir: URL,
        targetDir: URL,
        usedNames: inout Set<String>,
        createdAt: Date,
        remainingBudget: inout UInt64
    ) async throws -> [MediaAssetRecord] {
        struct MediaGroup {
            var sourceMediaID: String?
            var isVideo: Bool
            var isLive: Bool
            var hasStill: Bool
            var hasPairedMotion: Bool
            var primaryFileName: String
            var stem: String
            var files: [String]
        }
        var groups: [MediaGroup] = []
        var indexBySourceID: [String: Int] = [:]

        for row in rows {
            let rowStem = normalizedLiveStem(of: row.file)
            if row.component == "pairedVideo" {
                if !row.sourceMediaID.isEmpty, let existingIdx = indexBySourceID[row.sourceMediaID],
                   !groups[existingIdx].hasPairedMotion {
                    groups[existingIdx].files.append(row.file)
                    groups[existingIdx].isLive = true
                    groups[existingIdx].hasPairedMotion = true
                    continue
                }
                if let stemMatch = groups.firstIndex(where: {
                    !$0.isVideo && $0.hasStill && !$0.hasPairedMotion && !$0.stem.isEmpty && $0.stem == rowStem
                        && (row.sourceMediaID.isEmpty || $0.sourceMediaID == nil || $0.sourceMediaID == row.sourceMediaID)
                }) {
                    groups[stemMatch].files.append(row.file)
                    groups[stemMatch].isLive = true
                    groups[stemMatch].hasPairedMotion = true
                    continue
                }
                if let lastIdx = groups.indices.last,
                   !groups[lastIdx].isVideo,
                   groups[lastIdx].isLive,
                   groups[lastIdx].hasStill,
                   !groups[lastIdx].hasPairedMotion,
                   (row.sourceMediaID.isEmpty || groups[lastIdx].sourceMediaID == nil || groups[lastIdx].sourceMediaID == row.sourceMediaID) {
                    groups[lastIdx].files.append(row.file)
                    groups[lastIdx].hasPairedMotion = true
                    continue
                }
            }
            if row.component == "photo" {
                if !row.sourceMediaID.isEmpty, let existingIdx = indexBySourceID[row.sourceMediaID],
                   groups[existingIdx].hasPairedMotion, !groups[existingIdx].hasStill {
                    groups[existingIdx].files.insert(row.file, at: 0)
                    groups[existingIdx].isVideo = false
                    groups[existingIdx].hasStill = true
                    groups[existingIdx].primaryFileName = (row.file as NSString).lastPathComponent
                    continue
                }
                if row.isLive, let stemMatch = groups.firstIndex(where: {
                    !$0.isVideo && $0.hasPairedMotion && !$0.hasStill && !$0.stem.isEmpty && $0.stem == rowStem
                        && (row.sourceMediaID.isEmpty || $0.sourceMediaID == nil || $0.sourceMediaID == row.sourceMediaID)
                }) {
                    groups[stemMatch].files.insert(row.file, at: 0)
                    groups[stemMatch].isVideo = false
                    groups[stemMatch].hasStill = true
                    groups[stemMatch].primaryFileName = (row.file as NSString).lastPathComponent
                    continue
                }
            }
            let fileName = (row.file as NSString).lastPathComponent
            let isPairedMotion = row.component == "pairedVideo"
            let isStandaloneVideo = row.component == "video" || (row.isVideo && !isPairedMotion)
            let group = MediaGroup(
                sourceMediaID: row.sourceMediaID.nilIfEmpty,
                isVideo: isStandaloneVideo,
                isLive: row.isLive || isPairedMotion,
                hasStill: !isStandaloneVideo && !isPairedMotion,
                hasPairedMotion: isPairedMotion,
                primaryFileName: fileName,
                stem: rowStem,
                files: [row.file]
            )
            if let sourceID = group.sourceMediaID, indexBySourceID[sourceID] == nil {
                indexBySourceID[sourceID] = groups.count
            }
            groups.append(group)
        }

        var assets: [MediaAssetRecord] = []
        for group in groups {
            let extracted = try extractEntryPaths(
                group.files,
                from: reader,
                entriesByPath: entriesByPath,
                stagingDir: stagingDir,
                targetDir: targetDir,
                usedNames: &usedNames,
                remainingBudget: &remainingBudget
            )
            guard !extracted.isEmpty else { continue }
            let record = await makeRestoredMediaAsset(
                sourceMediaID: group.sourceMediaID,
                fileName: group.primaryFileName,
                isVideo: group.isVideo,
                isLive: group.isLive && extracted.count >= 2,
                finalPaths: extracted.map(\.targetPath),
                stagedURLs: extracted.map(\.stagingURL),
                createdAt: createdAt
            )
            assets.append(record)
        }
        return assets
    }

    private static func makeRestoredMediaAsset(
        sourceMediaID: String?,
        fileName: String,
        isVideo: Bool,
        isLive: Bool,
        finalPaths: [String],
        stagedURLs: [URL],
        createdAt: Date
    ) async -> MediaAssetRecord {
        let dims = await probeDimensions(of: stagedURLs, isVideo: isVideo)
        let totalBytes = stagedURLs.reduce(Int64(0)) { $0 + byteCount(of: $1) }
        var record = MediaAssetRecord(
            localIdentifier: "file:" + finalPaths.joined(separator: "\n"),
            fileName: fileName.isEmpty ? (stagedURLs.first?.lastPathComponent ?? "media") : fileName,
            isVideo: isVideo,
            pixelWidth: dims?.width,
            pixelHeight: dims?.height,
            byteCount: totalBytes > 0 ? totalBytes : nil,
            createdAt: createdAt
        )
        record.sourceMediaID = sourceMediaID
        record.filesPaths = finalPaths
        record.isLive = isLive ? true : nil
        return record
    }

    private static func probeDimensions(of urls: [URL], isVideo: Bool) async -> (width: Int, height: Int)? {
        if !isVideo {
            for url in urls where !MediaFileValidator.isVideoFile(url) {
                if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                   let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                   let w = props[kCGImagePropertyPixelWidth] as? Int,
                   let h = props[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0 {
                    let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
                    if [5, 6, 7, 8].contains(orientation) {
                        return (h, w)
                    }
                    return (w, h)
                }
            }
        }
        for url in urls where MediaFileValidator.isVideoFile(url) {
            let asset = AVURLAsset(url: url)
            if let track = try? await asset.loadTracks(withMediaType: .video).first,
               let natural = try? await track.load(.naturalSize),
               let transform = try? await track.load(.preferredTransform) {
                let transformed = natural.applying(transform)
                let w = Int(abs(transformed.width).rounded())
                let h = Int(abs(transformed.height).rounded())
                if w > 0, h > 0 { return (w, h) }
            }
        }
        return nil
    }

    private static func matchingOriginalAssetIndex(
        for item: ArchiveMediaIndexEntry,
        in existing: [MediaAssetRecord],
        claimed: inout Set<Int>
    ) -> Int? {
        if let sourceID = item.sourceMediaID?.nilIfEmpty,
           let idx = existing.indices.first(where: {
               !claimed.contains($0) && existing[$0].sourceMediaID == sourceID && existing[$0].isVideo == item.isVideo
           }) {
            claimed.insert(idx)
            return idx
        }
        if !item.fileName.isEmpty,
           let idx = existing.indices.first(where: {
               !claimed.contains($0)
                   && existing[$0].fileName.caseInsensitiveCompare(item.fileName) == .orderedSame
                   && existing[$0].isVideo == item.isVideo
                   && (item.sourceMediaID == nil || existing[$0].sourceMediaID == nil || existing[$0].sourceMediaID == item.sourceMediaID)
           }) {
            claimed.insert(idx)
            return idx
        }
        return nil
    }

    private static func mergeRestoredAssets(
        existing: [MediaAssetRecord],
        restored: [MediaAssetRecord],
        presentPhotoIDs: Set<String>
    ) -> [MediaAssetRecord] {
        // Keep only non-empty, non-bare-"file:" records from backup.json.
        var result = existing.filter { !$0.localIdentifier.isEmpty && $0.localIdentifier != "file:" }
        let initialCount = result.count
        var claimed = Set<Int>()

        for asset in restored {
            var matchedIdx: Int?
            if !asset.localIdentifier.isEmpty && !asset.localIdentifier.hasPrefix("file:") {
                matchedIdx = (0..<initialCount).first(where: {
                    !claimed.contains($0) && result[$0].localIdentifier == asset.localIdentifier
                })
            }
            if matchedIdx == nil, let sourceID = asset.sourceMediaID?.nilIfEmpty {
                matchedIdx = (0..<initialCount).first(where: {
                    !claimed.contains($0) && result[$0].sourceMediaID == sourceID && result[$0].isVideo == asset.isVideo
                })
            }
            if matchedIdx == nil, !asset.fileName.isEmpty {
                matchedIdx = (0..<initialCount).first(where: {
                    !claimed.contains($0)
                        && result[$0].isVideo == asset.isVideo
                        && result[$0].fileName.caseInsensitiveCompare(asset.fileName) == .orderedSame
                        && (asset.sourceMediaID == nil || result[$0].sourceMediaID == nil || result[$0].sourceMediaID == asset.sourceMediaID)
                })
            }
            if let idx = matchedIdx {
                claimed.insert(idx)
                var merged = result[idx]
                merged.filesPaths = asset.filesPaths
                if merged.localIdentifier.isEmpty || merged.localIdentifier == "file:"
                    || (!merged.localIdentifier.hasPrefix("file:") && !presentPhotoIDs.contains(merged.localIdentifier)) {
                    merged.localIdentifier = asset.localIdentifier
                }
                if merged.sourceMediaID == nil { merged.sourceMediaID = asset.sourceMediaID }
                if merged.pixelWidth == nil { merged.pixelWidth = asset.pixelWidth }
                if merged.pixelHeight == nil { merged.pixelHeight = asset.pixelHeight }
                if merged.byteCount == nil { merged.byteCount = asset.byteCount }
                if merged.isLive == nil { merged.isLive = asset.isLive }
                result[idx] = merged
            } else {
                result.append(asset)
            }
        }
        return result
    }

    private struct InferredLegacyNote {
        let noteID: String?
        let title: String
        let body: String
        let metadata: NoteMetadata
        let createdAt: Date
    }

    private static func inferLegacyMetadata(
        folder: String,
        rows: [ManifestRow],
        reader: ZipReader,
        entriesByPath: [String: ZipReader.Entry]
    ) -> InferredLegacyNote {
        let parts = folder.split(separator: "/").map(String.init)
        let authorDir = parts.count >= 2 ? parts[0] : ""
        let noteDir = parts.last ?? folder

        // 1. Note ID from manifest.csv first, falling back to trailing 24-hex suffix on folder name.
        var noteID = rows.first(where: { !$0.noteID.isEmpty })?.noteID
        if noteID == nil {
            if noteDir.count == 24, isHex24(noteDir) {
                noteID = noteDir
            } else if let underscore = noteDir.lastIndex(of: "_") {
                let tail = String(noteDir[noteDir.index(after: underscore)...])
                if isHex24(tail) { noteID = tail }
            }
        }

        // 2. Title from noteDir minus trailing `_<noteID>`.
        var title = noteDir
        if let id = noteID {
            if title == id {
                title = ""
            } else if title.hasSuffix("_" + id) {
                title = String(title.dropLast(id.count + 1))
            }
        }

        // 3. Author name & userId from `<userName>_<userId>`.
        var userName: String?
        var userId: String?
        var profileURL: URL?
        if !authorDir.isEmpty && authorDir != "unknown-author" {
            if let underscore = authorDir.lastIndex(of: "_") {
                let tail = String(authorDir[authorDir.index(after: underscore)...])
                if isHex24(tail) {
                    userId = tail
                    let namePart = String(authorDir[..<underscore]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !namePart.isEmpty { userName = namePart }
                    profileURL = URL(string: "https://www.xiaohongshu.com/user/profile/\(tail)")
                } else {
                    userName = authorDir
                }
            } else if isHex24(authorDir) {
                userId = authorDir
                profileURL = URL(string: "https://www.xiaohongshu.com/user/profile/\(authorDir)")
            } else {
                userName = authorDir
            }
        }

        // 4. Body from `<folder>/caption.txt`, falling back to any `.txt` / `.md` caption in `<folder>/`.
        var body = ""
        if let captionEntry = entriesByPath[folder + "/caption.txt"],
           let data = try? reader.readData(entry: captionEntry, maxBytes: ZipReader.maxMetadataBytes),
           let text = String(data: data, encoding: .utf8) {
            body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            let folderPrefix = folder + "/"
            let textCandidate = entriesByPath.keys.sorted().first { key in
                guard key.hasPrefix(folderPrefix) else { return false }
                let rest = String(key.dropFirst(folderPrefix.count))
                guard !rest.contains("/") else { return false }
                let ext = (rest as NSString).pathExtension.lowercased()
                return ext == "txt" || ext == "md"
            }
            if let key = textCandidate,
               let entry = entriesByPath[key],
               let data = try? reader.readData(entry: entry, maxBytes: ZipReader.maxMetadataBytes),
               let text = String(data: data, encoding: .utf8) {
                body = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        // 5. Timestamp from earliest entry's DOS modification time (if valid).
        let dates: [Date] = rows.compactMap { entriesByPath[$0.file]?.modifiedAt }
        let createdAt = dates.min() ?? entriesByPath[folder + "/caption.txt"]?.modifiedAt ?? Date()

        let metadata = NoteMetadata(userName: userName, userId: userId, profileURL: profileURL)
        return InferredLegacyNote(noteID: noteID, title: title, body: body, metadata: metadata, createdAt: createdAt)
    }

    private static func isHex24(_ value: String) -> Bool {
        guard value.count == 24 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57) ||
            (scalar.value >= 65 && scalar.value <= 70) ||
            (scalar.value >= 97 && scalar.value <= 102)
        }
    }

    private static func commitStagedDirectories(_ commits: [(stagingDir: URL, targetDir: URL)]) throws {
        let fm = FileManager.default
        for (stagingDir, targetDir) in commits {
            try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
            let files = (try? fm.contentsOfDirectory(at: stagingDir, includingPropertiesForKeys: nil)) ?? []
            for file in files {
                let destination = targetDir.appendingPathComponent(file.lastPathComponent)
                if fm.fileExists(atPath: destination.path) {
                    _ = try fm.replaceItemAt(destination, withItemAt: file)
                } else {
                    try fm.moveItem(at: file, to: destination)
                }
            }
        }
    }

    /// Re-writes avatar bytes into the local cache after an import, so restored
    /// notes show author images offline.
    func restoreAvatars(_ avatars: [BackupAvatar]) async {
        for avatar in avatars {
            guard let url = URL(string: avatar.url) else { continue }
            _ = try? await AuthorAvatarStore.shared.store(data: avatar.data, for: url)
        }
    }

    // MARK: - Storage

    func usage(previewCacheBytes: Int64) -> StorageUsage {
        var usage = StorageUsage()
        usage.previews = previewCacheBytes + Self.size(of: MediaDiskThumbnailCache.defaultDirectory)
        usage.avatars = Self.size(of: Self.supportDirectory("AuthorAvatars"))
        usage.pending = Self.size(of: Self.supportDirectory("Transfers"))
            + Self.size(of: Self.supportDirectory("BackgroundTransfers"))
        usage.restored = Self.size(of: Self.restoredArchivesRoot)
        return usage
    }

    func clearPreviews() async {
        await ArchiveMediaLoader.shared.clearThumbnails()
        await MediaDiskThumbnailCache.shared.removeAll()
        URLCache.shared.removeAllCachedResponses()
    }

    // MARK: - Helpers

    private static func supportDirectory(_ name: String) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(name, isDirectory: true)
    }

    static func size(of directory: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey])
            guard values?.isRegularFile == true else { continue }
            total += Int64(values?.totalFileAllocatedSize ?? values?.fileSize ?? 0)
        }
        return total
    }

    static func folderName(for note: StoredNote) -> String {
        let author = FileArchiver.directoryComponent(
            [note.metadata.userName, note.metadata.userId].compactMap { $0 }.joined(separator: "_"),
            fallback: "unknown-author")
        let title = note.noteID.map { note.title.isEmpty ? $0 : note.title + "_" + $0 } ?? note.title
        let folder = FileArchiver.directoryComponent(title.nilIfEmpty ?? note.canonicalURL, fallback: note.id)
        return author + "/" + folder
    }

    private static let knownFileExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "avif", "tif", "tiff", "bmp",
        "mp4", "mov", "m4v", "webm", "mkv", "avi", "3gp", "txt", "md", "json", "csv"
    ]

    internal static func unique(_ base: String, in used: inout Set<String>, keepingExtensionOf url: URL) -> String {
        let ext = url.pathExtension
        let suffix = ext.isEmpty ? "" : "." + ext
        var stem = base
        if !suffix.isEmpty {
            let existingExt = (base as NSString).pathExtension
            if !existingExt.isEmpty &&
                (existingExt.caseInsensitiveCompare(ext) == .orderedSame
                 || knownFileExtensions.contains(existingExt.lowercased())) {
                stem = (base as NSString).deletingPathExtension
            }
        }
        var candidate = stem + suffix
        var counter = 2
        while used.contains(candidate) {
            candidate = stem + "_" + String(counter) + suffix
            counter += 1
        }
        used.insert(candidate)
        return candidate
    }

    private static func escapeCSV(_ value: String) -> String {
        var safe = value
        if let first = safe.first, "=+-@\t\r".contains(first) {
            safe = "'" + safe
        }
        guard safe.contains(",") || safe.contains("\"") || safe.contains("\n") || safe.contains("\r") else { return safe }
        return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - ZIP

/// A stored (uncompressed) ZIP writer. Media files are already compressed, so
/// storing them avoids a second pass over hundreds of megabytes.
final class ZipWriter {
    private struct Entry {
        let name: Data
        let crc: UInt32
        let size: UInt32
        let offset: UInt32
        let dosTime: UInt16
        let dosDate: UInt16
    }

    private let handle: FileHandle
    private var entries: [Entry] = []
    private var closed = false

    init(url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
    }

    deinit { try? handle.close() }

    func add(file: URL, name: String) throws {
        let timestamp = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
        let fileSize = UInt64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        guard entries.count < Int(UInt16.max) else { throw BackupError.zipTooLarge(name) }
        guard fileSize < UInt64(UInt32.max) else { throw BackupError.zipTooLarge(name) }
        let nameData = Data(name.utf8)
        guard nameData.count < Int(UInt16.max) else { throw BackupError.zipTooLarge(name) }
        let currentOffset = handle.offsetInFile
        let localHeaderSize = UInt64(30 + nameData.count)
        guard currentOffset < UInt64(UInt32.max),
              currentOffset + localHeaderSize + fileSize < UInt64(UInt32.max) else {
            throw BackupError.zipTooLarge(name)
        }

        // Stream CRC32 first in 1MB chunks so multi-hundred-MB videos never OOM.
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        var crcState: UInt32 = 0xFFFF_FFFF
        var actualSize: UInt64 = 0
        let chunkSize = 1024 * 1024
        while true {
            let chunk: Data? = try autoreleasepool { try reader.read(upToCount: chunkSize) }
            guard let chunk, !chunk.isEmpty else { break }
            crcState = CRC32.update(crcState, with: chunk)
            actualSize += UInt64(chunk.count)
            guard actualSize < UInt64(UInt32.max) else { throw BackupError.zipTooLarge(name) }
        }
        let crc = crcState ^ 0xFFFF_FFFF
        let size = UInt32(actualSize)
        let offset = UInt32(currentOffset)
        let (time, date) = Self.dosTimestamp(timestamp)

        var header = Data()
        header.appendLE(UInt32(0x0403_4B50))
        header.appendLE(UInt16(20))
        header.appendLE(UInt16(0x0800))
        header.appendLE(UInt16(0))
        header.appendLE(time)
        header.appendLE(date)
        header.appendLE(crc)
        header.appendLE(size)
        header.appendLE(size)
        header.appendLE(UInt16(nameData.count))
        header.appendLE(UInt16(0))
        header.append(nameData)
        try handle.write(contentsOf: header)

        try reader.seek(toOffset: 0)
        while true {
            let chunk: Data? = try autoreleasepool { try reader.read(upToCount: chunkSize) }
            guard let chunk, !chunk.isEmpty else { break }
            try handle.write(contentsOf: chunk)
        }
        entries.append(Entry(name: nameData, crc: crc, size: size, offset: offset, dosTime: time, dosDate: date))
    }

    func add(data: Data, name: String) throws {
        try add(data: data, name: name, timestamp: Date())
    }

    private func add(data: Data, name: String, timestamp: Date) throws {
        guard entries.count < Int(UInt16.max) else { throw BackupError.zipTooLarge(name) }
        guard UInt64(data.count) < UInt64(UInt32.max) else { throw BackupError.zipTooLarge(name) }
        let nameData = Data(name.utf8)
        guard nameData.count < Int(UInt16.max) else { throw BackupError.zipTooLarge(name) }
        let currentOffset = handle.offsetInFile
        guard currentOffset < UInt64(UInt32.max),
              currentOffset + UInt64(30 + nameData.count + data.count) < UInt64(UInt32.max) else {
            throw BackupError.zipTooLarge(name)
        }
        let crc = CRC32.checksum(data)
        let size = UInt32(data.count)
        let offset = UInt32(currentOffset)
        let (time, date) = Self.dosTimestamp(timestamp)

        var header = Data()
        header.appendLE(UInt32(0x0403_4B50))
        header.appendLE(UInt16(20))
        header.appendLE(UInt16(0x0800))
        header.appendLE(UInt16(0))
        header.appendLE(time)
        header.appendLE(date)
        header.appendLE(crc)
        header.appendLE(size)
        header.appendLE(size)
        header.appendLE(UInt16(nameData.count))
        header.appendLE(UInt16(0))
        header.append(nameData)
        try handle.write(contentsOf: header)
        try handle.write(contentsOf: data)
        entries.append(Entry(name: nameData, crc: crc, size: size, offset: offset, dosTime: time, dosDate: date))
    }

    func close() throws {
        guard !closed else { return }
        closed = true
        let rawOffset = handle.offsetInFile
        guard rawOffset < UInt64(UInt32.max), entries.count <= Int(UInt16.max) else {
            throw BackupError.zipTooLarge("archive")
        }
        let directoryOffset = UInt32(rawOffset)
        var directory = Data()
        for entry in entries {
            directory.appendLE(UInt32(0x0201_4B50))
            directory.appendLE(UInt16(20))
            directory.appendLE(UInt16(20))
            directory.appendLE(UInt16(0x0800))
            directory.appendLE(UInt16(0))
            directory.appendLE(entry.dosTime)
            directory.appendLE(entry.dosDate)
            directory.appendLE(entry.crc)
            directory.appendLE(entry.size)
            directory.appendLE(entry.size)
            directory.appendLE(UInt16(entry.name.count))
            directory.appendLE(UInt16(0))
            directory.appendLE(UInt16(0))
            directory.appendLE(UInt16(0))
            directory.appendLE(UInt16(0))
            directory.appendLE(UInt32(0))
            directory.appendLE(entry.offset)
            directory.append(entry.name)
        }
        guard UInt64(directory.count) < UInt64(UInt32.max) else {
            throw BackupError.zipTooLarge("archive")
        }
        try handle.write(contentsOf: directory)
        let directorySize = UInt32(directory.count)

        var end = Data()
        end.appendLE(UInt32(0x0605_4B50))
        end.appendLE(UInt16(0))
        end.appendLE(UInt16(0))
        end.appendLE(UInt16(entries.count))
        end.appendLE(UInt16(entries.count))
        end.appendLE(directorySize)
        end.appendLE(directoryOffset)
        end.appendLE(UInt16(0))
        try handle.write(contentsOf: end)
        try handle.close()
    }

    internal static func dosTimestamp(_ date: Date) -> (UInt16, UInt16) {
        let components = Calendar(identifier: .gregorian).dateComponents(
            [.year, .month, .day, .hour, .minute, .second], from: date)
        let year = min(2107, max(1980, components.year ?? 1980)) - 1980
        let month = min(12, max(1, components.month ?? 1))
        let dayOfMonth = min(31, max(1, components.day ?? 1))
        let hour = min(23, max(0, components.hour ?? 0))
        let minute = min(59, max(0, components.minute ?? 0))
        let second = min(59, max(0, components.second ?? 0))
        let time = UInt16((hour << 11) | (minute << 5) | (second / 2))
        let day = UInt16((year << 9) | (month << 5) | dayOfMonth)
        return (time, day)
    }
}

/// Streaming pure-Swift ZIP reader supporting Stored (0) and Deflate (8)
/// entries with Central Directory parsing, CRC32 checks, symlink rejection,
/// zip-slip protection, and bounded memory/size budgets.
final class ZipReader {
    static let maxEntryCount = 20_000
    static let maxMetadataBytes: UInt64 = 64 * 1024 * 1024
    static let maxTotalArchiveBytes: UInt64 = 16 * 1024 * 1024 * 1024

    struct Entry: Sendable {
        let name: String
        let method: UInt16
        let crc: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
        let modifiedAt: Date?
    }

    private let url: URL
    private let fileSize: UInt64
    let entries: [Entry]

    init(url: URL) throws {
        self.url = url
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        guard size >= 22 else { throw CocoaError(.fileReadCorruptFile) }
        self.fileSize = size

        let tailSize = min(size, 65_557)
        try handle.seek(toOffset: size - tailSize)
        guard let tail = try handle.read(upToCount: Int(tailSize)), tail.count >= 22 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        // Find End-of-Central-Directory (0x06054B50) scanning backward.
        var eocdIndex: Int?
        var pos = tail.count - 22
        while pos >= 0 {
            if tail[pos] == 0x50 && tail[pos + 1] == 0x4B && tail[pos + 2] == 0x05 && tail[pos + 3] == 0x06 {
                let commentLen = Int(tail.readUInt16LE(at: pos + 20))
                if pos + 22 + commentLen == tail.count {
                    eocdIndex = pos
                    break
                }
            }
            pos -= 1
        }
        guard let eocdOffsetInTail = eocdIndex else {
            throw CocoaError(.fileReadCorruptFile)
        }

        let diskNumber = tail.readUInt16LE(at: eocdOffsetInTail + 4)
        let cdDisk = tail.readUInt16LE(at: eocdOffsetInTail + 6)
        let entriesOnDisk = tail.readUInt16LE(at: eocdOffsetInTail + 8)
        var totalEntries = UInt64(tail.readUInt16LE(at: eocdOffsetInTail + 10))
        var cdSize = UInt64(tail.readUInt32LE(at: eocdOffsetInTail + 12))
        var cdOffset = UInt64(tail.readUInt32LE(at: eocdOffsetInTail + 16))

        let needsZip64 = diskNumber == 0xFFFF || cdDisk == 0xFFFF || entriesOnDisk == 0xFFFF
            || totalEntries == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF
        if needsZip64 {
            let eocdAbsolute = (size - tailSize) + UInt64(eocdOffsetInTail)
            guard eocdAbsolute >= 20 else { throw CocoaError(.fileReadCorruptFile) }
            try handle.seek(toOffset: eocdAbsolute - 20)
            guard let locator = try handle.read(upToCount: 20),
                  locator.count == 20,
                  locator.readUInt32LE(at: 0) == 0x0706_4B50 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let z64Offset = locator.readUInt64LE(at: 8)
            guard size >= 56, z64Offset <= size - 56 else { throw CocoaError(.fileReadCorruptFile) }
            try handle.seek(toOffset: z64Offset)
            guard let z64 = try handle.read(upToCount: 56),
                  z64.count == 56,
                  z64.readUInt32LE(at: 0) == 0x0606_4B50,
                  z64.readUInt32LE(at: 16) == 0,
                  z64.readUInt32LE(at: 20) == 0 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            totalEntries = z64.readUInt64LE(at: 32)
            cdSize = z64.readUInt64LE(at: 40)
            cdOffset = z64.readUInt64LE(at: 48)
        } else {
            guard diskNumber == 0 && cdDisk == 0 else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }

        guard totalEntries <= UInt64(Self.maxEntryCount),
              cdSize <= Self.maxMetadataBytes,
              cdOffset <= size,
              cdSize <= size - cdOffset else {
            throw CocoaError(.fileReadCorruptFile)
        }

        try handle.seek(toOffset: cdOffset)
        guard let cd = try handle.read(upToCount: Int(cdSize)), cd.count == Int(cdSize) else {
            throw CocoaError(.fileReadCorruptFile)
        }

        var parsed: [Entry] = []
        parsed.reserveCapacity(Int(totalEntries))
        var cursor = 0
        for _ in 0..<Int(totalEntries) {
            guard cursor + 46 <= cd.count,
                  cd.readUInt32LE(at: cursor) == 0x0201_4B50 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let versionMadeBy = cd.readUInt16LE(at: cursor + 4)
            let flags = cd.readUInt16LE(at: cursor + 8)
            let method = cd.readUInt16LE(at: cursor + 10)
            let dosTime = cd.readUInt16LE(at: cursor + 12)
            let dosDate = cd.readUInt16LE(at: cursor + 14)
            let crc = cd.readUInt32LE(at: cursor + 16)
            var compressedSize = UInt64(cd.readUInt32LE(at: cursor + 20))
            var uncompressedSize = UInt64(cd.readUInt32LE(at: cursor + 24))
            let nameLen = Int(cd.readUInt16LE(at: cursor + 28))
            let extraLen = Int(cd.readUInt16LE(at: cursor + 30))
            let commentLen = Int(cd.readUInt16LE(at: cursor + 32))
            let externalAttrs = cd.readUInt32LE(at: cursor + 38)
            var localHeaderOffset = UInt64(cd.readUInt32LE(at: cursor + 42))

            let nameStart = cursor + 46
            let extraStart = nameStart + nameLen
            let nextCursor = extraStart + extraLen + commentLen
            guard nextCursor <= cd.count else { throw CocoaError(.fileReadCorruptFile) }

            // Reject encrypted entries.
            guard (flags & 0x0001) == 0 else { throw CocoaError(.fileReadCorruptFile) }

            let nameSlice = cd[nameStart..<extraStart]
            // Parse ZIP64 (0x0001) and Info-ZIP Unicode Path (0x7075) extra fields.
            var unicodePathName: String?
            do {
                var ePos = extraStart
                let eEnd = extraStart + extraLen
                while ePos + 4 <= eEnd {
                    let headerID = cd.readUInt16LE(at: ePos)
                    let dataSize = Int(cd.readUInt16LE(at: ePos + 2))
                    let bodyStart = ePos + 4
                    guard bodyStart + dataSize <= eEnd else { break }
                    if headerID == 0x0001,
                       (uncompressedSize == 0xFFFF_FFFF || compressedSize == 0xFFFF_FFFF || localHeaderOffset == 0xFFFF_FFFF) {
                        var fPos = bodyStart
                        if uncompressedSize == 0xFFFF_FFFF, fPos + 8 <= bodyStart + dataSize {
                            uncompressedSize = cd.readUInt64LE(at: fPos); fPos += 8
                        }
                        if compressedSize == 0xFFFF_FFFF, fPos + 8 <= bodyStart + dataSize {
                            compressedSize = cd.readUInt64LE(at: fPos); fPos += 8
                        }
                        if localHeaderOffset == 0xFFFF_FFFF, fPos + 8 <= bodyStart + dataSize {
                            localHeaderOffset = cd.readUInt64LE(at: fPos)
                        }
                    } else if headerID == 0x7075, dataSize >= 5, cd[bodyStart] == 1 {
                        let expectedNameCRC = cd.readUInt32LE(at: bodyStart + 1)
                        if CRC32.checksum(Data(nameSlice)) == expectedNameCRC {
                            unicodePathName = String(data: cd[(bodyStart + 5)..<(bodyStart + dataSize)], encoding: .utf8)
                        }
                    }
                    ePos = bodyStart + dataSize
                }
            }

            let nameData = Data(nameSlice)
            let rawName = unicodePathName
                ?? String(data: nameData, encoding: .utf8)
                ?? Self.decodeGB18030(nameData)
                ?? String(data: nameData, encoding: .isoLatin1)
            guard let name = rawName else { throw CocoaError(.fileReadCorruptFile) }

            // Skip directory entries (POSIX `/` or Windows `\`) and `.` placeholder.
            if name.hasSuffix("/") || name.hasSuffix("\\") || name == "." {
                cursor = nextCursor
                continue
            }

            // Reject Unix (3) and macOS/Darwin (19) symlinks (S_IFLNK = 0o120000) and zip-slip paths.
            let hostOS = versionMadeBy >> 8
            if hostOS == 3 || hostOS == 19 {
                let mode = (externalAttrs >> 16) & 0xF000
                if mode == 0xA000 { throw CocoaError(.fileReadCorruptFile) }
            }
            guard BackupService.sanitizeRelativeArchivePath(name) != nil else {
                throw CocoaError(.fileReadCorruptFile)
            }
            guard method == 0 || method == 8 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            if method == 0 && compressedSize != uncompressedSize {
                throw CocoaError(.fileReadCorruptFile)
            }
            guard size >= 30, localHeaderOffset <= size - 30 else {
                throw CocoaError(.fileReadCorruptFile)
            }

            parsed.append(Entry(
                name: name,
                method: method,
                crc: crc,
                compressedSize: compressedSize,
                uncompressedSize: uncompressedSize,
                localHeaderOffset: localHeaderOffset,
                modifiedAt: Self.date(fromDOSTime: dosTime, date: dosDate)
            ))
            cursor = nextCursor
        }
        self.entries = parsed
    }

    func readData(entry: Entry, maxBytes: UInt64) throws -> Data {
        guard entry.uncompressedSize <= maxBytes else {
            throw BackupError.zipTooLarge(entry.name)
        }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("zip-read-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        var budget = maxBytes
        try extract(entry: entry, to: temp, remainingBudget: &budget)
        return try Data(contentsOf: temp)
    }

    func extract(entry: Entry, to destination: URL, remainingBudget: inout UInt64) throws {
        guard entry.uncompressedSize <= remainingBudget else {
            throw BackupError.zipTooLarge(entry.name)
        }
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        try reader.seek(toOffset: entry.localHeaderOffset)
        guard let localHeader = try reader.read(upToCount: 30),
              localHeader.count == 30,
              localHeader.readUInt32LE(at: 0) == 0x0403_4B50 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let localNameLen = UInt64(localHeader.readUInt16LE(at: 26))
        let localExtraLen = UInt64(localHeader.readUInt16LE(at: 28))
        let headerTotal = 30 + localNameLen + localExtraLen
        guard entry.localHeaderOffset <= fileSize,
              headerTotal <= fileSize - entry.localHeaderOffset else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let dataOffset = entry.localHeaderOffset + headerTotal
        guard entry.compressedSize <= fileSize - dataOffset else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try reader.seek(toOffset: dataOffset)

        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        guard fm.createFile(atPath: destination.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        var succeeded = false
        defer { if !succeeded { try? fm.removeItem(at: destination) } }

        let writer = try FileHandle(forWritingTo: destination)
        defer { try? writer.close() }

        var crcState: UInt32 = 0xFFFF_FFFF
        var totalWritten: UInt64 = 0

        if entry.method == 0 {
            var remaining = entry.compressedSize
            let chunkSize = 1024 * 1024
            while remaining > 0 {
                let toRead = Int(min(UInt64(chunkSize), remaining))
                let chunk: Data? = try autoreleasepool { try reader.read(upToCount: toRead) }
                guard let chunk, !chunk.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                crcState = CRC32.update(crcState, with: chunk)
                try writer.write(contentsOf: chunk)
                remaining -= UInt64(chunk.count)
                totalWritten += UInt64(chunk.count)
            }
        } else {
            // Method 8: raw Deflate via Apple Compression framework (COMPRESSION_ZLIB uses raw RFC-1951 deflate).
            var stream = compression_stream(
                dst_ptr: UnsafeMutablePointer<UInt8>.allocate(capacity: 1),
                dst_size: 0,
                src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
                src_size: 0,
                state: nil
            )
            let dummyDst = stream.dst_ptr
            defer { dummyDst.deallocate() }
            let initStatus = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
            guard initStatus == COMPRESSION_STATUS_OK else { throw CocoaError(.fileReadCorruptFile) }
            defer { compression_stream_destroy(&stream) }

            let outCapacity = 64 * 1024
            let outBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: outCapacity)
            defer { outBuffer.deallocate() }

            var remainingCompressed = entry.compressedSize
            let inChunkSize = 64 * 1024
            var finished = false

            while !finished {
                try autoreleasepool {
                    var inputData = Data()
                    if remainingCompressed > 0 {
                        let toRead = Int(min(UInt64(inChunkSize), remainingCompressed))
                        guard let chunk = try reader.read(upToCount: toRead), !chunk.isEmpty else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                        inputData = chunk
                        remainingCompressed -= UInt64(chunk.count)
                    }
                    let flags: Int32 = remainingCompressed == 0 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                    try inputData.withUnsafeBytes { rawBuf in
                        let base = rawBuf.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(outBuffer)
                        stream.src_ptr = base
                        stream.src_size = rawBuf.count
                        while true {
                            let srcBefore = stream.src_size
                            stream.dst_ptr = outBuffer
                            stream.dst_size = outCapacity
                            let status = compression_stream_process(&stream, flags)
                            let produced = outCapacity - stream.dst_size
                            if produced > 0 {
                                totalWritten += UInt64(produced)
                                guard totalWritten <= entry.uncompressedSize, totalWritten <= remainingBudget else {
                                    throw BackupError.zipTooLarge(entry.name)
                                }
                                let chunk = Data(bytes: outBuffer, count: produced)
                                crcState = CRC32.update(crcState, with: chunk)
                                try writer.write(contentsOf: chunk)
                            }
                            if status == COMPRESSION_STATUS_END {
                                finished = true
                                break
                            } else if status == COMPRESSION_STATUS_OK {
                                if stream.dst_size == 0 {
                                    // Output buffer filled; keep draining before reading more input.
                                    continue
                                }
                                if stream.src_size == 0 {
                                    if flags != 0 { throw CocoaError(.fileReadCorruptFile) }
                                    break
                                }
                                if stream.src_size == srcBefore && produced == 0 {
                                    throw CocoaError(.fileReadCorruptFile)
                                }
                            } else {
                                throw CocoaError(.fileReadCorruptFile)
                            }
                        }
                    }
                }
            }
        }

        guard totalWritten == entry.uncompressedSize else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let computedCRC = crcState ^ 0xFFFF_FFFF
        if !(entry.uncompressedSize == 0 && entry.crc == 0) {
            guard computedCRC == entry.crc else { throw CocoaError(.fileReadCorruptFile) }
        }
        remainingBudget -= totalWritten
        succeeded = true
    }

    private static func decodeGB18030(_ data: Data) -> String? {
        let cfEncoding = CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        let nsEncoding = CFStringConvertEncodingToNSStringEncoding(cfEncoding)
        return String(data: data, encoding: String.Encoding(rawValue: nsEncoding))
    }

    private static func date(fromDOSTime time: UInt16, date: UInt16) -> Date? {
        guard date != 0 else { return nil }
        let year = Int((date >> 9) & 0x7F) + 1980
        let month = Int((date >> 5) & 0x0F)
        let day = Int(date & 0x1F)
        let hour = Int((time >> 11) & 0x1F)
        let minute = Int((time >> 5) & 0x3F)
        let second = Int(time & 0x1F) * 2
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.year = year
        components.month = max(1, min(12, month))
        components.day = max(1, min(31, day))
        components.hour = min(23, hour)
        components.minute = min(59, minute)
        components.second = min(59, second)
        return components.date
    }
}

private extension Data {
    func readUInt16LE(at offset: Int) -> UInt16 {
        let i = startIndex + offset
        return UInt16(self[i]) | (UInt16(self[i + 1]) << 8)
    }

    func readUInt32LE(at offset: Int) -> UInt32 {
        let i = startIndex + offset
        return UInt32(self[i])
            | (UInt32(self[i + 1]) << 8)
            | (UInt32(self[i + 2]) << 16)
            | (UInt32(self[i + 3]) << 24)
    }

    func readUInt64LE(at offset: Int) -> UInt64 {
        let lo = UInt64(readUInt32LE(at: offset))
        let hi = UInt64(readUInt32LE(at: offset + 4))
        return lo | (hi << 32)
    }

    mutating func appendLE(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
    }

    mutating func appendLE(_ value: UInt32) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 24) & 0xFF))
    }
}

private enum CRC32 {
    static let table: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 {
            value = (value & 1) != 0 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1
        }
        return value
    }

    static func update(_ initial: UInt32, with data: Data) -> UInt32 {
        var crc = initial
        for byte in data {
            crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc
    }

    static func checksum(_ data: Data) -> UInt32 {
        update(0xFFFF_FFFF, with: data) ^ 0xFFFF_FFFF
    }
}
