import SwiftUI
import WebKit
import Combine

/// A persistent browsing surface. It shares the app's website data store with
/// the rest of the downloader, so a login performed here immediately supplies
/// cookies to the parser and the media transfers.
struct BrowserView: View {
    @ObservedObject var settings: AppSettings
    var initialURL: URL? = nil
    var keepOpenOnImport: Bool = false
    var onImport: (BrowserImport, ImportRequest.Behavior) -> Void
    var onCaptureMetadata: ((BrowserNotePayload) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("browser.zoom") private var storedZoom: Double = 1.0
    @StateObject private var model = BrowserModel()
    @ObservedObject private var session = WebSession.shared

    @State private var showsLinks = false
    @State private var showsZoom = false
    @State private var isImporting = false
    @State private var zoomBeforeEditing: Double?
    @State private var toastMessage: String?
    @State private var toastTask: Task<Void, Never>?
    @FocusState private var addressFocused: Bool

    var body: some View {
        NavigationStack {
            BrowserWebContainer(model: model)
                .overlay(alignment: .top) {
                    if model.progress > 0, model.progress < 1 {
                        ProgressView(value: model.progress)
                            .progressViewStyle(.linear)
                            .tint(.coral)
                    }
                }
                .overlay(alignment: .bottom) {
                    if let toastMessage {
                        Label(toastMessage, systemImage: "checkmark.circle.fill")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .xhsGlass(in: Capsule())
                            .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 12)
                            .allowsHitTesting(false)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(XHSDesign.animation(reduceMotion, XHSDesign.snappy), value: toastMessage)
                .xhsSafeAreaBar(edge: .top, spacing: 0) { addressBar }
                .xhsSafeAreaBar(edge: .bottom, spacing: 0) { bottomBar }
            .navigationTitle(session.account?.name ?? L10n.text("browser.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarContent }
            .sheet(isPresented: $showsLinks) {
                BrowserLinkList(
                    links: model.noteLinks,
                    onOpen: { link in
                        showsLinks = false
                        model.load(link.href)
                    },
                    onImport: { link in
                        showsLinks = false
                        onImport(.link(link.href), .direct)
                        if keepOpenOnImport {
                            showQueuedToast()
                        }
                    },
                    onBatchImport: { selected in
                        showsLinks = false
                        let joined = selected.map(\.href).joined(separator: "\n")
                        guard !joined.isEmpty else { return }
                        onImport(.link(joined), .direct)
                        if keepOpenOnImport {
                            showQueuedToast()
                        }
                    }
                )
            }
            .sheet(isPresented: $showsZoom) {
                zoomSheet
                    .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.medium, .large] : [.height(240), .medium])
            }
            .task {
                let clampedZoom = min(max(storedZoom, 0.5), 2.0)
                if abs(model.zoom - clampedZoom) > 0.001 {
                    model.zoom = clampedZoom
                }
                model.startSessionObservation()
                if model.address.isEmpty {
                    model.load(initialURL?.absoluteString ?? "https://www.xiaohongshu.com/explore")
                }
            }
            .onChange(of: model.zoom) { _, newValue in
                let clamped = min(max(newValue, 0.5), 2.0)
                if abs(storedZoom - clamped) > 0.001 {
                    storedZoom = clamped
                }
            }
            .onDisappear {
                toastTask?.cancel()
                toastTask = nil
                model.stopSessionObservation()
                Task { await model.refreshSession() }
            }
            .onChange(of: showsLinks) { _, shown in if shown { AppFeedback.play(.navigation) } }
            .onChange(of: showsZoom) { _, shown in if shown { AppFeedback.play(.navigation) } }
            .onChange(of: model.alert) { _, message in if message != nil { AppFeedback.play(.error) } }
            .alert(L10n.text("common.notice"), isPresented: Binding(
                get: { model.alert != nil }, set: { if !$0 { model.alert = nil } }
            )) {
                Button(L10n.text("common.ok"), role: .cancel) { model.alert = nil }
            } message: { Text(model.alert ?? "") }
        }
        .tint(.coral)
    }

    private func showQueuedToast(_ message: String = L10n.text("browser.keep_open_queued")) {
        toastTask?.cancel()
        toastMessage = message
        AppFeedback.play(.success)
        toastTask = Task {
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            toastMessage = nil
        }
    }

    private var addressBar: some View {
        HStack(spacing: 8) {
            if model.currentURL?.scheme?.lowercased() == "https" {
                Image(systemName: "lock.fill")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            TextField(L10n.text("web.address"), text: $model.address)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.callout)
                .focused($addressFocused)
                .onChange(of: addressFocused) { _, focused in model.setEditingAddress(focused) }
                .submitLabel(.go)
                .onSubmit {
                    addressFocused = false
                    model.commitAddress()
                    AppFeedback.play(.confirmation)
                }
                .accessibilityIdentifier("browser-address-field")
            if model.isLoading {
                Button {
                    model.stop()
                    AppFeedback.play(.deactivation)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.text("action.stop"))
            } else {
                if !model.address.isEmpty {
                    Button {
                        model.address = ""
                        addressFocused = true
                        AppFeedback.play(.selection)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.text("browser.clear_address"))
                    .accessibilityIdentifier("browser-clear-address")
                }
                if !addressFocused {
                    Button {
                        model.reload()
                        AppFeedback.play(.confirmation)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.text("browser.reload"))
                }
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 40)
        .xhsGlass(interactive: true, in: Capsule())
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background { browserBarBackdrop(edge: .top) }
    }

    private var bottomBar: some View {
        let canImport = model.currentNoteURL != nil && !isImporting
        return XHSGlassContainer(spacing: 6) {
            if let onCaptureMetadata {
                Button {
                    captureMetadata(onCaptureMetadata)
                } label: {
                    Label(L10n.text("browser.capture_metadata"), systemImage: "arrow.triangle.2.circlepath")
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(.white)
                        .opacity(canImport ? 1 : 0.45)
                        .padding(.horizontal, 16)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Capsule())
                        .xhsGlass(tint: .coral, prominent: true, interactive: canImport, in: Capsule())
                }
                .buttonStyle(.xhsGlass)
                .disabled(!canImport)
                .accessibilityIdentifier("browser-capture-metadata")
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        downloadCurrentButton(canImport: canImport, expandWidth: true)
                        Button {
                            importCurrent(.select)
                        } label: {
                            Label(L10n.text("browser.choose"), systemImage: "checklist")
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(.primary)
                                .opacity(canImport ? 1 : 0.45)
                                .padding(.horizontal, 10)
                                .frame(minHeight: 44)
                                .contentShape(Capsule())
                                .xhsGlass(interactive: canImport, in: Capsule())
                        }
                        .buttonStyle(.xhsGlass)
                        .disabled(!canImport)

                        Button {
                            importCurrent(.informationOnly)
                        } label: {
                            Label(L10n.text("browser.save_caption"), systemImage: "text.alignleft")
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .foregroundStyle(.primary)
                                .opacity(canImport ? 1 : 0.45)
                                .padding(.horizontal, 10)
                                .frame(minHeight: 44)
                                .contentShape(Capsule())
                                .xhsGlass(interactive: canImport, in: Capsule())
                        }
                        .buttonStyle(.xhsGlass)
                        .disabled(!canImport)

                        linksCircleButton
                    }

                    HStack(spacing: 6) {
                        downloadCurrentButton(canImport: canImport, expandWidth: true)
                        Button {
                            importCurrent(.select)
                        } label: {
                            Image(systemName: "checklist")
                                .foregroundStyle(.primary)
                                .opacity(canImport ? 1 : 0.45)
                                .frame(width: 44, height: 44)
                                .contentShape(Circle())
                                .xhsGlass(interactive: canImport, in: Circle())
                        }
                        .buttonStyle(.xhsGlass)
                        .disabled(!canImport)
                        .accessibilityLabel(L10n.text("browser.choose"))

                        Button {
                            importCurrent(.informationOnly)
                        } label: {
                            Image(systemName: "text.alignleft")
                                .foregroundStyle(.primary)
                                .opacity(canImport ? 1 : 0.45)
                                .frame(width: 44, height: 44)
                                .contentShape(Circle())
                                .xhsGlass(interactive: canImport, in: Circle())
                        }
                        .buttonStyle(.xhsGlass)
                        .disabled(!canImport)
                        .accessibilityLabel(L10n.text("browser.save_caption"))

                        linksCircleButton
                    }
                }
            }
        }
        .font(.footnote.weight(.semibold))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background { browserBarBackdrop(edge: .bottom) }
    }

    private func downloadCurrentButton(canImport: Bool, expandWidth: Bool) -> some View {
        Button {
            importCurrent(.direct)
        } label: {
            Label(L10n.text("browser.download_this"), systemImage: "arrow.down.circle.fill")
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundStyle(.white)
                .opacity(canImport ? 1 : 0.45)
                .padding(.horizontal, 12)
                .frame(maxWidth: expandWidth ? .infinity : nil, minHeight: 44)
                .contentShape(Capsule())
                .xhsGlass(tint: .coral, prominent: true, interactive: canImport, in: Capsule())
        }
        .buttonStyle(.xhsGlass)
        .disabled(!canImport)
        .layoutPriority(1)
    }

    private var linksCircleButton: some View {
        Button {
            model.refreshLinks()
            showsLinks = true
        } label: {
            Image(systemName: "list.bullet.rectangle")
                .foregroundStyle(.primary)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
                .xhsGlass(interactive: true, in: Circle())
        }
        .buttonStyle(.xhsGlass)
        .accessibilityLabel(L10n.text("browser.links"))
        .accessibilityIdentifier("browser-links-button")
    }

    @ViewBuilder
    private func browserBarBackdrop(edge: VerticalEdge) -> some View {
        if #available(iOS 26.0, *) {
            Color.clear
        } else {
            Rectangle()
                .fill(.bar)
                .overlay(alignment: edge == .top ? .bottom : .top) {
                    Divider()
                }
                .ignoresSafeArea(edges: edge == .top ? .top : .bottom)
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button(L10n.text("common.close")) {
                AppFeedback.play(.navigation)
                dismiss()
            }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button {
                model.goBack()
                AppFeedback.play(.navigation)
            } label: {
                Image(systemName: "chevron.backward")
            }
            .disabled(!model.canGoBack)
            .accessibilityLabel(L10n.text("browser.back"))

            Button {
                model.goForward()
                AppFeedback.play(.navigation)
            } label: {
                Image(systemName: "chevron.forward")
            }
            .disabled(!model.canGoForward)
            .accessibilityLabel(L10n.text("browser.forward"))

            Menu {
                Button {
                    model.reload()
                    AppFeedback.play(.confirmation)
                } label: {
                    Label(L10n.text("browser.reload"), systemImage: "arrow.clockwise")
                }
                Button {
                    showsZoom = true
                } label: {
                    Label(L10n.text("browser.zoom"), systemImage: "textformat.size")
                }
                if let url = model.currentURL {
                    Link(destination: url) {
                        Label(L10n.text("browser.open_system"), systemImage: "safari")
                    }
                }
                if session.account == nil {
                    Button {
                        model.load("https://www.xiaohongshu.com/explore")
                    } label: {
                        Label(L10n.text("browser.login"), systemImage: "person.crop.circle")
                    }
                }
            } label: {
                if #available(iOS 26.0, *) {
                    Image(systemName: "ellipsis")
                } else {
                    Image(systemName: "ellipsis.circle")
                }
            }
            .accessibilityLabel(L10n.text("common.more"))
        }
    }

    private var zoomSheet: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(L10n.text("browser.zoom")).font(.headline)
                HStack {
                    Text("\(Int(model.zoom * 100))%")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Slider(value: $model.zoom, in: 0.5...2.0, step: 0.1) { editing in
                        if editing { zoomBeforeEditing = model.zoom }
                        else {
                            let changed = zoomBeforeEditing.map { $0 != model.zoom } ?? false
                            zoomBeforeEditing = nil
                            if changed { AppFeedback.play(.selection) }
                        }
                    }
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    XHSGlassContainer(spacing: 8) {
                        HStack(spacing: 8) {
                            ForEach([0.75, 1.0, 1.25, 1.5], id: \.self) { value in
                                let selected = abs(model.zoom - value) < 0.01
                                Button {
                                    guard model.zoom != value else { return }
                                    model.zoom = value
                                    AppFeedback.play(.selection)
                                } label: {
                                    Text("\(Int(value * 100))%")
                                        .font(.footnote.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(selected ? .white : .primary)
                                        .padding(.horizontal, 14)
                                        .frame(minHeight: 36)
                                        .contentShape(Capsule())
                                        .xhsGlass(tint: selected ? .coral : nil, prominent: selected, interactive: true, in: Capsule())
                                }
                                .buttonStyle(.xhsGlass)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
                .scrollClipDisabled()
            }
            .padding(20)
        }
    }

    private func captureMetadata(_ handler: @escaping (BrowserNotePayload) -> Void) {
        guard !isImporting else { return }
        guard model.currentNoteURL != nil else {
            model.alert = L10n.text("browser.no_note")
            return
        }
        isImporting = true
        Task {
            defer { isImporting = false }
            if let payload = await model.extractCurrentNote() {
                handler(payload)
                dismiss()
            } else {
                model.alert = L10n.text("browser.no_note")
            }
        }
    }

    /// Prefers the note object already in the page; falls back to the URL only
    /// when the page has no structured state yet (for example a just-opened tab).
    private func importCurrent(_ behavior: ImportRequest.Behavior) {
        guard !isImporting else { return }
        guard let url = model.currentNoteURL else {
            model.alert = L10n.text("browser.no_note")
            return
        }
        isImporting = true
        Task {
            defer { isImporting = false }
            if let payload = await model.extractCurrentNote() {
                onImport(.page(payload), behavior)
            } else {
                onImport(.link(url.absoluteString), behavior)
            }
            if keepOpenOnImport {
                showQueuedToast()
            }
        }
    }
}

private struct BrowserLinkList: View {
    let links: [BrowserLink]
    let onOpen: (BrowserLink) -> Void
    let onImport: (BrowserLink) -> Void
    let onBatchImport: ([BrowserLink]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedIDs = Set<String>()

    private var allSelected: Bool {
        !links.isEmpty && selectedIDs.count == links.count
    }

    private var selectedLinks: [BrowserLink] {
        links.filter { selectedIDs.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            List {
                if links.isEmpty {
                    Section {
                        Text(L10n.text("browser.links.empty"))
                            .foregroundStyle(.secondary)
                    } footer: {
                        Text(L10n.text("browser.links.hint"))
                    }
                } else {
                    Section {
                        ForEach(links) { link in
                            let selected = selectedIDs.contains(link.id)
                            HStack(spacing: 12) {
                                Button {
                                    if selected {
                                        selectedIDs.remove(link.id)
                                    } else {
                                        selectedIDs.insert(link.id)
                                    }
                                    AppFeedback.play(.selection)
                                } label: {
                                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                        .font(.title3)
                                        .foregroundStyle(selected ? Color.coral : Color.secondary)
                                        .frame(width: 32, height: 32)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(selected ? .isSelected : [])

                                Button {
                                    onOpen(link)
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(link.title.isEmpty ? link.id : link.title)
                                            .font(.callout)
                                            .lineLimit(2)
                                            .foregroundStyle(.primary)
                                        Text(link.id)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                            .swipeActions {
                                Button {
                                    onImport(link)
                                } label: {
                                    Label(L10n.text("browser.download_this"), systemImage: "arrow.down")
                                }
                                .tint(.coral)
                            }
                        }
                    } header: {
                        Text(L10n.text("browser.links"))
                    } footer: {
                        Text(L10n.text("browser.links.hint"))
                    }
                }
            }
            .xhsSafeAreaBar(edge: .bottom, spacing: 0) {
                if !selectedIDs.isEmpty {
                    Button {
                        onBatchImport(selectedLinks)
                    } label: {
                        Label(
                            L10n.format("browser.batch_download", selectedIDs.count),
                            systemImage: "arrow.down.circle.fill"
                        )
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .contentShape(Capsule())
                        .xhsGlass(tint: .coral, prominent: true, interactive: true, in: Capsule())
                    }
                    .buttonStyle(.xhsGlass)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .xhsBarBackdrop(edge: .bottom)
                    .accessibilityIdentifier("browser-batch-download")
                }
            }
            .navigationTitle(L10n.text("browser.links"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !links.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(L10n.text(allSelected ? "library.deselect_all" : "library.select_all")) {
                            if allSelected {
                                selectedIDs.removeAll()
                            } else {
                                selectedIDs = Set(links.map(\.id))
                            }
                            AppFeedback.play(.selection)
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L10n.text("common.done")) { dismiss() }
                }
            }
        }
        .tint(.coral)
    }
}

/// What the browser hands to the import pipeline: either the note data it already
/// has, or a link when the page has no usable state.
enum BrowserImport {
    case page(BrowserNotePayload)
    case link(String)

    var text: String {
        switch self {
        case .page(let payload): return payload.pageURL.absoluteString
        case .link(let value): return value
        }
    }
}

/// Structured note data captured from the live page. Passing it to the download
/// pipeline skips a second network request and keeps the page's own access token.
struct BrowserNotePayload: @unchecked Sendable {
    let note: [String: Any]
    let comments: Any?
    let pageURL: URL
    let noteID: String
}

struct BrowserLink: Identifiable, Hashable {
    let id: String
    let href: String
    let title: String
}

@MainActor
final class BrowserModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKHTTPCookieStoreObserver {
    @Published var address = ""
    @Published var progress: Double = 0
    @Published var isLoading = false
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var noteLinks: [BrowserLink] = []
    @Published var currentURL: URL?
    @Published var alert: String?
    @Published var zoom: Double = {
        if let saved = UserDefaults.standard.object(forKey: "browser.zoom") as? Double {
            return min(max(saved, 0.5), 2.0)
        }
        return 1.0
    }() {
        didSet {
            let clamped = min(max(zoom, 0.5), 2.0)
            if abs(zoom - clamped) > 0.001 {
                zoom = clamped
                return
            }
            webView.pageZoom = clamped
            UserDefaults.standard.set(clamped, forKey: "browser.zoom")
        }
    }

    private(set) lazy var webView: WKWebView = {
        let configuration = WKWebViewConfiguration()
        // The shared store is what makes a login persist across launches and
        // what lets the downloader read the same cookies.
        configuration.websiteDataStore = WebSession.shared.dataStore
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.defaultWebpagePreferences.preferredContentMode = .desktop
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        view.pageZoom = zoom
        view.isInspectable = false
        return view
    }()

    private var progressObservation: NSKeyValueObservation?
    private var urlObservation: NSKeyValueObservation?
    private var backObservation: NSKeyValueObservation?
    private var forwardObservation: NSKeyValueObservation?

    override init() {
        super.init()
        _ = webView
        // Bind the weak reference to a local constant before hopping to the main
        // actor: capturing a mutable weak binding inside Task is a Swift 6 error.
        progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
            let value = view.estimatedProgress
            guard let owner = self else { return }
            Task { @MainActor in owner.progress = value }
        }
        urlObservation = webView.observe(\.url, options: [.new]) { [weak self] view, _ in
            let url = view.url
            guard let owner = self else { return }
            Task { @MainActor in
                guard let url else { return }
                owner.currentURL = url
                if !owner.isEditingAddress { owner.address = url.absoluteString }
            }
        }
        backObservation = webView.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
            let value = view.canGoBack
            guard let owner = self else { return }
            Task { @MainActor in owner.canGoBack = value }
        }
        forwardObservation = webView.observe(\.canGoForward, options: [.new]) { [weak self] view, _ in
            let value = view.canGoForward
            guard let owner = self else { return }
            Task { @MainActor in owner.canGoForward = value }
        }
    }

    private var isEditingAddress = false
    private var observesSession = false
    private var cookieRefresh: Task<Void, Never>?
    private var sessionNeedsRefresh = false

    func setEditingAddress(_ editing: Bool) {
        isEditingAddress = editing
    }

    func startSessionObservation() {
        guard !observesSession else { return }
        observesSession = true
        webView.configuration.websiteDataStore.httpCookieStore.add(self)
    }

    func stopSessionObservation() {
        guard observesSession else { return }
        observesSession = false
        webView.configuration.websiteDataStore.httpCookieStore.remove(self)
    }

    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { @MainActor [weak self] in
            guard let self, self.observesSession else { return }
            self.sessionNeedsRefresh = true
            guard self.cookieRefresh == nil else { return }
            self.cookieRefresh = Task { @MainActor [weak self] in
                guard let self else { return }
                repeat {
                    self.sessionNeedsRefresh = false
                    await self.refreshSession()
                } while self.sessionNeedsRefresh && self.observesSession
                self.cookieRefresh = nil
            }
        }
    }

    func refreshSession() async {
        await WebSession.shared.captureAccount(from: webView)
    }

    /// The live page URL, including `xsec_token` and friends. Rebuilding a bare
    /// `/explore/ID` would drop the token the signed-in page actually used.
    var currentNoteURL: URL? {
        guard let url = currentURL, Self.noteID(from: url) != nil else { return nil }
        return url
    }

    static func noteID(from url: URL) -> String? {
        XHSURLDetector.noteID(from: url)
    }

    func load(_ string: String) {
        guard let url = Self.normalizedURL(string) else {
            alert = L10n.text("error.invalid_url")
            return
        }
        address = url.absoluteString
        webView.load(URLRequest(url: url))
    }

    func commitAddress() {
        load(address)
    }

    static func normalizedURL(_ string: String) -> URL? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let value = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let url = URL(string: value),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func reload() { webView.reload() }
    func stop() { webView.stopLoading() }

    /// Reads the note object that the signed-in page has already loaded, so the
    /// app parses the same data the browser shows instead of fetching the URL
    /// again. Returns nil when the page has no note state yet.
    func extractCurrentNote() async -> BrowserNotePayload? {
        guard let pageURL = currentURL, let noteID = Self.noteID(from: pageURL) else { return nil }
        let script = Self.noteCaptureScript(noteID: noteID)
        guard let text = try? await webView.evaluateJavaScript(script) as? String,
              currentURL == pageURL,
              let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let note = object["note"] as? [String: Any] else { return nil }
        return BrowserNotePayload(note: note,
                                  comments: object["comments"],
                                  pageURL: pageURL,
                                  noteID: noteID)
    }

    static func noteCaptureScript(noteID: String) -> String {
        // JSON encoding keeps this helper safe even outside the validated URL path.
        let encodedID = String(data: try! JSONEncoder().encode(noteID), encoding: .utf8)!
        return """
        (() => {
          const target = \(encodedID);
          const s = window.__INITIAL_STATE__;
          if (!s) return null;
          const unwrap = v => (v && typeof v === 'object' && ('_rawValue' in v)) ? v._rawValue : v;
          const identity = v => v && (v.noteId || v.note_id || v.id);
          const fromEntry = entry => entry && unwrap(unwrap(entry).note || unwrap(entry));
          const map = unwrap(s.note && s.note.noteDetailMap);
          let note = null;
          if (map && typeof map === 'object') {
            note = fromEntry(map[target]);
            if (note && identity(note) && identity(note) !== target) note = null;
            if (!note) note = Object.values(map).map(fromEntry).find(v => identity(v) === target) || null;
          }
          if (!note) {
            const data = unwrap(s.noteData && s.noteData.data);
            const candidate = data ? unwrap(data.noteData) : null;
            if (identity(candidate) === target) note = candidate;
          }
          if (!note) return null;
          const comments = unwrap(s.note && s.note.comments);
          return JSON.stringify({ note: note, comments: comments || null });
        })()
        """
    }

    func refreshLinks() {
        let script = """
        (() => {
          const out = [];
          const byId = new Map();
          document.querySelectorAll('a[href*="/explore/"], a[href*="/discovery/item/"], a[href*="/user/profile/"]').forEach(a => {
            const href = a.href || '';
            const m = href.match(/(?:\\/explore\\/|\\/discovery\\/item\\/|\\/user\\/profile\\/[^/?#]+\\/)([0-9a-zA-Z]{24})(?:[/?#]|$)/);
            if (!m) return;
            const id = m[1];
            const title = (a.innerText || a.getAttribute('title') || '').trim().replace(/\\s+/g, ' ').slice(0, 80);
            if (byId.has(id)) {
              const existing = byId.get(id);
              if (!existing.title && title) existing.title = title;
              return;
            }
            const item = {id: id, href: href, title: title};
            byId.set(id, item);
            out.push(item);
          });
          return JSON.stringify(out.slice(0, 200));
        })()
        """
        webView.evaluateJavaScript(script) { [weak self] result, _ in
            guard let text = result as? String, let data = text.data(using: .utf8),
                  let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
            let links = items.compactMap { item -> BrowserLink? in
                guard let id = item["id"] as? String, let href = item["href"] as? String else { return nil }
                return BrowserLink(id: id, href: href, title: item["title"] as? String ?? "")
            }
            Task { @MainActor in self?.noteLinks = links }
        }
    }

    // MARK: - WKUIDelegate

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url,
           let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            webView.load(navigationAction.request)
        }
        return nil
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let scheme = navigationAction.request.url?.scheme?.lowercased(),
           !["http", "https", "about", "blob", "data"].contains(scheme) {
            // Silently ignore app deep-link schemes (e.g. xhsdiscover://) so
            // they don't fail provisional navigation with an error alert.
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
        syncNavigationState()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        progress = 1
        syncNavigationState()
        Task { await refreshSession() }
        refreshLinks()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        syncNavigationState()
        if (error as NSError).code != NSURLErrorCancelled { alert = error.localizedDescription }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        syncNavigationState()
        if (error as NSError).code != NSURLErrorCancelled { alert = error.localizedDescription }
    }

    private func syncNavigationState() {
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
    }
}

private struct BrowserWebContainer: UIViewRepresentable {
    @ObservedObject var model: BrowserModel

    func makeUIView(context: Context) -> WKWebView {
        model.webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}
}
