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
    @Published var toolsVisible = true
    @Published var problem: String?
    private let route: MediaRoute, drive: Drive
    private var time: Any?, status: NSKeyValueObservation?, transport: NSKeyValueObservation?, end: NSObjectProtocol?
    private var hide: Task<Void, Never>?
    private var resumeTask: Task<Void, Never>?
    private var didSeek = false, started = false, sought = false
    var onFirstPlay: (() -> Void)?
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
                if self.player.timeControlStatus == .playing {
                    self.onFirstPlay?()
                    self.onFirstPlay = nil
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
        guard started else { return }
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
// A directionally constrained gesture leaves native scrubbers, document scrolling and zoom intact.
@MainActor
private final class FileSwipe: NSObject, UIGestureRecognizerDelegate {
    let vertical: Bool
    let move: (Int) -> Void
    weak var excluded: UIView?
    init(vertical: Bool, move: @escaping (Int) -> Void) {
        self.vertical = vertical
        self.move = move
    }
    func install(on view: UIView) {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(finish(_:)))
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = false
        pan.delegate = self
        view.addGestureRecognizer(pan)
    }
    private func component(_ point: CGPoint) -> CGFloat { vertical ? point.y : point.x }
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
        let v = pan.velocity(in: pan.view)
        return abs(component(v)) > 1.8 * abs(vertical ? v.x : v.y)
    }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var node = touch.view
        while let view = node {
            if view === excluded || view is UIControl { return false }
            if let scroll = view as? UIScrollView, scroll.isZooming || scroll.zoomScale > scroll.minimumZoomScale + 0.01 {
                return false
            }
            if view === gestureRecognizer.view { break }
            node = view.superview
        }
        return true
    }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { !vertical }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        // In a video queue a downward page gesture must win over interactive dismissal.
        vertical && otherGestureRecognizer is UIPanGestureRecognizer
    }
    @objc private func finish(_ pan: UIPanGestureRecognizer) {
        guard pan.state == .ended else { return }
        let translation = pan.translation(in: pan.view)
        let distance = component(translation)
        guard abs(distance) >= 65 || (abs(distance) >= 24 && abs(component(pan.velocity(in: pan.view))) > 600),
              abs(distance) > abs(vertical ? translation.x : translation.y) * 1.5 else { return }
        let reverse = !vertical && pan.view?.effectiveUserInterfaceLayoutDirection == .rightToLeft
        move((distance < 0) != reverse ? 1 : -1)
    }
}

struct QuickPreview: UIViewControllerRepresentable {
    let url: URL
    let step: (Int) -> Void
    class Source: NSObject, QLPreviewControllerDataSource {
        let url: URL
        fileprivate var swipe: FileSwipe?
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
        let swipe = FileSwipe(vertical: false, move: step)
        swipe.install(on: vc.view)
        context.coordinator.swipe = swipe
        return vc
    }
    func updateUIViewController(_ vc: QLPreviewController, context: Context) {}
}
struct MediaScreen: View {
    let route: MediaRoute
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    @Environment(\.layoutDirection) private var direction
    @State private var local: URL?
    @State private var problem: String?
    @State private var attempt = 0
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                FileBadge(item: route.item)
                Text(verbatim: route.item.name).font(.headline).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                TextAction(L("Close")) { desk.media = nil }
            }.padding(.horizontal, 16).padding(.vertical, 5).protectedBar(atTop: true)
            .contentShape(Rectangle())
            .simultaneousGesture(DragGesture(minimumDistance: 30).onEnded { gesture in
                let distance = gesture.translation.width
                if abs(distance) > 65 && abs(distance) > abs(gesture.translation.height) * 1.8 {
                    desk.step(route, by: (distance < 0) != (direction == .rightToLeft) ? 1 : -1)
                }
            })
            if route.queue.count > 1 {
                Text(verbatim: L("Swipe left or right to switch files"))
                    .font(.footnote).foregroundStyle(Color.secondaryInk).padding(.bottom, 6)
            }
            Hairline()
            if desk.busy { ProgressMessage(line: L("Opening file…")) }
            if let notice = desk.notice {
                Text(verbatim: notice).font(.footnote).foregroundStyle(Color.ember).padding(10)
            }
            if let local {
                QuickPreview(url: local) { desk.step(route, by: $0) }.ignoresSafeArea(.container, edges: .bottom)
            } else if let problem {
                Problem(message: problem) { attempt += 1 }.padding(20)
                Spacer()
            } else {
                ProgressMessage(line: L("Opening file…")).padding(.horizontal, 20)
                Spacer()
            }
        }.background { Color.paper.ignoresSafeArea(.container) }.task(id: attempt) {
            guard local == nil else { return }
            problem = nil
            do {
                let file = try await PreviewCache.fetch(
                    route.url, name: route.item.name, scope: drive.disk.scope)
                do {
                    try drive.api.check()
                    guard desk.media?.id == route.id else { throw CancellationError() }
                    guard QLPreviewController.canPreview(file as NSURL) else {
                        throw Issue("This file format cannot be previewed.")
                    }
                    local = file
                } catch {
                    if !route.url.isFileURL { try? FileManager.default.removeItem(at: file) }
                    throw error
                }
            } catch is CancellationError {} catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
        .onDisappear {
            guard desk.media?.id != route.id else { return }
            if !route.url.isFileURL, let local { try? FileManager.default.removeItem(at: local) }
            local = nil
        }
        .accessibilityScrollAction { edge in
            if edge == .trailing { desk.step(route, by: 1) }
            if edge == .leading { desk.step(route, by: -1) }
        }
    }
}
// The workspace presents AVKit itself so its fullscreen controls own the only movie presentation.
struct MoviePresentation: UIViewControllerRepresentable {
    let route: MediaRoute
    let desk: Desk

    func makeUIViewController(context: Context) -> MoviePresenter { MoviePresenter(route: route, desk: desk) }
    func updateUIViewController(_ presenter: MoviePresenter, context: Context) {
        // Stopping the old player checkpoints watch history, which publishes a SwiftUI update.
        Task { @MainActor [weak presenter] in
            guard desk.media?.id == route.id else { return }
            presenter?.replace(with: route)
        }
    }
    static func dismantleUIViewController(_ presenter: MoviePresenter, coordinator: ()) { presenter.close() }
}

@MainActor
final class MoviePresenter: UIViewController, @preconcurrency AVPlayerViewControllerDelegate, UIGestureRecognizerDelegate {
    private var route: MediaRoute
    private let desk: Desk
    private var playback: Playback
    private var swipe: FileSwipe?
    private var accessoryHost: UIHostingController<AnyView>?
    private let movie = AVPlayerViewController()
    private weak var accessoryView: UIView?
    private var closing = false
    private var finished = false

    init(route: MediaRoute, desk: Desk) {
        self.route = route
        self.desk = desk
        self.playback = Playback(route: route, drive: desk.drive)
        super.init(nibName: nil, bundle: nil)
        playback.onFirstPlay = { [weak desk] in desk?.videoStarted(route.id) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !closing, !finished, movie.player == nil, desk.media?.id == route.id else { return }
        movie.modalPresentationStyle = .fullScreen
        movie.delegate = self
        movie.player = playback.player
        movie.videoGravity = .resizeAspectFill
        movie.allowsPictureInPicturePlayback = true
        let host = UIHostingController(rootView: configureMovie())
        accessoryHost = host
        movie.addChild(host)
        host.sizingOptions = [.intrinsicContentSize]
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        movie.view.addSubview(host.view)
        let safe = movie.view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            host.view.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -8),
            host.view.leadingAnchor.constraint(greaterThanOrEqualTo: safe.leadingAnchor, constant: 8),
            host.view.centerYAnchor.constraint(equalTo: safe.centerYAnchor),
            host.view.heightAnchor.constraint(lessThanOrEqualTo: safe.heightAnchor, multiplier: 0.7),
            host.view.widthAnchor.constraint(lessThanOrEqualToConstant: 380)
        ])
        host.didMove(toParent: movie)
        accessoryView = host.view
        if route.queue.count > 1 {
            let recognizer = FileSwipe(vertical: route.vertical) { [weak self] offset in
                guard let self, !self.closing, !self.finished else { return }
                self.desk.step(self.route, by: offset)
            }
            recognizer.excluded = host.view
            recognizer.install(on: movie.view)
            swipe = recognizer
        }
        let tap = UITapGestureRecognizer(target: self, action: #selector(toggleAccessories))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        movie.view.addGestureRecognizer(tap)
        NotificationCenter.default.addObserver(self, selector: #selector(checkpoint),
            name: UIScene.willDeactivateNotification, object: view.window?.windowScene)
        present(movie, animated: true) { [weak self] in
            guard let self, !self.closing, !self.finished else { return }
            self.playback.start()
        }
    }

    private func configureMovie() -> AnyView {
        let title = AVMutableMetadataItem()
        title.identifier = .commonIdentifierTitle
        title.value = route.item.name as NSString
        title.extendedLanguageTag = "und"
        playback.player.currentItem?.externalMetadata = [title]

        let accessories = MovieAccessories(route: route, desk: desk, playback: playback) { [weak movie] fill in
            movie?.videoGravity = fill ? .resizeAspectFill : .resizeAspect
        }
        let language = AppLanguage.selection
        return AnyView(accessories.id(route.id)
            .environment(\.locale, AppLanguage.locale(for: language))
            .environment(\.layoutDirection, AppLanguage.resolvedCode(language).hasPrefix("ar") ? .rightToLeft : .leftToRight))
    }

    func replace(with next: MediaRoute) {
        guard next.id != route.id, !finished, !closing else { return }
        playback.stop()
        route = next
        playback = Playback(route: next, drive: desk.drive)
        playback.onFirstPlay = { [weak desk] in desk?.videoStarted(next.id) }
        guard let accessoryHost else { return }
        movie.player = playback.player
        movie.videoGravity = .resizeAspectFill
        accessoryHost.rootView = configureMovie()
        playback.start()
    }
    @objc private func toggleAccessories() { playback.toggleTools() }
    @objc private func checkpoint() { playback.checkpoint() }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let accessoryView, let view = touch.view else { return true }
        return !view.isDescendant(of: accessoryView)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }

    func playerViewControllerShouldAutomaticallyDismissAtPictureInPictureStart(_ playerViewController: AVPlayerViewController) -> Bool {
        false
    }

    func playerViewController(_ playerViewController: AVPlayerViewController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(!closing && movie.presentingViewController != nil)
    }

    func playerViewController(_ playerViewController: AVPlayerViewController,
        willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
        coordinator.animate(alongsideTransition: nil) { [self] transition in
            if !transition.isCancelled { finish() }
        }
    }

    func close() {
        guard !closing, !finished else { return }
        closing = true
        if movie.isBeingPresented, let transition = movie.transitionCoordinator {
            transition.animate(alongsideTransition: nil) { [self] _ in dismissMovie() }
        } else {
            dismissMovie()
        }
    }

    private func dismissMovie() {
        guard !finished else { return }
        if movie.presentingViewController != nil {
            movie.dismiss(animated: true) { [self] in finish() }
        } else {
            finish()
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        NotificationCenter.default.removeObserver(self)
        playback.stop()
        movie.player = nil
        movie.delegate = nil
        if desk.media?.id == route.id { desk.media = nil }
        if desk.media == nil {
            desk.mediaClosed()
            desk.checkGuide()
        }
    }
}

private struct MovieAccessories: View {
    let route: MediaRoute
    @ObservedObject var desk: Desk
    @ObservedObject var playback: Playback
    let setFill: (Bool) -> Void
    @State private var queueVisible = false
    @State private var fillsScreen = true
    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 50

    var body: some View {
        if desk.busy || playback.toolsVisible || queueVisible || playback.problem != nil || desk.notice != nil {
            VStack(alignment: .trailing, spacing: 0) {
                HStack(spacing: 6) {
                    TextAction(L(fillsScreen ? "Fit video" : "Fill screen"), color: .white) {
                        fillsScreen.toggle()
                        setFill(fillsScreen)
                        playback.scheduleHide()
                    }
                    if route.queue.count > 1 {
                        IconAction(glyph: "List", label: L("Play queue"), color: .white) { queueVisible.toggle() }
                            .accessibilityAddTraits(queueVisible ? .isSelected : [])
                    }
                }
                if route.queue.count > 1, !queueVisible, playback.toolsVisible, !desk.busy {
                    Text(verbatim: L(route.vertical ? "Swipe up or down to switch videos" : "Swipe left or right to switch files"))
                        .font(.footnote).multilineTextAlignment(.trailing).padding(8)
                }
                if desk.busy { ProgressMessage(line: L("Opening file…")) }
                if let problem = playback.problem { Text(verbatim: problem).font(.subheadline).padding(8) }
                if let notice = desk.notice {
                    HStack {
                        Text(verbatim: notice).font(.subheadline)
                        TextAction(L("Done"), color: .white) { desk.notice = nil }
                    }.padding(.horizontal, 8)
                }
                if queueVisible {
                    Text(verbatim: L("Play queue")).font(.headline)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(route.queue) { row in
                                Button {
                                    queueVisible = false
                                    if row.id != route.originID { desk.open(row, queue: route.queue, parent: route.parent) }
                                } label: {
                                    HStack {
                                        Text(verbatim: row.name).lineLimit(2).multilineTextAlignment(.leading)
                                        Spacer()
                                        if row.id == route.originID { Glyph(name: "Play", size: 12) }
                                    }.padding(.horizontal, 10).frame(minHeight: rowHeight).contentShape(Rectangle())
                                }.buttonStyle(.plain).accessibilityAddTraits(row.id == route.originID ? .isSelected : [])
                            }
                        }
                    }.frame(idealHeight: min(CGFloat(route.queue.count), 5) * rowHeight)
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 4)
            .background(Color.black.opacity(queueVisible ? 0.95 : 0.70), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}
