import Foundation
import Testing
import SwiftUI
import Photos
import ImageIO
import UIKit
import UIKit.UIGestureRecognizerSubclass
import WebKit
@testable import XHS_Downloader_iOS

struct NoteLibraryTests {
    @Test(arguments: [-35.0, 45.0])
    func recatchingHorizontalReturnPreservesVerticalTravel(drift: Double) {
        // A 100pt rightward drag at scale 0.945, with both upward and downward drift.
        let translation = NoteHeroDragGeometry.resumedTranslation(
            frame: CGRect(x: 111, y: 211 + drift, width: 378, height: 378),
            expanded: CGRect(x: 0, y: 200, width: 400, height: 400),
            bounds: CGRect(x: 0, y: 0, width: 400, height: 800),
            anchor: CGPoint(x: 200, y: 400), horizontal: true)
        #expect(abs(translation.x - 100) < 0.001)
        #expect(abs(translation.y - drift) < 0.001)
    }

    @Test func recatchingReturnPreservesTheOffCenterTouchAnchor() {
        let translation = NoteHeroDragGeometry.resumedTranslation(
            frame: CGRect(x: 105.5, y: 250.5, width: 378, height: 378),
            expanded: CGRect(x: 0, y: 200, width: 400, height: 400),
            bounds: CGRect(x: 0, y: 0, width: 400, height: 800),
            anchor: CGPoint(x: 100, y: 300), horizontal: true)
        #expect(abs(translation.x - 100) < 0.001)
        #expect(abs(translation.y - 45) < 0.001)
    }

    @Test func recatchingVerticalReturnPreservesHorizontalTravel() {
        let translation = NoteHeroDragGeometry.resumedTranslation(
            frame: CGRect(x: 66, y: 386, width: 348, height: 348),
            expanded: CGRect(x: 0, y: 200, width: 400, height: 400),
            bounds: CGRect(x: 0, y: 0, width: 400, height: 800),
            anchor: CGPoint(x: 200, y: 400), horizontal: false)
        #expect(abs(translation.x - 40) < 0.001)
        #expect(abs(translation.y - 160) < 0.001)
    }

    @Test(arguments: [true, false])
    func publishedSortingUsesTheTimestampRatherThanSaveOrderWithinTheSameDay(useStoredNotes: Bool) {
        let morning = Date(timeIntervalSince1970: 1794358800)
        let evening = morning.addingTimeInterval(3600 * 8)
        func stored(_ id: String, published: Date, saved: Date) -> StoredNote {
            var metadata = NoteMetadata(userName: "author", publishTime: "26-11-11")
            metadata.publishedAt = published
            return StoredNote(id: id, noteID: id, canonicalURL: "https://example.com/\(id)",
                              title: id, body: "body", metadata: metadata, createdAt: saved)
        }
        let earlier = stored("earlier", published: morning, saved: evening)
        let later = stored("later", published: evening, saved: morning)
        let cards: [LibraryNote]
        if useStoredNotes {
            cards = NoteLibrary.notes(stored: [earlier, later], media: [])
        } else {
            let tasks = [earlier, later].map { note in
                var task = DownloadTaskRecord(sourceText: "", normalizedURL: note.canonicalURL,
                                              title: note.title, noteText: note.body, status: .completed)
                task.createdAt = note.createdAt
                task.resolvedNote = ResolvedNote(noteID: note.id, canonicalURL: URL(string: note.canonicalURL)!,
                                                 title: note.title, body: note.body, metadata: note.metadata, media: [])
                return task
            }
            cards = NoteLibrary.notes(tasks: tasks, media: [])
        }
        #expect(NoteLibrary.sorted(cards, by: .publishedNewest).map(\.title) == ["later", "earlier"])
    }

    @Test func publishedSortingSupportsLegacyDaysAndUsesSavedDateWhenMissing() {
        let saved = Date(timeIntervalSince1970: 0)
        func note(_ id: String, _ day: String?) -> LibraryNote {
            LibraryNote(id: id, title: id, body: "", author: "a", avatarURL: nil,
                        publishTime: day, topics: [], sourceURL: nil, date: saved, media: [])
        }
        let notes = [note("b", "26-11-11"), note("missing", nil), note("a", "2026-11-11"), note("old", "26-11-10")]
        #expect(NoteLibrary.sorted(notes, by: .publishedNewest).map(\.id) == ["a", "b", "old", "missing"])
    }

    @Test func titleRemainsVisibleWhenTheReplacementHasNoLayout() async {
        let frame = CGRect(x: 10, y: 100, width: 180, height: 42)
        #expect(!NoteHeroTitleVisibility.canTransfer(source: frame, destination: nil, text: "两行标题"))
        #expect(!NoteHeroTitleVisibility.canTransfer(source: .zero, destination: frame, text: "标题"))
        #expect(NoteHeroTitleVisibility.canTransfer(source: frame, destination: frame, text: "两行标题"))
    }

    @Test @MainActor func cookiesSynchronizeEvenBeforeThePageHasAccountState() async throws {
        let name = "xhs_test_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let cookie = try #require(HTTPCookie(properties: [
            .domain: ".xiaohongshu.com", .path: "/", .name: name,
            .value: "fixture", .secure: "TRUE"
        ]))
        let store = WebSession.shared.dataStore.httpCookieStore
        await store.setCookie(cookie)
        await WebSession.shared.captureAccount(from: WKWebView())
        let saved = HTTPCookieStorage.shared.cookies?.contains { $0.name == name && $0.value == "fixture" } == true
        await store.deleteCookie(cookie)
        HTTPCookieStorage.shared.deleteCookie(cookie)
        #expect(saved)
    }

    @Test func rightwardReturnDoesNotRequireAnEdgeAndLeavesVerticalScrollingAlone() async {
        #expect(NoteHeroReturnDirection.isHorizontal(CGPoint(x: 260, y: 40)))
        #expect(!NoteHeroReturnDirection.isHorizontal(CGPoint(x: -260, y: 40)))
        #expect(!NoteHeroReturnDirection.isHorizontal(CGPoint(x: 40, y: 260)))
        #expect(!NoteHeroReturnDirection.isHorizontal(.zero))
    }

    @Test @MainActor func leftEdgeReturnUsesInitialTouchAndModelPagerState() async throws {
        // Boundary cases for NoteHeroReturnPolicy.
        #expect(!NoteHeroReturnPolicy.shouldYieldHorizontalDrag(
            leadingDistance: 24, inMediaPager: true, canPageBackward: true))
        #expect(!NoteHeroReturnPolicy.shouldYieldHorizontalDrag(
            leadingDistance: NoteHeroReturnPolicy.leadingEdgeThreshold, inMediaPager: true, canPageBackward: true))
        #expect(NoteHeroReturnPolicy.shouldYieldHorizontalDrag(
            leadingDistance: NoteHeroReturnPolicy.leadingEdgeThreshold + 0.5, inMediaPager: true, canPageBackward: true))
        #expect(!NoteHeroReturnPolicy.shouldYieldHorizontalDrag(
            leadingDistance: 120, inMediaPager: true, canPageBackward: false))
        #expect(!NoteHeroReturnPolicy.shouldYieldHorizontalDrag(
            leadingDistance: 120, inMediaPager: false, canPageBackward: true))

        // NoteHeroPanGestureRecognizer preserves touch-down location even after
        // the finger moves past 36pt during pan recognition slop.
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        let hostView = UIView(frame: window.bounds)
        window.addSubview(hostView)
        window.isHidden = false
        defer { window.isHidden = true }

        let pan = NoteHeroPanGestureRecognizer()
        hostView.addGestureRecognizer(pan)
        let touch = HeroMockPanTouch(windowPoint: CGPoint(x: 24, y: 360))
        pan.touchesBegan([touch], with: UIEvent())
        // Simulate slop moving finger past the 36pt edge threshold before shouldBegin fires.
        touch.windowPoint = CGPoint(x: 52, y: 360)

        let initial = pan.initialLocation(in: hostView)
        #expect(initial == CGPoint(x: 24, y: 360))
        #expect(!NoteHeroReturnPolicy.shouldYieldHorizontalDrag(
            leadingDistance: initial.x, inMediaPager: true, canPageBackward: true))

        pan.reset()
        #expect(pan.initialLocationInWindow == nil)
    }

    @Test @MainActor func landedCardIsClippedBelowTheFeedHeader() async throws {
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 420, height: 912))
        let geometry = NoteHeroGeometry()
        geometry.register(CGRect(x: 220, y: -80, width: 192, height: 480), role: "card", id: "note")
        geometry.register(CGRect(x: 0, y: 160, width: 420, height: 680), role: "scroll", id: "feed")
        let visible = try #require(geometry.visibleCardFrame("note", in: container))
        #expect(visible.minY == 160)
        #expect(visible.maxY == 400)
        #expect(visible.width == 192)
    }

    @Test @MainActor func translucentHeaderStaysAboveReturnStageAndExtendsVisibleCard() async throws {
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 420, height: 912))
        let geometry = NoteHeroGeometry()
        geometry.register(CGRect(x: 12, y: -60, width: 192, height: 440), role: "card", id: "note")
        geometry.register(CGRect(x: 0, y: 0, width: 420, height: 912), role: "scroll", id: "feed")
        let visible = try #require(geometry.visibleCardFrame("note", in: container))
        #expect(visible.minY == 0)
        #expect(visible.maxY == 380)

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = container.bounds
        let tabs = UITabBarController()
        let feedVC = UIViewController()
        feedVC.tabBarItem = UITabBarItem(title: "笔记", image: UIImage(systemName: "photo"), tag: 1)
        tabs.viewControllers = [feedVC]
        window.rootViewController = tabs
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        tabs.view.layoutIfNeeded()

        var chrome: UIView = tabs.tabBar
        while let ancestor = chrome.superview, ancestor !== tabs.view { chrome = ancestor }
        let overlay = UIView(frame: window.bounds)
        window.addSubview(overlay)
        let headerOverlay = UIView()
        let foreground = try #require(NoteHeroFeedForeground(presenting: tabs, in: overlay, header: headerOverlay))
        let stage = UIView(frame: overlay.bounds)
        foreground.insert(stage, convertingFrom: overlay)
        defer { foreground.restore(); stage.removeFromSuperview() }

        let stageIndex = try #require(tabs.view.subviews.firstIndex(of: stage))
        let headerIndex = try #require(tabs.view.subviews.firstIndex(of: headerOverlay))
        let barIndex = try #require(tabs.view.subviews.firstIndex(of: chrome))
        #expect(stageIndex < headerIndex)
        #expect(headerIndex < barIndex)
        foreground.alpha = 0.5
        #expect(headerOverlay.alpha == 0.5)
        foreground.restore()
        #expect(headerOverlay.superview == nil)
    }

    @Test @MainActor func foregroundHeaderOverlayPreservesTopSafeAreaInset() async throws {
        #expect(NoteHeroFeedForeground.resolvedHeaderTopInset(measuredHeaderMinY: 59, safeAreaTop: 59) == 59)
        #expect(NoteHeroFeedForeground.resolvedHeaderTopInset(measuredHeaderMinY: 54, safeAreaTop: 59) == 54)
        #expect(NoteHeroFeedForeground.resolvedHeaderTopInset(measuredHeaderMinY: 0, safeAreaTop: 59) == 59)
        #expect(NoteHeroFeedForeground.resolvedHeaderTopInset(measuredHeaderMinY: nil, safeAreaTop: 59) == 59)
        #expect(NoteHeroFeedForeground.resolvedHeaderTopInset(measuredHeaderMinY: 59, safeAreaTop: 0) == 59)

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        let tabs = UITabBarController()
        let feedVC = UIViewController()
        feedVC.tabBarItem = UITabBarItem(title: "笔记", image: UIImage(systemName: "photo"), tag: 1)
        tabs.viewControllers = [feedVC]
        window.rootViewController = tabs
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        tabs.view.layoutIfNeeded()

        let probeView = UIView()
        let topInset: CGFloat = 59
        let headerController = NoteHeroFeedForeground.makeHeaderOverlay(topInset: topInset) {
            AnyView(HeroOverlayProbe(view: probeView).frame(height: 92))
        }
        #expect(headerController.safeAreaRegions.isEmpty)

        let overlay = UIView(frame: window.bounds)
        window.addSubview(overlay)
        let foreground = try #require(NoteHeroFeedForeground(
            presenting: tabs, in: overlay, header: headerController.view, headerController: headerController))
        let stage = UIView(frame: overlay.bounds)
        foreground.insert(stage, convertingFrom: overlay)
        defer { foreground.restore(); stage.removeFromSuperview() }
        window.layoutIfNeeded()
        headerController.view.layoutIfNeeded()

        let probeFrame = probeView.convert(probeView.bounds, to: window)
        #expect(probeFrame.minY >= topInset - 1)
        #expect(probeFrame.minY <= topInset + 1)
    }

    @Test @MainActor func dismissSettlementKeepsCardConcealedDuringFlightAndClearsOnCompletion() async throws {
        let oppositeSwipe = NoteHeroScene.clampedInitialVelocity(
            velocity: CGPoint(x: 1200, y: 0),
            delta: CGPoint(x: -180, y: -120),
            expanded: false
        )
        #expect(oppositeSwipe.dx >= -0.8)

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        let tabs = UITabBarController()
        let feedVC = UIViewController()
        feedVC.tabBarItem = UITabBarItem(title: "笔记", image: UIImage(systemName: "photo"), tag: 1)
        tabs.viewControllers = [feedVC]
        window.rootViewController = tabs
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        tabs.view.layoutIfNeeded()

        let container = UIView(frame: window.bounds)
        window.addSubview(container)
        defer { container.removeFromSuperview() }
        let readerVC = UIViewController()
        readerVC.view.frame = container.bounds
        container.addSubview(readerVC.view)

        let source = NoteHeroGeometry()
        source.selectedID = "note-1"
        source.register(CGRect(x: 8, y: 175, width: 188, height: 220), role: "card", id: "note-1")
        source.register(CGRect(x: 8, y: 175, width: 188, height: 150), role: "image", id: "note-1")
        source.register(CGRect(x: 0, y: 0, width: 402, height: 874), role: "scroll", id: "feed")
        source.register(CGRect(x: 0, y: 59, width: 402, height: 96), role: "header", id: "feed")

        let destination = NoteHeroGeometry()
        destination.selectedID = "note-1"
        destination.image = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 160)).image { _ in }
        destination.register(CGRect(x: 0, y: 112, width: 402, height: 320), role: "image", id: "note-1")
        destination.register(CGRect(x: 0, y: 112, width: 402, height: 320), role: "viewport", id: "note-1")
        destination.register(CGRect(x: 0, y: 0, width: 402, height: 874), role: "scroll", id: "note-1")

        let context = HeroMockTransitionContext(containerView: container, fromVC: readerVC, toVC: tabs)
        let heroScene = try #require(NoteHeroScene(
            context: context,
            opening: false,
            card: true,
            source: source,
            destination: destination,
            foregroundHeader: { AnyView(Color.clear.frame(height: 96)) },
            reduceMotion: false
        ))
        #expect(source.concealedCardID == "note-1")
        #expect(source.concealedContentID == "note-1")
        #expect(source.concealingHeader == true)

        heroScene.follow(translation: CGPoint(x: 110, y: 30), anchor: CGPoint(x: 200, y: 400), edge: true)

        var settled = false
        heroScene.settle(expanded: false, velocity: CGPoint(x: 1200, y: 60)) {
            settled = true
        }

        // Wait past the old 0.16s mid-flight reveal timer: the empty card shell
        // must remain concealed until the returning stage lands cleanly.
        try await Task.sleep(for: .milliseconds(220))
        #expect(source.concealedCardID == "note-1")
        #expect(source.concealedContentID == "note-1")
        #expect(heroScene.background.alpha == 1)

        for _ in 0..<40 where !settled {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(settled)
        #expect(heroScene.background.frame == heroScene.cardMask.frame)
        #expect(heroScene.cardMask.layer.cornerRadius == 14)

        var finished = false
        heroScene.complete(true) { finished = true }
        for _ in 0..<20 where !finished {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(finished)
        #expect(context.didComplete == true)
        #expect(source.concealedCardID == nil)
        #expect(source.concealedContentID == nil)
        #expect(source.concealingHeader == false)
    }

    @Test @MainActor func secondCardDismissNeverFliesToFirstCardAfterColumnMove() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        let tabs = UITabBarController()
        let feedVC = UIViewController()
        feedVC.tabBarItem = UITabBarItem(title: "笔记", image: UIImage(systemName: "photo"), tag: 1)
        tabs.viewControllers = [feedVC]
        window.rootViewController = tabs
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        tabs.view.layoutIfNeeded()

        let container = UIView(frame: window.bounds)
        window.addSubview(container)
        defer { container.removeFromSuperview() }
        let readerVC = UIViewController()
        readerVC.view.frame = container.bounds
        container.addSubview(readerVC.view)

        let card1Slot = CGRect(x: 8, y: 175, width: 188, height: 220)
        let card1ImageSlot = CGRect(x: 8, y: 175, width: 188, height: 150)
        let card2InitialSlot = CGRect(x: 204, y: 175, width: 188, height: 220)
        let card2ImageSlot = CGRect(x: 204, y: 175, width: 188, height: 150)

        let card2LiveAnchor = UIView(frame: card2InitialSlot)
        let card2LiveImageAnchor = UIView(frame: card2ImageSlot)
        feedVC.view.addSubview(card2LiveAnchor)
        feedVC.view.addSubview(card2LiveImageAnchor)

        let source = NoteHeroGeometry()
        source.selectedID = "card-2"
        source.register(CGRect(x: 0, y: 0, width: 402, height: 874), role: "scroll", id: "feed")

        // 1. Old exiting copy of card-2 sat in Position #1 (column 0).
        let oldGen = NoteHeroGeometry.allocateGeneration()
        source.register(card1Slot, role: "card", id: "card-2", generation: oldGen)
        source.register(card1ImageSlot, role: "image", id: "card-2", generation: oldGen)

        // 2. New live copy of card-2 mounts at Position #2 (column 1).
        let newGen = NoteHeroGeometry.allocateGeneration()
        source.registerAnchor(card2LiveAnchor, role: "card", id: "card-2", generation: newGen)
        source.registerAnchor(card2LiveImageAnchor, role: "image", id: "card-2", generation: newGen)
        source.register(card2InitialSlot, role: "card", id: "card-2", generation: newGen)
        source.register(card2ImageSlot, role: "image", id: "card-2", generation: newGen)

        // 3. Exiting copy fires a late onGeometryChange with Position #1 and dismantles.
        source.register(card1Slot, role: "card", id: "card-2", generation: oldGen)
        source.register(card1ImageSlot, role: "image", id: "card-2", generation: oldGen)
        source.unregisterAnchor(role: "card", id: "card-2", generation: oldGen)
        source.unregisterAnchor(role: "image", id: "card-2", generation: oldGen)

        // 4. Even if card-2 moves via scroll/MasonryLayout without a new onGeometryChange,
        //    the live anchor reports its exact updated window coordinates.
        let card2MovedSlot = CGRect(x: 204, y: 240, width: 188, height: 220)
        let card2MovedImageSlot = CGRect(x: 204, y: 240, width: 188, height: 150)
        card2LiveAnchor.frame = card2MovedSlot
        card2LiveImageAnchor.frame = card2MovedImageSlot

        #expect(source.frame("card", "card-2", in: container) == card2MovedSlot)
        #expect(source.frame("image", "card-2", in: container) == card2MovedImageSlot)

        let destination = NoteHeroGeometry()
        destination.selectedID = "card-2"
        destination.image = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 160)).image { _ in }
        destination.register(CGRect(x: 0, y: 112, width: 402, height: 320), role: "image", id: "card-2")
        destination.register(CGRect(x: 0, y: 112, width: 402, height: 320), role: "viewport", id: "card-2")
        destination.register(CGRect(x: 0, y: 0, width: 402, height: 874), role: "scroll", id: "card-2")

        let context = HeroMockTransitionContext(containerView: container, fromVC: readerVC, toVC: tabs)
        let heroScene = try #require(NoteHeroScene(
            context: context, opening: false, card: true, source: source, destination: destination, reduceMotion: false
        ))
        #expect(heroScene.cardFrame == card2MovedSlot)
        #expect(heroScene.from == card2MovedImageSlot)
        heroScene.complete(true)
    }

    @Test @MainActor func removedCardAndLandscapeInsetsAndScrolledReaderClipCleanly() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 874, height: 402)
        let tabs = UITabBarController()
        let feedVC = UIViewController()
        feedVC.tabBarItem = UITabBarItem(title: "笔记", image: UIImage(systemName: "photo"), tag: 1)
        tabs.viewControllers = [feedVC]
        window.rootViewController = tabs
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        tabs.view.layoutIfNeeded()

        // Landscape header overlay preserves leading & trailing safe area insets.
        let probeView = UIView()
        let headerController = NoteHeroFeedForeground.makeHeaderOverlay(
            topInset: 24, leadingInset: 59, trailingInset: 59
        ) {
            AnyView(HeroOverlayProbe(view: probeView).frame(height: 52))
        }
        let overlay = UIView(frame: window.bounds)
        window.addSubview(overlay)
        let foreground = try #require(NoteHeroFeedForeground(
            presenting: tabs, in: overlay, header: headerController.view, headerController: headerController
        ))
        let stage = UIView(frame: overlay.bounds)
        foreground.insert(stage, convertingFrom: overlay)
        window.layoutIfNeeded()
        headerController.view.layoutIfNeeded()
        let probeFrame = probeView.convert(probeView.bounds, to: window)
        #expect(probeFrame.minX >= 58)
        #expect(probeFrame.maxX <= window.bounds.width - 58)
        foreground.restore()
        stage.removeFromSuperview()
        overlay.removeFromSuperview()

        // Removing a card via pruneCards (e.g. unliking in Bookmarks) preserves
        // feed scroll/header frames and triggers a clean fade-dismiss without
        // concealing or flying onto a neighbor card.
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.layoutIfNeeded()
        let container = UIView(frame: window.bounds)
        window.addSubview(container)
        defer { container.removeFromSuperview() }
        let readerVC = UIViewController()
        readerVC.view.frame = container.bounds
        container.addSubview(readerVC.view)

        let source = NoteHeroGeometry()
        source.selectedID = "unliked-note"
        source.register(CGRect(x: 0, y: 0, width: 402, height: 874), role: "scroll", id: "feed")
        source.register(CGRect(x: 0, y: 59, width: 402, height: 96), role: "header", id: "feed")
        source.register(CGRect(x: 8, y: 175, width: 188, height: 220), role: "card", id: "unliked-note")
        source.register(CGRect(x: 8, y: 175, width: 188, height: 150), role: "image", id: "unliked-note")
        source.pruneCards(keeping: ["other-note"])

        #expect(!source.isCardPresent("unliked-note"))
        #expect(source.frame("scroll", "feed", in: container) != nil)
        #expect(source.frame("header", "feed", in: container) != nil)

        let destination = NoteHeroGeometry()
        destination.selectedID = "unliked-note"
        destination.image = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 160)).image { _ in }
        destination.register(CGRect(x: 0, y: 0, width: 402, height: 112), role: "topBar", id: "unliked-note")
        destination.register(CGRect(x: 0, y: 780, width: 402, height: 94), role: "bottomBar", id: "unliked-note")
        destination.register(CGRect(x: 0, y: 40, width: 402, height: 280), role: "image", id: "unliked-note")
        destination.register(CGRect(x: 0, y: 40, width: 402, height: 280), role: "viewport", id: "unliked-note")
        destination.register(CGRect(x: 0, y: 0, width: 402, height: 874), role: "scroll", id: "unliked-note")

        let context = HeroMockTransitionContext(containerView: container, fromVC: readerVC, toVC: tabs)
        let heroScene = try #require(NoteHeroScene(
            context: context, opening: false, card: true, source: source, destination: destination, reduceMotion: false
        ))
        // Because unliked-note is gone from the feed, no neighbor card is concealed.
        #expect(source.concealedCardID == nil)
        // Media mask is clipped strictly below topBar.maxY (112), never overlapping authorBar.
        let mediaWindow = try #require(heroScene.movingImage.superview)
        let mediaMaskFrame = try #require(mediaWindow.mask?.frame)
        #expect(mediaMaskFrame.minY >= 112)

        var settled = false
        heroScene.settle(expanded: false) { settled = true }
        for _ in 0..<30 where !settled {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(settled)
        #expect(heroScene.stage.alpha == 0)
        heroScene.complete(true)
    }

    @Test @MainActor func pruneCardsPreservesLiveWindowAttachedAnchorsWhileMarkingCardAbsent() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        let host = UIView(frame: window.bounds)
        window.addSubview(host)
        window.isHidden = false
        defer { window.isHidden = true }

        let imageRect = CGRect(x: 8, y: 175, width: 188, height: 188)
        let cardRect = CGRect(x: 8, y: 175, width: 188, height: 260)
        let footerRect = CGRect(x: 8, y: 391, width: 188, height: 44)

        let liveImage = UIView(frame: imageRect)
        let liveCard = UIView(frame: cardRect)
        let liveFooter = UIView(frame: footerRect)
        host.addSubview(liveCard)
        host.addSubview(liveImage)
        host.addSubview(liveFooter)

        let detachedImage = UIView(frame: CGRect(x: 204, y: 175, width: 188, height: 188))

        let geometry = NoteHeroGeometry()
        let genA = NoteHeroGeometry.allocateGeneration()
        let genDetached = NoteHeroGeometry.allocateGeneration()
        geometry.registerAnchor(liveCard, role: "card", id: "card-a", generation: genA)
        geometry.registerAnchor(liveImage, role: "image", id: "card-a", generation: genA)
        geometry.registerAnchor(liveFooter, role: "footer", id: "card-a", generation: genA)
        geometry.register(imageRect, role: "image", id: "card-a", generation: genA)
        geometry.registerAnchor(detachedImage, role: "image", id: "card-detached", generation: genDetached)
        geometry.register(detachedImage.frame, role: "image", id: "card-detached", generation: genDetached)

        // Switching Discover -> Bookmarks removes card-a from visibleIDs while
        // its MasonryCardTransition view is still attached to the window.
        geometry.pruneCards(keeping: ["card-b"])
        #expect(!geometry.isCardPresent("card-a"))
        #expect(geometry.frame("image", "card-a", in: host) == imageRect)
        #expect(geometry.frame("footer", "card-a", in: host) == footerRect)
        // Truly detached anchors + cached frames for absent cards are cleaned up.
        #expect(geometry.frame("image", "card-detached", in: host) == nil)

        // Reversing back to Discover restores presence immediately with intact live anchors.
        geometry.pruneCards(keeping: ["card-a", "card-b"])
        #expect(geometry.isCardPresent("card-a"))
        #expect(geometry.frame("card", "card-a", in: host) == cardRect)
        #expect(geometry.frame("image", "card-a", in: host) == imageRect)
        #expect(geometry.frame("footer", "card-a", in: host) == footerRect)
    }

    @Test func frameResolverNeverFallsBackToFullscreenWhenCardOrViewportKnown() {
        let fullscreenFallback = CGRect(x: 0, y: 230, width: 393, height: 393)
        let cardFrame = CGRect(x: 8, y: 175, width: 188, height: 280)
        let validImage = CGRect(x: 8, y: 175, width: 188, height: 188)

        // Valid measured image inside card is returned directly.
        #expect(NoteHeroFrameResolver.resolveSourceImageFrame(
            measuredImage: validImage, cardFrame: cardFrame, coverRatio: 1.0, fallback: fullscreenFallback
        ) == validImage)

        // Missing measured image derives exact top cover rect from cardFrame + coverRatio.
        let derivedFromCard = NoteHeroFrameResolver.resolveSourceImageFrame(
            measuredImage: nil, cardFrame: cardFrame, coverRatio: 1.0, fallback: fullscreenFallback
        )
        #expect(derivedFromCard == CGRect(x: 8, y: 175, width: 188, height: 188))
        #expect(derivedFromCard != fullscreenFallback)

        // Bogus oversized measured image outside card width falls back to derived cover rect, never fullscreen.
        let rejectedOversized = NoteHeroFrameResolver.resolveSourceImageFrame(
            measuredImage: fullscreenFallback, cardFrame: cardFrame, coverRatio: 4.0 / 3.0, fallback: fullscreenFallback
        )
        #expect(rejectedOversized == CGRect(x: 8, y: 175, width: 188, height: 141))

        // Destination resolver: missing measured image aspect-fits inside known TabView viewport.
        let viewport = CGRect(x: 0, y: 112, width: 402, height: 320)
        let fittedPortrait = NoteHeroFrameResolver.resolveDestinationImageFrame(
            measuredImage: nil, viewport: viewport, imageSize: CGSize(width: 1200, height: 1600), fallback: fullscreenFallback
        )
        #expect(abs(fittedPortrait.minX - 81) < 0.01)
        #expect(abs(fittedPortrait.minY - 112) < 0.01)
        #expect(abs(fittedPortrait.width - 240) < 0.01)
        #expect(abs(fittedPortrait.height - 320) < 0.01)

        // Destination resolver: valid measured image intersecting viewport is kept verbatim.
        let measuredDest = CGRect(x: 0, y: 112, width: 402, height: 300)
        #expect(NoteHeroFrameResolver.resolveDestinationImageFrame(
            measuredImage: measuredDest, viewport: viewport, imageSize: CGSize(width: 400, height: 300), fallback: fullscreenFallback
        ) == measuredDest)
    }

    @Test @MainActor func heroShadowAndFooterGeometryStayConsistent() async throws {
        let cardFrame = CGRect(x: 8, y: 175, width: 188, height: 260)
        let measuredFooter = CGRect(x: 8, y: 391, width: 188, height: 44)
        #expect(NoteHeroFrameResolver.resolveSourceFooterFrame(measuredFooter: measuredFooter, cardFrame: cardFrame) == measuredFooter)
        #expect(NoteHeroFrameResolver.resolveSourceFooterFrame(measuredFooter: nil, cardFrame: cardFrame) == measuredFooter)

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        let tabs = UITabBarController()
        let feedVC = UIViewController()
        feedVC.tabBarItem = UITabBarItem(title: "笔记", image: UIImage(systemName: "photo"), tag: 1)
        tabs.viewControllers = [feedVC]
        window.rootViewController = tabs
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        tabs.view.layoutIfNeeded()

        let container = UIView(frame: window.bounds)
        window.addSubview(container)
        defer { container.removeFromSuperview() }
        let readerVC = UIViewController()
        readerVC.view.frame = container.bounds
        container.addSubview(readerVC.view)

        let source = NoteHeroGeometry()
        source.selectedID = "note-footer"
        source.coverRatio = 1.0
        source.register(CGRect(x: 0, y: 0, width: 402, height: 874), role: "scroll", id: "feed")
        source.register(cardFrame, role: "card", id: "note-footer")
        source.register(CGRect(x: 8, y: 175, width: 188, height: 188), role: "image", id: "note-footer")
        source.register(measuredFooter, role: "footer", id: "note-footer")
        source.pruneCards(keeping: ["note-footer"])
        #expect(source.frame("footer", "note-footer", in: container) == measuredFooter)

        let destination = NoteHeroGeometry()
        destination.selectedID = "note-footer"
        destination.image = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 200)).image { _ in }
        destination.register(CGRect(x: 0, y: 112, width: 402, height: 402), role: "image", id: "note-footer")
        destination.register(CGRect(x: 0, y: 112, width: 402, height: 402), role: "viewport", id: "note-footer")
        destination.register(CGRect(x: 0, y: 0, width: 402, height: 874), role: "scroll", id: "note-footer")

        let context = HeroMockTransitionContext(containerView: container, fromVC: readerVC, toVC: tabs)
        let heroScene = try #require(NoteHeroScene(
            context: context,
            opening: false,
            card: true,
            source: source,
            destination: destination,
            cardFooter: {
                AnyView(NoteFeedCardFooter(author: "测试作者", avatarURL: nil, liked: true, isSelecting: false))
            },
            reduceMotion: false
        ))

        let footerView = try #require(heroScene.footerController?.view)
        #expect(footerView.superview === heroScene.stage)
        #expect(heroScene.dimmingView.superview === heroScene.transitionRoot)
        #expect(heroScene.cardShadowView.superview === heroScene.transitionRoot)
        #expect(heroScene.stage.superview === heroScene.transitionRoot)

        heroScene.follow(translation: CGPoint(x: 90, y: 40), anchor: CGPoint(x: 200, y: 400), edge: true)
        #expect(heroScene.cardShadowView.transform == heroScene.stage.transform)
        #expect(heroScene.cardShadowView.layer.shadowOpacity > 0)
        #expect(footerView.alpha == 0)

        var settled = false
        heroScene.settle(expanded: false, velocity: CGPoint(x: 900, y: 40)) { settled = true }
        for _ in 0..<40 where !settled {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(settled)
        #expect(heroScene.cardShadowView.transform == .identity)
        #expect(heroScene.cardShadowView.frame == heroScene.cardMask.frame)
        #expect(heroScene.cardShadowView.layer.cornerRadius == 14)
        #expect(heroScene.dimmingView.alpha == 0)
        #expect(footerView.transform == .identity)
        #expect(footerView.alpha == 1)

        var finished = false
        heroScene.complete(true) { finished = true }
        for _ in 0..<20 where !finished {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(finished)
        #expect(heroScene.transitionRoot.superview == nil)
    }

    @Test @MainActor func preparedStillCannotBeReplacedByASmallerImage() async throws {
        let cache = MediaPreviewImages()
        let sharp = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 160)).image { _ in }
        let small = UIGraphicsImageRenderer(size: CGSize(width: 12, height: 16)).image { _ in }
        cache.insert(sharp, for: "asset")
        cache.insert(small, for: "asset")
        #expect(cache.image(for: "asset") === sharp)
        let geometry = NoteHeroGeometry()
        let view = UIImageView(image: small)
        geometry.register(view, role: "image", id: "asset")
        geometry.adoptStill(sharp, for: "asset")
        #expect(view.image === sharp)
    }

    @Test @MainActor func loginBrowserRequestsDesktopContentBeforeLoading() async {
        let model = BrowserModel()
        #expect(model.webView.configuration.defaultWebpagePreferences.preferredContentMode == .desktop)
        #expect(model.webView.customUserAgent?.contains("Macintosh") == true)
        #expect(model.webView.customUserAgent?.contains("Mobile/") == false)
        #expect(model.webView.url == nil)
    }

    @Test @MainActor func returnStageStaysBelowWholeNativeTabBarAndRestoresItsAppearance() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 420, height: 912)
        let tabs = UITabBarController()
        tabs.viewControllers = ["下载", "笔记", "设置"].enumerated().map { index, title in
            let controller = UIViewController()
            controller.tabBarItem = UITabBarItem(title: title, image: UIImage(systemName: "circle"), tag: index)
            return controller
        }
        tabs.selectedIndex = 1
        window.rootViewController = tabs
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        tabs.view.layoutIfNeeded()
        let parent = try #require(tabs.tabBar.superview)
        var chrome: UIView = tabs.tabBar
        while let ancestor = chrome.superview, ancestor !== tabs.view { chrome = ancestor }
        let originalAlpha = chrome.alpha
        let originalFrame = tabs.tabBar.frame
        let overlay = UIView(frame: window.bounds)
        window.addSubview(overlay)
        let foreground = try #require(NoteHeroFeedForeground(presenting: tabs, in: overlay))
        let stage = UIView(frame: overlay.bounds)
        foreground.insert(stage, convertingFrom: overlay)
        defer { foreground.restore(); stage.removeFromSuperview() }

        #expect(stage.superview === tabs.view)
        let stageIndex = try #require(tabs.view.subviews.firstIndex(of: stage))
        let barIndex = try #require(tabs.view.subviews.firstIndex(of: chrome))
        #expect(stageIndex < barIndex)
        // The stage must also be above the feed, rather than behind a shared
        // wrapper that would conceal the transition along with its content.
        var content = try #require(tabs.selectedViewController?.view)
        while let ancestor = content.superview, ancestor !== tabs.view { content = ancestor }
        let contentIndex = try #require(tabs.view.subviews.firstIndex(of: content))
        #expect(contentIndex < stageIndex)
        #expect(tabs.tabBar.superview === parent)
        #expect(tabs.tabBar.frame == originalFrame)
        #expect(tabs.tabBar.items?.count == 3 && tabs.selectedIndex == 1)
        #expect(stage.convert(stage.bounds, to: window) == overlay.convert(overlay.bounds, to: window))
        let page = UIView(frame: stage.bounds)
        stage.addSubview(page)
        let receiver = UIView(frame: CGRect(x: 120, y: 300, width: 100, height: 100))
        page.addSubview(receiver)
        let input = NoteHeroTransitionInput(frame: overlay.bounds)
        input.target = page
        overlay.addSubview(input)
        stage.transform = CGAffineTransform(translationX: 30, y: 80).scaledBy(x: 0.8, y: 0.8)
        let heldPoint = receiver.convert(CGPoint(x: 50, y: 50), to: window)
        #expect(window.hitTest(heldPoint, with: nil) === receiver)
        // The visible native tab bar must not receive taps during a gesture.
        let emptyPoint = CGPoint(x: 1, y: 1)
        #expect(window.hitTest(emptyPoint, with: nil) === input)
        foreground.alpha = 0
        #expect(chrome.alpha == 0)
        foreground.alpha = 0.5
        #expect(chrome.alpha == originalAlpha * 0.5)
        foreground.restore()
        #expect(chrome.alpha == originalAlpha)
        #expect(tabs.tabBar.superview === parent && tabs.tabBar.frame == originalFrame)
    }

    @Test @MainActor func returnGestureLocksNestedScrollingAndRestoresEachOriginalState() async {
        let root = UIView(frame: CGRect(x: 0, y: 0, width: 420, height: 912))
        let body = UIScrollView(frame: root.bounds)
        body.contentSize = CGSize(width: 420, height: 1800)
        body.contentOffset = CGPoint(x: 0, y: 180)
        body.showsHorizontalScrollIndicator = false
        root.addSubview(body)
        let pager = UIScrollView(frame: CGRect(x: 0, y: 180, width: 420, height: 550))
        pager.contentSize = CGSize(width: 840, height: 550)
        pager.contentOffset = CGPoint(x: 420, y: 0)
        pager.showsVerticalScrollIndicator = false
        body.addSubview(pager)
        let disabled = UIScrollView(frame: pager.bounds)
        disabled.isScrollEnabled = false
        pager.addSubview(disabled)

        let lock = NoteHeroScrollLock(in: root)
        #expect(!body.isScrollEnabled && !pager.isScrollEnabled && !disabled.isScrollEnabled)
        #expect(!body.showsVerticalScrollIndicator && !pager.showsHorizontalScrollIndicator)
        #expect(body.contentOffset == CGPoint(x: 0, y: 180))
        #expect(pager.contentOffset == CGPoint(x: 420, y: 0))
        lock.restore()
        #expect(body.isScrollEnabled && pager.isScrollEnabled && !disabled.isScrollEnabled)
        #expect(body.showsVerticalScrollIndicator && !body.showsHorizontalScrollIndicator)
        #expect(!pager.showsVerticalScrollIndicator && pager.showsHorizontalScrollIndicator)
        #expect(body.contentOffset == CGPoint(x: 0, y: 180))
        #expect(pager.contentOffset == CGPoint(x: 420, y: 0))
        // A later normal scroll must not be undone by releasing the old lock twice.
        body.contentOffset.y = 240
        lock.restore()
        #expect(body.contentOffset.y == 240)
    }

    @Test func groupsSavedNoteInOriginalOrderAndRetainsOrphanPhotos() async {
        let media = [LibraryMedia(id: "third", isLive: true), LibraryMedia(id: "first"), LibraryMedia(id: "orphan")]
        var task = DownloadTaskRecord(sourceText: "", normalizedURL: "https://www.xiaohongshu.com/explore/test", title: "日常随拍", noteText: "一段完整的文案")
        task.mediaAssets = ["first", "missing", "third", "first"].map {
            MediaAssetRecord(localIdentifier: $0, fileName: "fixture.heic", isVideo: false)
        }
        let notes = NoteLibrary.notes(tasks: [task], media: media)
        #expect(notes.count == 2)
        let note = notes.first { $0.id == task.id.uuidString }
        #expect(note?.identifiers == ["first", "third"])
        #expect(note?.title == "日常随拍")
        #expect(note?.body == "一段完整的文案")
        #expect(notes.contains { $0.identifiers == ["orphan"] })
        // 1.1.0 keeps text-only notes (the "save note only" action) as summary
        // cards instead of dropping them when no media exists.
        let textOnly = NoteLibrary.notes(tasks: [task], media: [])
        #expect(textOnly.count == 1)
        #expect(textOnly.first?.isTextOnly == true)
        #expect(textOnly.first?.body == "一段完整的文案")
        var empty = DownloadTaskRecord(sourceText: "", normalizedURL: "https://www.xiaohongshu.com/explore/empty")
        empty.noteText = ""
        #expect(NoteLibrary.notes(tasks: [empty], media: []).isEmpty)
    }

    @Test func searchesWholeNoteAndFiltersWithoutDiscardingCompanionMedia() async {
        let note = LibraryNote(id: "note", title: "旅行", body: "完整的笔记\n#晚霞", author: "记录员",
                               avatarURL: nil, publishTime: nil, topics: ["摄影"], sourceURL: nil, date: .now,
                               media: [LibraryMedia(id: "cover"), LibraryMedia(id: "live", isLive: true), LibraryMedia(id: "movie", isVideo: true)])
        #expect(note.matches(query: "记录员", filter: 0))
        #expect(note.matches(query: "摄影", filter: 3))
        #expect(note.matches(query: "晚霞", filter: 2))
        #expect(!note.matches(query: "不存在的标题", filter: 0))
        #expect(note.identifiers == ["cover", "live", "movie"])
        let columns = NoteLibrary.columns([note, note, note], count: 2)
        #expect(columns.map(\.count) == [2, 1])
    }

    @Test func oldMetadataDecodesAndNewAuthorFieldsResolve() async throws {
        let old = try JSONDecoder().decode(NoteMetadata.self, from: Data(#"{"userName":"作者","publishTime":"26-11-08"}"#.utf8))
        #expect(old.avatarURL == nil && old.topics == nil)
        let note = try XHSDownloader().resolveNote(
            html: #"<script>window.__INITIAL_STATE__={"note":{"noteId":"test","title":"随拍","user":{"nickname":"作者","userId":"author123","redId":"myredid","avatar":"//example.com/avatar.jpg"},"tagList":[{"name":"生活"}],"imageList":[{"url":"https://example.com/image.heic"}]}};</script>"#,
            noteID: "test", canonicalURL: URL(string: "https://www.xiaohongshu.com/explore/test")!)
        #expect(note.metadata.avatarURL?.absoluteString == "https://example.com/avatar.jpg")
        #expect(note.metadata.topics == ["生活"])
        var task = DownloadTaskRecord(sourceText: "", normalizedURL: note.canonicalURL.absoluteString)
        task.resolvedNote = note
        task.mediaAssets = [MediaAssetRecord(localIdentifier: "cover", fileName: "image.heic", isVideo: false)]
        let restored = try JSONDecoder().decode(DownloadTaskRecord.self, from: JSONEncoder().encode(task))
        let saved = try #require(NoteLibrary.notes(tasks: [restored], media: [LibraryMedia(id: "cover")]).first)
        #expect(saved.author == "作者" && saved.authorRedID == "myredid")
        #expect(saved.authorProfileURL?.absoluteString == "https://www.xiaohongshu.com/user/profile/author123")
        #expect(saved.avatarURL == note.metadata.avatarURL)
    }

    @Test func avatarSurvivesStoreRecreationWithoutNetwork() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AvatarTests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = URL(string: "https://example.com/avatar.jpg")!
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 400), format: format).image { context in
            UIColor.red.setFill(); context.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
        }
        let data = try #require(image.pngData())
        _ = try await AuthorAvatarStore(directory: directory).store(data: data, for: url)
        let saved = try #require(await AuthorAvatarStore(directory: directory).imageData(for: url))
        let source = try #require(CGImageSourceCreateWithData(saved as CFData, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        #expect(properties[kCGImagePropertyPixelWidth as String] as? Int == 192)
        #expect(properties[kCGImagePropertyPixelHeight as String] as? Int == 128)
    }

    @Test @MainActor func localLikesAndBookmarksPersistIndependently() async throws {
        let name = "NoteLibraryTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = NoteLibraryPreferences(defaults: defaults)
        preferences.toggleLike("a")
        preferences.toggleBookmark("b")
        let loaded = NoteLibraryPreferences(defaults: defaults)
        #expect(loaded.likes == ["a"])
        #expect(loaded.bookmarks == ["b"])
        loaded.toggleBookmark("b")
        #expect(NoteLibraryPreferences(defaults: defaults).bookmarks.isEmpty)
        #expect(NoteLibraryPreferences(defaults: defaults).likes == ["a"])
    }

    @Test func captionRetainsParagraphsAndCreatesTopicLinks() async {
        let text = NoteCaption.attributed("第一段🌸\n\n第二段 #生活记录[话题]# #随手拍")
        #expect(String(text.characters) == "第一段🌸\n\n第二段 #生活记录 #随手拍")
        let links = text.runs.compactMap { $0.link }
        #expect(links.count == 2)
        #expect(links.allSatisfy { $0.scheme == "xhsdn" && $0.host == "topic" })
        #expect(URLComponents(url: links[0], resolvingAgainstBaseURL: false)?.queryItems?.first?.value == "生活记录")
    }

    @Test func mobileNickNameAndSnakeCaseAuthorsPersistWithAvatar() async throws {
        for key in ["user", "user_info"] {
            let note = try XHSDownloader().resolveNote(
                html: """
                <script>window.__INITIAL_STATE__={"noteData":{"data":{"noteData":{"noteId":"6aa2443700000000260303c2","title":"DeepSeek V4.1 Flash：更强、更快、更普惠",
                "\(key)":{"nickName":"DeepSeek","userId":"66821202000000001b01a005","avatar":"https://sns-avatar-qc.xhscdn.com/avatar/sample?imageView2/2/w/120/format/jpg"},
                "imageList":[{"url":"https://example.com/image.heic"}]}}}};</script>
                """, noteID: "6aa2443700000000260303c2", canonicalURL: URL(string: "https://www.xiaohongshu.com/explore/6aa2443700000000260303c2")!)
            var task = DownloadTaskRecord(sourceText: "", normalizedURL: note.canonicalURL.absoluteString)
            task.resolvedNote = note
            task.mediaAssets = [MediaAssetRecord(localIdentifier: "photo", fileName: "image.heic", isVideo: false)]
            let restored = try JSONDecoder().decode(DownloadTaskRecord.self, from: JSONEncoder().encode(task))
            let saved = try #require(NoteLibrary.notes(tasks: [restored], media: [LibraryMedia(id: "photo")]).first)
            #expect(saved.author == "DeepSeek")
            #expect(saved.avatarURL?.host == "sns-avatar-qc.xhscdn.com")
            #expect(saved.authorID == "66821202000000001b01a005")
        }
    }

    @Test @MainActor func repairsStoredAuthorWithoutDownloadingOrChangingSavedMedia() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = URL(string: "https://www.xiaohongshu.com/explore/6a3d3338000000000603375d")!
        let media = RemoteMedia(url: URL(string: "https://example.com/original.heic")!, type: .image,
                                fileBaseName: "original", originalURLString: "https://example.com/original.heic")
        var task = DownloadTaskRecord(sourceText: "", normalizedURL: url.absoluteString, title: "原来的标题", status: .completed)
        task.resolvedNote = ResolvedNote(noteID: url.lastPathComponent, canonicalURL: url, title: task.title,
                                        body: "原来的正文", metadata: NoteMetadata(), media: [media])
        task.mediaAssets = [MediaAssetRecord(localIdentifier: "saved-photo", fileName: "original.heic", isVideo: false)]
        task.savedCount = 1
        let store = DownloadTaskStore(fileURL: root.appendingPathComponent("tasks.json"))
        try await store.save([task])
        let before = try #require(await store.load().first)
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [AuthorRepairFixtureProtocol.self]
        let coordinator = DownloadCoordinator(settings: AppSettings(), store: store,
                                              downloader: XHSDownloader(session: URLSession(configuration: session)))
        await coordinator.waitUntilLoaded()
        await coordinator.restoreMissingAuthor(task.id)
        await coordinator.flushPersistence()
        let saved = try #require(await store.load().first)
        #expect(saved.resolvedNote?.metadata.userName == "DeepSeek")
        #expect(saved.resolvedNote?.media == [media])
        #expect(saved.mediaAssets == before.mediaAssets)
        #expect(saved.title == task.title && saved.status == .completed && saved.savedCount == 1)
        #expect(saved.resolvedNote?.body == "原来的正文")
    }

    @Test @MainActor func mediaThumbnailCacheStoresLooksUpRemovesAndClears() {
        let cache = MediaThumbnailCache()
        let imgA = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).image { _ in }
        let imgB = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 80)).image { _ in }
        #expect(cache.image(for: "a") == nil)
        cache.insert(imgA, for: "a")
        cache.insert(imgB, for: "b")
        #expect(cache.image(for: "a") === imgA)
        #expect(cache.image(for: "b") === imgB)
        cache.remove(identifiers: ["a"])
        #expect(cache.image(for: "a") == nil)
        #expect(cache.image(for: "b") === imgB)
        cache.removeAll()
        #expect(cache.image(for: "b") == nil)
    }

    @Test @MainActor func mediaPresentationOpensInstantlyFromThumbnailCacheWithoutLoadingIndicator() {
        let id = "thumb-hit-\(UUID().uuidString)"
        let fallbackID = "fallback-hit-\(UUID().uuidString)"
        defer {
            MediaThumbnailCache.shared.remove(identifiers: [id, fallbackID])
            MediaPreviewImages.shared.remove(identifiers: [id, fallbackID])
        }
        let thumb = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).image { _ in }
        let fallback = UIGraphicsImageRenderer(size: CGSize(width: 48, height: 48)).image { _ in }
        MediaThumbnailCache.shared.insert(thumb, for: id)

        let presentation = MediaPresentation(loadingIndicatorDelay: .zero)
        presentation.open(id, identifiers: [id], sourceKey: "note-card-1")
        #expect(presentation.selection?.id == id)
        #expect(presentation.selection?.image === thumb)
        #expect(presentation.loadingIdentifier == nil)
        #expect(presentation.loadingSourceKey == nil)

        presentation.selection = nil
        presentation.open(fallbackID, identifiers: [fallbackID], sourceKey: "note-card-2", fallbackImage: fallback)
        #expect(presentation.selection?.id == fallbackID)
        #expect(presentation.selection?.image === fallback)
        #expect(presentation.loadingIdentifier == nil)
        #expect(presentation.loadingSourceKey == nil)
    }

    @Test @MainActor func mediaPresentationDelaysLoadingIndicatorOnMissAndClearsOnCancelOrCompletion() async throws {
        let fastID = "file:/tmp/nonexistent-fast-\(UUID().uuidString).heic"
        let slowID = "file:/tmp/nonexistent-slow-\(UUID().uuidString).heic"
        defer {
            MediaThumbnailCache.shared.remove(identifiers: [fastID, slowID])
            MediaPreviewImages.shared.remove(identifiers: [fastID, slowID])
        }

        // 1. Fast load completes before loadingIndicatorDelay: indicator never fires.
        let fastImage = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 120)).image { _ in }
        let fastPresentation = MediaPresentation(loadingIndicatorDelay: .milliseconds(250)) { _ in
            try await Task.sleep(for: .milliseconds(15))
            return fastImage
        }
        fastPresentation.open(fastID, identifiers: [fastID], sourceKey: "note-fast")
        #expect(fastPresentation.loadingIdentifier == nil)
        #expect(fastPresentation.loadingSourceKey == nil)
        for _ in 0..<40 where fastPresentation.selection == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(fastPresentation.selection?.id == fastID)
        #expect(fastPresentation.selection?.image === fastImage)
        #expect(fastPresentation.loadingIdentifier == nil)
        #expect(fastPresentation.loadingSourceKey == nil)
        #expect(MediaPreviewImages.shared.image(for: fastID) === fastImage)

        // 2. Slow miss reveals delayed indicator with distinct sourceKey, and cancel() cleans up.
        let slowPresentation = MediaPresentation(loadingIndicatorDelay: .milliseconds(40)) { _ in
            try await Task.sleep(for: .seconds(5))
            return fastImage
        }
        slowPresentation.open(slowID, identifiers: [slowID], sourceKey: "note-slow")
        #expect(slowPresentation.loadingIdentifier == nil)
        #expect(slowPresentation.loadingSourceKey == nil)
        for _ in 0..<30 where slowPresentation.loadingIdentifier == nil {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(slowPresentation.loadingIdentifier == slowID)
        #expect(slowPresentation.loadingSourceKey == "note-slow")

        slowPresentation.cancel()
        #expect(slowPresentation.loadingIdentifier == nil)
        #expect(slowPresentation.loadingSourceKey == nil)
        #expect(slowPresentation.selection == nil)
        #expect(slowPresentation.errorMessage == nil)
        try await Task.sleep(for: .milliseconds(60))
        #expect(slowPresentation.loadingIdentifier == nil)
        #expect(slowPresentation.loadingSourceKey == nil)
    }

    @Test func requestPacerCancellationDoesNotLeakPacingSlots() async throws {
        let pacer = RequestPacer()
        let interval = 0.45
        let start = ContinuousClock.now
        try await pacer.wait(interval: interval)

        // Launch 5 waiters that will queue/sleep behind the first turn, then cancel all 5.
        // A broken pacer that advances `next` before sleep would push the next turn out by ~2.7s.
        let cancelledTasks = (0..<5).map { _ in
            Task {
                try await pacer.wait(interval: interval)
            }
        }
        try await Task.sleep(for: .milliseconds(40))
        for task in cancelledTasks { task.cancel() }
        for task in cancelledTasks {
            await #expect(throws: CancellationError.self) {
                try await task.value
            }
        }

        // Subsequent uncancelled waiter must only wait the single interval from `start`,
        // with zero leaked slots from the 5 cancelled tasks.
        try await pacer.wait(interval: interval)
        let elapsed = start.duration(to: .now)
        #expect(elapsed < .milliseconds(1300))

        // Zero interval returns immediately without touching pacing state.
        let zeroStart = ContinuousClock.now
        try await pacer.wait(interval: 0)
        #expect(zeroStart.duration(to: .now) < .milliseconds(200))
    }

    @Test func libraryNoteAuthorKeyProfileURLAndDisplayAuthorRespectKnownAuthors() {
        let unknown = LibraryNote(
            id: "u1", title: "t", body: "", author: L10n.text("feed.author.unknown"),
            avatarURL: nil, publishTime: nil, topics: [], sourceURL: nil, date: .now, media: [],
            authorID: "should-ignore"
        )
        let saved = LibraryNote(
            id: "u2", title: "t", body: "", author: L10n.text("feed.author.saved"),
            avatarURL: nil, publishTime: nil, topics: [], sourceURL: nil, date: .now, media: []
        )
        let blank = LibraryNote(
            id: "u3", title: "t", body: "", author: "   ",
            avatarURL: nil, publishTime: nil, topics: [], sourceURL: nil, date: .now, media: []
        )
        #expect(!unknown.hasKnownAuthor && unknown.authorKey == nil)
        #expect(!saved.hasKnownAuthor && saved.authorKey == nil)
        #expect(!blank.hasKnownAuthor && blank.authorKey == nil)
        #expect(unknown.displayAuthor(remark: "自定义备注") == L10n.text("feed.author.unknown"))
        #expect(saved.displayAuthor(remark: "自定义备注") == L10n.text("feed.author.saved"))

        let tokenizedProfile = URL(string: "https://www.xiaohongshu.com/user/profile/uid42?xsec_token=tok123&xsec_source=pc_note")!
        let knownWithProfile = LibraryNote(
            id: "k1", title: "t", body: "", author: "原名",
            avatarURL: nil, publishTime: nil, topics: [], sourceURL: nil, date: .now, media: [],
            authorID: "uid42", profileURL: tokenizedProfile
        )
        #expect(knownWithProfile.hasKnownAuthor)
        #expect(knownWithProfile.authorKey == "uid42")
        #expect(knownWithProfile.authorProfileURL == tokenizedProfile)
        #expect(knownWithProfile.displayAuthor(remark: "  特别关注  ") == "特别关注")
        #expect(knownWithProfile.displayAuthor(remark: "   ") == "原名")
        #expect(knownWithProfile.displayAuthor(remark: nil) == "原名")

        let knownFallback = LibraryNote(
            id: "k2", title: "t", body: "", author: "仅昵称",
            avatarURL: nil, publishTime: nil, topics: [], sourceURL: nil, date: .now, media: [],
            authorID: "uid99"
        )
        #expect(knownFallback.authorProfileURL?.absoluteString == "https://www.xiaohongshu.com/user/profile/uid99")

        // Verify NoteLibrary.notes(stored:media:) forwards profileURL.
        var storedMeta = NoteMetadata(userName: "原名", userId: "uid42")
        storedMeta.profileURL = tokenizedProfile
        let stored = StoredNote(id: "note:k1", noteID: "6b0000000000000000000001",
                                canonicalURL: "https://www.xiaohongshu.com/explore/6b0000000000000000000001",
                                title: "t", body: "b", metadata: storedMeta)
        let projected = NoteLibrary.notes(stored: [stored], media: []).first
        #expect(projected?.profileURL == tokenizedProfile)
        #expect(projected?.authorProfileURL == tokenizedProfile)
    }

    @Test @MainActor func storedNoteNeedsMetadataRepairAndLegacyMediaOnlyTaskMigrates() async throws {
        var completeMeta = NoteMetadata(userName: "作者", userId: "uid1")
        completeMeta.avatarURL = URL(string: "https://example.com/a.jpg")
        completeMeta.publishedAt = Date(timeIntervalSince1970: 1700000000)
        completeMeta.profileURL = URL(string: "https://www.xiaohongshu.com/user/profile/uid1")
        let base = StoredNote(
            id: "note:complete", noteID: "6b0000000000000000000002",
            canonicalURL: "https://www.xiaohongshu.com/explore/6b0000000000000000000002",
            title: "完整笔记", body: "正文", metadata: completeMeta
        )
        #expect(!base.needsMetadataRepair)

        var missingUserName = base; missingUserName.metadata.userName = "  "
        #expect(missingUserName.needsMetadataRepair)
        var missingUserId = base; missingUserId.metadata.userId = ""
        #expect(missingUserId.needsMetadataRepair)
        var missingAvatar = base; missingAvatar.metadata.avatarURL = nil
        #expect(missingAvatar.needsMetadataRepair)
        var missingPublishedAt = base; missingPublishedAt.metadata.publishedAt = nil
        #expect(missingPublishedAt.needsMetadataRepair)
        var missingProfileURL = base; missingProfileURL.metadata.profileURL = nil
        #expect(missingProfileURL.needsMetadataRepair)

        // No usable URL, sourceLink, or 24-char noteID -> cannot repair.
        let unaddressable = StoredNote(id: "note:none", noteID: "short", canonicalURL: "   ",
                                       title: "", body: "", metadata: NoteMetadata())
        #expect(!unaddressable.needsMetadataRepair)
        let bySourceLink = StoredNote(id: "note:src", noteID: nil, canonicalURL: "",
                                      title: "", body: "", metadata: NoteMetadata(),
                                      sourceLink: "https://xhslink.com/a/abc123")
        #expect(bySourceLink.needsMetadataRepair)
        let byNoteID = StoredNote(id: "note:id", noteID: "6b0000000000000000000003", canonicalURL: "",
                                  title: "", body: "", metadata: NoteMetadata())
        #expect(byNoteID.needsMetadataRepair)

        // Legacy media-only task (resolvedNote == nil, empty title/body, non-empty mediaAssets)
        // must migrate into a repairable StoredNote instead of becoming an orphan asset card.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LegacyMig-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "NoteLibraryTests.LegacyMig.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var legacyTask = DownloadTaskRecord(sourceText: "https://xhslink.com/a/legacy99",
                                            normalizedURL: "https://xhslink.com/a/legacy99",
                                            title: "", noteText: "", status: .completed)
        legacyTask.resolvedNote = nil
        legacyTask.mediaAssets = [MediaAssetRecord(localIdentifier: "legacy-photo-1", fileName: "1.heic", isVideo: false)]
        let store = DownloadTaskStore(fileURL: root.appendingPathComponent("tasks.json"))
        try await store.save([legacyTask])

        let coordinator = DownloadCoordinator(settings: AppSettings(defaults: defaults), store: store)
        await coordinator.waitUntilLoaded()
        let migrated = try #require(coordinator.notes.first)
        #expect(coordinator.notes.count == 1)
        #expect(migrated.canonicalURL == "https://xhslink.com/a/legacy99")
        #expect(migrated.sourceLink == "https://xhslink.com/a/legacy99")
        #expect(migrated.mediaAssets.map(\.localIdentifier) == ["legacy-photo-1"])
        #expect(migrated.needsMetadataRepair)
        let libraryNotes = NoteLibrary.notes(stored: coordinator.notes, media: [LibraryMedia(id: "legacy-photo-1")])
        #expect(libraryNotes.count == 1)
        #expect(!libraryNotes[0].id.hasPrefix("asset:"))
        #expect(libraryNotes[0].sourceURL?.absoluteString == "https://xhslink.com/a/legacy99")
    }

    @Test func mobileSiblingUserAndExtendedAvatarKeysResolveMetadata() throws {
        let html = """
        <script>window.__INITIAL_STATE__={"noteData":{"data":{
            "user":{"nickName":"移动端作者","userId":"uid-mobile-1","images":"//sns-avatar-qc.xhscdn.com/avatar/m.jpg"},
            "noteData":{"noteId":"6c1111110000000011111111","title":"标题","publish_time":1735689600000,
                        "imageList":[{"url":"https://example.com/pic.heic"}]}
        }}};</script>
        """
        let note = try XHSDownloader().resolveNote(
            html: html,
            noteID: "6c1111110000000011111111",
            canonicalURL: URL(string: "https://www.xiaohongshu.com/explore/6c1111110000000011111111")!
        )
        #expect(note.metadata.userName == "移动端作者")
        #expect(note.metadata.userId == "uid-mobile-1")
        #expect(note.metadata.avatarURL?.absoluteString == "https://sns-avatar-qc.xhscdn.com/avatar/m.jpg")
        #expect(note.metadata.publishedAt != nil)
        #expect(note.metadata.profileURL?.absoluteString == "https://www.xiaohongshu.com/user/profile/uid-mobile-1")
    }

    @Test @MainActor func metadataRepairFallsBackAcrossCandidatesMergesNonEmptyFieldsAndMigratesRemarks() async throws {
        let noteID = "6d1111110000000011111111"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RepairFallback-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "NoteLibraryTests.RepairFallback.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        var policy = DownloadPolicy(); policy.requestInterval = 0; policy.save(defaults: defaults)

        let requestedPaths = LockedBox<[String]>([])
        MetadataRepairFixtureProtocol.register(noteID: noteID) { request in
            let path = request.url?.path ?? ""
            requestedPaths.withLock { $0.append(path) }
            if path.contains("/explore/") {
                return .immediate(.failure(URLError(.cannotConnectToHost)))
            }
            // /discovery/item/<id> returns empty userName/redId (must NOT overwrite local non-empty values)
            // plus newly discovered userId, avatar, publish_time.
            let html = """
            <script>window.__INITIAL_STATE__={"note":{"noteId":"\(noteID)","title":"","desc":"补全正文","time":1735689600000,
            "author":{"nickname":"","userId":"uid-migrated-99","redId":"   ","avatarUrl":"//sns-avatar-qc.xhscdn.com/avatar/new.jpg"},
            "imageList":[{"url":"https://example.com/1.heic"}]}};</script>
            """
            return .immediate(.success((200, html)))
        }
        defer { MetadataRepairFixtureProtocol.unregister(noteID: noteID) }

        let initialNote = StoredNote(
            id: "note:\(noteID)", noteID: noteID,
            canonicalURL: "https://www.xiaohongshu.com/explore/\(noteID)",
            title: "保留标题", body: "",
            metadata: NoteMetadata(userName: "原昵称", userId: nil, title: "保留标题", publishTime: "25-01-01", redId: "origRed")
        )
        let taskStore = DownloadTaskStore(fileURL: root.appendingPathComponent("tasks.json"))
        let noteStore = NoteStore(fileURL: root.appendingPathComponent("notes-v1.json"))
        try await taskStore.save([])
        try await noteStore.save([initialNote])

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MetadataRepairFixtureProtocol.self]
        let coordinator = DownloadCoordinator(
            settings: AppSettings(defaults: defaults),
            store: taskStore,
            noteStore: noteStore,
            downloader: XHSDownloader(session: URLSession(configuration: config))
        )
        await coordinator.waitUntilLoaded()
        coordinator.setRemark("常用备注", for: "原昵称")

        let outcome = await coordinator.refreshNoteMetadata(noteKey: initialNote.id)
        #expect(outcome == .updated)

        let paths = requestedPaths.withLock { $0 }
        #expect(paths.contains { $0.contains("/explore/\(noteID)") })
        #expect(paths.contains { $0.contains("/discovery/item/\(noteID)") })

        let updated = try #require(coordinator.notes.first { $0.id == initialNote.id })
        // Empty "" / whitespace "   " from incoming payload must never overwrite valid local strings.
        #expect(updated.metadata.userName == "原昵称")
        #expect(updated.metadata.redId == "origRed")
        #expect(updated.title == "保留标题")
        #expect(updated.body == "补全正文")
        #expect(updated.metadata.userId == "uid-migrated-99")
        #expect(updated.metadata.avatarURL?.absoluteString == "https://sns-avatar-qc.xhscdn.com/avatar/new.jpg")
        #expect(updated.metadata.publishedAt != nil)
        #expect(updated.metadata.profileURL?.absoluteString == "https://www.xiaohongshu.com/user/profile/uid-migrated-99")
        // Author remark must migrate from nickname key to newly discovered userId.
        #expect(coordinator.remark(for: "uid-migrated-99") == "常用备注")
        #expect(coordinator.remark(for: "原昵称") == nil)
    }

    @Test @MainActor func metadataRepairCancellationDoesNotBlockSubsequentRetry() async throws {
        let noteID = "6e2222220000000022222222"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RepairCancel-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "NoteLibraryTests.RepairCancel.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        var policy = DownloadPolicy(); policy.requestInterval = 0; policy.save(defaults: defaults)

        let (startedStream, startedContinuation) = AsyncStream<Void>.makeStream()
        let attempts = LockedBox<Int>(0)
        MetadataRepairFixtureProtocol.register(noteID: noteID) { _ in
            let attempt = attempts.withLock { count -> Int in
                count += 1
                return count
            }
            if attempt == 1 {
                startedContinuation.yield()
                startedContinuation.finish()
                return .delayed(seconds: 5, response: .failure(URLError(.timedOut)))
            }
            let html = """
            <script>window.__INITIAL_STATE__={"note":{"noteId":"\(noteID)","title":"重试成功",
            "user":{"nickname":"恢复作者","userId":"uid-retry-1","avatar":"https://example.com/a.jpg"},
            "time":1735689600000,"imageList":[{"url":"https://example.com/1.heic"}]}};</script>
            """
            return .immediate(.success((200, html)))
        }
        defer {
            startedContinuation.finish()
            MetadataRepairFixtureProtocol.unregister(noteID: noteID)
        }

        let initialNote = StoredNote(
            id: "note:\(noteID)", noteID: noteID,
            canonicalURL: "https://www.xiaohongshu.com/explore/\(noteID)",
            title: "", body: "", metadata: NoteMetadata()
        )
        let taskStore = DownloadTaskStore(fileURL: root.appendingPathComponent("tasks.json"))
        let noteStore = NoteStore(fileURL: root.appendingPathComponent("notes-v1.json"))
        try await taskStore.save([])
        try await noteStore.save([initialNote])

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MetadataRepairFixtureProtocol.self]
        let coordinator = DownloadCoordinator(
            settings: AppSettings(defaults: defaults),
            store: taskStore,
            noteStore: noteStore,
            downloader: XHSDownloader(session: URLSession(configuration: config))
        )
        coordinator.metadataRepairCooldown = 300
        await coordinator.waitUntilLoaded()

        // Cancel a refresh task MID-FLIGHT while repairStates[noteKey] == .running;
        // CancellationError must reset state to idle (never cooldown).
        let inFlight = Task { @MainActor in
            await coordinator.refreshNoteMetadata(noteKey: initialNote.id)
        }
        var sawRequest = false
        for await _ in startedStream {
            sawRequest = true
            break
        }
        #expect(sawRequest)
        inFlight.cancel()
        let cancelledOutcome = await inFlight.value
        #expect(cancelledOutcome == .unchanged)

        // restoreMissingAuthor(noteKey:) respects cooldown; if cancellation had poisoned state
        // with cooldown or stuck `.running`, this retry would be silently skipped.
        await coordinator.restoreMissingAuthor(noteKey: initialNote.id)
        let repaired = try #require(coordinator.notes.first { $0.id == initialNote.id })
        #expect(repaired.metadata.userName == "恢复作者")
        #expect(repaired.metadata.userId == "uid-retry-1")
    }

    @Test @MainActor func applyBrowserNoteMetadataUpdatesInPlaceAndLibraryRevisionTracksOnlyLibraryChanges() async throws {
        let noteID = "6f3333330000000033333333"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BrowserApply-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "NoteLibraryTests.BrowserApply.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let canonicalURL = URL(string: "https://www.xiaohongshu.com/explore/\(noteID)")!
        var task = DownloadTaskRecord(sourceText: canonicalURL.absoluteString,
                                      normalizedURL: canonicalURL.absoluteString,
                                      title: "已有标题", noteText: "已有正文", status: .completed)
        task.noteKey = "note:\(noteID)"
        task.resolvedNote = ResolvedNote(noteID: noteID, canonicalURL: canonicalURL, title: "已有标题",
                                         body: "已有正文", metadata: NoteMetadata(), media: [])
        let stored = StoredNote(id: "note:\(noteID)", noteID: noteID, canonicalURL: canonicalURL.absoluteString,
                                title: "已有标题", body: "已有正文", metadata: NoteMetadata())
        let taskStore = DownloadTaskStore(fileURL: root.appendingPathComponent("tasks.json"))
        let noteStore = NoteStore(fileURL: root.appendingPathComponent("notes-v1.json"))
        try await taskStore.save([task])
        try await noteStore.save([stored])

        let coordinator = DownloadCoordinator(settings: AppSettings(defaults: defaults),
                                              store: taskStore, noteStore: noteStore)
        await coordinator.waitUntilLoaded()

        let rev0 = coordinator.libraryRevision
        // Unrelated coordinator state must NOT bump libraryRevision.
        coordinator.alertMessage = "unrelated"
        coordinator.selectionState = nil
        coordinator.enqueueMetadataRepair(noteKey: "asset:orphan")
        #expect(coordinator.libraryRevision == rev0)

        // Browser capture updates existing note + linked task in place without creating duplicate tasks.
        let pageURL = URL(string: "https://www.xiaohongshu.com/explore/\(noteID)?xsec_token=tokXYZ&xsec_source=pc_feed")!
        let payload = BrowserNotePayload(
            note: [
                "noteId": noteID,
                "title": "新标题",
                "desc": "新正文",
                "time": 1735689600000,
                "userInfo": [
                    "nickName": "浏览器作者",
                    "userId": "uid-browser-1",
                    "images": "//example.com/browser-avatar.jpg"
                ],
                "imageList": [["url": "https://example.com/img.heic"]]
            ],
            comments: nil,
            pageURL: pageURL,
            noteID: noteID
        )
        let applied = coordinator.applyBrowserNoteMetadata(payload, toNoteKey: stored.id)
        #expect(applied)
        #expect(coordinator.tasks.count == 1)
        #expect(coordinator.notes.count == 1)
        let revAfterBrowser = coordinator.libraryRevision
        #expect(revAfterBrowser > rev0)

        let updatedNote = try #require(coordinator.notes.first)
        #expect(updatedNote.metadata.userName == "浏览器作者")
        #expect(updatedNote.metadata.userId == "uid-browser-1")
        #expect(updatedNote.metadata.avatarURL?.absoluteString == "https://example.com/browser-avatar.jpg")
        #expect(updatedNote.metadata.profileURL?.absoluteString == "https://www.xiaohongshu.com/user/profile/uid-browser-1?xsec_token=tokXYZ&xsec_source=pc_feed")
        #expect(coordinator.tasks.first?.resolvedNote?.metadata.userName == "浏览器作者")

        // Likes, remarks, and collections each bump libraryRevision.
        coordinator.toggleLike(noteID: stored.id)
        let revAfterLike = coordinator.libraryRevision
        #expect(revAfterLike > revAfterBrowser)

        coordinator.setRemark("好作者", for: "uid-browser-1")
        let revAfterRemark = coordinator.libraryRevision
        #expect(revAfterRemark > revAfterLike)
        // Setting identical remark is a no-op and must not bump libraryRevision.
        coordinator.setRemark("好作者", for: "uid-browser-1")
        #expect(coordinator.libraryRevision == revAfterRemark)

        let collection = try #require(coordinator.createCollection(named: "灵感"))
        let revAfterCreate = coordinator.libraryRevision
        #expect(revAfterCreate > revAfterRemark)

        coordinator.setMembership([stored.id], in: collection.id, included: true)
        let revAfterMember = coordinator.libraryRevision
        #expect(revAfterMember > revAfterCreate)

        coordinator.deleteCollection(collection.id)
        #expect(coordinator.libraryRevision > revAfterMember)
    }

    @Test @MainActor func startupReconciliationBackfillsTaskMediaIntoExistingTextOnlyNote() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("note-split-backfill-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let noteID = "673f8c2a000000001e034b19"
        let canonical = "https://www.xiaohongshu.com/explore/\(noteID)"
        let storedTextOnly = StoredNote(
            id: "note:\(noteID)",
            noteID: noteID,
            canonicalURL: canonical,
            title: "(75/100) 滨崎茉幌",
            body: "仍无法触及 那束光",
            metadata: NoteMetadata(userName: "红伞伞&白杆杆", userId: "u-1"),
            createdAt: Date(timeIntervalSince1970: 1790000000),
            mediaAssets: []
        )
        let noteStore = NoteStore(fileURL: dir.appendingPathComponent("notes-v1.json"))
        try await noteStore.save([storedTextOnly])

        var task = DownloadTaskRecord(
            sourceText: canonical,
            normalizedURL: canonical,
            title: "(75/100) 滨崎茉幌",
            noteText: "仍无法触及 那束光",
            status: .paused,
            mediaAssets: [
                MediaAssetRecord(localIdentifier: "PH-A1", fileName: "\(noteID)_01.heic", isVideo: false),
                MediaAssetRecord(localIdentifier: "PH-A2", fileName: "\(noteID)_02.heic", isVideo: false)
            ]
        )
        task.noteKey = "note:\(noteID)"
        task.resolvedNote = ResolvedNote(
            noteID: noteID,
            canonicalURL: URL(string: canonical)!,
            title: "(75/100) 滨崎茉幌",
            body: "仍无法触及 那束光",
            metadata: NoteMetadata(userName: "红伞伞&白杆杆", userId: "u-1"),
            media: []
        )
        let taskStore = DownloadTaskStore(fileURL: dir.appendingPathComponent("tasks.json"))
        try await taskStore.save([task])

        let suite = "test.split.backfill.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let coordinator = DownloadCoordinator(settings: AppSettings(defaults: defaults), store: taskStore, noteStore: noteStore)
        await coordinator.waitUntilLoaded()

        #expect(coordinator.notes.count == 1)
        #expect(coordinator.notes.first?.mediaAssets.map(\.localIdentifier) == ["PH-A1", "PH-A2"])

        let feed = NoteLibrary.notes(
            stored: coordinator.notes,
            media: [LibraryMedia(id: "PH-A1"), LibraryMedia(id: "PH-A2")]
        )
        #expect(feed.count == 1)
        #expect(feed.first?.isTextOnly == false)
        #expect(feed.first?.identifiers == ["PH-A1", "PH-A2"])
    }

    @Test @MainActor func startupReconciliationFoldsSplitURLAndNoteIDDuplicatesAndRemapsLikes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("note-split-fold-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let noteID = "673f8c2a000000001e034b20"
        let canonical = "https://www.xiaohongshu.com/explore/\(noteID)"
        let urlKey = "url:\(canonical)"
        let noteKey = "note:\(noteID)"

        let splitMediaNote = StoredNote(
            id: urlKey,
            noteID: nil,
            canonicalURL: canonical,
            title: "",
            body: "",
            metadata: NoteMetadata(),
            createdAt: Date(timeIntervalSince1970: 1790000000),
            mediaAssets: [MediaAssetRecord(localIdentifier: "PH-B1", fileName: "\(noteID)_01.heic", isVideo: false)]
        )
        let splitTextNote = StoredNote(
            id: noteKey,
            noteID: noteID,
            canonicalURL: canonical,
            title: "(74/100) 琴平凪",
            body: "もう長い間忘れている",
            metadata: NoteMetadata(userName: "红伞伞&白杆杆", userId: "u-1"),
            createdAt: Date(timeIntervalSince1970: 1790000010),
            mediaAssets: []
        )

        let noteStore = NoteStore(fileURL: dir.appendingPathComponent("notes-v1.json"))
        try await noteStore.save([splitMediaNote, splitTextNote])
        let taskStore = DownloadTaskStore(fileURL: dir.appendingPathComponent("tasks.json"))
        try await taskStore.save([])

        let suite = "test.split.fold.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set([urlKey], forKey: "library.likedNotes")

        let coordinator = DownloadCoordinator(settings: AppSettings(defaults: defaults), store: taskStore, noteStore: noteStore)
        await coordinator.waitUntilLoaded()

        #expect(coordinator.notes.count == 1)
        let merged = try #require(coordinator.notes.first)
        #expect(merged.id == noteKey)
        #expect(merged.title == "(74/100) 琴平凪")
        #expect(merged.mediaAssets.map(\.localIdentifier) == ["PH-B1"])
        #expect(coordinator.likedNotes == [noteKey])
    }

    @Test func orphanPhotoReconcilerReattachesByNoteIDInSequenceOrder() {
        let noteID = "673f8c2a000000001e034b21"
        let note = StoredNote(
            id: "note:\(noteID)",
            noteID: noteID,
            canonicalURL: "https://www.xiaohongshu.com/explore/\(noteID)",
            title: "(75/100) 滨崎茉幌",
            body: "文案",
            metadata: NoteMetadata(userName: "红伞伞&白杆杆"),
            mediaAssets: []
        )
        let candidates = [
            OrphanPhotoCandidate(localIdentifier: "PH-2", originalFilename: "\(noteID)_02.heic", pixelWidth: 1080, pixelHeight: 1440, isVideo: false, isLive: false, creationDate: Date(timeIntervalSince1970: 200)),
            OrphanPhotoCandidate(localIdentifier: "PH-1", originalFilename: "\(noteID)_01.heic", pixelWidth: 1440, pixelHeight: 1080, isVideo: false, isLive: false, creationDate: Date(timeIntervalSince1970: 100)),
            OrphanPhotoCandidate(localIdentifier: "PH-UNRELATED", originalFilename: "IMG_9999.JPG", pixelWidth: 1200, pixelHeight: 1600, isVideo: false, isLive: false, creationDate: Date(timeIntervalSince1970: 300))
        ]
        let result = NoteMediaReconciler.reconcile(
            notes: [note],
            candidates: candidates,
            presentPhotoIDs: Set(candidates.map(\.localIdentifier)),
            hiddenMediaIDs: []
        )
        #expect(result.healedNoteIDs == ["note:\(noteID)"])
        #expect(result.notes.first?.mediaAssets.map(\.localIdentifier) == ["PH-1", "PH-2"])
    }

    @Test func orphanPhotoReconcilerRebindsStaleLocalIdentifiersByFileNameAndDimensions() {
        let noteID = "673f8c2a000000001e034b22"
        var oldRecord = MediaAssetRecord(
            localIdentifier: "OLD-STALE-UUID/L0/001",
            fileName: "\(noteID)_01.jpg",
            isVideo: false,
            pixelWidth: 1080,
            pixelHeight: 1440
        )
        oldRecord.sourceMediaID = "slot-1"
        let note = StoredNote(
            id: "note:\(noteID)",
            noteID: noteID,
            canonicalURL: "https://www.xiaohongshu.com/explore/\(noteID)",
            title: "旧记录",
            body: "内容",
            metadata: NoteMetadata(userName: "作者"),
            mediaAssets: [oldRecord]
        )
        let candidate = OrphanPhotoCandidate(
            localIdentifier: "NEW-PHOTO-UUID/L0/001",
            originalFilename: "\(noteID)_01.heic",
            pixelWidth: 1080,
            pixelHeight: 1440,
            isVideo: false,
            isLive: true,
            creationDate: Date()
        )
        let result = NoteMediaReconciler.reconcile(
            notes: [note],
            candidates: [candidate],
            presentPhotoIDs: ["NEW-PHOTO-UUID/L0/001"],
            hiddenMediaIDs: []
        )
        #expect(result.healedNoteIDs == ["note:\(noteID)"])
        #expect(result.notes.first?.mediaAssets.count == 1)
        #expect(result.notes.first?.mediaAssets.first?.localIdentifier == "NEW-PHOTO-UUID/L0/001")
        #expect(result.notes.first?.mediaAssets.first?.sourceMediaID == "slot-1")
        #expect(result.notes.first?.mediaAssets.first?.isLive == true)
    }

    @Test func orphanPhotoReconcilerMatchesCustomTitleAndUniquePublishTimestamp() {
        let pub1 = Date(timeIntervalSince1970: 1785000000)
        let pub2 = Date(timeIntervalSince1970: 1786000000)
        let noteCustom = StoredNote(
            id: "note:673f8c2a000000001e034b23",
            noteID: "673f8c2a000000001e034b23",
            canonicalURL: "https://www.xiaohongshu.com/explore/673f8c2a000000001e034b23",
            title: "(75/100) 滨崎茉幌",
            body: "自定义命名笔记",
            metadata: NoteMetadata(userName: "红伞伞&白杆杆", publishTime: "26-07-25", publishedAt: pub1),
            mediaAssets: []
        )
        let notePubOnly = StoredNote(
            id: "note:673f8c2a000000001e034b24",
            noteID: "673f8c2a000000001e034b24",
            canonicalURL: "https://www.xiaohongshu.com/explore/673f8c2a000000001e034b24",
            title: "(74/100) 琴平凪",
            body: "发布时间匹配笔记",
            metadata: NoteMetadata(userName: "红伞伞&白杆杆", publishTime: "26-08-06", publishedAt: pub2),
            mediaAssets: []
        )
        let candidates = [
            OrphanPhotoCandidate(localIdentifier: "PH-CUSTOM-1", originalFilename: "(75_100)_滨崎茉幌_26-07-25_1790000000_01.heic", pixelWidth: 1080, pixelHeight: 1440, isVideo: false, isLive: false, creationDate: pub1.addingTimeInterval(500)),
            OrphanPhotoCandidate(localIdentifier: "PH-PUB-1", originalFilename: "IMG_0042.HEIC", pixelWidth: 1080, pixelHeight: 1440, isVideo: false, isLive: false, creationDate: pub2.addingTimeInterval(0.4))
        ]
        let result = NoteMediaReconciler.reconcile(
            notes: [noteCustom, notePubOnly],
            candidates: candidates,
            presentPhotoIDs: Set(candidates.map(\.localIdentifier)),
            hiddenMediaIDs: []
        )
        #expect(result.healedNoteIDs == [noteCustom.id, notePubOnly.id])
        #expect(result.notes[0].mediaAssets.map(\.localIdentifier) == ["PH-CUSTOM-1"])
        #expect(result.notes[1].mediaAssets.map(\.localIdentifier) == ["PH-PUB-1"])
    }

    @Test func orphanPhotoReconcilerRespectsHiddenMediaAndInformationOnlyNotes() {
        let noteID = "673f8c2a000000001e034b25"
        let infoOnly = StoredNote(
            id: "note:\(noteID)",
            noteID: noteID,
            canonicalURL: "https://www.xiaohongshu.com/explore/\(noteID)",
            title: "纯文案笔记",
            body: "仅保存文案",
            metadata: NoteMetadata(userName: "作者"),
            mediaAssets: [],
            informationOnly: true
        )
        let regularID = "673f8c2a000000001e034b26"
        let regular = StoredNote(
            id: "note:\(regularID)",
            noteID: regularID,
            canonicalURL: "https://www.xiaohongshu.com/explore/\(regularID)",
            title: "常规笔记",
            body: "内容",
            metadata: NoteMetadata(userName: "作者"),
            mediaAssets: []
        )
        let candidates = [
            OrphanPhotoCandidate(localIdentifier: "PH-INFO", originalFilename: "\(noteID)_01.heic", pixelWidth: 1080, pixelHeight: 1440, isVideo: false, isLive: false, creationDate: Date()),
            OrphanPhotoCandidate(localIdentifier: "PH-HIDDEN", originalFilename: "\(regularID)_01.heic", pixelWidth: 1080, pixelHeight: 1440, isVideo: false, isLive: false, creationDate: Date())
        ]
        let result = NoteMediaReconciler.reconcile(
            notes: [infoOnly, regular],
            candidates: candidates,
            presentPhotoIDs: Set(candidates.map(\.localIdentifier)),
            hiddenMediaIDs: ["PH-HIDDEN"]
        )
        #expect(result.healedNoteIDs.isEmpty)
        #expect(result.notes[0].mediaAssets.isEmpty)
        #expect(result.notes[1].mediaAssets.isEmpty)
    }

    @Test @MainActor func coordinatorReconcileOrphanPhotosUpdatesNotesTasksAndPersists() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("note-orphan-reconcile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let noteID = "673f8c2a000000001e034b27"
        let canonical = "https://www.xiaohongshu.com/explore/\(noteID)"
        let staleRecord = MediaAssetRecord(localIdentifier: "STALE-1", fileName: "\(noteID)_01.heic", isVideo: false, pixelWidth: 1000, pixelHeight: 1500)
        let note = StoredNote(
            id: "note:\(noteID)",
            noteID: noteID,
            canonicalURL: canonical,
            title: "重连测试",
            body: "文案",
            metadata: NoteMetadata(userName: "作者"),
            mediaAssets: [staleRecord]
        )
        var task = DownloadTaskRecord(
            sourceText: canonical,
            normalizedURL: canonical,
            title: "重连测试",
            noteText: "文案",
            status: .completed,
            mediaAssets: [staleRecord]
        )
        task.noteKey = note.id

        let noteStore = NoteStore(fileURL: dir.appendingPathComponent("notes-v1.json"))
        try await noteStore.save([note])
        let taskStore = DownloadTaskStore(fileURL: dir.appendingPathComponent("tasks.json"))
        try await taskStore.save([task])

        let suite = "test.orphan.reconcile.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let coordinator = DownloadCoordinator(settings: AppSettings(defaults: defaults), store: taskStore, noteStore: noteStore)
        await coordinator.waitUntilLoaded()
        let revBefore = coordinator.libraryRevision

        let healed = coordinator.reconcileOrphanPhotos(
            [OrphanPhotoCandidate(localIdentifier: "FRESH-1", originalFilename: "\(noteID)_01.heic", pixelWidth: 1000, pixelHeight: 1500, isVideo: false, isLive: false, creationDate: Date())],
            presentPhotoIDs: ["FRESH-1"]
        )
        await coordinator.flushPersistence()

        #expect(healed == 1)
        #expect(coordinator.libraryRevision > revBefore)
        #expect(coordinator.notes.first?.mediaAssets.map(\.localIdentifier) == ["FRESH-1"])
        #expect(coordinator.tasks.first?.mediaAssets.map(\.localIdentifier) == ["FRESH-1"])

        let reloaded = await noteStore.load()
        #expect(reloaded.first?.mediaAssets.map(\.localIdentifier) == ["FRESH-1"])
    }
}

private final class HeroMockPanTouch: UITouch {
    var windowPoint: CGPoint
    init(windowPoint: CGPoint) {
        self.windowPoint = windowPoint
        super.init()
    }
    override func location(in view: UIView?) -> CGPoint {
        guard let view else { return windowPoint }
        return view.convert(windowPoint, from: view.window)
    }
}

private struct HeroOverlayProbe: UIViewRepresentable {
    let view: UIView
    func makeUIView(context: Context) -> UIView { view }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

@MainActor
private final class HeroMockTransitionContext: NSObject, UIViewControllerContextTransitioning {
    let containerView: UIView
    private let fromVC: UIViewController
    private let toVC: UIViewController
    private(set) var didComplete: Bool?

    init(containerView: UIView, fromVC: UIViewController, toVC: UIViewController) {
        self.containerView = containerView
        self.fromVC = fromVC
        self.toVC = toVC
    }

    var isAnimated: Bool { true }
    var isInteractive: Bool { true }
    var transitionWasCancelled: Bool { false }
    var presentationStyle: UIModalPresentationStyle { .custom }
    var targetTransform: CGAffineTransform { .identity }

    func updateInteractiveTransition(_ percentComplete: CGFloat) {}
    func finishInteractiveTransition() {}
    func cancelInteractiveTransition() {}
    func pauseInteractiveTransition() {}
    func completeTransition(_ didComplete: Bool) { self.didComplete = didComplete }

    func viewController(forKey key: UITransitionContextViewControllerKey) -> UIViewController? {
        switch key {
        case .from: fromVC
        case .to: toVC
        default: nil
        }
    }

    func view(forKey key: UITransitionContextViewKey) -> UIView? {
        switch key {
        case .from: fromVC.view
        case .to: toVC.view
        default: nil
        }
    }

    func initialFrame(for vc: UIViewController) -> CGRect { containerView.bounds }
    func finalFrame(for vc: UIViewController) -> CGRect { containerView.bounds }
}

private final class AuthorRepairFixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        guard url.host == "www.xiaohongshu.com" else { client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)); return }
        let html = """
        <script>window.__INITIAL_STATE__={"note":{"noteId":"6a3d3338000000000603375d",
        "title":"DeepSeek 寻找闪亮发光的你","user":{"nickName":"DeepSeek","userId":"66821202000000001b01a005"},
        "imageList":[{"url":"https://example.com/new-media.jpg"}]}};</script>
        """
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(html.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

private final class MetadataRepairFixtureProtocol: URLProtocol, @unchecked Sendable {
    enum Action: @unchecked Sendable {
        case immediate(Result<(Int, String), Error>)
        case delayed(seconds: TimeInterval, response: Result<(Int, String), Error>)
    }

    private static let lock = NSLock()
    private static var handlers: [String: @Sendable (URLRequest) -> Action] = [:]
    private var workItem: DispatchWorkItem?
    private var stopped = false

    static func register(noteID: String, handler: @escaping @Sendable (URLRequest) -> Action) {
        lock.lock()
        handlers[noteID] = handler
        lock.unlock()
    }

    static func unregister(noteID: String) {
        lock.lock()
        handlers.removeValue(forKey: noteID)
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let urlString = url.absoluteString
        Self.lock.lock()
        let handler = Self.handlers.first(where: { urlString.contains($0.key) })?.value
        Self.lock.unlock()
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        switch handler(request) {
        case .immediate(let result):
            deliver(result, for: url)
        case .delayed(let seconds, let result):
            let item = DispatchWorkItem { [weak self] in
                guard let self, !self.stopped else { return }
                self.deliver(result, for: url)
            }
            workItem = item
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: item)
        }
    }

    private func deliver(_ result: Result<(Int, String), Error>, for url: URL) {
        switch result {
        case .success(let (status, html)):
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(html.utf8))
            client?.urlProtocolDidFinishLoading(self)
        case .failure(let error):
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        stopped = true
        workItem?.cancel()
        workItem = nil
    }
}

struct UXPolishAndDeepLinkTests {
    @Test func authorAppURLBuildsDeepLinkAndPreservesXsecTokens() throws {
        let profileURL = try #require(URL(
            string: "https://www.xiaohongshu.com/user/profile/5f1234abcd5678ef90123456?xsec_token=AB123%3D&xsec_source=pc_note&ignored=1"
        ))
        let appURL = try #require(XHSAppLink.authorAppURL(userID: "5f1234abcd5678ef90123456", profileURL: profileURL))
        let components = try #require(URLComponents(url: appURL, resolvingAgainstBaseURL: false))
        #expect(components.scheme == "xhsdiscover")
        #expect(components.host == "user")
        #expect(components.path == "/5f1234abcd5678ef90123456")
        let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(query["xsec_token"] == "AB123=")
        #expect(query["xsec_source"] == "pc_note")
        #expect(query["ignored"] == nil)
    }

    @Test func authorAppURLExtractsUserIDFromProfileURLWhenUserIDMissing() throws {
        let profileURL = try #require(URL(string: "https://www.xiaohongshu.com/user/profile/author-fixture-1"))
        let appURL = try #require(XHSAppLink.authorAppURL(userID: nil, profileURL: profileURL))
        #expect(appURL.absoluteString == "xhsdiscover://user/author-fixture-1")
        #expect(XHSAppLink.authorAppURL(userID: "  ", profileURL: nil) == nil)
        #expect(XHSAppLink.authorAppURL(userID: "bad/id", profileURL: nil) == nil)
        #expect(XHSAppLink.canonicalAuthorWebURL(userID: "author-fixture-1", profileURL: nil)?.absoluteString
            == "https://www.xiaohongshu.com/user/profile/author-fixture-1")
    }

    @Test func noteAppURLConvertsExploreAndProfileNoteURLsWhileKeepingUniversalLinks() throws {
        let explore = try #require(URL(
            string: "https://www.xiaohongshu.com/explore/66821202000000001b01a005?xsec_token=tok123&xsec_source=pc_feed"
        ))
        let exploreDeep = try #require(XHSAppLink.noteAppURL(noteID: nil, sourceURL: explore))
        #expect(exploreDeep.scheme == "xhsdiscover")
        #expect(exploreDeep.host == "item")
        #expect(exploreDeep.path == "/66821202000000001b01a005")
        let query = URLComponents(url: exploreDeep, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(query.contains(where: { $0.name == "xsec_token" && $0.value == "tok123" }))
        #expect(query.contains(where: { $0.name == "xsec_source" && $0.value == "pc_feed" }))

        let profileNote = try #require(URL(
            string: "https://www.xiaohongshu.com/user/profile/5f1234abcd/66821202000000001b01a005"
        ))
        #expect(XHSAppLink.noteAppURL(noteID: nil, sourceURL: profileNote)?.absoluteString
            == "xhsdiscover://item/66821202000000001b01a005")

        let discovery = try #require(URL(string: "https://www.xiaohongshu.com/discovery/item/66821202000000001b01a005"))
        #expect(XHSAppLink.noteAppURL(noteID: "66821202000000001b01a005", sourceURL: discovery) == nil)

        let shortLink = try #require(URL(string: "http://xhslink.com/n/7abcDEF123"))
        #expect(XHSAppLink.noteAppURL(noteID: "66821202000000001b01a005", sourceURL: shortLink) == nil)

        let cnShortLink = try #require(URL(string: "https://xhslink.cn/n/7abcDEF123"))
        #expect(XHSAppLink.noteAppURL(noteID: "66821202000000001b01a005", sourceURL: cnShortLink) == nil)
        let cnSubdomainShortLink = try #require(URL(string: "https://m.xhslink.cn/a/xyz987"))
        #expect(XHSAppLink.noteAppURL(noteID: "66821202000000001b01a005", sourceURL: cnSubdomainShortLink) == nil)
    }

    @Test @MainActor func appLinkOpenFallsBackToWebOnlyWhenDeepLinkFails() async throws {
        let appURL = try #require(URL(string: "xhsdiscover://user/u123"))
        let webURL = try #require(URL(string: "https://www.xiaohongshu.com/user/profile/u123"))

        var openedOnSuccess: [URL] = []
        XHSAppLink.open(appURL: appURL, fallback: webURL) { url, completion in
            openedOnSuccess.append(url)
            completion(true)
        }
        try await Task.sleep(for: .milliseconds(20))
        #expect(openedOnSuccess == [appURL])

        var openedOnFailure: [URL] = []
        XHSAppLink.open(appURL: appURL, fallback: webURL) { url, completion in
            openedOnFailure.append(url)
            completion(url != appURL)
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(openedOnFailure == [appURL, webURL])

        var openedDirectWeb: [URL] = []
        XHSAppLink.open(appURL: nil, fallback: webURL) { url, completion in
            openedDirectWeb.append(url)
            completion(true)
        }
        #expect(openedDirectWeb == [webURL])
    }

    @Test func taskFocusDefaultsToNonZoomForOffscreenNavigation() {
        let id = UUID()
        let offscreen = TaskFocus(id: id)
        #expect(!offscreen.animatedFromCard)
        let cardTap = TaskFocus(id: id, animatedFromCard: true)
        #expect(cardTap.animatedFromCard)
    }

    @Test @MainActor func mediaLibraryModelInitializesAuthorizationSynchronouslyWithoutPrompting() async {
        let authorizedModel = MediaLibraryModel(authorizationStatusProvider: { .authorized })
        #expect(authorizedModel.authorized)
        #expect(!authorizedModel.hasLoaded)

        let limitedModel = MediaLibraryModel(authorizationStatusProvider: { .limited })
        #expect(limitedModel.authorized)
        #expect(!limitedModel.hasLoaded)

        let undeterminedModel = MediaLibraryModel(authorizationStatusProvider: { .notDetermined })
        #expect(!undeterminedModel.authorized)
        #expect(!undeterminedModel.hasLoaded)

        let deniedModel = MediaLibraryModel(authorizationStatusProvider: { .denied })
        #expect(!deniedModel.authorized)
        #expect(!deniedModel.hasLoaded)

        let coordinator = DownloadCoordinator(settings: AppSettings())
        await undeterminedModel.prewarmIfAuthorized(coordinator: coordinator)
        #expect(!undeterminedModel.authorized)
        #expect(!undeterminedModel.hasLoaded)
        #expect(undeterminedModel.assets.isEmpty)
    }

    @Test func mediaThumbnailSizingKeepsPortraitNotesRetinaSharpAndCapsLongEdges() {
        // Standard Xiaohongshu 3:4, 9:16 & 1:1 assets target 768px width (~1.3x
        // supersampled on 2-column @3x feed cards) while preserving aspect ratio.
        #expect(MediaThumbnailSizing.targetSize(pixelWidth: 1080, pixelHeight: 1440) == CGSize(width: 768, height: 1024))
        #expect(MediaThumbnailSizing.targetSize(pixelWidth: 1080, pixelHeight: 1920) == CGSize(width: 768, height: 1365))
        #expect(MediaThumbnailSizing.targetSize(pixelWidth: 1080, pixelHeight: 1080) == CGSize(width: 768, height: 768))

        // Large 12MP portrait camera photos scale down to 768x1024 for RAM safety.
        #expect(MediaThumbnailSizing.targetSize(pixelWidth: 3024, pixelHeight: 4032) == CGSize(width: 768, height: 1024))

        // Ultra-tall 1:3 comics cap the long edge at 2160 while preserving portrait aspect.
        #expect(MediaThumbnailSizing.targetSize(pixelWidth: 1080, pixelHeight: 3240) == CGSize(width: 720, height: 2160))

        // Wide 16:9 landscape keeps at least 960px height.
        let landscape = MediaThumbnailSizing.targetSize(pixelWidth: 1920, pixelHeight: 1080)
        #expect(landscape.height == 960)
        #expect(landscape.width == 1707)

        // Small assets never upscale past their native dimensions.
        #expect(MediaThumbnailSizing.targetSize(pixelWidth: 400, pixelHeight: 500) == CGSize(width: 400, height: 500))
    }

    @Test func diskThumbnailCacheRoundTripsAndRemovesEntries() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DiskThumbTests-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = MediaDiskThumbnailCache(directory: dir, maxBytes: 1024 * 1024)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let sample = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 400), format: format).image { ctx in
            UIColor.systemPink.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 300, height: 400))
        }

        await cache.store(sample, for: "asset-1")
        let loaded = try #require(await cache.image(for: "asset-1"))
        #expect(loaded.cgImage?.width == 300)
        #expect(loaded.cgImage?.height == 400)

        await cache.remove(identifiers: ["asset-1"])
        #expect(await cache.image(for: "asset-1") == nil)
    }

    @Test func diskThumbnailCachePreservesExifOrientationAndSkipsHDR() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DiskThumbExifTests-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = MediaDiskThumbnailCache(directory: dir, maxBytes: 2 * 1024 * 1024)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let rawLandscape = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 300), format: format).image { ctx in
            UIColor.systemRed.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 150))
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 150, width: 400, height: 150))
        }
        let rawCG = try #require(rawLandscape.cgImage)

        // 1. Storing a 90°-rotated (.right) UIImage normalizes to upright .up portrait (300x400).
        let rotatedRight = UIImage(cgImage: rawCG, scale: 1, orientation: .right)
        #expect(rotatedRight.size == CGSize(width: 300, height: 400))
        await cache.store(rotatedRight, for: "rotated-right")
        let loadedRight = try #require(await cache.image(for: "rotated-right"))
        #expect(loadedRight.imageOrientation == .up)
        #expect(loadedRight.size == CGSize(width: 300, height: 400))
        #expect(loadedRight.cgImage?.width == 300)
        #expect(loadedRight.cgImage?.height == 400)

        // 2. Reading a legacy JPEG already on disk with EXIF Orientation=6 (.right) also decodes upright (300x400).
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let legacyURL = cache.fileURL(for: "legacy-exif-6")
        let destination = try #require(CGImageDestinationCreateWithURL(legacyURL as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, rawCG, [
            kCGImagePropertyOrientation: CGImagePropertyOrientation.right.rawValue
        ] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        let loadedLegacy = try #require(await cache.image(for: "legacy-exif-6"))
        #expect(loadedLegacy.size == CGSize(width: 300, height: 400))
        #expect(loadedLegacy.cgImage?.width == 300)
        #expect(loadedLegacy.cgImage?.height == 400)

        // 3. Explicit HDR / Gain-Map assets are never flattened to SDR JPEG on disk.
        await cache.store(rawLandscape, for: "hdr-gainmap", isHDR: true)
        #expect(await cache.image(for: "hdr-gainmap") == nil)
    }

    @Test func taskNotesPreserveFilesOnlyMediaRecords() throws {
        var first = MediaAssetRecord(localIdentifier: "", fileName: "1.heic", isVideo: false, pixelWidth: 800, pixelHeight: 1000)
        first.filesPaths = ["/tmp/archive/1.heic"]
        var second = MediaAssetRecord(localIdentifier: "", fileName: "2.heic", isVideo: false, pixelWidth: 900, pixelHeight: 1200)
        second.isLive = true
        second.filesPaths = ["/tmp/archive/2.heic", "/tmp/archive/2.mov"]
        var duplicateFirst = MediaAssetRecord(localIdentifier: "", fileName: "1-dup.heic", isVideo: false)
        duplicateFirst.filesPaths = ["/tmp/archive/1.heic"]

        var task = DownloadTaskRecord(
            sourceText: "https://www.xiaohongshu.com/explore/files-only-1",
            normalizedURL: "https://www.xiaohongshu.com/explore/files-only-1",
            title: "纯文件保存",
            noteText: "文案内容",
            status: .completed
        )
        task.mediaAssets = [first, second, duplicateFirst]

        let notes = NoteLibrary.notes(tasks: [task], media: [])
        #expect(notes.count == 1)
        let note = try #require(notes.first)
        #expect(!note.isTextOnly)
        #expect(note.identifiers == ["file:/tmp/archive/1.heic", "file:/tmp/archive/2.heic\n/tmp/archive/2.mov"])
        #expect(note.media[0].width == 800 && note.media[0].height == 1000)
        #expect(note.media[1].isLive == true && note.media[1].width == 900 && note.media[1].height == 1200)
    }

    @Test func libraryNoteMatchesTextOnlyFilter() {
        let textNote = LibraryNote(
            id: "text-1", title: "纯文案笔记", body: "没有图片的正文", author: "作者A",
            avatarURL: nil, publishTime: nil, topics: ["随笔"], sourceURL: nil, date: .now, media: []
        )
        let imageNote = LibraryNote(
            id: "img-1", title: "图文笔记", body: "带图正文", author: "作者B",
            avatarURL: nil, publishTime: nil, topics: [], sourceURL: nil, date: .now,
            media: [LibraryMedia(id: "p1")]
        )
        let videoNote = LibraryNote(
            id: "vid-1", title: "视频笔记", body: "带视频正文", author: "作者C",
            avatarURL: nil, publishTime: nil, topics: [], sourceURL: nil, date: .now,
            media: [LibraryMedia(id: "v1", isVideo: true)]
        )

        #expect(textNote.matches(query: "", filter: 4))
        #expect(textNote.matches(query: "随笔", filter: 4))
        #expect(textNote.matches(query: "自定义备注", filter: 4, remark: "自定义备注"))
        #expect(!textNote.matches(query: "不存在", filter: 4))
        #expect(textNote.matches(query: "", filter: 0))
        #expect(textNote.matches(query: "", filter: 1))
        #expect(!textNote.matches(query: "", filter: 2))
        #expect(!textNote.matches(query: "", filter: 3))

        #expect(!imageNote.matches(query: "", filter: 4))
        #expect(imageNote.matches(query: "", filter: 1))
        #expect(!videoNote.matches(query: "", filter: 4))
        #expect(videoNote.matches(query: "", filter: 2))
    }

    @Test @MainActor func heroReturnPolicyBlocksControlsAndValidatesMediaSourceFrame() {
        // P1-1: UIControl and descendants (such as video timeline sliders) block drags in both directions.
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let scroll = UIScrollView(frame: container.bounds)
        let slider = UISlider(frame: CGRect(x: 20, y: 200, width: 300, height: 40))
        let sliderKnob = UIView(frame: CGRect(x: 10, y: 5, width: 24, height: 24))
        let button = UIButton(type: .system)
        let plainImage = UIImageView(frame: CGRect(x: 0, y: 0, width: 390, height: 390))
        slider.addSubview(sliderKnob)
        scroll.addSubview(slider)
        scroll.addSubview(button)
        scroll.addSubview(plainImage)
        container.addSubview(scroll)

        #expect(NoteHeroReturnPolicy.shouldBlockDrag(for: slider))
        #expect(NoteHeroReturnPolicy.shouldBlockDrag(for: sliderKnob))
        #expect(NoteHeroReturnPolicy.shouldBlockDrag(for: button))
        #expect(!NoteHeroReturnPolicy.shouldBlockDrag(for: plainImage))
        #expect(!NoteHeroReturnPolicy.shouldBlockDrag(for: scroll))
        #expect(!NoteHeroReturnPolicy.shouldBlockDrag(for: nil))

        // P2-3: card == false MediaViewer dismiss rejects off-screen TabView pages and fits inside viewport.
        let viewport = CGRect(x: 0, y: 112, width: 402, height: 320)
        let scrollBounds = CGRect(x: 0, y: 112, width: 402, height: 668)
        let fallback = CGRect(x: 0, y: 200, width: 402, height: 536)
        let imageSize = CGSize(width: 1200, height: 1600)

        let offscreenPage = CGRect(x: 453, y: 112, width: 240, height: 320)
        let resolvedOffscreen = NoteHeroFrameResolver.resolveMediaSourceImageFrame(
            measuredImage: offscreenPage, viewport: viewport, scrollBounds: scrollBounds,
            imageSize: imageSize, fallback: fallback
        )
        #expect(abs(resolvedOffscreen.minX - 81) < 0.01)
        #expect(abs(resolvedOffscreen.minY - 112) < 0.01)
        #expect(abs(resolvedOffscreen.width - 240) < 0.01)
        #expect(abs(resolvedOffscreen.height - 320) < 0.01)

        // Touching-edge frame at x == viewport.maxX is also rejected as off-screen.
        let touchingEdge = CGRect(x: 402, y: 112, width: 240, height: 320)
        let resolvedTouching = NoteHeroFrameResolver.resolveMediaSourceImageFrame(
            measuredImage: touchingEdge, viewport: viewport, scrollBounds: scrollBounds,
            imageSize: imageSize, fallback: fallback
        )
        #expect(abs(resolvedTouching.minX - 81) < 0.01)

        // On-screen image frame intersecting viewport is preserved verbatim.
        let onscreenFrame = CGRect(x: 81, y: 112, width: 240, height: 320)
        #expect(NoteHeroFrameResolver.resolveMediaSourceImageFrame(
            measuredImage: onscreenFrame, viewport: viewport, scrollBounds: scrollBounds,
            imageSize: imageSize, fallback: fallback
        ) == onscreenFrame)

        // Viewport scrolled completely off-screen falls back instead of flying off-screen.
        let scrolledOffViewport = CGRect(x: 0, y: -400, width: 402, height: 320)
        #expect(NoteHeroFrameResolver.resolveMediaSourceImageFrame(
            measuredImage: CGRect(x: 81, y: -400, width: 240, height: 320),
            viewport: scrolledOffViewport, scrollBounds: scrollBounds,
            imageSize: imageSize, fallback: fallback
        ) == fallback)
    }

    @Test @MainActor func heroSceneHandlesInterruptReturnReduceMotionMissingSourceOpenAndTeardown() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        let rootVC = UIViewController()
        window.rootViewController = rootVC
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()

        let container = UIView(frame: window.bounds)
        window.addSubview(container)
        defer { container.removeFromSuperview() }
        let readerVC = UIViewController()
        readerVC.view.frame = container.bounds
        container.addSubview(readerVC.view)

        // P1-2: Text-only note (no movingImage) caught via interruptReturn computes frame from stageLayer
        // instead of teleporting back to full screen.
        let textSource = NoteHeroGeometry()
        textSource.selectedID = "text-note"
        textSource.register(CGRect(x: 8, y: 180, width: 188, height: 220), role: "card", id: "text-note")
        textSource.register(CGRect(x: 0, y: 0, width: 402, height: 874), role: "scroll", id: "feed")
        let textDest = NoteHeroGeometry()
        textDest.selectedID = "text-note"
        textDest.image = nil
        let textContext = HeroMockTransitionContext(containerView: container, fromVC: readerVC, toVC: rootVC)
        let textScene = try #require(NoteHeroScene(
            context: textContext, opening: false, card: true,
            source: textSource, destination: textDest, reduceMotion: false
        ))
        let anchor = CGPoint(x: 201, y: 437)
        textScene.follow(translation: CGPoint(x: 110, y: 35), anchor: anchor, edge: true)
        let resumed = textScene.interruptReturn(anchor: anchor, edge: true)
        #expect(abs(resumed.x - 110) < 1.0)
        #expect(abs(resumed.y - 35) < 1.0)
        textScene.complete(false)

        // P1-3: Reduce Motion open & dismiss crossfade cleanly without concealing the live source card.
        let rmSource = NoteHeroGeometry()
        rmSource.selectedID = "rm-note"
        rmSource.register(CGRect(x: 8, y: 180, width: 188, height: 220), role: "card", id: "rm-note")
        rmSource.register(CGRect(x: 8, y: 180, width: 188, height: 150), role: "image", id: "rm-note")
        rmSource.register(CGRect(x: 0, y: 0, width: 402, height: 874), role: "scroll", id: "feed")
        let rmDest = NoteHeroGeometry()
        rmDest.selectedID = "rm-note"
        rmDest.image = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 160)).image { _ in }
        rmDest.register(CGRect(x: 0, y: 112, width: 402, height: 320), role: "image", id: "rm-note")
        rmDest.register(CGRect(x: 0, y: 112, width: 402, height: 320), role: "viewport", id: "rm-note")

        let openReaderVC = UIViewController()
        let rmOpenContext = HeroMockTransitionContext(containerView: container, fromVC: rootVC, toVC: openReaderVC)
        let rmOpenScene = try #require(NoteHeroScene(
            context: rmOpenContext, opening: true, card: true,
            source: rmSource, destination: rmDest, reduceMotion: true
        ))
        #expect(rmSource.concealedCardID == nil)
        #expect(rmOpenScene.transitionRoot.alpha == 0)
        var rmOpenSettled = false
        rmOpenScene.settle(expanded: true) { rmOpenSettled = true }
        for _ in 0..<30 where !rmOpenSettled { try await Task.sleep(for: .milliseconds(20)) }
        #expect(rmOpenSettled)
        #expect(rmOpenScene.transitionRoot.alpha == 1)
        rmOpenScene.complete(true)

        let rmDismissContext = HeroMockTransitionContext(containerView: container, fromVC: openReaderVC, toVC: rootVC)
        let rmDismissScene = try #require(NoteHeroScene(
            context: rmDismissContext, opening: false, card: true,
            source: rmSource, destination: rmDest, reduceMotion: true
        ))
        #expect(rmSource.concealedCardID == nil)
        #expect(rmDismissScene.transitionRoot.alpha == 1)
        var rmDismissSettled = false
        rmDismissScene.settle(expanded: false) { rmDismissSettled = true }
        for _ in 0..<30 where !rmDismissSettled { try await Task.sleep(for: .milliseconds(20)) }
        #expect(rmDismissSettled)
        #expect(rmDismissScene.transitionRoot.alpha == 0)
        rmDismissScene.complete(true)

        // P1-4: Opening without a live source card starts at full bounds with alpha=0, scale=0.96
        // and animates smoothly to alpha=1, identity transform.
        let noCardSource = NoteHeroGeometry()
        noCardSource.selectedID = "missing-card"
        noCardSource.pruneCards(keeping: [])
        let noCardDest = NoteHeroGeometry()
        noCardDest.selectedID = "missing-card"
        noCardDest.image = rmDest.image
        let noCardReaderVC = UIViewController()
        let noCardContext = HeroMockTransitionContext(containerView: container, fromVC: rootVC, toVC: noCardReaderVC)
        let noCardScene = try #require(NoteHeroScene(
            context: noCardContext, opening: true, card: true,
            source: noCardSource, destination: noCardDest, reduceMotion: false
        ))
        #expect(noCardScene.cardMask.frame == container.bounds)
        #expect(noCardScene.stage.alpha == 0)
        #expect(abs(noCardScene.stage.transform.a - 0.96) < 0.01)
        var noCardSettled = false
        noCardScene.settle(expanded: true) { noCardSettled = true }
        for _ in 0..<30 where !noCardSettled { try await Task.sleep(for: .milliseconds(20)) }
        #expect(noCardSettled)
        #expect(noCardScene.stage.alpha == 1)
        #expect(noCardScene.stage.transform == .identity)
        noCardScene.complete(true)
        #expect(noCardReaderVC.view.backgroundColor == .systemBackground)

        // Hero mediaWindow must sit beneath `page` (and above `background`) while `page`
        // is transparent during transition so iOS 26+ Liquid Glass controls in `authorBar`
        // sample `movingImage` continuously instead of flashing bright at `complete(_:)`.
        let glassSource = NoteHeroGeometry()
        glassSource.selectedID = "glass-note"
        glassSource.image = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 200)).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
        }
        glassSource.register(CGRect(x: 10, y: 120, width: 180, height: 240), role: "card", id: "glass-note")
        glassSource.register(CGRect(x: 10, y: 120, width: 180, height: 180), role: "image", id: "glass-note")
        glassSource.register(CGRect(x: 0, y: 0, width: 402, height: 874), role: "scroll", id: "feed")
        let glassDest = NoteHeroGeometry()
        glassDest.selectedID = "glass-note"
        glassDest.image = glassSource.image
        glassDest.register(CGRect(x: 0, y: 112, width: 402, height: 402), role: "image", id: "glass-note")
        glassDest.register(CGRect(x: 0, y: 112, width: 402, height: 402), role: "viewport", id: "glass-note")
        glassDest.register(CGRect(x: 0, y: 0, width: 402, height: 112), role: "topBar", id: "glass-note")
        glassDest.register(CGRect(x: 0, y: 0, width: 402, height: 874), role: "scroll", id: "glass-note")
        let glassReaderVC = UIViewController()
        glassReaderVC.view.backgroundColor = .systemBackground
        let glassContext = HeroMockTransitionContext(containerView: container, fromVC: rootVC, toVC: glassReaderVC)
        let glassScene = try #require(NoteHeroScene(
            context: glassContext, opening: true, card: true,
            source: glassSource, destination: glassDest, reduceMotion: false
        ))
        let glassMediaWindow = try #require(glassScene.movingImage.superview)
        let bgIdx = try #require(glassScene.stage.subviews.firstIndex(of: glassScene.background))
        let mediaIdx = try #require(glassScene.stage.subviews.firstIndex(of: glassMediaWindow))
        let pageIdx = try #require(glassScene.stage.subviews.firstIndex(of: glassScene.page))
        #expect(bgIdx < mediaIdx)
        #expect(mediaIdx < pageIdx)
        #expect(glassScene.page.backgroundColor == .clear)
        glassScene.complete(true)
        #expect(glassScene.page.backgroundColor == .systemBackground)

        // P0-1: dismantleUIViewController tears down an active modal host cleanly.
        let teardownWindow = UIWindow(windowScene: scene)
        teardownWindow.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        let presenter = NoteHeroPresenter()
        teardownWindow.rootViewController = presenter
        teardownWindow.isHidden = false
        defer { teardownWindow.isHidden = true }
        teardownWindow.layoutIfNeeded()

        struct TeardownItem: Identifiable, Sendable { let id = "teardown-item" }
        let teardownSource = NoteHeroGeometry()
        teardownSource.selectedID = "teardown-item"
        let teardownDest = NoteHeroGeometry()
        teardownDest.selectedID = "teardown-item"
        let representation = NoteHeroPresentation(
            item: Binding<TeardownItem?>.constant(TeardownItem()),
            card: true,
            source: teardownSource,
            destination: teardownDest
        ) { _, _ in
            Color.clear
        }
        let coordinator = representation.makeCoordinator()
        coordinator.presenter = presenter
        coordinator.update()
        try await Task.sleep(for: .milliseconds(50))
        for _ in 0..<120 {
            if let presented = presenter.presentedViewController, !presented.isBeingPresented {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(presenter.presentedViewController != nil)
        // Verify custom modal presentation locks userInterfaceLevel to `.base`
        // so Dark Mode `.systemBackground` stays `#000000` across transition handoff
        // instead of jumping to elevated `#1C1C1E` at `complete(true)`.
        let presentedHost = try #require(presenter.presentedViewController)
        #expect(presentedHost.traitCollection.userInterfaceLevel == .base)
        let darkTraits = UITraitCollection { traits in
            traits.userInterfaceStyle = .dark
            traits.userInterfaceLevel = presentedHost.traitCollection.userInterfaceLevel
        }
        var bgR: CGFloat = -1, bgG: CGFloat = -1, bgB: CGFloat = -1, bgA: CGFloat = -1
        UIColor.systemBackground.resolvedColor(with: darkTraits).getRed(&bgR, green: &bgG, blue: &bgB, alpha: &bgA)
        #expect(bgR < 0.01 && bgG < 0.01 && bgB < 0.01)

        NoteHeroPresentation.dismantleUIViewController(presenter, coordinator: coordinator)
        for _ in 0..<80 where presenter.presentedViewController != nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(presenter.presentedViewController == nil)
        #expect(teardownSource.concealedCardID == nil)
    }

    @Test func taskDetailHeroBridgeSelectsVisibleImageStateDeterministically() {
        let ordered = ["img-1", "img-2", "img-3", "img-4", "img-5"]

        // Default on Files tab with cover visible -> bridges cover.
        #expect(
            TaskDetailHeroBridge.select(
                isFilesSection: true,
                orderedMediaIDs: ordered,
                visibleMediaIDs: ["img-1", "img-2", "img-3"],
                lastInteractedMediaID: nil
            ) == .init(mediaID: "img-1", animatedFromTile: true)
        )

        // Recently inspected visible tile takes priority.
        #expect(
            TaskDetailHeroBridge.select(
                isFilesSection: true,
                orderedMediaIDs: ordered,
                visibleMediaIDs: ["img-1", "img-2", "img-3"],
                lastInteractedMediaID: "img-3"
            ) == .init(mediaID: "img-3", animatedFromTile: true)
        )

        // Scrolled deep so cover and last-interacted are off-screen -> topmost visible tile.
        #expect(
            TaskDetailHeroBridge.select(
                isFilesSection: true,
                orderedMediaIDs: ordered,
                visibleMediaIDs: ["img-4", "img-5"],
                lastInteractedMediaID: "img-1"
            ) == .init(mediaID: "img-4", animatedFromTile: true)
        )

        // Non-Files tab (Caption / Resources) -> opens cover without off-tab tile zoom.
        #expect(
            TaskDetailHeroBridge.select(
                isFilesSection: false,
                orderedMediaIDs: ordered,
                visibleMediaIDs: ["img-1", "img-2"],
                lastInteractedMediaID: "img-2"
            ) == .init(mediaID: "img-1", animatedFromTile: false)
        )

        // Files tab with all tiles scrolled off-screen -> opens cover cleanly without off-screen flight.
        #expect(
            TaskDetailHeroBridge.select(
                isFilesSection: true,
                orderedMediaIDs: ordered,
                visibleMediaIDs: [],
                lastInteractedMediaID: "img-1"
            ) == .init(mediaID: "img-1", animatedFromTile: false)
        )

        // Text-only note -> nil mediaID.
        #expect(
            TaskDetailHeroBridge.select(
                isFilesSection: true,
                orderedMediaIDs: [],
                visibleMediaIDs: [],
                lastInteractedMediaID: nil
            ) == .init(mediaID: nil, animatedFromTile: false)
        )
    }

    @Test @MainActor func predictedCoverIdentifiersHonorSortOrderAndHiddenMedia() {
        let older = StoredNote(
            id: "note-old",
            noteID: "old",
            canonicalURL: "https://www.xiaohongshu.com/explore/old",
            title: "Older",
            body: "",
            metadata: NoteMetadata(publishedAt: Date(timeIntervalSince1970: 5000)),
            createdAt: Date(timeIntervalSince1970: 1000),
            mediaAssets: [
                MediaAssetRecord(localIdentifier: "hidden-id", fileName: "a.jpg", isVideo: false),
                MediaAssetRecord(localIdentifier: "old-cover", fileName: "b.jpg", isVideo: false)
            ]
        )
        var fileRecord = MediaAssetRecord(localIdentifier: "", fileName: "c.jpg", isVideo: false)
        fileRecord.filesPaths = ["/archive/c.jpg"]
        let newer = StoredNote(
            id: "note-new",
            noteID: "new",
            canonicalURL: "https://www.xiaohongshu.com/explore/new",
            title: "Newer",
            body: "",
            metadata: NoteMetadata(publishedAt: Date(timeIntervalSince1970: 1500)),
            createdAt: Date(timeIntervalSince1970: 2000),
            mediaAssets: [fileRecord]
        )
        let newestOrder = MediaLibraryModel.predictedCoverIdentifiers(
            notes: [older, newer],
            hiddenMediaIDs: ["hidden-id"],
            sortOrder: .savedNewest,
            limit: 10
        )
        #expect(newestOrder == ["file:/archive/c.jpg", "old-cover"])

        let publishedOrder = MediaLibraryModel.predictedCoverIdentifiers(
            notes: [older, newer],
            hiddenMediaIDs: ["hidden-id"],
            sortOrder: .publishedNewest,
            limit: 10
        )
        #expect(publishedOrder == ["old-cover", "file:/archive/c.jpg"])
    }

    @Test @MainActor func noteReaderViewIsTransparentOverHeroMediaWindowDuringTransition() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.overrideUserInterfaceStyle = .dark
        let rootVC = UIViewController()
        rootVC.view.backgroundColor = .systemBackground
        window.rootViewController = rootVC
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()

        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("hero-white-\(UUID().uuidString).png")
        let whiteImage = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 400)).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 400))
        }
        let pngData = try #require(whiteImage.pngData())
        try pngData.write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let mediaID = "file:\(tempFile.path)"
        let note = LibraryNote(
            id: "hero-glass-note",
            title: "Glass Continuity",
            body: "Caption body",
            author: "Author",
            avatarURL: nil,
            publishTime: "26-11-17",
            topics: [],
            sourceURL: URL(string: "https://www.xiaohongshu.com/explore/123"),
            date: Date(),
            media: [LibraryMedia(id: mediaID, width: 400, height: 400)]
        )
        let suiteName = "xhs-hero-glass-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("hero-glass-store-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: storeURL) }
        let coordinator = DownloadCoordinator(
            settings: AppSettings(defaults: defaults),
            store: DownloadTaskStore(fileURL: storeURL)
        )
        let source = NoteHeroGeometry()
        source.selectedID = note.id
        source.image = whiteImage
        source.coverRatio = 1
        source.register(CGRect(x: 10, y: 120, width: 180, height: 240), role: "card", id: note.id)
        source.register(CGRect(x: 10, y: 120, width: 180, height: 180), role: "image", id: note.id)
        source.register(CGRect(x: 0, y: 0, width: 402, height: 874), role: "scroll", id: "feed")

        let destination = NoteHeroGeometry()
        destination.selectedID = note.id
        destination.image = whiteImage

        struct ReaderHostWrapper: View {
            let note: LibraryNote
            let image: UIImage
            let coordinator: DownloadCoordinator
            let heroGeometry: NoteHeroGeometry
            @Namespace var ns
            var body: some View {
                NoteReaderView(
                    note: note,
                    initialImage: image,
                    coordinator: coordinator,
                    namespace: ns,
                    heroGeometry: heroGeometry,
                    onClose: {},
                    onDelete: { _ in },
                    onCopy: { _ in },
                    onTopic: { _ in }
                )
            }
        }

        let readerVC = UIHostingController(rootView: ReaderHostWrapper(
            note: note, image: whiteImage, coordinator: coordinator, heroGeometry: destination
        ))
        readerVC.overrideUserInterfaceStyle = .dark
        readerVC.view.backgroundColor = .systemBackground

        let container = UIView(frame: window.bounds)
        container.overrideUserInterfaceStyle = .dark
        rootVC.view.addSubview(container)
        let context = HeroMockTransitionContext(containerView: container, fromVC: rootVC, toVC: readerVC)
        let heroScene = try #require(NoteHeroScene(
            context: context, opening: true, card: true,
            source: source, destination: destination, reduceMotion: false
        ))
        // Let SwiftUI & PhotosMediaController mount, then place at expanded endpoint
        // BEFORE `complete(true)` while real `imageView` is still concealed (`alpha == 0`).
        heroScene.setEndpoint(expanded: true)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        heroScene.setEndpoint(expanded: true)
        window.layoutIfNeeded()

        func sampleRGB(in image: UIImage, point: CGPoint) -> (r: Int, g: Int, b: Int) {
            guard let cg = image.cgImage else { return (0, 0, 0) }
            let sx = Int(round(point.x * image.scale))
            let sy = Int(round(point.y * image.scale))
            let px = max(0, min(cg.width - 1, sx))
            let py = max(0, min(cg.height - 1, sy))
            var pixel = [UInt8](repeating: 0, count: 4)
            let ctx = CGContext(
                data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
            ctx?.draw(cg, in: CGRect(x: -px, y: -(cg.height - 1 - py), width: cg.width, height: cg.height))
            return (Int(pixel[0]), Int(pixel[1]), Int(pixel[2]))
        }

        let beforeImage = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        // Center of the photo area MUST show the white `movingImage` from `mediaWindow`
        // through the transparent `NoteReaderView` (`TabView` + `ScrollView` + `PhotosMediaView`).
        let photoCenter = CGPoint(x: heroScene.to.midX, y: heroScene.to.midY)
        let beforePhoto = sampleRGB(in: beforeImage, point: photoCenter)
        #expect(beforePhoto.r > 240 && beforePhoto.g > 240 && beforePhoto.b > 240,
                "Expected movingImage to shine through transparent NoteReaderView during transition, got \(beforePhoto)")

        heroScene.complete(true)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        let afterImage = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let afterPhoto = sampleRGB(in: afterImage, point: photoCenter)
        #expect(afterPhoto.r > 240 && afterPhoto.g > 240 && afterPhoto.b > 240)
        #expect(readerVC.view.backgroundColor == .systemBackground)

        // Verify Dark Mode background above/below the photo stays identical (`#000000`)
        // across `complete(true)` with zero `.base -> .elevated` (`#000000 -> #1C1C1E`) shift.
        let statusBGPoint = CGPoint(x: 50, y: 20)
        let beforeBG = sampleRGB(in: beforeImage, point: statusBGPoint)
        let afterBG = sampleRGB(in: afterImage, point: statusBGPoint)
        #expect(beforeBG.r == afterBG.r && beforeBG.g == afterBG.g && beforeBG.b == afterBG.b,
                "Background shifted across complete(true): before=\(beforeBG) after=\(afterBG)")
    }
}
