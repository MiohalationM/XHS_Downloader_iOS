import SwiftUI
import UIKit
import Photos
import WebKit
import UniformTypeIdentifiers

/// Settings open on an overview: the account, the three switches people touch
/// most, and one row per area with its current state. Each area has its own
/// page, so no single screen carries all seven groups at once.
struct SettingsView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var coordinator: DownloadCoordinator
    @ObservedObject private var session = WebSession.shared

    @State private var showsBrowser = false
    @State private var pendingBrowserImport: (BrowserImport, ImportRequest.Behavior)?
    @State private var storage = StorageUsage()
    @State private var statusMessage: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        AccountSettingsView(settings: settings, coordinator: coordinator)
                    } label: {
                        accountHeader
                    }
                    .accessibilityIdentifier("settings-row-account")
                }

                if session.account == nil {
                    Section {
                        Button {
                            showsBrowser = true
                        } label: {
                            Label(L10n.text("settings.account.sign_in"), systemImage: "person.crop.circle.badge.checkmark")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity, minHeight: 46)
                                .contentShape(Capsule())
                                .xhsGlass(tint: .coral, prominent: true, interactive: true, in: Capsule())
                        }
                        .buttonStyle(.xhsGlass)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                        .accessibilityIdentifier("settings-sign-in")
                    }
                }

                Section {
                    Toggle(isOn: $settings.clipboardSuggestions.feedbackSelection()) {
                        SettingsRowLabel(title: L10n.text("settings.clipboard"), systemImage: "doc.on.clipboard.fill", color: .orange)
                    }
                    Toggle(isOn: $settings.selectiveDownload.feedbackSelection()) {
                        SettingsRowLabel(title: L10n.text("settings.selective"), systemImage: "checklist", color: .blue)
                    }
                    Picker(selection: $settings.policy.destination.feedbackSelection()) {
                        ForEach(SaveDestination.allCases, id: \.self) { value in
                            Text(L10n.text("destination." + value.rawValue)).tag(value)
                        }
                    } label: {
                        SettingsRowLabel(title: L10n.text("settings.destination"), systemImage: "tray.and.arrow.down.fill", color: .green)
                    }
                } header: {
                    Text(L10n.text("settings.group.quick"))
                }

                Section {
                    row(L10n.text("settings.group.media"), "photo.on.rectangle.angled", .coral,
                        value: L10n.text("image.format." + settings.policy.imageFormat.rawValue), id: "media") {
                        MediaSettingsView(settings: settings)
                    }
                    let destinationTitle = L10n.text("destination." + settings.policy.destination.rawValue)
                    row(L10n.text("settings.group.archive"), "folder.fill", .blue,
                        value: settings.policy.namingEnabled ? "\(destinationTitle) · \(L10n.text("settings.naming.custom"))" : destinationTitle,
                        id: "archive") {
                        ArchiveSettingsView(settings: settings, coordinator: coordinator)
                    }
                    row(L10n.text("settings.group.network"), "network", .teal,
                        value: settings.policy.proxy.trimmingCharacters(in: .whitespaces).isEmpty
                            ? L10n.format("settings.seconds", Int(settings.policy.timeout))
                            : L10n.text("settings.proxy.configured"), id: "network") {
                        NetworkSettingsView(settings: settings)
                    }
                    row(L10n.text("settings.group.interaction"), "hand.tap.fill", .purple,
                        value: L10n.text("appearance." + settings.appearance), id: "interaction") {
                        InteractionSettingsView(settings: settings)
                    }
                    row(L10n.text("settings.group.storage"), "externaldrive.fill", .gray,
                        value: ByteCountFormatter.string(fromByteCount: storage.total, countStyle: .file), id: "storage") {
                        StorageSettingsView(settings: settings, coordinator: coordinator)
                    }
                }

                Section {
                    row(L10n.text("settings.about"), "info.circle.fill", .indigo, value: SettingsView.versionString, id: "about") {
                        AboutSettingsView(settings: settings, coordinator: coordinator)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(14)
            .scrollContentBackground(.hidden)
            .background { GlassBackdrop(color: .coral, intensity: 0.8) }
            .navigationTitle(L10n.text("settings.title"))
            .onChange(of: showsBrowser) { _, shown in if shown { AppFeedback.play(.navigation) } }
            .onAppear {
                Task { storage = await SettingsView.loadStorage() }
            }
            .task {
                if let loadError = coordinator.loadError, !loadError.isEmpty {
                    statusMessage = L10n.format("library.load.failed", loadError)
                }
            }
            .sheet(isPresented: $showsBrowser, onDismiss: flushPendingBrowserImport) {
                BrowserView(settings: settings) { importValue, behavior in
                    pendingBrowserImport = (importValue, behavior)
                    showsBrowser = false
                }
            }
            .settingsAlert($statusMessage)
        }
        .tint(.coral)
    }

    private func flushPendingBrowserImport() {
        guard let pending = pendingBrowserImport else { return }
        pendingBrowserImport = nil
        switch pending.0 {
        case .page(let payload): coordinator.enqueue(payload, behavior: pending.1)
        case .link(let text): coordinator.enqueue(text, behavior: pending.1)
        }
    }

    private var accountHeader: some View {
        HStack(spacing: 14) {
            Group {
                if let account = session.account {
                    NoteAuthorAvatar(name: account.name, url: account.avatar, size: 56)
                } else {
                    Circle()
                        .fill(Color.coral.opacity(0.12))
                        .frame(width: 56, height: 56)
                        .overlay {
                            Image(systemName: "person.fill")
                                .font(.title2.weight(.semibold))
                                .foregroundStyle(Color.coral)
                        }
                }
            }
            .overlay(alignment: .bottomTrailing) {
                    Circle()
                        .fill(session.account == nil ? Color(uiColor: .systemGray3) : Color.green)
                        .frame(width: 14, height: 14)
                        .overlay(Circle().stroke(Color.cardBackground, lineWidth: 2.5))
                }
            VStack(alignment: .leading, spacing: 4) {
                Text(session.account?.name ?? L10n.text("settings.account.signed_out"))
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                Text(accountDetail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 6)
    }

    private var accountDetail: String {
        guard let account = session.account else { return L10n.text("settings.account.hint.short") }
        var parts: [String] = [L10n.text("settings.account.signed_in")]
        if let redID = account.redID, !redID.isEmpty { parts.append(L10n.text("caption.red_id") + " " + redID) }
        else if let uid = account.uid, !uid.isEmpty { parts.append(uid) }
        return parts.joined(separator: " · ")
    }

    private func row<Destination: View>(_ title: String, _ systemImage: String, _ color: Color,
                                        value: String?, id: String,
                                        @ViewBuilder destination: @escaping () -> Destination) -> some View {
        NavigationLink {
            destination()
        } label: {
            HStack {
                SettingsRowLabel(title: title, systemImage: systemImage, color: color)
                Spacer(minLength: 8)
                if let value {
                    Text(value)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .accessibilityIdentifier("settings-row-\(id)")
    }

    // MARK: Shared helpers

    static var versionString: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "-"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "-"
        return "\(version) (\(build))"
    }

    static func loadStorage() async -> StorageUsage {
        let previews = Int64(URLCache.shared.currentDiskUsage)
        return await BackupService.shared.usage(previewCacheBytes: previews)
    }

    /// Numeric component comparison: "1.10.0" is newer than "1.9.0", and a
    /// release ("1.0.0") is newer than a pre-release ("1.0.0-beta.1").
    static func isVersion(_ lhs: String, newerThan rhs: String) -> Bool {
        func parse(_ raw: String) -> (numbers: [Int], prerelease: String?) {
            let withoutBuild = raw.split(separator: "+", maxSplits: 1).first.map(String.init) ?? raw
            let parts = withoutBuild.split(separator: "-", maxSplits: 1)
            let core = parts.first.map(String.init) ?? withoutBuild
            let pre = parts.count > 1 ? String(parts[1]) : nil
            let numbers = core.split(separator: ".").map { Int($0) ?? 0 }
            return (numbers, pre)
        }
        let left = parse(lhs)
        let right = parse(rhs)
        for index in 0..<max(left.numbers.count, right.numbers.count) {
            let a = index < left.numbers.count ? left.numbers[index] : 0
            let b = index < right.numbers.count ? right.numbers[index] : 0
            if a != b { return a > b }
        }
        switch (left.prerelease, right.prerelease) {
        case (nil, .some): return true
        case (.some, nil), (nil, nil): return false
        case (.some(let a), .some(let b)):
            return a.localizedStandardCompare(b) == .orderedDescending
        }
    }
}

// MARK: - Building blocks

struct SettingsRowLabel: View {
    let title: String
    let systemImage: String
    let color: Color

    var body: some View {
        Label {
            Text(title)
        } icon: {
            IconTile(systemImage: systemImage, color: color, size: 29)
        }
    }
}

/// A selectable tile used for media types and destinations. It keeps toggle
/// semantics for VoiceOver while reading as a visual choice.
private struct TileToggleStyle: ToggleStyle {
    let systemImage: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        Button {
            withAnimation(XHSDesign.animation(reduceMotion, XHSDesign.snappy)) { configuration.isOn.toggle() }
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: systemImage)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(configuration.isOn ? Color.coral : Color.secondary)
                        .frame(width: 34, height: 34)
                        .background(
                            (configuration.isOn ? Color.coral.opacity(0.14) : Color.primary.opacity(0.05)),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                        .symbolEffect(.bounce, value: configuration.isOn)
                    Spacer()
                    Image(systemName: configuration.isOn ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(configuration.isOn ? Color.coral : Color(uiColor: .systemGray3))
                        .contentTransition(.symbolEffect(.replace))
                }
                configuration.label
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 92, alignment: .topLeading)
            .background {
                RoundedRectangle(cornerRadius: XHSDesign.tileRadius, style: .continuous)
                    .fill(Color.cardBackground)
                if configuration.isOn {
                    RoundedRectangle(cornerRadius: XHSDesign.tileRadius, style: .continuous)
                        .fill(Color.coral.opacity(0.08))
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: XHSDesign.tileRadius, style: .continuous)
                    .strokeBorder(configuration.isOn ? Color.coral.opacity(0.6) : Color.primary.opacity(0.07),
                                  lineWidth: configuration.isOn ? 1.5 : 0.6)
            }
            .contentShape(RoundedRectangle(cornerRadius: XHSDesign.tileRadius, style: .continuous))
        }
        .buttonStyle(.pressable)
        .accessibilityAddTraits(configuration.isOn ? .isSelected : [])
    }
}

/// Exactly-one choice shown as cards (destination, appearance).
private struct ChoiceCards<Value: Hashable>: View {
    struct Option: Identifiable {
        let value: Value
        let title: String
        let systemImage: String
        var id: Value { value }
    }
    let options: [Option]
    @Binding var selection: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 10) {
            ForEach(options) { option in
                let selected = option.value == selection
                Button {
                    guard selection != option.value else { return }
                    withAnimation(XHSDesign.animation(reduceMotion, XHSDesign.snappy)) { selection = option.value }
                } label: {
                    VStack(spacing: 8) {
                        Image(systemName: option.systemImage)
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(selected ? Color.white : Color.coral)
                            .frame(width: 44, height: 44)
                            .background(selected ? AnyShapeStyle(.coralGradient) : AnyShapeStyle(Color.coral.opacity(0.12)),
                                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .symbolEffect(.bounce, value: selected)
                        Text(option.title)
                            .font(.footnote.weight(selected ? .semibold : .medium))
                            .foregroundStyle(selected ? Color.primary : Color.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background {
                        RoundedRectangle(cornerRadius: XHSDesign.tileRadius, style: .continuous)
                            .fill(Color.cardBackground)
                        if selected {
                            RoundedRectangle(cornerRadius: XHSDesign.tileRadius, style: .continuous)
                                .fill(Color.coral.opacity(0.07))
                        }
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: XHSDesign.tileRadius, style: .continuous)
                            .strokeBorder(selected ? Color.coral.opacity(0.6) : Color.primary.opacity(0.07),
                                          lineWidth: selected ? 1.5 : 0.6)
                    }
                    .contentShape(RoundedRectangle(cornerRadius: XHSDesign.tileRadius, style: .continuous))
                }
                .buttonStyle(.pressable)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }
}

/// Shared ScrollView canvas and inset-grouped card helpers for subpages with
/// multi-column tile cards, preventing UITableView section corner clipping.
private struct SettingsScrollContainer<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                content()
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
    }
}

private struct SettingsSectionBlock<Content: View>: View {
    var header: String? = nil
    var footer: String? = nil
    var grouped = true
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let header {
                Text(header)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
            if grouped {
                VStack(alignment: .leading, spacing: 0) {
                    content()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: XHSDesign.cardRadius, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: XHSDesign.cardRadius, style: .continuous))
            } else {
                content()
            }
            if let footer {
                Text(footer)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
        }
    }
}

private struct SettingsCardRow<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .frame(minHeight: 48)
    }
}

private struct SettingsRowDivider: View {
    var leading: CGFloat = 16

    var body: some View {
        Divider()
            .padding(.leading, leading)
    }
}

private struct SettingsMenuRow<Value: Hashable, Options: View>: View {
    let title: String
    @Binding var selection: Value
    @ViewBuilder let options: () -> Options

    var body: some View {
        SettingsCardRow {
            HStack(spacing: 12) {
                Text(title)
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                Picker(title, selection: $selection) {
                    options()
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .tint(.secondary)
            }
        }
    }
}

private struct TimeZonePickerView: View {
    @Binding var selection: String
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss

    private var filtered: [String] {
        let all = TimeZone.knownTimeZoneIdentifiers
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return all }
        return all.filter { $0.localizedCaseInsensitiveContains(trimmed) }
    }

    var body: some View {
        List(filtered, id: \.self) { identifier in
            Button {
                selection = identifier
                AppFeedback.play(.selection)
                dismiss()
            } label: {
                HStack {
                    Text(identifier)
                        .foregroundStyle(.primary)
                    Spacer()
                    if identifier == selection {
                        Image(systemName: "checkmark")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.coral)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background { GlassBackdrop(color: .coral, intensity: 0.55) }
        .searchable(text: $query)
        .navigationTitle(L10n.text("settings.naming.timezone"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

private extension View {
    func settingsAlert(_ message: Binding<String?>) -> some View {
        alert(L10n.text("common.notice"), isPresented: Binding(
            get: { message.wrappedValue != nil },
            set: { if !$0 { message.wrappedValue = nil } }
        )) {
            Button(L10n.text("common.ok"), role: .cancel) { message.wrappedValue = nil }
        } message: {
            Text(message.wrappedValue ?? "")
        }
    }

    func settingsPage(_ title: String) -> some View {
        self
            .scrollContentBackground(.hidden)
            .background { GlassBackdrop(color: .coral, intensity: 0.55) }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Account

private struct AccountSettingsView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var coordinator: DownloadCoordinator
    @ObservedObject private var session = WebSession.shared
    @State private var showsBrowser = false
    @State private var pendingBrowserImport: (BrowserImport, ImportRequest.Behavior)?
    @State private var manualCookies: [String: String] = [:]
    @State private var configuredHosts: Set<String> = []
    @State private var statusMessage: String?

    var body: some View {
        Form {
            Section {
                VStack(spacing: 10) {
                    if let account = session.account {
                        NoteAuthorAvatar(name: account.name, url: account.avatar, size: 76)
                    } else {
                        Circle()
                            .fill(Color.coral.opacity(0.12))
                            .frame(width: 76, height: 76)
                            .overlay {
                                Image(systemName: "person.fill")
                                    .font(.largeTitle.weight(.semibold))
                                    .foregroundStyle(Color.coral)
                            }
                    }
                    Text(session.account?.name ?? L10n.text("settings.account.signed_out"))
                        .font(.title3.weight(.semibold))
                    StatusCapsule(signedIn: session.account != nil)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .listRowBackground(Color.clear)
            }

            Section {
                Button {
                    showsBrowser = true
                } label: {
                    Label(session.account == nil ? L10n.text("settings.account.sign_in")
                                                 : L10n.text("settings.account.reverify"),
                          systemImage: "person.crop.circle.badge.checkmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .contentShape(Capsule())
                        .xhsGlass(tint: .coral, prominent: true, interactive: true, in: Capsule())
                }
                .buttonStyle(.xhsGlass)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            } footer: {
                if session.account == nil {
                    Text(L10n.text("settings.account.hint"))
                }
            }

            Section {
                if session.account != nil {
                    Button(role: .destructive) {
                        Task {
                            await session.logout()
                            refreshConfiguredHosts()
                            AppFeedback.play(.success)
                        }
                    } label: {
                        Label(L10n.text("settings.account.sign_out"), systemImage: "rectangle.portrait.and.arrow.right")
                    }
                }
                Button(role: .destructive) {
                    Task {
                        await clearBrowserCookies()
                        statusMessage = L10n.text("settings.account.browser_cleared")
                        AppFeedback.play(.success)
                    }
                } label: {
                    Label(L10n.text("settings.account.clear_browser"), systemImage: "trash")
                }
                .accessibilityIdentifier("settings-clear-browser-cookies")
            } footer: {
                if session.account != nil {
                    Text(L10n.text("settings.account.hint"))
                }
            }

            Section {
                ForEach(SessionVault.hosts, id: \.self) { host in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(host).font(.caption.monospaced())
                            Spacer()
                            if configuredHosts.contains(host) {
                                Label(L10n.text("settings.cookie.present"), systemImage: "checkmark.circle.fill")
                                    .labelStyle(.iconOnly)
                                    .foregroundStyle(.green)
                            }
                        }
                        TextField(L10n.text("settings.cookie.placeholder"), text: Binding(
                            get: { manualCookies[host] ?? "" },
                            set: { manualCookies[host] = $0 }
                        ), axis: .vertical)
                        .font(.caption.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .lineLimit(2...4)
                        HStack {
                            Button(L10n.text("settings.cookie.save")) { saveCookie(host) }
                                .buttonStyle(.bordered)
                                .disabled((manualCookies[host] ?? "").trimmingCharacters(in: .whitespaces).isEmpty)
                            Spacer()
                            Button(L10n.text("settings.cookie.clear"), role: .destructive) {
                                do {
                                    try SessionVault.set("", host: host)
                                    manualCookies[host] = ""
                                    configuredHosts.remove(host)
                                    AppFeedback.play(.success)
                                } catch {
                                    statusMessage = error.localizedDescription
                                    AppFeedback.play(.error)
                                }
                            }
                            .buttonStyle(.borderless)
                            .disabled(!configuredHosts.contains(host))
                        }
                        .font(.caption)
                    }
                    .padding(.vertical, 4)
                }
            } header: {
                Text(L10n.text("settings.cookie.title"))
            }
        }
        .settingsPage(L10n.text("settings.group.account"))
        .task { refreshConfiguredHosts() }
        .onChange(of: showsBrowser) { _, shown in if shown { AppFeedback.play(.navigation) } }
        .sheet(isPresented: $showsBrowser, onDismiss: flushPendingBrowserImport) {
            BrowserView(settings: settings) { importValue, behavior in
                pendingBrowserImport = (importValue, behavior)
                showsBrowser = false
            }
        }
        .settingsAlert($statusMessage)
    }

    private func refreshConfiguredHosts() {
        configuredHosts = Set(SessionVault.hosts.filter { SessionVault.hasCookie($0) })
    }

    /// Clears only WebKit and HTTPCookieStorage cookies for Xiaohongshu/RedNote
    /// domains while preserving manual Keychain cookies in `SessionVault`.
    private func clearBrowserCookies() async {
        let dataStore = session.dataStore
        let cookies = await dataStore.httpCookieStore.allCookies()
        for cookie in cookies where WebSession.trusted(cookie.domain) {
            await dataStore.httpCookieStore.deleteCookie(cookie)
        }
        for cookie in HTTPCookieStorage.shared.cookies ?? [] where WebSession.trusted(cookie.domain) {
            HTTPCookieStorage.shared.deleteCookie(cookie)
        }
        let records = await dataStore.dataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes())
        let own = records.filter { WebSession.trusted($0.displayName) }
        await dataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: own)
        await session.synchronize()
    }

    private func flushPendingBrowserImport() {
        guard let pending = pendingBrowserImport else { return }
        pendingBrowserImport = nil
        switch pending.0 {
        case .page(let payload): coordinator.enqueue(payload, behavior: pending.1)
        case .link(let text): coordinator.enqueue(text, behavior: pending.1)
        }
    }

    private func saveCookie(_ host: String) {
        let value = SessionVault.sanitize(manualCookies[host] ?? "")
        guard !value.isEmpty else {
            statusMessage = L10n.text("settings.cookie.invalid")
            AppFeedback.play(.warning)
            return
        }
        do {
            try SessionVault.set(value, host: host)
            manualCookies[host] = ""
            configuredHosts.insert(host)
            AppFeedback.play(.success)
        } catch {
            statusMessage = error.localizedDescription
            AppFeedback.play(.error)
        }
    }

    private struct StatusCapsule: View {
        let signedIn: Bool
        var body: some View {
            Label(L10n.text(signedIn ? "settings.account.signed_in" : "settings.account.signed_out"),
                  systemImage: signedIn ? "checkmark.seal.fill" : "person.crop.circle.badge.questionmark")
                .font(.caption.weight(.semibold))
                .foregroundStyle(signedIn ? Color.green : Color.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background((signedIn ? Color.green : Color.secondary).opacity(0.12), in: Capsule())
        }
    }
}

// MARK: - Media

private struct MediaSettingsView: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        SettingsScrollContainer {
            SettingsSectionBlock(header: L10n.text("settings.media.content"), grouped: false) {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    Toggle(L10n.text("settings.images"), isOn: $settings.policy.images.feedbackSelection())
                        .toggleStyle(TileToggleStyle(systemImage: "photo"))
                        .accessibilityIdentifier("settings-content-images")
                    Toggle(L10n.text("settings.videos"), isOn: $settings.policy.videos.feedbackSelection())
                        .toggleStyle(TileToggleStyle(systemImage: "video"))
                        .accessibilityIdentifier("settings-content-videos")
                    Toggle(L10n.text("settings.covers"), isOn: $settings.policy.covers.feedbackSelection())
                        .toggleStyle(TileToggleStyle(systemImage: "rectangle.on.rectangle"))
                        .accessibilityIdentifier("settings-content-covers")
                    Toggle(L10n.text("settings.comments"), isOn: $settings.policy.comments.feedbackSelection())
                        .toggleStyle(TileToggleStyle(systemImage: "text.bubble"))
                        .accessibilityIdentifier("settings-content-comments")
                }
            }

            SettingsSectionBlock(header: L10n.text("settings.media.quality")) {
                SettingsMenuRow(title: L10n.text("settings.image_format"), selection: $settings.policy.imageFormat.feedbackSelection()) {
                    ForEach(ImagePreference.allCases, id: \.self) { value in
                        Text(L10n.text("image.format." + value.rawValue)).tag(value)
                    }
                }
                SettingsRowDivider()
                SettingsMenuRow(title: L10n.text("settings.video_preference"), selection: $settings.policy.videoPreference.feedbackSelection()) {
                    ForEach(VideoPreference.allCases, id: \.self) { value in
                        Text(L10n.text("video.pref." + value.rawValue)).tag(value)
                    }
                }
                SettingsRowDivider()
                SettingsMenuRow(title: L10n.text("settings.live_photo"), selection: $settings.livePhotoMode.feedbackSelection()) {
                    ForEach(LivePhotoMode.allCases, id: \.self) { mode in
                        Text(L10n.text(mode.localizationKey)).tag(mode)
                    }
                }
                SettingsRowDivider()
                SettingsMenuRow(title: L10n.text("settings.caption_format"), selection: $settings.policy.captionFormat.feedbackSelection()) {
                    ForEach(CaptionFormat.allCases, id: \.self) { value in
                        Text(L10n.text("caption." + value.rawValue)).tag(value)
                    }
                }
                if settings.policy.destination == .photos {
                    Text(L10n.text("settings.files_only_hint"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                }
            }
        }
        .settingsPage(L10n.text("settings.group.media"))
    }
}

// MARK: - Archive & naming

private struct ArchiveSettingsView: View {
    private static let previewTimestamp: TimeInterval = 1_762_560_000

    @ObservedObject var settings: AppSettings
    @ObservedObject var coordinator: DownloadCoordinator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsDirectoryPicker = false
    @State private var statusMessage: String?
    @State private var directoryLabel = L10n.text("settings.directory.none")
    @State private var directoryNeedsAttention = false

    private var customNaming: Binding<Bool> { $settings.policy.namingEnabled }
    private var namingTemplate: Binding<String> { $settings.policy.namingTemplate }
    private var namingTimezone: Binding<String> { $settings.policy.namingTimezone }

    var body: some View {
        SettingsScrollContainer {
            SettingsSectionBlock(header: L10n.text("settings.destination"), grouped: false) {
                ChoiceCards(options: [
                    .init(value: SaveDestination.photos, title: L10n.text("destination.photos"), systemImage: "photo.on.rectangle"),
                    .init(value: SaveDestination.files, title: L10n.text("destination.files"), systemImage: "folder"),
                    .init(value: SaveDestination.both, title: L10n.text("destination.both"), systemImage: "square.stack")
                ], selection: $settings.policy.destination.feedbackSelection())
            }

            SettingsSectionBlock(
                header: L10n.text("destination.files"),
                footer: settings.policy.destination == .photos ? L10n.text("settings.files_only_hint") : nil
            ) {
                Button {
                    showsDirectoryPicker = true
                } label: {
                    SettingsCardRow {
                        HStack(spacing: 10) {
                            SettingsRowLabel(title: L10n.text("settings.directory"), systemImage: "folder.fill", color: .blue)
                                .foregroundStyle(.primary)
                            Spacer(minLength: 8)
                            Text(directoryLabel)
                                .font(.caption)
                                .foregroundStyle(directoryNeedsAttention ? Color.orange : Color.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if directoryNeedsAttention, settings.policy.filesBookmark != nil {
                    SettingsRowDivider()
                    SettingsCardRow {
                        Label(L10n.text("settings.directory.unavailable"), systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }

                SettingsRowDivider()
                SettingsCardRow {
                    Toggle(L10n.text("settings.author_directories"), isOn: $settings.policy.authorDirectories.feedbackSelection())
                        .tint(.coral)
                }
                SettingsRowDivider()
                SettingsCardRow {
                    Toggle(L10n.text("settings.note_directories"), isOn: $settings.policy.noteDirectories.feedbackSelection())
                        .tint(.coral)
                }
                SettingsRowDivider()
                SettingsCardRow {
                    Toggle(L10n.text("settings.skip_existing"), isOn: $settings.policy.skipExisting.feedbackSelection())
                        .tint(.coral)
                }
            }

            SettingsSectionBlock(footer: L10n.text("settings.write_publish_time.hint")) {
                SettingsCardRow {
                    Toggle(L10n.text("settings.write_publish_time"), isOn: $settings.policy.writePublishTime.feedbackSelection())
                        .tint(.coral)
                }
            }

            SettingsSectionBlock(header: L10n.text("settings.naming"),
                                 footer: L10n.text("settings.naming.placeholders")) {
                SettingsCardRow {
                    Toggle(L10n.text("settings.naming.enable"), isOn: customNaming.feedbackSelection())
                        .tint(.coral)
                }
                if customNaming.wrappedValue {
                    SettingsRowDivider()
                    SettingsCardRow {
                        TextField(L10n.text("settings.naming.template"), text: namingTemplate, axis: .vertical)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.callout.monospaced())
                            .accessibilityIdentifier("naming-template-field")
                    }

                    SettingsRowDivider()
                    if let error = NamingFormatter.validationError(namingTemplate.wrappedValue) {
                        SettingsCardRow {
                            Label(error, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    } else {
                        SettingsCardRow {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(L10n.text("settings.naming.preview"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Label {
                                    Text(namingPreview)
                                        .font(.caption.monospaced())
                                        .textSelection(.enabled)
                                } icon: {
                                    Image(systemName: "doc.richtext").foregroundStyle(Color.coral)
                                }
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.coral.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                        }
                    }

                    SettingsRowDivider()
                    SettingsCardRow {
                        ScrollView(.horizontal, showsIndicators: false) {
                            XHSGlassContainer(spacing: 8) {
                                HStack(spacing: 8) {
                                    preset(L10n.text("settings.naming.preset.plain"), "{title}_{index_padded}")
                                    preset(L10n.text("settings.naming.preset.dated"), NamingFormatter.defaultTemplate)
                                    preset(L10n.text("settings.naming.preset.author"), "{username}_{title}_{publishTime}")
                                }
                                .padding(.vertical, 2)
                            }
                        }
                        .scrollClipDisabled()
                    }

                    SettingsRowDivider()
                    Button {
                        namingTemplate.wrappedValue = NamingFormatter.defaultTemplate
                        AppFeedback.play(.confirmation)
                    } label: {
                        SettingsCardRow {
                            Text(L10n.text("settings.naming.reset"))
                                .foregroundStyle(Color.coral)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                SettingsRowDivider()
                NavigationLink {
                    TimeZonePickerView(selection: namingTimezone)
                } label: {
                    SettingsCardRow {
                        HStack(spacing: 10) {
                            Text(L10n.text("settings.naming.timezone"))
                                .foregroundStyle(.primary)
                            Spacer(minLength: 8)
                            Text(namingTimezone.wrappedValue)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .settingsPage(L10n.text("settings.group.archive"))
        .animation(XHSDesign.animation(reduceMotion, XHSDesign.snappy), value: customNaming.wrappedValue)
        .task(id: settings.policy.filesBookmark) {
            refreshDirectoryStatus()
        }
        .onChange(of: showsDirectoryPicker) { _, shown in if shown { AppFeedback.play(.navigation) } }
        .fileImporter(isPresented: $showsDirectoryPicker, allowedContentTypes: [.folder]) { result in
            handleDirectory(result)
        }
        .settingsAlert($statusMessage)
    }

    private func refreshDirectoryStatus() {
        let bookmark = settings.policy.filesBookmark
        guard bookmark != nil else {
            directoryLabel = L10n.text("settings.directory.none")
            directoryNeedsAttention = false
            return
        }
        directoryLabel = ArchiveDirectory.displayPath(bookmark) ?? L10n.text("settings.directory.unavailable")
        directoryNeedsAttention = !ArchiveDirectory.isUsable(bookmark)
    }

    private func preset(_ title: String, _ template: String) -> some View {
        let selected = namingTemplate.wrappedValue == template
        return Button {
            namingTemplate.wrappedValue = template
            AppFeedback.play(.confirmation)
        } label: {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(selected ? Color.white : Color.primary)
                .padding(.horizontal, 12)
                .frame(minHeight: 32)
                .contentShape(Capsule())
                .xhsGlass(tint: selected ? .coral : nil, prominent: selected, interactive: true, in: Capsule())
        }
        .buttonStyle(.xhsGlass)
    }

    /// The preview uses the same formatter as the download pipeline, so what the
    /// user sees here is exactly the file name a task will produce.
    private var namingPreview: String {
        let preferences = NamingPreferences(
            enabled: true,
            template: namingTemplate.wrappedValue,
            timeZone: TimeZone(identifier: namingTimezone.wrappedValue) ?? .current
        )
        let metadata = NoteMetadata(userName: "示例作者", userId: "5f0000000000000000000001",
                                    title: "周末随手拍", publishTime: "26-11-08", redId: "demo123")
        return NamingFormatter.makeBaseName(
            metadata: metadata,
            fallbackPostId: "65f0000000000000000000aa",
            index: 1,
            downloadEpochSeconds: Self.previewTimestamp,
            preferences: preferences
        ) + ".heic"
    }

    private func handleDirectory(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            do {
                let bookmark = try ArchiveDirectory.makeBookmark(for: url)
                // Also repoint tasks that still carry a stale bookmark.
                coordinator.reauthorizeArchiveDirectory(bookmark)
                AppFeedback.play(.success)
            } catch {
                statusMessage = error.localizedDescription
                AppFeedback.play(.error)
            }
        case .failure(let error as CocoaError) where error.code == .userCancelled:
            break
        case .failure(let error):
            statusMessage = error.localizedDescription
            AppFeedback.play(.error)
        }
    }
}

// MARK: - Network

private struct NetworkSettingsView: View {
    @ObservedObject var settings: AppSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var proxyCheck: ProxyCheck = .idle
    @State private var requestIntervalBeforeEditing: Double?

    private enum ProxyCheck: Equatable {
        case idle, checking, ok, failed(String)
    }

    var body: some View {
        Form {
            Section {
                Stepper(value: $settings.policy.timeout.feedbackSelection(), in: 5...180, step: 5) {
                    LabeledContent(L10n.text("settings.timeout"),
                                   value: L10n.format("settings.seconds", Int(settings.policy.timeout)))
                }
                Stepper(value: $settings.policy.retries.feedbackSelection(), in: 0...10) {
                    LabeledContent(L10n.text("settings.retries"), value: "\(settings.policy.retries)")
                }
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent(L10n.text("settings.request_interval"),
                                   value: L10n.format("settings.interval.value", settings.policy.requestInterval))
                    Slider(value: $settings.policy.requestInterval, in: 0...30, step: 0.5) { editing in
                        if editing { requestIntervalBeforeEditing = settings.policy.requestInterval }
                        else {
                            let changed = requestIntervalBeforeEditing.map { $0 != settings.policy.requestInterval } ?? false
                            requestIntervalBeforeEditing = nil
                            if changed { AppFeedback.play(.selection) }
                        }
                    }
                }
                Toggle(L10n.text("settings.use_web_session"), isOn: $settings.policy.useWebSession.feedbackSelection())
            } header: {
                Text(L10n.text("settings.network.requests"))
            }

            Section {
                TextField(L10n.text("settings.proxy.placeholder"), text: $settings.policy.proxy)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.callout.monospaced())

                Toggle(L10n.text("settings.proxy.media"), isOn: $settings.policy.proxyMedia.feedbackSelection())

                Button {
                    checkProxy()
                } label: {
                    HStack {
                        Label(L10n.text("settings.proxy.check"), systemImage: "network")
                        Spacer()
                        if proxyCheck == .checking { ProgressView() }
                    }
                }
                .disabled(proxyCheck == .checking || settings.policy.proxy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                switch proxyCheck {
                case .ok:
                    Label(L10n.text("settings.proxy.ok"), systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                case .failed(let message):
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                case .idle, .checking:
                    EmptyView()
                }
            } header: {
                Text(L10n.text("settings.proxy"))
            }
        }
        .settingsPage(L10n.text("settings.group.network"))
        .animation(XHSDesign.animation(reduceMotion, XHSDesign.snappy), value: proxyCheck)
        .onChange(of: settings.policy.proxy) { _, _ in
            if proxyCheck != .idle { proxyCheck = .idle }
        }
    }

    private func checkProxy() {
        proxyCheck = .checking
        Task {
            do {
                _ = try NetworkPolicy.proxy(settings.policy.proxy)
                proxyCheck = .ok
                AppFeedback.play(.success)
            } catch {
                proxyCheck = .failed(error.localizedDescription)
                AppFeedback.play(.error)
            }
        }
    }
}

// MARK: - Interaction

private struct InteractionSettingsView: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        SettingsScrollContainer {
            SettingsSectionBlock(header: L10n.text("settings.appearance"), grouped: false) {
                ChoiceCards(options: [
                    .init(value: "system", title: L10n.text("appearance.system"), systemImage: "circle.lefthalf.filled"),
                    .init(value: "light", title: L10n.text("appearance.light"), systemImage: "sun.max.fill"),
                    .init(value: "dark", title: L10n.text("appearance.dark"), systemImage: "moon.fill")
                ], selection: $settings.appearance.feedbackSelection())
            }

            SettingsSectionBlock(header: L10n.text("settings.group.interaction"),
                                 footer: L10n.text("settings.haptics.hint")) {
                SettingsCardRow {
                    Toggle(L10n.text("settings.keep_awake"), isOn: $settings.keepScreenAwake.feedbackSelection())
                        .tint(.coral)
                }
                SettingsRowDivider()
                SettingsCardRow {
                    Toggle(L10n.text("settings.haptics"), isOn: $settings.haptics.feedbackSelection())
                        .tint(.coral)
                        .accessibilityIdentifier("settings-haptics-toggle")
                }
                SettingsRowDivider()
                Menu {
                    Button(L10n.text("feedback.selection")) { AppFeedback.play(.selection) }
                    Button(L10n.text("feedback.confirmation")) { AppFeedback.play(.confirmation) }
                    Button(L10n.text("feedback.success")) { AppFeedback.play(.success) }
                    Button(L10n.text("feedback.warning")) { AppFeedback.play(.warning) }
                    Button(L10n.text("feedback.error")) { AppFeedback.play(.error) }
                } label: {
                    SettingsCardRow {
                        Label(L10n.text("settings.haptics.preview"), systemImage: "hand.tap")
                            .foregroundStyle(Color.coral)
                            .opacity(settings.haptics ? 1 : 0.4)
                    }
                    .contentShape(Rectangle())
                }
                .disabled(!settings.haptics)
                .accessibilityIdentifier("settings-haptics-preview")
            }

            SettingsSectionBlock(header: L10n.text("settings.system"),
                                 footer: L10n.text("settings.notifications.hint")) {
                SettingsCardRow {
                    Toggle(L10n.text("settings.notifications"), isOn: $settings.notifications.feedbackSelection())
                        .tint(.coral)
                }
                SettingsRowDivider()
                SettingsCardRow {
                    Toggle(L10n.text("settings.debug_notifications"), isOn: $settings.debugNotifications.feedbackSelection())
                        .tint(.coral)
                }
            }
        }
        .settingsPage(L10n.text("settings.group.interaction"))
    }
}

// MARK: - Storage

private struct StorageSettingsView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var coordinator: DownloadCoordinator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var storage = StorageUsage()
    @State private var exportFile: ExportFile?
    @State private var pendingExportFile: ExportFile?
    @State private var activeExportCleanupURL: URL?
    @State private var backupSummary: BackupImportSummary?
    @State private var isExporting = false
    @State private var isImporting = false
    @State private var isVisible = false
    @State private var statusMessage: String?

    private var isWorking: Bool { isExporting || isImporting }

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(bytes(storage.total))
                            .font(.title2.weight(.bold).monospacedDigit())
                            .contentTransition(.numericText())
                        Spacer()
                        Text(L10n.text("settings.storage.used"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    UsageBar(segments: [
                        (storage.previews, .coral),
                        (storage.avatars, .orange),
                        (storage.pending, .blue),
                        (storage.restored, .green)
                    ])
                    HStack(spacing: 12) {
                        legend(L10n.text("settings.storage.previews"), storage.previews, .coral)
                        legend(L10n.text("settings.storage.avatars"), storage.avatars, .orange)
                        legend(L10n.text("settings.storage.pending"), storage.pending, .blue)
                        if storage.restored > 0 {
                            legend(L10n.text("settings.storage.restored"), storage.restored, .green)
                        }
                    }
                }
                .padding(.vertical, 6)

                Button {
                    Task {
                        MediaThumbnailCache.shared.removeAll()
                        MediaPreviewImages.shared.removeAll()
                        await BackupService.shared.clearPreviews()
                        await refreshStorage()
                        statusMessage = L10n.text("settings.storage.cleared")
                        AppFeedback.play(.success)
                    }
                } label: {
                    Label(L10n.text("settings.storage.clear_previews"), systemImage: "trash")
                }

                Button {
                    Task {
                        await coordinator.clearPendingTransferCaches()
                        await refreshStorage()
                        statusMessage = L10n.text("settings.storage.pending_cleared")
                        AppFeedback.play(.success)
                    }
                } label: {
                    Label(L10n.text("settings.storage.clear_pending"), systemImage: "arrow.triangle.2.circlepath.circle")
                }
                .disabled(isWorking)
                .accessibilityIdentifier("settings-clear-pending")
            } header: {
                Text(L10n.text("settings.group.storage"))
            }

            Section {
                if let progress = coordinator.metadataRepairProgress, progress.isRunning {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                            Text(L10n.format("library.metadata.repairing", progress.completed, progress.total))
                                .font(.subheadline.weight(.medium).monospacedDigit())
                                .contentTransition(.numericText())
                            Spacer(minLength: 8)
                            Button(role: .destructive) {
                                coordinator.cancelMetadataRepair()
                                AppFeedback.play(.deactivation)
                            } label: {
                                Text(L10n.text("common.cancel"))
                                    .font(.subheadline.weight(.semibold))
                            }
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("settings-repair-metadata-cancel")
                        }
                        if progress.total > 0 {
                            CapsuleProgressBar(value: Double(progress.completed) / Double(progress.total), tint: .coral, height: 5)
                        }
                        Text(L10n.format("library.metadata.repair_summary", progress.updated, progress.failed))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                } else {
                    let repairableCount = coordinator.repairableMetadataCount
                    Button {
                        coordinator.repairAllMissingMetadata()
                        AppFeedback.play(.confirmation)
                    } label: {
                        HStack {
                            Label(L10n.text("library.metadata.repair_all"), systemImage: "arrow.triangle.2.circlepath")
                            Spacer(minLength: 8)
                            if repairableCount > 0 {
                                Text(L10n.format("settings.storage.repair_metadata_count", repairableCount))
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(Color.coral)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Color.coral.opacity(0.12), in: Capsule())
                            } else {
                                Text(L10n.text("library.metadata.up_to_date"))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .disabled(repairableCount == 0 || isWorking)
                    .accessibilityIdentifier("settings-repair-metadata")

                    if let progress = coordinator.metadataRepairProgress, !progress.isRunning, progress.total > 0 {
                        Label(L10n.format("library.metadata.repair_summary", progress.updated, progress.failed),
                              systemImage: progress.failed == 0 ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(progress.failed == 0 ? .green : .orange)
                    }
                }
            } header: {
                Text(L10n.text("settings.storage.repair_metadata"))
            }

            Section {
                Menu {
                    Button(L10n.text("settings.storage.export_json")) { export(.json) }
                    Button(L10n.text("settings.storage.export_csv")) { export(.csv) }
                        .disabled(coordinator.notes.isEmpty)
                    Button(L10n.text("settings.storage.export_zip")) { export(.zip) }
                        .disabled(coordinator.notes.isEmpty)
                } label: {
                    HStack {
                        Label(L10n.text("settings.storage.export"), systemImage: "square.and.arrow.up.on.square")
                        Spacer()
                        if isExporting { ProgressView() }
                    }
                }
                .disabled((coordinator.tasks.isEmpty && coordinator.notes.isEmpty) || isWorking)

                Button {
                    AppFeedback.play(.navigation)
                    BackupPickerPresenter.shared.present { picked in
                        guard let picked else { return }
                        handleImportURL(picked.url, deleteTemporaryCopy: picked.ownsTemporaryCopy)
                    }
                } label: {
                    HStack {
                        Label(L10n.text("settings.storage.import"), systemImage: "square.and.arrow.down.on.square")
                        Spacer()
                        if isImporting { ProgressView() }
                    }
                }
                .disabled(isWorking)

                if let backupSummary {
                    Label(backupSummary.localizedSplitSummary,
                          systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            } header: {
                Text(L10n.text("settings.storage.backup"))
            } footer: {
                Text(L10n.text("settings.storage.backup_footer"))
            }
        }
        .settingsPage(L10n.text("settings.group.storage"))
        .task { await refreshStorage() }
        .onChange(of: statusMessage) { _, message in
            if message == nil, let pending = pendingExportFile {
                pendingExportFile = nil
                presentExport(pending)
            }
        }
        .sheet(item: $exportFile, onDismiss: cleanupExportFile) { file in
            ShareSheet(items: [file.url])
        }
        .onAppear { isVisible = true }
        .onDisappear {
            isVisible = false
            if exportFile == nil {
                cleanupExportFile()
                if let pending = pendingExportFile {
                    pendingExportFile = nil
                    removeTemporaryItem(pending.url.deletingLastPathComponent())
                }
            }
        }
        .settingsAlert($statusMessage)
    }

    private func presentExport(_ file: ExportFile) {
        cleanupExportFile()
        activeExportCleanupURL = file.url.deletingLastPathComponent()
        exportFile = file
    }

    private func cleanupExportFile() {
        guard let directory = activeExportCleanupURL else { return }
        activeExportCleanupURL = nil
        removeTemporaryItem(directory)
    }

    private func removeTemporaryItem(_ url: URL) {
        let tempRoot = FileManager.default.temporaryDirectory.standardizedFileURL.path
        let candidate = url.standardizedFileURL.path
        guard candidate.hasPrefix(tempRoot + "/") else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private func legend(_ title: String, _ value: Int64, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(title).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Text(bytes(value)).font(.caption.weight(.semibold).monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private func refreshStorage() async {
        let usage = await SettingsView.loadStorage()
        withAnimation(XHSDesign.animation(reduceMotion, .smooth)) { storage = usage }
    }

    private enum ExportKind { case json, csv, zip }

    private func makeBackupLibraryPayload(notes: [StoredNote]) -> BackupService.BackupLibraryPayload {
        var payload = BackupService.BackupLibraryPayload()
        payload.notes = notes
        payload.collections = coordinator.collections
        payload.likedNotes = coordinator.likedNotes
        payload.bookmarkedNotes = coordinator.bookmarkedNotes
        payload.authorRemarks = coordinator.authorRemarks
        payload.hiddenMediaIDs = coordinator.hiddenMediaIDs
        payload.sortOrder = settings.defaults.string(forKey: "library.sortOrder")
        payload.settings = coordinator.exportSettingsSnapshot()
        return payload
    }

    private func export(_ kind: ExportKind) {
        isExporting = true
        AppFeedback.play(.confirmation)
        let tasks = coordinator.tasks
        let notes = coordinator.notes
        Task {
            defer { isExporting = false }
            do {
                let url: URL
                var incompleteNotice: String?
                switch kind {
                case .json:
                    let payload = makeBackupLibraryPayload(notes: notes)
                    url = try await BackupService.shared.exportJSON(tasks: tasks, library: payload)
                case .csv:
                    let csvData = await BackupService.shared.exportCSV(notes: notes)
                    let directory = FileManager.default.temporaryDirectory
                        .appendingPathComponent("Exports", isDirectory: true)
                        .appendingPathComponent(UUID().uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    let formatter = DateFormatter()
                    formatter.locale = Locale(identifier: "en_US_POSIX")
                    formatter.dateFormat = "yyyyMMdd-HHmmss"
                    let csvURL = directory.appendingPathComponent("xhs-notes-\(formatter.string(from: Date())).csv")
                    try csvData.write(to: csvURL, options: .atomic)
                    url = csvURL
                case .zip:
                    let payload = makeBackupLibraryPayload(notes: notes)
                    let archive = try await BackupService.shared.exportArchive(notes, tasks: tasks, library: payload)
                    url = archive.url
                    if !archive.failures.isEmpty {
                        // An incomplete archive is still offered, but show the
                        // warning alert first so it does not race with the share sheet.
                        incompleteNotice = L10n.format("backup.error.missing", archive.failures.count)
                        AppFeedback.play(.warning)
                    }
                }
                guard isVisible else {
                    removeTemporaryItem(url.deletingLastPathComponent())
                    return
                }
                let file = ExportFile(url: url)
                if let incompleteNotice {
                    pendingExportFile = file
                    statusMessage = incompleteNotice
                } else {
                    presentExport(file)
                }
            } catch {
                statusMessage = error.localizedDescription
                AppFeedback.play(.error)
            }
        }
    }

    private func handleImportURL(_ url: URL, deleteTemporaryCopy: Bool) {
        isImporting = true
        backupSummary = nil
        Task {
            defer {
                isImporting = false
                if deleteTemporaryCopy {
                    removeTemporaryItem(url)
                }
            }
            do {
                let document = try await BackupService.shared.importBackup(from: url)
                let summary = try await coordinator.applyBackup(document)
                backupSummary = summary
                await refreshStorage()
                await BackupPickerPresenter.waitUntilDismissed()
                statusMessage = summary.localizedSplitSummary
                AppFeedback.play(.success)
            } catch {
                await BackupPickerPresenter.waitUntilDismissed()
                statusMessage = error.localizedDescription
                AppFeedback.play(.error)
            }
        }
    }

    private struct UsageBar: View {
        let segments: [(Int64, Color)]
        var body: some View {
            GeometryReader { proxy in
                let total = max(segments.map(\.0).reduce(0, +), 1)
                HStack(spacing: 2) {
                    ForEach(segments.indices, id: \.self) { index in
                        let value = segments[index].0
                        if value > 0 {
                            Capsule()
                                .fill(segments[index].1.gradient)
                                .frame(width: max(4, proxy.size.width * CGFloat(value) / CGFloat(total)))
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
            }
            .frame(height: 10)
            .clipShape(Capsule())
            .accessibilityHidden(true)
        }
    }
}

// MARK: - About

private struct AboutSettingsView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var coordinator: DownloadCoordinator
    @ObservedObject private var session = WebSession.shared
    @Environment(\.openURL) private var openURL
    @State private var isCheckingUpdate = false
    @State private var isWorking = false
    @State private var exportFile: ExportFile?
    @State private var activeDiagnosticsURL: URL?
    @State private var statusMessage: String?
    @State private var updateReleaseURL: URL?

    var body: some View {
        Form {
            Section {
                VStack(spacing: 10) {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 34, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 80, height: 80)
                        .background(.coralGradient, in: RoundedRectangle(cornerRadius: 21.6, style: .continuous))
                        .shadow(color: .coral.opacity(0.28), radius: 14, y: 6)
                    Text(L10n.text("app.title"))
                        .font(.title3.weight(.bold))
                    Text(SettingsView.versionString)
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .listRowBackground(Color.clear)
            }

            Section {
                Link(destination: URL(string: "https://github.com/MiohalationM/XHS_Downloader_iOS")!) {
                    Label(L10n.text("settings.github"), systemImage: "link")
                }
                Link(destination: URL(string: "https://github.com/MiohalationM/XHS_Downloader_iOS/releases")!) {
                    Label(L10n.text("settings.about.release_notes"), systemImage: "doc.text")
                }
                Button {
                    Task { await checkForUpdates() }
                } label: {
                    HStack {
                        Label {
                            Text(L10n.text("settings.about.check_update"))
                        } icon: {
                            if #available(iOS 18.0, *) {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .symbolEffect(.rotate, isActive: isCheckingUpdate)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                        }
                        Spacer()
                        if isCheckingUpdate { ProgressView() }
                    }
                }
                .disabled(isCheckingUpdate)
                Button {
                    Task { await exportDiagnostics() }
                } label: {
                    Label(L10n.text("settings.about.diagnostics"), systemImage: "stethoscope")
                }
                .disabled(isWorking)
            }

            Section {
                Link(destination: URL(string: "https://github.com/MiohalationM/XHS_Downloader_iOS/blob/main/LICENSE")!) {
                    HStack {
                        Label(L10n.text("settings.about.license"), systemImage: "doc.plaintext")
                        Spacer(minLength: 8)
                        Text("GNU AGPL-3.0")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Link(destination: URL(string: "https://github.com/NEORUAA/XHS_Downloader_iOS")!) {
                    Label("NEORUAA / XHS_Downloader_iOS", systemImage: "arrow.up.right.square")
                }
                Link(destination: URL(string: "https://github.com/NEORUAA/XHS_Downloader_Android")!) {
                    Label("NEORUAA / XHS_Downloader_Android", systemImage: "arrow.up.right.square")
                }
                Link(destination: URL(string: "https://github.com/JoeanAmier/XHS-Downloader")!) {
                    Label("JoeanAmier / XHS-Downloader", systemImage: "arrow.up.right.square")
                }
            } header: {
                Text(L10n.text("settings.about.open_source"))
            } footer: {
                Text(L10n.text("settings.about.license_notice"))
            }
        }
        .settingsPage(L10n.text("settings.about"))
        .sheet(item: $exportFile, onDismiss: cleanupDiagnosticsFile) { file in
            ShareSheet(items: [file.url])
        }
        .onDisappear {
            if exportFile == nil { cleanupDiagnosticsFile() }
        }
        .alert(L10n.text("common.notice"), isPresented: Binding(
            get: { statusMessage != nil },
            set: {
                if !$0 {
                    statusMessage = nil
                    updateReleaseURL = nil
                }
            }
        )) {
            if let releaseURL = updateReleaseURL {
                Button(L10n.text("settings.update.open_release")) {
                    openURL(releaseURL)
                    statusMessage = nil
                    updateReleaseURL = nil
                }
            }
            Button(L10n.text("common.ok"), role: .cancel) {
                statusMessage = nil
                updateReleaseURL = nil
            }
        } message: {
            Text(statusMessage ?? "")
        }
    }

    private func cleanupDiagnosticsFile() {
        guard let url = activeDiagnosticsURL else { return }
        activeDiagnosticsURL = nil
        try? FileManager.default.removeItem(at: url)
    }

    private static func photoAuthorizationLabel(_ status: PHAuthorizationStatus) -> String {
        switch status {
        case .authorized: return "authorized"
        case .limited: return "limited"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "notDetermined"
        @unknown default: return "unknown"
        }
    }

    private static func archiveDirectoryStatus(_ bookmark: Data?) -> String {
        guard let bookmark else { return "none" }
        return ArchiveDirectory.isUsable(bookmark) ? "usable" : "unavailable"
    }

    private static func redactDiagnosticText(_ raw: String) -> String {
        var sanitized = raw.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let urlRegex = try? NSRegularExpression(pattern: #"https?://[^\s<>"]+"#, options: [.caseInsensitive]) {
            let matches = urlRegex.matches(in: sanitized, range: NSRange(sanitized.startIndex..., in: sanitized)).reversed()
            for match in matches {
                guard let range = Range(match.range, in: sanitized) else { continue }
                let candidate = String(sanitized[range])
                sanitized.replaceSubrange(range, with: BackupEntry.redactedURL(candidate))
            }
        }
        if let pathRegex = try? NSRegularExpression(pattern: #"/(?:private|var|Users)/[^\s,;:)]+"#) {
            let range = NSRange(sanitized.startIndex..., in: sanitized)
            sanitized = pathRegex.stringByReplacingMatches(in: sanitized, range: range, withTemplate: "<path>")
        }
        if sanitized.count > 200 {
            sanitized = String(sanitized.prefix(200)) + "…"
        }
        return sanitized
    }

    /// Diagnostics must never leak credentials: cookies, proxy credentials and
    /// absolute private paths are stripped before the report is written.
    private func exportDiagnostics() async {
        isWorking = true
        defer { isWorking = false }
        let usage = await SettingsView.loadStorage()
        let photoAuth = Self.photoAuthorizationLabel(PHPhotoLibrary.authorizationStatus(for: .readWrite))
        var lines: [String] = []
        lines.append("XHS Downloader \(SettingsView.versionString)")
        lines.append("iOS \(UIDevice.current.systemVersion) · \(UIDevice.current.model)")
        lines.append("tasks=\(coordinator.tasks.count) waiting=\(coordinator.waitingCount) failed=\(coordinator.failedCount)")
        lines.append("notes=\(coordinator.notes.count) noteMedia=\(coordinator.notes.flatMap(\.mediaAssets).count) loaded=\(coordinator.isLoaded) loadFailed=\(coordinator.loadError != nil)")
        let policy = settings.policy
        lines.append("photosAuth=\(photoAuth) archiveDirectory=\(Self.archiveDirectoryStatus(policy.filesBookmark))")
        lines.append("storage=total:\(usage.total) previews:\(usage.previews) avatars:\(usage.avatars) pending:\(usage.pending)")
        lines.append("destination=\(policy.destination.rawValue) image=\(policy.imageFormat.rawValue) video=\(policy.videoPreference.rawValue)")
        lines.append("captions=\(policy.captionFormat.rawValue) naming=\(policy.namingEnabled)")
        lines.append("timeout=\(Int(policy.timeout)) retries=\(policy.retries) interval=\(policy.requestInterval)")
        lines.append("proxy=\(policy.proxy.isEmpty ? "none" : "configured") mediaProxy=\(policy.proxyMedia)")
        lines.append("account=\(session.account == nil ? "signed-out" : "signed-in")")
        let recentFailures = coordinator.tasks
            .filter { ($0.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) }
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(5)
        if !recentFailures.isEmpty {
            let iso = ISO8601DateFormatter()
            for (index, failedTask) in recentFailures.enumerated() {
                let message = Self.redactDiagnosticText(failedTask.errorMessage ?? "")
                lines.append("failure[\(index)] status=\(failedTask.status.rawValue) updated=\(iso.string(from: failedTask.updatedAt)) msg=\(message)")
            }
        }
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("xhs-diagnostics-\(Int(Date().timeIntervalSince1970)).txt")
        do {
            try lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
            cleanupDiagnosticsFile()
            activeDiagnosticsURL = file
            exportFile = ExportFile(url: file)
        } catch {
            updateReleaseURL = nil
            statusMessage = error.localizedDescription
            AppFeedback.play(.error)
        }
    }

    /// Reads the published release tag instead of claiming the build is current.
    /// A failed or offline check reports that it could not verify.
    private func checkForUpdates() async {
        isCheckingUpdate = true
        defer { isCheckingUpdate = false }
        updateReleaseURL = nil
        guard let url = URL(string: "https://api.github.com/repos/MiohalationM/XHS_Downloader_iOS/releases/latest") else {
            statusMessage = L10n.text("settings.about.update_unknown")
            return
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let updateSession: URLSession
        let ownsSession: Bool
        if !settings.policy.proxy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let config = try? NetworkPolicy.configuration(settings.policy, media: false) {
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 30
            updateSession = URLSession(configuration: config)
            ownsSession = true
        } else {
            updateSession = .shared
            ownsSession = false
        }
        defer { if ownsSession { updateSession.finishTasksAndInvalidate() } }
        do {
            let (data, response) = try await updateSession.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = object["tag_name"] as? String else {
                statusMessage = L10n.text("settings.about.update_unknown")
                AppFeedback.play(.warning)
                return
            }
            let latest = tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
            let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
            if SettingsView.isVersion(latest, newerThan: current) {
                let candidateURL = (object["html_url"] as? String)
                    .flatMap(URL.init(string:))
                    .flatMap { ["https", "http"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil }
                updateReleaseURL = candidateURL ?? URL(string: "https://github.com/MiohalationM/XHS_Downloader_iOS/releases")
                statusMessage = L10n.format("settings.about.update_available", latest)
            } else {
                updateReleaseURL = nil
                statusMessage = L10n.text("settings.about.up_to_date")
            }
            AppFeedback.play(.success)
        } catch {
            updateReleaseURL = nil
            statusMessage = L10n.text("settings.about.update_unknown")
            AppFeedback.play(.warning)
        }
    }
}

struct ExportFile: Identifiable {
    let id = UUID()
    let url: URL
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

enum BackupDocumentPicker {
    /// Includes `com.pkware.zip-archive`, `.archive`, `.zip`, `.json`, and `.data`
    /// because iOS File Providers frequently tag `.zip` files as `com.pkware.zip-archive`
    /// (which does NOT conform to `UTType.zip` / `public.zip-archive`) or dynamic UTTypes.
    static var supportedContentTypes: [UTType] {
        var types: [UTType] = [.archive, .zip, .json, .data]
        if let pkware = UTType("com.pkware.zip-archive") {
            types.insert(pkware, at: 0)
        }
        return types
    }
}

/// Presents `UIDocumentPickerViewController` directly via UIKit instead of
/// nesting inside a SwiftUI `.sheet`, preventing iOS from tearing down the
/// delegate/dismissing the wrapper before `didPickDocumentsAt` fires.
@MainActor
final class BackupPickerPresenter: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
    struct PickedFile {
        let url: URL
        let ownsTemporaryCopy: Bool
    }

    static let shared = BackupPickerPresenter()
    private var completion: ((PickedFile?) -> Void)?
    private weak var activePicker: UIDocumentPickerViewController?
    private var isPresenting = false

    func present(completion: @escaping (PickedFile?) -> Void) {
        guard !isPresenting, activePicker?.presentingViewController == nil else {
            return
        }
        isPresenting = true
        self.completion = completion

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isPresenting = false }

            // Wait briefly if a previous modal/alert is still mid-dismissal so
            // UIKit never drops `present(_:animated:)` silently.
            var presenter = Self.topViewController()
            for _ in 0..<25 {
                if let current = presenter, current.presentedViewController == nil {
                    break
                }
                try? await Task.sleep(for: .milliseconds(40))
                presenter = Self.topViewController()
            }
            guard let presenter, presenter.presentedViewController == nil else {
                self.finish(with: nil)
                return
            }

            let controller = UIDocumentPickerViewController(
                forOpeningContentTypes: BackupDocumentPicker.supportedContentTypes,
                asCopy: true
            )
            controller.allowsMultipleSelection = false
            controller.shouldShowFileExtensions = true
            controller.delegate = self
            controller.presentationController?.delegate = self
            self.activePicker = controller
            presenter.present(controller, animated: true)
        }
    }

    static func waitUntilDismissed() async {
        for _ in 0..<25 {
            if shared.activePicker?.presentingViewController == nil { break }
            try? await Task.sleep(for: .milliseconds(40))
        }
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let window = activeScene?.windows.first(where: \.isKeyWindow) ?? activeScene?.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }

    private func finish(with picked: PickedFile?) {
        let callback = completion
        completion = nil
        callback?(picked)
    }

    /// Moves/copies the picker's temporary file immediately inside the delegate
    /// callback into an app-owned temp URL so iOS Inbox cleanup cannot delete it
    /// before our async import task opens it.
    static func claimPickedFile(at sourceURL: URL) -> PickedFile {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }
        let ext = sourceURL.pathExtension
        let name = ext.isEmpty ? "xhs-picked-\(UUID().uuidString)" : "xhs-picked-\(UUID().uuidString).\(ext)"
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try FileManager.default.moveItem(at: sourceURL, to: destination)
            return PickedFile(url: destination, ownsTemporaryCopy: true)
        } catch {
            do {
                try FileManager.default.copyItem(at: sourceURL, to: destination)
                return PickedFile(url: destination, ownsTemporaryCopy: true)
            } catch {
                return PickedFile(url: sourceURL, ownsTemporaryCopy: false)
            }
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let picked = urls.first.map(Self.claimPickedFile(at:))
        finish(with: picked)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finish(with: nil)
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        finish(with: nil)
    }
}
