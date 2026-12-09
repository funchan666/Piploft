import AVKit
import QuickLook
import SwiftUI

enum PreviewCache {
    static func root(_ scope: String) -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let previous = caches.appendingPathComponent("PiploftPreviews", isDirectory: true).appendingPathComponent(scope, isDirectory: true)
        if FileManager.default.fileExists(atPath: previous.path) { return previous }
        return caches.appendingPathComponent("BillowPreviews", isDirectory: true).appendingPathComponent(scope, isDirectory: true)
    }
    static func size(scope: String) -> Int64 {
        let files =
            (try? FileManager.default.contentsOfDirectory(at: root(scope), includingPropertiesForKeys: [.fileSizeKey]))
            ?? []
        return files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }
    static func clear(scope: String) throws {
        if FileManager.default.fileExists(atPath: root(scope).path) {
            try FileManager.default.removeItem(at: root(scope))
        }
    }
    static func fetch(_ url: URL, name: String, scope: String) async throws -> URL {
        if url.isFileURL { return url }
        let (temp, response) = try await URLSession.shared.download(from: url)
        defer { try? FileManager.default.removeItem(at: temp) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url?.scheme == "https" else {
            throw Issue("This file could not be opened.")
        }
        try Task.checkCancellation()
        let root = Self.root(scope)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let ext = (name as NSString).pathExtension
        let path = root.appendingPathComponent(UUID().uuidString).appendingPathExtension(
            ext.isEmpty ? url.pathExtension : ext)
        try FileManager.default.moveItem(at: temp, to: path)
        return path
    }
}

@MainActor
final class Playback: ObservableObject {
    let player: AVPlayer
    @Published var ready = false
    @Published var toolsVisible = true
    @Published var problem: String?
    private let route: MediaRoute, drive: Drive
    private var time: Any?, status: NSKeyValueObservation?, transport: NSKeyValueObservation?, end: NSObjectProtocol?
    private var hide: Task<Void, Never>?
    private var resumeTask: Task<Void, Never>?
    private var didSeek = false, started = false, sought = false
    private var endedAt: Double?
    private var unrestoredPosition: Double?
    init(route: MediaRoute, drive: Drive) {
        self.route = route
        self.drive = drive
        player = AVPlayer(url: route.url)
    }
    func start() {
        guard !started else { return }
        started = true
        problem = nil
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            problem = error.localizedDescription
            return
        }
        guard let item = player.currentItem else { return }
        status = item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in self?.itemChanged() }
        }
        transport = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.started else { return }
                self.ready =
                    self.player.currentItem?.status == .readyToPlay
                    && self.player.timeControlStatus != .waitingToPlayAtSpecifiedRate
                if self.player.timeControlStatus == .playing {
                    self.scheduleHide()
                } else {
                    self.hide?.cancel()
                    self.toolsVisible = true
                    self.checkpoint()
                }
            }
        }
        time = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 4, preferredTimescale: 600), queue: .main) {
            [weak self] _ in
            Task { @MainActor in self?.checkpoint() }
        }
        end = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main)
        { [weak self] _ in
            Task { @MainActor in
                guard let self, self.started else { return }
                self.endedAt = self.player.currentTime().seconds
                self.checkpoint()
                if UserDefaults.standard.bool(forKey: "billow.loop") {
                    await self.player.seek(to: .zero)
                    if self.started { self.player.play() }
                } else {
                    self.toolsVisible = true
                }
            }
        }
    }
    private func itemChanged() {
        guard let item = player.currentItem, started else { return }
        if item.status == .failed {
            problem = item.error?.localizedDescription ?? L("This video could not be played.")
            toolsVisible = true
            return
        }
        guard item.status == .readyToPlay, !sought else { return }
        sought = true
        let saved = drive.index.watched.first { $0.id == route.item.id }
        var position = saved?.isFinished == true ? 0 : (saved?.seconds ?? 0)
        let duration = item.duration.seconds
        if duration.isFinite, duration > 0, position >= duration - min(2, duration * 0.05) { position = 0 }
        let preferred = UserDefaults.standard.double(forKey: "billow.rate")
        player.defaultRate = [0.5, 1, 1.25, 1.5, 2].contains(preferred) ? Float(preferred) : 1
        resumeTask = Task {
            if position > 0 || player.currentTime().seconds > 0 {
                let restored = await player.seek(to: CMTime(seconds: position, preferredTimescale: 600),
                                                 toleranceBefore: .zero, toleranceAfter: .zero)
                guard !Task.isCancelled else { return }
                if position > 0, !restored || player.currentTime().seconds + 0.25 < position {
                    unrestoredPosition = position
                }
            }
            guard !Task.isCancelled, started, item.status == .readyToPlay else { return }
            didSeek = true
            ready = true
            player.play()
            checkpoint()
        }
    }
    func toggleTools() {
        toolsVisible.toggle()
        if toolsVisible { scheduleHide() }
    }
    func scheduleHide() {
        hide?.cancel()
        guard !UIAccessibility.isVoiceOverRunning,
            !UIApplication.shared.preferredContentSizeCategory.isAccessibilityCategory
        else {
            toolsVisible = true
            return
        }
        hide = Task {
            do {
                try await Task.sleep(for: .seconds(3))
                if player.timeControlStatus == .playing { toolsVisible = false }
            } catch {}
        }
    }
    func checkpoint() {
        guard started, didSeek else { return }
        let seconds = player.currentTime().seconds
        guard seconds.isFinite else { return }
        if let endedAt, seconds < endedAt - 0.1 { self.endedAt = nil }
        // Some streams can play from the start but cannot seek to the saved position.
        if let unrestoredPosition, endedAt == nil, seconds + 0.25 < unrestoredPosition { return }
        unrestoredPosition = nil
        drive.checkpoint(
            item: route.item, seconds: seconds, duration: player.currentItem?.duration.seconds ?? 0,
            completed: endedAt != nil
        )
    }
    func stop() {
        checkpoint()
        started = false
        resumeTask?.cancel()
        resumeTask = nil
        player.currentItem?.cancelPendingSeeks()
        hide?.cancel()
        player.pause()
        sought = false
        didSeek = false
        endedAt = nil
        unrestoredPosition = nil
        ready = false
        toolsVisible = true
        if let time {
            player.removeTimeObserver(time)
            self.time = nil
        }
        if let end {
            NotificationCenter.default.removeObserver(end)
            self.end = nil
        }
        status = nil
        transport = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
struct MovieController: UIViewControllerRepresentable {
    @ObservedObject var playback: Playback
    let fillsScreen: Bool
    let queueVisible: Bool
    let toolbarHeight: CGFloat
    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.player = playback.player
        vc.allowsPictureInPicturePlayback = true
        vc.canStartPictureInPictureAutomaticallyFromInline = true
        vc.view.backgroundColor = .black
        configure(vc)
        return vc
    }
    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {
        configure(vc)
    }
    private func configure(_ vc: AVPlayerViewController) {
        let gravity: AVLayerVideoGravity = fillsScreen ? .resizeAspectFill : .resizeAspect
        if vc.videoGravity != gravity { vc.videoGravity = gravity }
        let showsControls = playback.ready && !queueVisible
        if vc.showsPlaybackControls != showsControls { vc.showsPlaybackControls = showsControls }
        // Reserve room for the app toolbar in AVKit's controls while the picture fills the view.
        if vc.additionalSafeAreaInsets.top != toolbarHeight { vc.additionalSafeAreaInsets.top = toolbarHeight }
    }
}
struct QuickPreview: UIViewControllerRepresentable {
    let url: URL
    class Source: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(_ url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
    func makeCoordinator() -> Source { Source(url) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let vc = QLPreviewController()
        vc.dataSource = context.coordinator
        return vc
    }
    func updateUIViewController(_ vc: QLPreviewController, context: Context) {}
}
struct MediaScreen: View {
    let route: MediaRoute
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    @State private var local: URL?
    @State private var problem: String?
    @State private var attempt = 0
    var body: some View {
        Group {
            if route.item.kind == .video {
                MovieScreen(route: route, drive: drive)
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        FileBadge(item: route.item)
                        Text(verbatim: route.item.name).font(.headline).lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        TextAction(L("Close")) { desk.media = nil }
                    }.padding(.horizontal, 16).padding(.vertical, 5).protectedBar(atTop: true)
                    Hairline()
                    if let local {
                        QuickPreview(url: local).ignoresSafeArea(.container, edges: .bottom)
                    } else if let problem {
                        Problem(message: problem) { attempt += 1 }.padding(20)
                        Spacer()
                    } else {
                        ProgressMessage(line: L("Opening file…")).padding(.horizontal, 20)
                        Spacer()
                    }
                }.background { Color.paper.ignoresSafeArea(.container) }.task(id: attempt) {
                    problem = nil
                    do {
                        let file = try await PreviewCache.fetch(
                            route.url, name: route.item.name, scope: drive.disk.scope)
                        try drive.api.check()
                        guard QLPreviewController.canPreview(file as NSURL) else {
                            throw Issue("This file format cannot be previewed.")
                        }
                        local = file
                    } catch is CancellationError {} catch { problem = error.localizedDescription }
                }
            }
        }
    }
}
struct MovieScreen: View {
    let route: MediaRoute
    @StateObject private var playback: Playback
    @EnvironmentObject var desk: Desk
    @Environment(\.scenePhase) private var phase
    @State private var queueVisible = false
    @State private var fillsScreen = true
    @State private var toolbarHeight: CGFloat = 44
    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 50

    init(route: MediaRoute, drive: Drive) {
        self.route = route
        _playback = StateObject(wrappedValue: Playback(route: route, drive: drive))
    }
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .top) {
                Color.black.ignoresSafeArea(.container)
                MovieController(playback: playback, fillsScreen: fillsScreen, queueVisible: queueVisible,
                                toolbarHeight: chromeVisible ? toolbarHeight : 0)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea(.container)
                    .simultaneousGesture(TapGesture().onEnded { playback.toggleTools() })
                if chromeVisible {
                    VStack(alignment: .leading, spacing: 0) {
                        toolbar
                        if let problem = playback.problem { Text(verbatim: problem).font(.subheadline).padding(14) }
                        if let issue = desk.notice {
                            HStack(spacing: 12) {
                                Text(verbatim: issue).font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
                                if !desk.showingSaveSuccess {
                                    TextAction(L("Done"), color: .white) { desk.notice = nil }
                                }
                            }.padding(.horizontal, 16)
                        }
                        if queueVisible {
                            Text(verbatim: L("Play queue")).font(.headline).padding(.horizontal, 18).padding(
                                .vertical, 8)
                            ScrollView {
                                LazyVStack(spacing: 0) {
                                    ForEach(route.queue) { row in
                                        Button {
                                            queueVisible = false
                                            if row.id != route.originID { desk.open(row, queue: route.queue) }
                                        } label: {
                                            HStack(spacing: 10) {
                                                Text(verbatim: row.name).font(.subheadline).lineLimit(2)
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                                if row.id == route.originID { Glyph(name: "Play", size: 12) }
                                            }.padding(.horizontal, 18).frame(minHeight: rowHeight)
                                                .background(
                                                    row.id == route.originID ? Color.white.opacity(0.16) : .clear
                                                )
                                                .multilineTextAlignment(.leading).contentShape(Rectangle())
                                        }.buttonStyle(.plain).accessibilityAddTraits(
                                            row.id == route.originID ? .isSelected : [])
                                    }
                                }
                            }.frame(height: min(CGFloat(route.queue.count) * rowHeight, geometry.size.height * 0.42))
                        }
                    }.foregroundStyle(.white)
                        .background { Color.black.opacity(queueVisible ? 0.96 : 0.72).ignoresSafeArea(.container, edges: [.top, .horizontal]) }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(chromeVisible ? .automatic : .hidden)
        .accessibilityAction(.escape) { desk.media = nil }
        .onAppear { playback.start() }.onDisappear { playback.stop() }
            .onChange(of: phase) { _, p in if p != .active { playback.checkpoint() } }
    }

    private var chromeVisible: Bool { playback.toolsVisible || queueVisible || playback.problem != nil || desk.notice != nil }

    private var toolbar: some View {
        HStack(spacing: 6) {
            IconAction(glyph: "Back", label: L("Close"), color: .white) { desk.media = nil }
            Text(verbatim: route.item.name).font(.subheadline.weight(.semibold)).lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            TextAction(L(fillsScreen ? "Fit video" : "Fill screen"), color: .white) {
                fillsScreen.toggle()
                playback.scheduleHide()
            }.layoutPriority(1)
            if route.queue.count > 1 {
                IconAction(glyph: "List", label: L("Play queue"), color: .white) { queueVisible.toggle() }
                    .accessibilityAddTraits(queueVisible ? .isSelected : [])
            }
        }.padding(.horizontal, 8).protectedBar(atTop: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { toolbarHeight = $0 }
    }
}
