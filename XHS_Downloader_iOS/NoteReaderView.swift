import SwiftUI
import Photos

struct NoteAuthorAvatar: View {
    let name: String
    let url: URL?
    let size: CGFloat
    var isActive: Bool = true
    @State private var savedImage: UIImage?

    private struct AvatarLoadKey: Equatable {
        let url: URL?
        let active: Bool
    }

    init(name: String, url: URL?, size: CGFloat, isActive: Bool = true) {
        self.name = name
        self.url = url
        self.size = size
        self.isActive = isActive
        let initial = isActive ? url.flatMap { AuthorAvatarStore.shared.cachedImage(for: $0) } : nil
        _savedImage = State(initialValue: initial)
    }

    var body: some View {
        ZStack {
            Circle().fill(Color(uiColor: .tertiarySystemFill))
            if let savedImage {
                Image(uiImage: savedImage).resizable().scaledToFill()
            } else {
                Text(String(name.prefix(1))).font(.system(size: size * 0.42, weight: .medium)).foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size).clipShape(Circle()).accessibilityHidden(true)
        .task(id: AvatarLoadKey(url: url, active: isActive)) {
            guard isActive, let url else {
                savedImage = nil
                return
            }
            if let cached = AuthorAvatarStore.shared.cachedImage(for: url) {
                savedImage = cached
                return
            }
            savedImage = nil
            if let data = await AuthorAvatarStore.shared.imageData(for: url), !Task.isCancelled {
                savedImage = UIImage(data: data)
            }
        }
    }
}

struct NoteFeedCardFooter: View {
    let author: String
    let avatarURL: URL?
    let liked: Bool
    let isSelecting: Bool
    var isNearViewport: Bool = true
    var authorID: String? = nil
    var authorProfileURL: URL? = nil
    var noteID: String = ""
    var onOpen: (() -> Void)? = nil
    var onLike: (() -> Void)? = nil

    @ScaledMetric(relativeTo: .caption2) private var authorSize: CGFloat = 11

    private var isInteractive: Bool { onOpen != nil || onLike != nil }

    var body: some View {
        HStack(spacing: 0) {
            if isInteractive {
                Button {
                    if isSelecting { onOpen?() }
                    else if let profileURL = authorProfileURL {
                        AppFeedback.play(.navigation)
                        XHSAppLink.openAuthor(userID: authorID, profileURL: profileURL)
                    }
                } label: {
                    authorLabel
                }
                .buttonStyle(.plain)
                .disabled(!isSelecting && authorProfileURL == nil)
                .accessibilityIdentifier("feed-author-\(noteID)")
                .accessibilityValue(authorProfileURL?.absoluteString ?? "")
                if !isSelecting {
                    Button { onLike?() } label: {
                        Image(systemName: liked ? "heart.fill" : "heart")
                            .font(.system(size: 18)).foregroundStyle(liked ? Color.coral : Color.secondary)
                            .contentTransition(.symbolEffect(.replace))
                            .symbolEffect(.bounce, value: liked)
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.text(liked ? "feed.bookmark.remove" : "feed.bookmark"))
                    .accessibilityIdentifier("feed-like-\(noteID)")
                }
            } else {
                authorLabel
                if !isSelecting {
                    Image(systemName: liked ? "heart.fill" : "heart")
                        .font(.system(size: 18)).foregroundStyle(liked ? Color.coral : Color.secondary)
                        .frame(width: 44, height: 44)
                }
            }
        }
        .padding(.leading, 10).padding(.trailing, 5)
        .allowsHitTesting(isInteractive)
    }

    private var authorLabel: some View {
        HStack(spacing: 6) {
            NoteAuthorAvatar(name: author, url: avatarURL, size: 20, isActive: isNearViewport)
            Text(author).font(.system(size: authorSize)).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading).frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

struct NoteFeedCard: View {
    let note: LibraryNote
    let width: CGFloat
    let selected: Bool
    let isSelecting: Bool
    let liked: Bool
    let loading: Bool
    let previewRevision: Int
    var isNearViewport: Bool = true
    var displayAuthor: String? = nil
    let namespace: Namespace.ID
    @ObservedObject var heroGeometry: NoteHeroGeometry
    let onOpen: () -> Void
    let onLike: () -> Void
    @ScaledMetric(relativeTo: .subheadline) private var titleSize: CGFloat = 15
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var cardIdentifier: String { note.cover?.id ?? note.id }

    var body: some View {
        let shownAuthor = displayAuthor ?? note.author
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: 0) {
                    ZStack {
                        if let cover = note.cover {
                            PhotoAssetThumbnail(localIdentifier: cover.id, isActive: isNearViewport)
                                .id(previewRevision)
                                .allowsHitTesting(false)
                                .frame(width: width, height: width / note.coverRatio)
                                .clipped()
                                .overlay(alignment: .topTrailing) {
                                    if isSelecting {
                                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                            .font(.system(size: 24)).symbolRenderingMode(.palette)
                                            .foregroundStyle(selected ? Color.coral : .white, .white)
                                            .shadow(radius: 2).padding(8)
                                    } else if cover.isVideo {
                                        Image(systemName: "play.fill")
                                            .font(.system(size: 11, weight: .bold))
                                            .foregroundStyle(.white)
                                            .frame(width: 26, height: 26)
                                            .background(.black.opacity(0.45), in: Circle())
                                            .overlay(Circle().strokeBorder(.white.opacity(0.28), lineWidth: 0.5))
                                            .padding(8)
                                    }
                                }
                                .overlay(alignment: .bottomLeading) {
                                    if cover.isLive {
                                        Label("LIVE", systemImage: "livephoto")
                                            .font(.system(size: 10, weight: .semibold)).padding(.horizontal, 7).padding(.vertical, 4)
                                            .foregroundStyle(.white)
                                            .background(.black.opacity(0.45), in: Capsule())
                                            .overlay(Capsule().strokeBorder(.white.opacity(0.25), lineWidth: 0.5))
                                            .padding(8)
                                    }
                                }
                                .overlay {
                                    if loading { ProgressView().tint(.white).padding(12).background(.black.opacity(0.45), in: Circle()) }
                                }
                        } else {
                            // A note saved without media still needs a card: the body
                            // summary replaces the cover instead of leaving a hole.
                            TextSummaryCover(note: note, width: width, height: width / note.coverRatio)
                                .overlay(alignment: .topTrailing) {
                                    if isSelecting {
                                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                            .font(.system(size: 24)).symbolRenderingMode(.palette)
                                            .foregroundStyle(selected ? Color.coral : .white, .white)
                                            .shadow(radius: 2).padding(8)
                                    }
                                }
                        }
                    }
                    .frame(width: width, height: width / note.coverRatio)
                    .clipped()
                    .modifier(NoteHeroFrame(geometry: heroGeometry, role: "image", id: note.id))
                    if !note.title.isEmpty {
                        NoteHeroTitle(text: note.title, size: titleSize, lines: 2, geometry: heroGeometry, id: note.id)
                            .modifier(NoteHeroFrame(geometry: heroGeometry, role: "title", id: note.id))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10).padding(.top, 9)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle(scale: 1))
            .opacity(heroGeometry.concealedContentID == note.id ? 0 : 1)
            .animation(nil, value: heroGeometry.concealedContentID)
            .accessibilityIdentifier("library-item-\(cardIdentifier)")
            .accessibilityLabel(note.title.isEmpty ? shownAuthor : note.title)
            .accessibilityValue(isSelecting && selected ? L10n.text("library.selected") : "")
            .accessibilityAddTraits(isSelecting && selected ? .isSelected : [])
            NoteFeedCardFooter(
                author: shownAuthor,
                avatarURL: note.avatarURL,
                liked: liked,
                isSelecting: isSelecting,
                isNearViewport: isNearViewport,
                authorID: note.authorID,
                authorProfileURL: note.authorProfileURL,
                noteID: note.id,
                onOpen: onOpen,
                onLike: onLike
            )
            .modifier(NoteHeroFrame(geometry: heroGeometry, role: "footer", id: note.id))
        }
        .background(Color.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isSelecting && selected ? Color.coral : Color.primary.opacity(0.06),
                              lineWidth: isSelecting && selected ? 2.5 : 0.5)
        }
        .shadow(color: .black.opacity(0.05), radius: 8, y: 3)
        .scaleEffect(isSelecting && selected && !reduceMotion ? 0.97 : 1)
        .animation(XHSDesign.animation(reduceMotion, XHSDesign.snappy), value: selected)
        .modifier(NoteHeroFrame(geometry: heroGeometry, role: "card", id: note.id))
        .opacity(heroGeometry.concealedCardID == note.id ? 0 : 1)
        .animation(nil, value: heroGeometry.concealedCardID)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("feed-note-\(note.id)")
    }
}

/// Text-only notes get a paper-like summary card so the feed stays readable
/// without inventing a thumbnail.
private struct TextSummaryCover: View {
    let note: LibraryNote
    let width: CGFloat
    let height: CGFloat
    @ScaledMetric(relativeTo: .footnote) private var bodySize: CGFloat = 13

    var body: some View {
        ZStack(alignment: .topLeading) {
            LinearGradient(colors: [Color(uiColor: .secondarySystemBackground),
                                    Color(uiColor: .tertiarySystemBackground)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            VStack(alignment: .leading, spacing: 8) {
                Label(L10n.text("note.type.text"), systemImage: "text.alignleft")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(note.body)
                    .font(.system(size: bodySize))
                    .foregroundStyle(.primary)
                    .lineSpacing(3)
                    .lineLimit(max(3, Int(height / (bodySize * 1.6))))
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(12)
        }
        .frame(width: width, height: height)
        .clipped()
    }
}

enum NoteCaption {
    private static let expression = try! NSRegularExpression(pattern: #"#[^\s#\[\]，。！？、,!?]+(?:\[话题\]#)?"#)

    static func attributed(_ body: String) -> AttributedString {
        // The web description can contain the XHS topic marker. Render its
        // visible topic text, retaining every ordinary paragraph and emoji.
        let body = body.replacingOccurrences(of: "[话题]#", with: "")
        var result = AttributedString(body)
        for match in expression.matches(in: body, range: NSRange(body.startIndex..., in: body)) {
            guard let range = Range(match.range, in: body),
                  let attributedRange = Range(range, in: result) else { continue }
            let topic = String(body[range].dropFirst())
            var url = URLComponents()
            url.scheme = "xhsdn"; url.host = "topic"
            url.queryItems = [URLQueryItem(name: "name", value: topic)]
            result[attributedRange].link = url.url
            result[attributedRange].foregroundColor = Color(uiColor: UIColor { traits in
                traits.userInterfaceStyle == .dark
                    ? UIColor(red: 0.44, green: 0.72, blue: 0.96, alpha: 1)
                    : UIColor(red: 0.12, green: 0.31, blue: 0.46, alpha: 1)
            })
        }
        return result
    }
}

struct NoteReaderView: View {
    let note: LibraryNote
    let initialImage: UIImage
    /// The coordinator is the single source of truth for likes and bookmarks, so
    /// the detail view and the feed can never disagree.
    @ObservedObject var coordinator: DownloadCoordinator
    let namespace: Namespace.ID
    let heroGeometry: NoteHeroGeometry
    let onClose: () -> Void
    let onDelete: (Set<String>) async throws -> Void
    let onCopy: (String) -> Void
    let onTopic: (String) -> Void
    let heroMatchByMediaID: Bool
    let onSelectedMediaChange: ((String) -> Void)?
    let onDeleteNote: (() -> Void)?
    let onFilterAuthor: ((String) -> Void)?
    @State private var media: [LibraryMedia]
    @State private var selected: String
    private let initialBridgeMediaID: String
    @StateObject private var presentation = MediaPresentation()
    @StateObject private var imageGeometry = NoteHeroGeometry()
    @StateObject private var viewerGeometry = NoteHeroGeometry()
    @Namespace private var imageTransition
    @State private var deletion = Set<String>()
    @State private var showsDeletion = false
    @State private var showsNewCollection = false
    @State private var newCollectionName = ""
    @State private var showsAuthorRemark = false
    @State private var remarkText = ""
    @State private var busy = false
    @State private var isRefreshingMetadata = false
    @State private var errorMessage: String?
    @State private var browserCaptureURL: URL?
    @State private var browserSheetItem: BrowserCaptureSheetItem?
    @State private var pendingMetadataNotice: String?
    @State private var share: MediaShareFiles?
    @State private var shareDirectory: URL?
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?
    @ScaledMetric(relativeTo: .title3) private var titleSize: CGFloat = 20
    @ScaledMetric(relativeTo: .body) private var bodySize: CGFloat = 16
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct BrowserCaptureSheetItem: Identifiable {
        let id = UUID()
        let url: URL
    }

    private var displayedAuthor: String {
        note.displayAuthor(remark: coordinator.remark(for: note.authorKey))
    }

    private var authorSubtitle: String? {
        var parts: [String] = []
        if displayedAuthor != note.author, !note.author.isEmpty {
            parts.append(note.author)
        }
        if let redID = note.authorRedID, !redID.isEmpty {
            parts.append(L10n.format("feed.author.id", redID))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    @MainActor
    init(note: LibraryNote, initialImage: UIImage, coordinator: DownloadCoordinator,
         namespace: Namespace.ID, heroGeometry: NoteHeroGeometry, onClose: @escaping () -> Void,
         onDelete: @escaping (Set<String>) async throws -> Void, onCopy: @escaping (String) -> Void,
         onTopic: @escaping (String) -> Void,
         initialSelectedID: String? = nil,
         heroMatchByMediaID: Bool = false,
         onSelectedMediaChange: ((String) -> Void)? = nil,
         onDeleteNote: (() -> Void)? = nil,
         onFilterAuthor: ((String) -> Void)? = nil) {
        self.note = note; self.initialImage = initialImage; self.coordinator = coordinator
        self.namespace = namespace; self.onDelete = onDelete; self.onCopy = onCopy; self.onTopic = onTopic
        self.heroGeometry = heroGeometry; self.onClose = onClose
        self.heroMatchByMediaID = heroMatchByMediaID
        self.onSelectedMediaChange = onSelectedMediaChange
        self.onDeleteNote = onDeleteNote
        self.onFilterAuthor = onFilterAuthor
        let resolvedInitial: String
        if let initialSelectedID, note.media.contains(where: { $0.id == initialSelectedID }) {
            resolvedInitial = initialSelectedID
        } else {
            resolvedInitial = note.cover?.id ?? ""
        }
        self.initialBridgeMediaID = resolvedInitial
        _media = State(initialValue: note.media)
        _selected = State(initialValue: resolvedInitial)
        heroGeometry.canPageBackward = (note.media.firstIndex { $0.id == resolvedInitial } ?? 0) > 0
    }

    private var activeHeroID: String {
        heroMatchByMediaID ? (selected.isEmpty ? note.id : selected) : note.id
    }

    private func preloadSurroundingMedia(for currentID: String) {
        guard !currentID.isEmpty else { return }
        var ids = [currentID]
        if let index = media.firstIndex(where: { $0.id == currentID }) {
            if index + 1 < media.count { ids.append(media[index + 1].id) }
            if index - 1 >= 0 { ids.append(media[index - 1].id) }
        }
        MediaPreviewImages.shared.preload(identifiers: ids)
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if media.isEmpty {
                        TextOnlyHero(note: note, width: geometry.size.width)
                            .modifier(NoteHeroFrame(geometry: heroGeometry, role: "image", id: activeHeroID))
                            .modifier(NoteHeroFrame(geometry: heroGeometry, role: "viewport", id: activeHeroID))
                    } else {
                        let height = min(geometry.size.width / note.coverRatio, geometry.size.height * 0.78)
                        TabView(selection: $selected) {
                            ForEach(media) { item in
                                PhotosMediaView(identifier: item.id, initialImage: item.id == initialBridgeMediaID ? initialImage : nil,
                                                active: selected == item.id, zoomTrigger: 0, backgroundColor: .systemBackground,
                                                onOpen: { openImage(item.id) },
                                                canvasIdentifier: "note-media-canvas-\(item.id)", heroGeometry: imageGeometry,
                                                cardGeometry: heroGeometry, cardID: heroMatchByMediaID ? item.id : note.id)
                                    .tag(item.id)
                            }
                        }
                        .tabViewStyle(.page(indexDisplayMode: .never))
                        .frame(height: max(180, height))
                        .modifier(NoteHeroFrame(geometry: heroGeometry, role: "viewport", id: activeHeroID))
                        .modifier(NoteHeroFrame(geometry: imageGeometry, role: "viewport", id: selected))
                        .overlay(alignment: .topTrailing) {
                            if media.count > 1 {
                                Text("\((media.firstIndex { $0.id == selected } ?? 0) + 1)/\(media.count)")
                                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                                    .contentTransition(.numericText())
                                    .padding(.horizontal, 10).padding(.vertical, 6)
                                    .foregroundStyle(.white)
                                    .xhsGlass(tint: .black.opacity(0.28), darkOverlay: true, in: Capsule())
                                    .padding(12)
                                    .animation(XHSDesign.animation(reduceMotion, XHSDesign.snappy), value: selected)
                            }
                        }
                        .overlay(alignment: .bottomTrailing) {
                            Button { openImage(selected) } label: {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                                    .frame(width: 44, height: 44).contentShape(Circle())
                                    .xhsGlass(tint: .black.opacity(0.22), interactive: true, darkOverlay: true, in: Circle())
                            }
                            .buttonStyle(.xhsGlass)
                            .accessibilityLabel(L10n.text("library.open"))
                            .accessibilityIdentifier("note-expand-media").padding(12)
                        }

                        if media.count > 1 {
                            HStack(spacing: 5) {
                                ForEach(media) { item in
                                    Capsule().fill(selected == item.id ? Color.coral : Color(uiColor: .systemGray4))
                                        .frame(width: selected == item.id ? 14 : 5, height: 5)
                                }
                            }
                            .animation(XHSDesign.animation(reduceMotion, .spring(response: 0.32, dampingFraction: 0.8)), value: selected)
                            .frame(maxWidth: .infinity).padding(.top, 12).padding(.bottom, 2).accessibilityHidden(true)
                        }
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        if !note.title.isEmpty {
                            NoteHeroTitle(text: note.title, size: titleSize, lines: 0, geometry: heroGeometry,
                                          id: note.id, accessibilityID: "note-title")
                                .modifier(NoteHeroFrame(geometry: heroGeometry, role: "title", id: note.id))
                        }
                        if !note.body.isEmpty {
                            Text(NoteCaption.attributed(note.body))
                                .font(.system(size: bodySize)).lineSpacing(6).textSelection(.enabled)
                                .accessibilityIdentifier("note-caption")
                                .environment(\.openURL, OpenURLAction { url in
                                    if let topic = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "name" })?.value,
                                       url.scheme == "xhsdn", url.host == "topic" {
                                        onTopic(topic); onClose(); return .handled
                                    }
                                    return .systemAction
                                })
                        }
                        let extraTopics = note.topics.filter { !note.body.contains("#" + $0) }
                        if !extraTopics.isEmpty {
                            Text(NoteCaption.attributed(extraTopics.map { "#" + $0 }.joined(separator: " ")))
                                .font(.system(size: bodySize)).textSelection(.enabled)
                                .environment(\.openURL, OpenURLAction { url in
                                    if let topic = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "name" })?.value {
                                        onTopic(topic); onClose(); return .handled
                                    }
                                    return .systemAction
                                })
                        }
                        Text(note.publishTime.map { L10n.format("feed.published", $0) } ??
                             L10n.format("feed.saved.date", note.date.formatted(date: .abbreviated, time: .omitted)))
                            .font(.system(size: 12)).foregroundStyle(.tertiary).padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 18)
                }
                .padding(.bottom, 20)
            }
            .accessibilityIdentifier("note-reader-scroll")
            .modifier(NoteHeroFrame(geometry: heroGeometry, role: "scroll", id: activeHeroID))
            .modifier(NoteHeroFrame(geometry: imageGeometry, role: "scroll", id: selected))
            .background(Color(uiColor: .systemBackground))
        }
        .xhsSafeAreaBar(edge: .top, spacing: 0) {
            authorBar
                .modifier(NoteHeroFrame(geometry: heroGeometry, role: "topBar", id: activeHeroID))
                .modifier(NoteHeroFrame(geometry: imageGeometry, role: "topBar", id: selected))
                .background { readerBarScrim(edge: .top) }
        }
        .xhsSafeAreaBar(edge: .bottom, spacing: 0) {
            actionBar
                .modifier(NoteHeroFrame(geometry: heroGeometry, role: "bottomBar", id: activeHeroID))
                .modifier(NoteHeroFrame(geometry: imageGeometry, role: "bottomBar", id: selected))
                .background { readerBarScrim(edge: .bottom) }
        }
        .background(Color(uiColor: .systemBackground))
        .onAppear {
            syncPagerState()
            preloadSurroundingMedia(for: selected)
        }
        .onChange(of: note.media) { _, newMedia in
            guard media != newMedia else { return }
            media = newMedia
            if !newMedia.contains(where: { $0.id == selected }) {
                selected = newMedia.first?.id ?? ""
            }
            syncPagerState()
            preloadSurroundingMedia(for: selected)
        }
        .onChange(of: selected) { _, newID in
            syncPagerState()
            preloadSurroundingMedia(for: newID)
            onSelectedMediaChange?(newID)
            if presentation.selection == nil { AppFeedback.play(.selection) }
        }
        .onChange(of: media.count) { _, _ in syncPagerState() }
        .background {
            NoteHeroPresentation(item: $presentation.selection, card: false, source: imageGeometry, destination: viewerGeometry,
                                 preview: { $0.image }, onDismiss: { if media.isEmpty { onClose() } }) { selection, close in
                MediaViewer(identifiers: selection.identifiers, initialIdentifier: selection.id,
                            initialImage: selection.image, transition: imageTransition, onDelete: delete, onSelect: { id in
                                var transaction = Transaction(animation: nil)
                                transaction.disablesAnimations = true
                                withTransaction(transaction) { selected = id }
                            }, heroGeometry: viewerGeometry, onClose: close)
            }
        }
        .onChange(of: presentation.errorMessage) { _, message in
            if let message { errorMessage = message; presentation.errorMessage = nil }
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
            presentation.cancel()
        }
        .alert(showsDeletion ? L10n.format("library.delete.title", deletion.count) : L10n.text("common.notice"),
               isPresented: Binding(get: { showsDeletion || errorMessage != nil }, set: {
                   if !$0 { showsDeletion = false; errorMessage = nil }
               })) {
            if showsDeletion {
                Button(L10n.text("library.delete.confirm"), role: .destructive) {
                    let ids = deletion; busy = true
                    Task {
                        defer { busy = false }
                        do { try await delete(ids); AppFeedback.play(.success) }
                        catch { if !isPhotosCancellation(error) { errorMessage = error.localizedDescription; AppFeedback.play(.error) } }
                    }
                }
                Button(L10n.text("common.cancel"), role: .cancel) {}
            } else { Button(L10n.text("common.ok"), role: .cancel) {} }
        } message: { Text(showsDeletion ? L10n.text("library.delete.message") : errorMessage ?? "") }
        .alert(L10n.text("common.notice"), isPresented: Binding(
            get: { browserCaptureURL != nil },
            set: { if !$0 { browserCaptureURL = nil } }
        )) {
            Button(L10n.text("library.metadata.open_browser")) {
                if let url = browserCaptureURL {
                    browserCaptureURL = nil
                    browserSheetItem = BrowserCaptureSheetItem(url: url)
                    AppFeedback.play(.navigation)
                }
            }
            Button(L10n.text("common.cancel"), role: .cancel) { browserCaptureURL = nil }
        } message: {
            Text(L10n.text("library.metadata.needs_browser"))
        }
        .sheet(item: $browserSheetItem, onDismiss: {
            if let notice = pendingMetadataNotice {
                pendingMetadataNotice = nil
                errorMessage = notice
            }
        }) { item in
            BrowserView(
                settings: coordinator.settings,
                initialURL: item.url,
                onImport: { _, _ in },
                onCaptureMetadata: { payload in
                    let applied = coordinator.applyBrowserNoteMetadata(payload, toNoteKey: note.id)
                    browserSheetItem = nil
                    if applied {
                        AppFeedback.play(.success)
                    } else {
                        AppFeedback.play(.warning)
                        pendingMetadataNotice = L10n.text("library.metadata.up_to_date")
                    }
                }
            )
        }
        .alert(L10n.text("library.collection.new"), isPresented: $showsNewCollection) {
            TextField(L10n.text("library.collection.name"), text: $newCollectionName)
            Button(L10n.text("common.cancel"), role: .cancel) {}
            Button(L10n.text("common.done")) {
                if let created = coordinator.createCollection(named: newCollectionName) {
                    coordinator.setMembership([note.id], in: created.id, included: true)
                }
            }
        }
        .alert(L10n.text("library.author.remark"), isPresented: $showsAuthorRemark) {
            TextField(L10n.text("library.author.remark"), text: $remarkText)
            Button(L10n.text("common.cancel"), role: .cancel) {}
            Button(L10n.text("common.done")) {
                if let authorKey = note.authorKey {
                    coordinator.setRemark(remarkText, for: authorKey)
                }
            }
        } message: {
            Text(L10n.text("library.author.remark.hint"))
        }
        .sheet(item: $share, onDismiss: {
            if let shareDirectory { try? FileManager.default.removeItem(at: shareDirectory) }
            shareDirectory = nil
        }) { MediaShareSheet(urls: $0.urls) }
        .disabled(busy)
        .tint(.coral)
    }

    @ViewBuilder
    private func readerBarScrim(edge: VerticalEdge) -> some View {
        if #available(iOS 26.0, *) {
            EmptyView()
        } else {
            let base = Color(uiColor: .systemBackground)
            LinearGradient(
                stops: edge == .top
                    ? [.init(color: base.opacity(0.95), location: 0),
                       .init(color: base.opacity(0.78), location: 0.72),
                       .init(color: base.opacity(0), location: 1)]
                    : [.init(color: base.opacity(0), location: 0),
                       .init(color: base.opacity(0.78), location: 0.28),
                       .init(color: base.opacity(0.95), location: 1)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: edge == .top ? .top : .bottom)
            .allowsHitTesting(false)
        }
    }

    private var authorBar: some View {
        XHSGlassContainer(spacing: 8) {
            HStack(spacing: 8) {
                Button { AppFeedback.play(.navigation); onClose() } label: {
                    Image(systemName: "chevron.left").font(.system(size: 18, weight: .semibold))
                        .frame(width: 44, height: 44).contentShape(Circle())
                        .xhsGlass(interactive: true, in: Circle())
                }
                .buttonStyle(.xhsGlass)
                .accessibilityLabel(L10n.text("common.done")).accessibilityIdentifier("note-close")
                Button {
                    if let profileURL = note.authorProfileURL {
                        AppFeedback.play(.navigation)
                        XHSAppLink.openAuthor(userID: note.authorID, profileURL: profileURL)
                    }
                } label: {
                    HStack(spacing: 8) {
                        NoteAuthorAvatar(name: displayedAuthor, url: note.avatarURL, size: 32)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(displayedAuthor).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                            if let subtitle = authorSubtitle {
                                Text(subtitle).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                    .padding(.leading, 6).padding(.trailing, 14)
                    .frame(minHeight: 44).contentShape(Capsule())
                    .xhsGlass(interactive: true, in: Capsule())
                }
                .buttonStyle(.xhsGlass).disabled(note.authorProfileURL == nil)
                .accessibilityIdentifier("note-author-profile")
                .accessibilityValue(note.authorProfileURL?.absoluteString ?? "")
                Spacer(minLength: 4)
                if let sourceURL = note.sourceURL {
                    Button {
                        AppFeedback.play(.navigation)
                        XHSAppLink.openNote(noteID: note.noteID, sourceURL: sourceURL)
                    } label: {
                        Text(L10n.text("feed.source")).font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(.white).padding(.horizontal, 14)
                            .frame(minHeight: 44).contentShape(Capsule())
                            .xhsGlass(tint: .coral, prominent: true, interactive: true, in: Capsule())
                    }
                    .buttonStyle(.xhsGlass)
                    .accessibilityIdentifier("note-source")
                }
                Menu {
                    if !media.isEmpty && !selected.isEmpty {
                        Button { exportCurrentMedia() } label: {
                            Label(L10n.text("library.share_current"), systemImage: "photo.on.rectangle")
                        }
                    }
                    Button { export() } label: {
                        Label(L10n.text("library.notes.share"), systemImage: "square.and.arrow.up")
                    }
                    Button { copyCaption() } label: {
                        Label(L10n.text("action.copy_caption"), systemImage: "doc.on.doc")
                    }
                    .disabled(note.body.isEmpty)

                    Divider()

                    Menu {
                        ForEach(coordinator.collections) { collection in
                            let included = collection.noteIDs.contains(note.id)
                            Button {
                                coordinator.setMembership([note.id], in: collection.id, included: !included)
                            } label: {
                                Label(collection.name, systemImage: included ? "checkmark" : "folder")
                            }
                        }
                        if !coordinator.collections.isEmpty {
                            Divider()
                        }
                        Button {
                            newCollectionName = ""
                            showsNewCollection = true
                        } label: {
                            Label(L10n.text("library.collection.new"), systemImage: "plus")
                        }
                    } label: {
                        Label(L10n.text("library.collection.add"), systemImage: "folder.badge.plus")
                    }

                    if let authorKey = note.authorKey {
                        Button {
                            remarkText = coordinator.remark(for: authorKey) ?? ""
                            showsAuthorRemark = true
                        } label: {
                            Label(L10n.text("library.author.remark"), systemImage: "pencil")
                        }
                        if let onFilterAuthor {
                            Button {
                                AppFeedback.play(.navigation)
                                onFilterAuthor(authorKey)
                                onClose()
                            } label: {
                                Label(L10n.text("library.author.view_notes"), systemImage: "person.text.rectangle")
                            }
                        }
                    }

                    if note.sourceURL != nil && !note.id.hasPrefix("asset:") {
                        Button { refreshMetadata() } label: {
                            Label(L10n.text("library.note.refresh_metadata"), systemImage: "arrow.clockwise")
                        }
                        .disabled(isRefreshingMetadata)
                    }

                    let canDeleteCurrent = !media.isEmpty && !selected.isEmpty
                    if canDeleteCurrent || media.count > 1 || onDeleteNote != nil {
                        Divider()
                        if canDeleteCurrent {
                            Button(role: .destructive) { confirmDelete([selected]) } label: {
                                Label(L10n.text("feed.delete.current"), systemImage: "trash")
                            }
                        }
                        if media.count > 1 {
                            Button(role: .destructive) { confirmDelete(Set(media.map(\.id))) } label: {
                                Label(L10n.text("feed.delete.note"), systemImage: "trash")
                            }
                        }
                        if let onDeleteNote {
                            Button(role: .destructive) {
                                AppFeedback.play(.warning)
                                onDeleteNote()
                                onClose()
                            } label: {
                                Label(L10n.text("library.notes.delete"), systemImage: "trash")
                            }
                        }
                    }
                } label: {
                    Group {
                        if isRefreshingMetadata {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "ellipsis").font(.system(size: 18, weight: .semibold))
                        }
                    }
                    .frame(width: 44, height: 44).contentShape(Circle())
                }
                .buttonStyle(.xhsGlass)
                .xhsGlass(interactive: true, in: Circle())
                .accessibilityLabel(L10n.text("common.more")).accessibilityIdentifier("note-more")
            }
            .foregroundStyle(.primary)
        }
        .padding(.horizontal, 12).padding(.top, 2).padding(.bottom, 6)
    }

    private var actionBar: some View {
        let favorited = coordinator.likedNotes.contains(note.id)
        return XHSGlassContainer(spacing: 10) {
            HStack(spacing: 10) {
                Button { copyCaption() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: copied ? "checkmark" : "square.and.pencil")
                            .contentTransition(.symbolEffect(.replace))
                        Text(L10n.text(copied ? "feed.copied" : "action.copy_caption"))
                            .font(.system(size: 14, weight: .medium)).lineLimit(1)
                            .contentTransition(.opacity)
                    }
                    .foregroundStyle(copied ? Color.coral : .secondary)
                    .padding(.horizontal, 16)
                    .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                    .contentShape(Capsule())
                    .xhsGlass(interactive: true, in: Capsule())
                }
                .buttonStyle(.xhsGlass)
                .disabled(note.body.isEmpty).accessibilityIdentifier("note-copy-caption")
                HStack(spacing: 0) {
                    Button { coordinator.toggleLike(noteID: note.id) } label: {
                        Image(systemName: favorited ? "heart.fill" : "heart")
                            .foregroundStyle(favorited ? Color.coral : .primary)
                            .contentTransition(.symbolEffect(.replace))
                            .symbolEffect(.bounce, value: favorited)
                            .font(.system(size: 21)).frame(width: 48, height: 48).contentShape(Rectangle())
                    }
                    .buttonStyle(.xhsGlass)
                    .accessibilityLabel(L10n.text(favorited ? "feed.bookmark.remove" : "feed.bookmark"))
                    .accessibilityIdentifier("note-like")
                    Button { export() } label: {
                        Image(systemName: "square.and.arrow.up").font(.system(size: 19))
                            .frame(width: 48, height: 48).foregroundStyle(.primary).contentShape(Rectangle())
                    }
                    .buttonStyle(.xhsGlass)
                    .accessibilityLabel(L10n.text("library.notes.share")).accessibilityIdentifier("note-share")
                }
                .padding(.horizontal, 4)
                .xhsGlass(interactive: true, in: Capsule())
            }
        }
        .padding(.horizontal, 14).padding(.top, 6).padding(.bottom, 4)
        .animation(XHSDesign.animation(reduceMotion, XHSDesign.snappy), value: copied)
    }

    private struct TextOnlyHero: View {
        let note: LibraryNote
        let width: CGFloat
        @ScaledMetric(relativeTo: .body) private var size: CGFloat = 16

        var body: some View {
            ZStack(alignment: .topLeading) {
                LinearGradient(colors: [Color(uiColor: .secondarySystemBackground),
                                        Color(uiColor: .tertiarySystemBackground)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                VStack(alignment: .leading, spacing: 10) {
                    Label(L10n.text("note.type.text"), systemImage: "text.alignleft")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(note.body.isEmpty ? note.title : String(note.body.prefix(220)))
                        .font(.system(size: size))
                        .lineSpacing(5)
                        .lineLimit(9)
                    Spacer(minLength: 0)
                }
                .padding(20)
            }
            .frame(width: width, height: max(180, width * 0.62))
            .clipped()
        }
    }

    private func syncPagerState() {
        heroGeometry.canPageBackward = (media.firstIndex { $0.id == selected } ?? 0) > 0
    }

    private func copyCaption() {
        onCopy(note.body)
        copied = true
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
    private func openImage(_ id: String) {
        imageGeometry.selectedID = id
        viewerGeometry.selectedID = id
        presentation.open(id, identifiers: media.map(\.id))
    }
    private func confirmDelete(_ ids: Set<String>) { deletion = ids; showsDeletion = true; AppFeedback.play(.warning) }
    private func delete(_ ids: Set<String>) async throws {
        try await onDelete(ids)
        media.removeAll { ids.contains($0.id) }
        if media.isEmpty {
            if presentation.selection == nil { onClose() }
        }
        else if !media.contains(where: { $0.id == selected }) { selected = media[0].id }
    }
    private func refreshMetadata() {
        guard !isRefreshingMetadata else { return }
        isRefreshingMetadata = true
        AppFeedback.play(.navigation)
        let noteKey = note.id
        Task {
            defer { isRefreshingMetadata = false }
            let outcome = await coordinator.refreshNoteMetadata(noteKey: noteKey)
            switch outcome {
            case .updated:
                AppFeedback.play(.success)
            case .unchanged:
                AppFeedback.play(.confirmation)
                errorMessage = L10n.text("library.metadata.up_to_date")
            case .needsBrowser(let url):
                AppFeedback.play(.warning)
                browserCaptureURL = url
            case .failed(let message):
                AppFeedback.play(.error)
                errorMessage = message
            }
        }
    }

    private func exportCurrentMedia() {
        guard !media.isEmpty, !selected.isEmpty else { return }
        let targetID = selected
        busy = true; AppFeedback.play(.navigation)
        Task {
            defer { busy = false }
            do {
                let files = try await MediaExporter.shared.export(identifiers: [targetID])
                shareDirectory = files.directory; share = files
            } catch {
                if !isPhotosCancellation(error) {
                    errorMessage = error.localizedDescription
                    AppFeedback.play(.error)
                }
            }
        }
    }

    private func export() {
        busy = true; AppFeedback.play(.navigation)
        Task {
            defer { busy = false }
            do {
                let files = try await MediaExporter.shared.export(notes: [note])
                shareDirectory = files.directory; share = files
            } catch { if !isPhotosCancellation(error) { errorMessage = error.localizedDescription; AppFeedback.play(.error) } }
        }
    }
}
