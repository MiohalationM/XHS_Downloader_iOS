import Foundation

struct ImportRequest: Codable, Identifiable, Sendable {
    enum Source: String, Codable, Sendable { case share, clipboard, manual }
    enum Behavior: String, Codable, Sendable { case useSettings, select, informationOnly, direct }

    let id: UUID
    let text: String
    let source: Source
    let behavior: Behavior
    let createdAt: Date

    init(id: UUID = UUID(), text: String, source: Source, behavior: Behavior = .useSettings, createdAt: Date = Date()) {
        self.id = id
        self.text = text
        self.source = source
        self.behavior = behavior
        self.createdAt = createdAt
    }

    var handoffURL: URL {
        URL(string: "xhsdn://import?request=\(id.uuidString)")!
    }

    var directImportURL: URL? {
        var components = URLComponents()
        components.scheme = "xhsdn"
        components.host = "import"
        components.queryItems = [
            URLQueryItem(name: "text", value: text),
            URLQueryItem(name: "behavior", value: behavior.rawValue)
        ]
        return components.url
    }

    static func requestID(from url: URL) -> UUID? {
        guard url.scheme?.lowercased() == "xhsdn", url.host?.lowercased() == "import",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let value = components.queryItems?.first(where: { $0.name == "request" })?.value else { return nil }
        return UUID(uuidString: value)
    }

    static func directImport(from url: URL) -> (text: String, behavior: Behavior)? {
        guard url.scheme?.lowercased() == "xhsdn",
              url.host?.lowercased() == "import",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems,
              let rawText = items.first(where: { $0.name == "text" })?.value else { return nil }
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let behavior = items.first(where: { $0.name == "behavior" })?.value
            .flatMap(Behavior.init(rawValue:)) ?? .useSettings
        return (text: trimmed, behavior: behavior)
    }
}

/// One shared link grammar and canonicalizer: the app and the share extension
/// must agree on both link count and deduplication so they never disagree on
/// case-sensitive short links or trailing punctuation.
enum ImportText {
    static let linkPattern = #"(?<![a-zA-Z0-9@.])(?:https?://)?(?:www\.)?(?:xiaohongshu\.com|rednote\.com|xhslink\.(?:com|cn))/[A-Za-z0-9\-._~:/?#\[\]@!$&'()*+=%]+"#

    private static let expression = try! NSRegularExpression(
        pattern: linkPattern,
        options: [.caseInsensitive]
    )

    static func extractLinks(from input: String) -> [String] {
        let range = NSRange(input.startIndex..<input.endIndex, in: input)
        var seen = Set<String>()
        return expression.matches(in: input, range: range).compactMap { match in
            guard let swiftRange = Range(match.range, in: input) else { return nil }
            var value = String(input[swiftRange])
            while let last = value.last, ".,;:!?)]}".contains(last) { value.removeLast() }
            if !value.lowercased().hasPrefix("http") { value = "https://" + value }
            guard let url = URL(string: value), let host = url.host?.lowercased() else { return nil }
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            components?.host = host
            value = components?.url?.absoluteString ?? value
            guard seen.insert(value).inserted else { return nil }
            return value
        }
    }

    static func linkCount(in input: String) -> Int {
        extractLinks(from: input).count
    }
}

/// Both processes use immutable, individual files. Acknowledgement happens only
/// after the main app has persisted the corresponding tasks.
struct ImportInbox {
    static let configuredGroupIdentifier: String = {
        if let configured = Bundle.main.object(forInfoDictionaryKey: "XHSAppGroupIdentifier") as? String {
            let trimmed = configured.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !trimmed.hasPrefix("$(") { return trimmed }
        }
        return "group.io.github.miohalationm.xhsdownloader"
    }()

    /// Derives `group.<hostBundleID>` for personal-team sideloads where signing
    /// tools rewrite bundle IDs and App Group entitlements without updating
    /// `XHSAppGroupIdentifier` in `Info.plist`.
    static func derivedGroupIdentifier(forBundleIdentifier bundleID: String?) -> String? {
        guard var id = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
            return nil
        }
        let suffix = ".ShareExtension"
        if id.count > suffix.count, id.lowercased().hasSuffix(suffix.lowercased()) {
            id = String(id.dropLast(suffix.count))
        }
        guard !id.isEmpty else { return nil }
        return "group." + id
    }

    static let groupIdentifier: String = {
        let primary = configuredGroupIdentifier
        if FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: primary) != nil {
            return primary
        }
        if let derived = derivedGroupIdentifier(forBundleIdentifier: Bundle.main.bundleIdentifier),
           derived != primary,
           FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: derived) != nil {
            return derived
        }
        return primary
    }()
    let directory: URL

    static func shared() throws -> ImportInbox {
        let candidates = [
            configuredGroupIdentifier,
            derivedGroupIdentifier(forBundleIdentifier: Bundle.main.bundleIdentifier)
        ].compactMap { $0 }
        var seen = Set<String>()
        for identifier in candidates where seen.insert(identifier).inserted {
            if let root = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: identifier
            ) {
                return ImportInbox(directory: root.appendingPathComponent("ImportInbox", isDirectory: true))
            }
        }
        throw CocoaError(.fileNoSuchFile)
    }

    func append(_ request: ImportRequest) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(request).write(to: fileURL(request.id), options: .atomic)
    }

    func pending() throws -> [ImportRequest] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        var requests: [ImportRequest] = []
        let decoder = JSONDecoder()
        for url in files {
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                continue
            }
            do {
                requests.append(try decoder.decode(ImportRequest.self, from: data))
            } catch is DecodingError {
                // Quarantine/remove corrupt inbox entries so a single bad JSON
                // file cannot permanently poison all subsequent share imports.
                try? FileManager.default.removeItem(at: url)
            }
        }
        return requests.sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
    }

    func acknowledge(_ id: UUID) throws {
        let url = fileURL(id)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    func migrateLegacyDefaults() throws {
        struct LegacyItem: Decodable { let id: UUID; let text: String; let createdAt: Date }
        let defaults = UserDefaults(suiteName: Self.groupIdentifier)
        guard let data = defaults?.data(forKey: "shared_inbox_items") else { return }
        let items: [LegacyItem]
        do {
            items = try JSONDecoder().decode([LegacyItem].self, from: data)
        } catch is DecodingError {
            defaults?.removeObject(forKey: "shared_inbox_items")
            return
        }
        for item in items {
            try append(ImportRequest(id: item.id, text: item.text, source: .share, createdAt: item.createdAt))
        }
        defaults?.removeObject(forKey: "shared_inbox_items")
    }

    private func fileURL(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString).appendingPathExtension("json")
    }
}
