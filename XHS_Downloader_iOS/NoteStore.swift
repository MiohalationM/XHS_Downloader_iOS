import Foundation

/// Notes are the durable product of the app; tasks are just the work that
/// produced them. Keeping them in one file makes "remove finished history" a
/// task-only operation and lets a note survive failed media, a Files-only save,
/// and a restored backup.
struct StoredNote: Identifiable, Codable, Hashable {
    /// Stable join key. A note ID is preferred because the same note can be
    /// downloaded twice from different share links.
    var id: String
    var noteID: String?
    var canonicalURL: String
    var sourceLink: String? = nil
    var title: String
    var body: String
    var metadata: NoteMetadata
    var createdAt: Date
    var updatedAt: Date
    var mediaAssets: [MediaAssetRecord]
    var archiveTextPaths: [String]
    /// Caption paths that already existed on disk and were reused via
    /// `skipExisting`. Note deletion must never unlink pre-existing user files.
    var reusedArchiveTextPaths: [String]? = nil
    var informationOnly: Bool
    var archiveGrants: [ArchiveGrant]?

    init(id: String,
         noteID: String?,
         canonicalURL: String,
         title: String,
         body: String,
         metadata: NoteMetadata,
         createdAt: Date = Date(),
         updatedAt: Date = Date(),
         mediaAssets: [MediaAssetRecord] = [],
         archiveTextPaths: [String] = [],
         informationOnly: Bool = false,
         archiveGrants: [ArchiveGrant]? = nil,
         reusedArchiveTextPaths: [String]? = nil,
         sourceLink: String? = nil) {
        self.id = id
        self.noteID = noteID
        self.canonicalURL = canonicalURL
        self.sourceLink = sourceLink
        self.title = title
        self.body = body
        self.metadata = metadata
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.mediaAssets = mediaAssets
        self.archiveTextPaths = archiveTextPaths
        self.reusedArchiveTextPaths = reusedArchiveTextPaths
        self.informationOnly = informationOnly
        self.archiveGrants = archiveGrants
    }

    static func key(noteID: String?, url: String) -> String {
        if let noteID, !noteID.isEmpty { return "note:" + noteID }
        return "url:" + url
    }

    /// A note is worth keeping when it carries text, media, or author identity.
    var isMeaningful: Bool {
        !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !mediaAssets.isEmpty
            || metadata.userName?.isEmpty == false
    }

    var needsMetadataRepair: Bool {
        let hasAddress = !canonicalURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || sourceLink?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            || (noteID?.count == 24)
        guard hasAddress else { return false }
        return metadata.userName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
            || metadata.userId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
            || metadata.avatarURL == nil
            || metadata.publishedAt == nil
            || metadata.profileURL == nil
    }

    var archivePaths: [String] {
        Array(Set(archiveTextPaths + mediaAssets.flatMap(\.archivePaths))).sorted()
    }
}

/// A small, explicit store: one JSON document, atomic writes, one rolling
/// backup. It never derives notes from tasks, so deleting a task cannot delete a
/// note, and a note whose media all failed still keeps its text.
actor NoteStore {
    nonisolated let fileURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private(set) var loadError: String?

    init(fileURL: URL? = nil) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        self.encoder = encoder
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder

        if let fileURL {
            self.fileURL = fileURL
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let directory = support.appendingPathComponent("XHSDownloader", isDirectory: true)
            self.fileURL = directory.appendingPathComponent("notes-v1.json")
        }
    }

    func load() -> [StoredNote] {
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            if let data = try? Data(contentsOf: backupURL),
               let notes = try? decoder.decode([StoredNote].self, from: data) {
                return notes
            }
            return []
        }
        do {
            return try decoder.decode([StoredNote].self, from: Data(contentsOf: fileURL))
        } catch {
            loadError = error.localizedDescription
            // Never replace an unreadable note file with an empty one; try the
            // rolling backup so a corrupt write does not lose the library.
            let backup = backupURL
            if let data = try? Data(contentsOf: backup),
               let notes = try? decoder.decode([StoredNote].self, from: data) {
                return notes
            }
            return []
        }
    }

    func save(_ notes: [StoredNote]) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let sorted = notes.sorted { $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt }
        let data = try encoder.encode(sorted)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let previous = try Data(contentsOf: fileURL)
            if (try? decoder.decode([StoredNote].self, from: previous)) != nil {
                if previous == data {
                    // An unchanged second save still establishes the recovery
                    // copy; later repeats keep the previous distinct generation.
                    if !FileManager.default.fileExists(atPath: backupURL.path) {
                        try previous.write(to: backupURL, options: .atomic)
                    }
                    return
                }
                // Keep the last readable generation, not the first-ever save.
                try previous.write(to: backupURL, options: .atomic)
            } else {
                // A recovered backup may replace corrupt primary data. Without
                // a readable backup, refuse to overwrite the only copy.
                guard let backup = try? Data(contentsOf: backupURL),
                      (try? decoder.decode([StoredNote].self, from: backup)) != nil else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
        }
        try data.write(to: fileURL, options: [.atomic])
    }

    private var backupURL: URL {
        fileURL.deletingPathExtension().appendingPathExtension("backup.json")
    }
}

extension NoteLibrary {
    /// Builds feed entries from stored notes instead of from task records, so
    /// removing history only removes work history.
    static func notes(stored: [StoredNote], media: [LibraryMedia], hiddenMediaIDs: Set<String> = []) -> [LibraryNote] {
        let lookup = Dictionary(media.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var used = Set<String>()
        var result: [LibraryNote] = []
        for note in stored {
            var seen = Set<String>()
            let available = note.mediaAssets.compactMap { record -> LibraryMedia? in
                guard seen.insert(record.localIdentifier).inserted else { return nil }
                // Files-only saves have no PHAsset: resolve the recorded path so
                // the note still shows its media without photo permission.
                return LibraryMedia(record: record, lookup: lookup)
            }
            used.formUnion(available.map(\.id))
            let trimmedTitle = note.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedBody = note.body.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedAuthor = note.metadata.userName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !available.isEmpty || !trimmedBody.isEmpty || !trimmedTitle.isEmpty || !trimmedAuthor.isEmpty else { continue }
            result.append(LibraryNote(
                id: note.id,
                title: trimmedTitle.isEmpty ? String(trimmedBody.prefix(80)) : trimmedTitle,
                body: note.body,
                author: trimmedAuthor.isEmpty ? L10n.text("feed.author.unknown") : trimmedAuthor,
                avatarURL: note.metadata.avatarURL,
                publishTime: note.metadata.publishTime,
                topics: note.metadata.topics ?? [],
                sourceURL: URL(string: note.canonicalURL) ?? note.sourceLink.flatMap(URL.init(string:)),
                date: note.createdAt,
                media: available,
                authorID: note.metadata.userId,
                authorRedID: note.metadata.redId,
                noteID: note.noteID,
                publishedAt: note.metadata.publishedAt,
                profileURL: note.metadata.profileURL
            ))
        }
        // Photos that no longer have a note stay visible as standalone cards
        // unless the user explicitly deleted the note while keeping originals.
        for asset in media where !used.contains(asset.id) && !hiddenMediaIDs.contains(asset.id) {
            result.append(LibraryNote(id: "asset:" + asset.id,
                                      title: L10n.text(asset.isVideo ? "note.type.video" : asset.isLive ? "note.type.live_photo" : "note.type.image"),
                                      body: "", author: L10n.text("feed.author.saved"), avatarURL: nil,
                                      publishTime: nil, topics: [], sourceURL: nil, date: asset.date, media: [asset]))
        }
        return result.sorted { $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }
    }
}

/// Snapshot of an unattached Photos asset used for deterministic, off-main
/// reconciliation when legacy notes lose their `PHAsset.localIdentifier` link
/// (e.g., interrupted writes, backup restores, or iCloud Photos re-syncs).
struct OrphanPhotoCandidate: Sendable, Hashable {
    let localIdentifier: String
    let originalFilename: String?
    let pixelWidth: Int
    let pixelHeight: Int
    let isVideo: Bool
    let isLive: Bool
    let creationDate: Date?
}

/// Deterministically re-attaches orphaned Photos assets back to their owning
/// `StoredNote` records using strict, unambiguous signals (saved filename,
/// embedded 24-character Xiaohongshu note ID, exact dimensions + timestamp,
/// sanitized title prefix, or exact publish-second timestamp). Ambiguous
/// candidates are always left untouched rather than risking cross-note merges.
enum NoteMediaReconciler {
    struct Result: Sendable {
        let notes: [StoredNote]
        let healedNoteIDs: Set<String>
    }

    static func reconcile(
        notes: [StoredNote],
        candidates: [OrphanPhotoCandidate],
        presentPhotoIDs: Set<String>,
        hiddenMediaIDs: Set<String>
    ) -> Result {
        guard !notes.isEmpty, !candidates.isEmpty else {
            return Result(notes: notes, healedNoteIDs: [])
        }
        let alreadyBound = Set(notes.flatMap(\.mediaAssets).map(\.localIdentifier))
        var remaining = candidates.filter { candidate in
            let id = candidate.localIdentifier
            guard !id.isEmpty, !id.hasPrefix("file:") else { return false }
            guard !hiddenMediaIDs.contains(id), !alreadyBound.contains(id) else { return false }
            return true
        }
        guard !remaining.isEmpty else {
            return Result(notes: notes, healedNoteIDs: [])
        }

        var updated = notes
        var healed = Set<String>()
        var claimed = Set<String>()

        func consume(_ ids: Set<String>) {
            claimed.formUnion(ids)
            remaining.removeAll { claimed.contains($0.localIdentifier) }
        }

        // MARK: Tier 1 — Unresolved record matched by exact/stem filename + media kind + dimensions
        do {
            struct Slot {
                let noteIndex: Int
                let assetIndex: Int
                let normalizedName: String
                let stem: String
                let isVideo: Bool
                let pixelWidth: Int?
                let pixelHeight: Int?
            }
            var slots: [Slot] = []
            for (noteIndex, note) in updated.enumerated() where !note.informationOnly {
                for (assetIndex, record) in note.mediaAssets.enumerated() where isUnresolvedPhotoRecord(record, presentPhotoIDs: presentPhotoIDs) {
                    guard let norm = normalizedFilename(record.fileName) else { continue }
                    slots.append(Slot(
                        noteIndex: noteIndex,
                        assetIndex: assetIndex,
                        normalizedName: norm.lowercased(),
                        stem: filenameStem(norm).lowercased(),
                        isVideo: record.isVideo,
                        pixelWidth: record.pixelWidth,
                        pixelHeight: record.pixelHeight
                    ))
                }
            }
            var candidateToSlots: [Int: [Int]] = [:]
            var slotToCandidates: [Int: [Int]] = [:]
            for (candidateIndex, candidate) in remaining.enumerated() {
                guard let cNorm = normalizedFilename(candidate.originalFilename) else { continue }
                let cLower = cNorm.lowercased()
                let cStem = filenameStem(cNorm).lowercased()
                let matchingSlots = slots.indices.filter { slotIndex in
                    let slot = slots[slotIndex]
                    guard slot.isVideo == candidate.isVideo else { return false }
                    if let pw = slot.pixelWidth, let ph = slot.pixelHeight, pw > 0, ph > 0,
                       candidate.pixelWidth > 0, candidate.pixelHeight > 0 {
                        guard candidate.pixelWidth == pw && candidate.pixelHeight == ph else { return false }
                    }
                    return slot.normalizedName == cLower || slot.stem == cStem
                }
                guard !matchingSlots.isEmpty else { continue }
                candidateToSlots[candidateIndex] = matchingSlots
                for slotIndex in matchingSlots {
                    slotToCandidates[slotIndex, default: []].append(candidateIndex)
                }
            }
            var newlyClaimed = Set<String>()
            for (candidateIndex, matchingSlots) in candidateToSlots {
                guard matchingSlots.count == 1, let slotIndex = matchingSlots.first,
                      slotToCandidates[slotIndex]?.count == 1 else { continue }
                let candidate = remaining[candidateIndex]
                let slot = slots[slotIndex]
                applyRebind(candidate, to: &updated[slot.noteIndex].mediaAssets[slot.assetIndex])
                updated[slot.noteIndex].updatedAt = Date()
                healed.insert(updated[slot.noteIndex].id)
                newlyClaimed.insert(candidate.localIdentifier)
            }
            consume(newlyClaimed)
        }

        // MARK: Tier 2 — Exact 24-character Xiaohongshu noteID token embedded in originalFilename
        if !remaining.isEmpty {
            var noteIDBuckets: [String: [Int]] = [:]
            for (index, note) in updated.enumerated() where !note.informationOnly {
                if let noteID = effectiveNoteID(of: note) {
                    noteIDBuckets[noteID.lowercased(), default: []].append(index)
                }
            }
            let uniqueNoteIDs: [(lowerID: String, noteIndex: Int)] = noteIDBuckets.compactMap { key, indices in
                guard indices.count == 1, let first = indices.first else { return nil }
                return (key, first)
            }
            var grouped: [Int: [OrphanPhotoCandidate]] = [:]
            for candidate in remaining {
                guard let cNorm = normalizedFilename(candidate.originalFilename) else { continue }
                let stem = filenameStem(cNorm).lowercased()
                let matches = uniqueNoteIDs.filter { containsToken($0.lowerID, in: stem) }
                guard matches.count == 1, let target = matches.first else { continue }
                grouped[target.noteIndex, default: []].append(candidate)
            }
            var newlyClaimed = Set<String>()
            for (noteIndex, group) in grouped {
                let sorted = sortCandidates(group)
                attach(sorted, to: &updated[noteIndex], presentPhotoIDs: presentPhotoIDs)
                healed.insert(updated[noteIndex].id)
                newlyClaimed.formUnion(sorted.map(\.localIdentifier))
            }
            consume(newlyClaimed)
        }

        // MARK: Tier 3 — Unresolved record matched by exact dimensions + tight timestamp
        if !remaining.isEmpty {
            struct DimSlot {
                let noteIndex: Int
                let assetIndex: Int
                let isVideo: Bool
                let pixelWidth: Int
                let pixelHeight: Int
                let recordCreatedAt: Date
                let notePublishedAt: Date?
            }
            var slots: [DimSlot] = []
            for (noteIndex, note) in updated.enumerated() where !note.informationOnly {
                for (assetIndex, record) in note.mediaAssets.enumerated() where isUnresolvedPhotoRecord(record, presentPhotoIDs: presentPhotoIDs) {
                    guard let pw = record.pixelWidth, let ph = record.pixelHeight, pw > 0, ph > 0 else { continue }
                    slots.append(DimSlot(
                        noteIndex: noteIndex,
                        assetIndex: assetIndex,
                        isVideo: record.isVideo,
                        pixelWidth: pw,
                        pixelHeight: ph,
                        recordCreatedAt: record.createdAt,
                        notePublishedAt: note.metadata.publishedAt
                    ))
                }
            }
            var candidateToSlots: [Int: [Int]] = [:]
            var slotToCandidates: [Int: [Int]] = [:]
            for (candidateIndex, candidate) in remaining.enumerated() {
                guard let cDate = candidate.creationDate,
                      candidate.pixelWidth > 0, candidate.pixelHeight > 0 else { continue }
                let matchingSlots = slots.indices.filter { slotIndex in
                    let slot = slots[slotIndex]
                    guard slot.isVideo == candidate.isVideo,
                          slot.pixelWidth == candidate.pixelWidth,
                          slot.pixelHeight == candidate.pixelHeight else { return false }
                    let matchesPublished = slot.notePublishedAt.map { abs(cDate.timeIntervalSince($0)) <= 3 } ?? false
                    let matchesCreated = abs(cDate.timeIntervalSince(slot.recordCreatedAt)) <= 30
                    return matchesPublished || matchesCreated
                }
                guard !matchingSlots.isEmpty else { continue }
                candidateToSlots[candidateIndex] = matchingSlots
                for slotIndex in matchingSlots {
                    slotToCandidates[slotIndex, default: []].append(candidateIndex)
                }
            }
            var newlyClaimed = Set<String>()
            for (candidateIndex, matchingSlots) in candidateToSlots {
                guard matchingSlots.count == 1, let slotIndex = matchingSlots.first,
                      slotToCandidates[slotIndex]?.count == 1 else { continue }
                let candidate = remaining[candidateIndex]
                let slot = slots[slotIndex]
                applyRebind(candidate, to: &updated[slot.noteIndex].mediaAssets[slot.assetIndex])
                updated[slot.noteIndex].updatedAt = Date()
                healed.insert(updated[slot.noteIndex].id)
                newlyClaimed.insert(candidate.localIdentifier)
            }
            consume(newlyClaimed)
        }

        // MARK: Tier 4 — Custom-named filename starting with sanitized note title + corroboration
        if !remaining.isEmpty {
            struct TitleTarget {
                let noteIndex: Int
                let prefixLower: String
                let titleLength: Int
                let publishToken: String?
                let publishedAt: Date?
                let createdAt: Date
            }
            var targets: [TitleTarget] = []
            for (index, note) in updated.enumerated() where !note.informationOnly && !hasResolvedMedia(note, presentPhotoIDs: presentPhotoIDs) {
                let rawTitle = note.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? (note.metadata.title ?? "")
                    : note.title
                guard let sanitized = NamingFormatter.sanitize(rawTitle, maxUTF8Bytes: 96),
                      sanitized.count >= 4 else { continue }
                targets.append(TitleTarget(
                    noteIndex: index,
                    prefixLower: sanitized.lowercased() + "_",
                    titleLength: sanitized.count,
                    publishToken: note.metadata.publishTime?.trimmingCharacters(in: .whitespacesAndNewlines),
                    publishedAt: note.metadata.publishedAt,
                    createdAt: note.createdAt
                ))
            }
            var grouped: [Int: [OrphanPhotoCandidate]] = [:]
            for candidate in remaining {
                guard let cNorm = normalizedFilename(candidate.originalFilename) else { continue }
                let stemLower = filenameStem(cNorm).lowercased()
                let prefixMatches = targets.filter { stemLower.hasPrefix($0.prefixLower) }
                guard !prefixMatches.isEmpty else { continue }
                let corroborated = prefixMatches.filter { target in
                    if let pubToken = target.publishToken, !pubToken.isEmpty,
                       stemLower.contains(pubToken.lowercased()) {
                        return true
                    }
                    if let cDate = candidate.creationDate {
                        if abs(cDate.timeIntervalSince(target.createdAt)) <= 180 { return true }
                        if let pub = target.publishedAt, abs(cDate.timeIntervalSince(pub)) <= 60 { return true }
                    }
                    return false
                }
                guard corroborated.count == 1, let target = corroborated.first else { continue }
                grouped[target.noteIndex, default: []].append(candidate)
            }
            var newlyClaimed = Set<String>()
            for (noteIndex, group) in grouped {
                let sorted = sortCandidates(group)
                attach(sorted, to: &updated[noteIndex], presentPhotoIDs: presentPhotoIDs)
                healed.insert(updated[noteIndex].id)
                newlyClaimed.formUnion(sorted.map(\.localIdentifier))
            }
            consume(newlyClaimed)
        }

        // MARK: Tier 5 — Exact publish-second timestamp match when writePublishTime was enabled
        if !remaining.isEmpty {
            let allPublishedDates = updated.compactMap(\.metadata.publishedAt)
            let eligibleTargets: [(noteIndex: Int, publishedAt: Date)] = updated.enumerated().compactMap { index, note in
                guard !note.informationOnly,
                      !hasResolvedMedia(note, presentPhotoIDs: presentPhotoIDs),
                      let publishedAt = note.metadata.publishedAt else { return nil }
                let nearbyCount = allPublishedDates.filter { abs($0.timeIntervalSince(publishedAt)) <= 10 }.count
                guard nearbyCount == 1 else { return nil }
                return (index, publishedAt)
            }
            var grouped: [Int: [OrphanPhotoCandidate]] = [:]
            for candidate in remaining {
                guard let cDate = candidate.creationDate else { continue }
                let matches = eligibleTargets.filter { abs(cDate.timeIntervalSince($0.publishedAt)) <= 1.0 }
                guard matches.count == 1, let target = matches.first else { continue }
                grouped[target.noteIndex, default: []].append(candidate)
            }
            var newlyClaimed = Set<String>()
            for (noteIndex, group) in grouped {
                let sorted = sortCandidates(group)
                attach(sorted, to: &updated[noteIndex], presentPhotoIDs: presentPhotoIDs)
                healed.insert(updated[noteIndex].id)
                newlyClaimed.formUnion(sorted.map(\.localIdentifier))
            }
            consume(newlyClaimed)
        }

        return Result(notes: updated, healedNoteIDs: healed)
    }

    static func effectiveNoteID(of note: StoredNote) -> String? {
        if let id = note.noteID, isValid24CharNoteID(id) { return id }
        if note.id.hasPrefix("note:") {
            let suffix = String(note.id.dropFirst(5))
            if isValid24CharNoteID(suffix) { return suffix }
        }
        if let url = URL(string: note.canonicalURL),
           let id = XHSURLDetector.noteID(from: url), isValid24CharNoteID(id) {
            return id
        }
        if let source = note.sourceLink, let url = URL(string: source),
           let id = XHSURLDetector.noteID(from: url), isValid24CharNoteID(id) {
            return id
        }
        return nil
    }

    private static func isValid24CharNoteID(_ value: String) -> Bool {
        guard value.count == 24 else { return false }
        return value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
    }

    private static func isUnresolvedPhotoRecord(_ record: MediaAssetRecord, presentPhotoIDs: Set<String>) -> Bool {
        if !record.archivePaths.isEmpty { return false }
        if record.localIdentifier == "file:" { return true }
        if record.localIdentifier.hasPrefix("file:") { return false }
        if record.localIdentifier.isEmpty { return true }
        return !presentPhotoIDs.contains(record.localIdentifier)
    }

    private static func hasResolvedMedia(_ note: StoredNote, presentPhotoIDs: Set<String>) -> Bool {
        note.mediaAssets.contains { record in
            if !record.archivePaths.isEmpty { return true }
            if !record.localIdentifier.isEmpty, !record.localIdentifier.hasPrefix("file:"),
               presentPhotoIDs.contains(record.localIdentifier) {
                return true
            }
            return false
        }
    }

    private static func normalizedFilename(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var name = (raw as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        if name.count > 37,
           UUID(uuidString: String(name.prefix(36))) != nil,
           name.dropFirst(36).first == "_" {
            name = String(name.dropFirst(37))
        }
        return name.isEmpty ? nil : name
    }

    private static func filenameStem(_ filename: String) -> String {
        (filename as NSString).deletingPathExtension
    }

    private static func containsToken(_ token: String, in text: String) -> Bool {
        var searchRange = text.startIndex..<text.endIndex
        while let range = text.range(of: token, options: [], range: searchRange) {
            let beforeOK: Bool = if range.lowerBound == text.startIndex {
                true
            } else {
                !isASCIIAlphanumeric(text[text.index(before: range.lowerBound)])
            }
            let afterOK: Bool = if range.upperBound == text.endIndex {
                true
            } else {
                !isASCIIAlphanumeric(text[range.upperBound])
            }
            if beforeOK && afterOK { return true }
            searchRange = range.upperBound..<text.endIndex
        }
        return false
    }

    private static func isASCIIAlphanumeric(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        let v = scalar.value
        return (48...57).contains(v) || (65...90).contains(v) || (97...122).contains(v)
    }

    private static func sequenceIndex(from filename: String?) -> Int? {
        guard let norm = normalizedFilename(filename) else { return nil }
        var stem = filenameStem(norm)
        if stem.hasSuffix("_motion") { stem = String(stem.dropLast(7)) }
        guard let underscore = stem.lastIndex(of: "_") else { return nil }
        let suffix = stem[stem.index(after: underscore)...]
        guard !suffix.isEmpty, suffix.count <= 3, suffix.allSatisfy(\.isASCII), suffix.allSatisfy(\.isNumber) else {
            return nil
        }
        return Int(suffix)
    }

    private static func sortCandidates(_ candidates: [OrphanPhotoCandidate]) -> [OrphanPhotoCandidate] {
        candidates.sorted { lhs, rhs in
            let li = sequenceIndex(from: lhs.originalFilename) ?? Int.max
            let ri = sequenceIndex(from: rhs.originalFilename) ?? Int.max
            if li != ri { return li < ri }
            let ld = lhs.creationDate ?? .distantPast
            let rd = rhs.creationDate ?? .distantPast
            if ld != rd { return ld < rd }
            return lhs.localIdentifier < rhs.localIdentifier
        }
    }

    private static func applyRebind(_ candidate: OrphanPhotoCandidate, to record: inout MediaAssetRecord) {
        record.localIdentifier = candidate.localIdentifier
        if candidate.pixelWidth > 0 { record.pixelWidth = candidate.pixelWidth }
        if candidate.pixelHeight > 0 { record.pixelHeight = candidate.pixelHeight }
        record.isLive = candidate.isLive ? true : nil
        if let norm = normalizedFilename(candidate.originalFilename), !norm.isEmpty {
            record.fileName = norm
        }
    }

    private static func attach(
        _ candidates: [OrphanPhotoCandidate],
        to note: inout StoredNote,
        presentPhotoIDs: Set<String>
    ) {
        for candidate in candidates {
            guard !note.mediaAssets.contains(where: { $0.localIdentifier == candidate.localIdentifier }) else { continue }
            let candidateNorm = normalizedFilename(candidate.originalFilename)
            let candidateStem = candidateNorm.map { filenameStem($0).lowercased() }
            let candidateSeq = sequenceIndex(from: candidate.originalFilename)
            let preferredIndex = note.mediaAssets.firstIndex(where: { record in
                guard isUnresolvedPhotoRecord(record, presentPhotoIDs: presentPhotoIDs),
                      record.isVideo == candidate.isVideo else { return false }
                if let candidateStem, let recNorm = normalizedFilename(record.fileName),
                   filenameStem(recNorm).lowercased() == candidateStem {
                    return true
                }
                if let candidateSeq, sequenceIndex(from: record.fileName) == candidateSeq {
                    return true
                }
                return false
            })
            let unresolvedIndex = preferredIndex ?? note.mediaAssets.firstIndex(where: { record in
                isUnresolvedPhotoRecord(record, presentPhotoIDs: presentPhotoIDs) && record.isVideo == candidate.isVideo
            })
            if let unresolvedIndex {
                applyRebind(candidate, to: &note.mediaAssets[unresolvedIndex])
            } else {
                var record = MediaAssetRecord(
                    localIdentifier: candidate.localIdentifier,
                    fileName: normalizedFilename(candidate.originalFilename) ?? "",
                    isVideo: candidate.isVideo,
                    pixelWidth: candidate.pixelWidth > 0 ? candidate.pixelWidth : nil,
                    pixelHeight: candidate.pixelHeight > 0 ? candidate.pixelHeight : nil,
                    createdAt: candidate.creationDate ?? note.createdAt
                )
                if candidate.isLive { record.isLive = true }
                note.mediaAssets.append(record)
            }
        }
        let indexed = note.mediaAssets.compactMap { record -> (Int, MediaAssetRecord)? in
            guard let seq = sequenceIndex(from: record.fileName) else { return nil }
            return (seq, record)
        }
        if indexed.count == note.mediaAssets.count, Set(indexed.map(\.0)).count == indexed.count {
            note.mediaAssets = indexed.sorted { $0.0 < $1.0 }.map(\.1)
        }
        note.updatedAt = Date()
    }
}
