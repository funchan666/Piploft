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
    @Published var fillsScreen = true
    @Published private(set) var queueVisible = false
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
        if queueVisible {
            showQueue(false)
            return
        }
        if UIAccessibility.isVoiceOverRunning || UIApplication.shared.preferredContentSizeCategory.isAccessibilityCategory {
            toolsVisible = true
            return
        }
        toolsVisible.toggle()
        if toolsVisible { scheduleHide() }
    }
    func showQueue(_ visible: Bool) {
        queueVisible = visible
        toolsVisible = true
        scheduleHide()
    }
    func scheduleHide() {
        hide?.cancel()
        guard !queueVisible, !UIAccessibility.isVoiceOverRunning,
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
        queueVisible = false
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
    let rightToLeft: Bool
    let move: (Int) -> Void
    weak var excluded: UIView?
    init(vertical: Bool, rightToLeft: Bool, move: @escaping (Int) -> Void) {
        self.vertical = vertical
        self.rightToLeft = rightToLeft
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
        let reverse = !vertical && rightToLeft
        move((distance < 0) != reverse ? 1 : -1)
    }
}

struct QuickPreview: UIViewControllerRepresentable {
    let url: URL
    let step: ((Int) -> Void)?
    @Environment(\.layoutDirection) private var direction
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
        if let step {
            let swipe = FileSwipe(vertical: false, rightToLeft: direction == .rightToLeft, move: step)
            swipe.install(on: vc.view)
            context.coordinator.swipe = swipe
        }
        return vc
    }
    func updateUIViewController(_ vc: QLPreviewController, context: Context) {}
}
private extension MediaRoute {
    var queueIndex: Int? {
        queue.count > 1 ? queue.firstIndex(where: { $0.id == originID }) : nil
    }
    var queuePosition: String? {
        guard let index = queueIndex else { return nil }
        return (index + 1).formatted(.number.locale(appLocale)) + " / " + queue.count.formatted(.number.locale(appLocale))
    }
}

struct MediaScreen: View {
    let route: MediaRoute
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    @Environment(\.layoutDirection) private var direction
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.verticalSizeClass) private var verticalSize
    @State private var local: URL?
    @State private var problem: String?
    @State private var attempt = 0
    var body: some View {
        VStack(spacing: 0) {
            header
            if let notice = desk.notice {
                HStack(spacing: 10) {
                    let message = Text(verbatim: notice).font(.subheadline).foregroundStyle(Color.ember)
                        .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                    ViewThatFits(in: .vertical) {
                        message
                        ScrollView { message }.frame(maxHeight: verticalSize == .compact ? 72 : 120)
                    }
                    TextAction(L("Done")) { if desk.notice == notice { desk.notice = nil } }
                }.padding(.horizontal, 16)
            }
            if let local {
                QuickPreview(url: local, step: route.queueIndex == nil ? nil : step)
                    .ignoresSafeArea(.container, edges: .bottom)
            } else {
                ScrollView {
                    if let problem {
                        Problem(message: problem) { attempt += 1 }.padding(20)
                    } else {
                        ProgressMessage(line: L("Opening file…")).padding(.horizontal, 20)
                    }
                }.scrollBounceBehavior(.basedOnSize)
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
        .accessibilityAction(.escape, close)
    }

    private func close() {
        if desk.media?.id == route.id { desk.media = nil }
    }
    private func step(_ offset: Int) { desk.step(route, by: offset) }

    private var header: some View {
        let closeButton = TextAction(L("Close"), close)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                // Quick Look already fetches this item. A remote image badge here would start a second download.
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: route.item.name).font(.headline)
                        .lineLimit(verticalSize == .compact ? 1 : 2).truncationMode(.middle)
                    if let position = route.queuePosition, !type.isAccessibilitySize {
                        Text(verbatim: position).font(.caption).monospacedDigit().foregroundStyle(Color.secondaryInk)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
                .contentShape(Rectangle())
                .simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { gesture in
                    let distance = gesture.translation.width
                    guard abs(distance) > abs(gesture.translation.height) * 1.8,
                          abs(distance) > 65 || abs(gesture.predictedEndTranslation.width) > 110 else { return }
                    step((distance < 0) != (direction == .rightToLeft) ? 1 : -1)
                })
                if desk.busy && local != nil {
                    LoadingGlyph(size: 18).accessibilityElement(children: .ignore)
                        .accessibilityLabel(Text(verbatim: L("Opening file…")))
                }
                if !type.isAccessibilitySize, let index = route.queueIndex { controls(index: index) }
                closeButton.layoutPriority(1)
            }
            if type.isAccessibilitySize, let index = route.queueIndex {
                HStack(spacing: 12) {
                    controls(index: index)
                    if let position = route.queuePosition {
                        Text(verbatim: position).font(.caption).monospacedDigit().foregroundStyle(Color.secondaryInk)
                    }
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 6).protectedBar(atTop: true)
    }

    private func controls(index: Int) -> some View {
        HStack(spacing: 0) {
            stepButton(-1, index: index)
            stepButton(1, index: index)
        }
        .controlGlass(in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityHint(Text(verbatim: L("Swipe left or right to switch files")))
    }

    private func stepButton(_ offset: Int, index: Int) -> some View {
        let enabled = route.queue.indices.contains(index + offset) && !desk.busy
        return Button { step(offset) } label: {
            Glyph(name: "Back", size: 15, forward: offset > 0)
                .foregroundStyle(enabled ? Color.brand : Color.secondaryInk.opacity(0.45))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(BillowPress()).disabled(!enabled)
        .accessibilityLabel(Text(verbatim: L(offset > 0 ? "Next file" : "Previous file")))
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
        movie.videoGravity = playback.fillsScreen ? .resizeAspectFill : .resizeAspect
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
            let rtl = AppLanguage.resolvedCode(AppLanguage.selection).hasPrefix("ar")
            let recognizer = FileSwipe(vertical: route.vertical, rightToLeft: rtl) { [weak self] offset in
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
        let fillsScreen = playback.fillsScreen
        playback.stop()
        route = next
        playback = Playback(route: next, drive: desk.drive)
        playback.fillsScreen = fillsScreen
        playback.onFirstPlay = { [weak desk] in desk?.videoStarted(next.id) }
        guard let accessoryHost else { return }
        movie.player = playback.player
        movie.videoGravity = fillsScreen ? .resizeAspectFill : .resizeAspect
        accessoryHost.rootView = configureMovie()
        playback.start()
    }
    @objc private func toggleAccessories() { playback.toggleTools() }
    @objc private func checkpoint() { playback.checkpoint() }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var current = touch.view
        while let view = current {
            if view === accessoryView || view is UIControl { return false }
            if view === gestureRecognizer.view { break }
            current = view.superview
        }
        return true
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.verticalSizeClass) private var verticalSize
    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 50

    private var hasMessage: Bool { desk.busy || playback.problem != nil || desk.notice != nil }
    private var visible: Bool { hasMessage || playback.toolsVisible || playback.queueVisible || voiceOver || type.isAccessibilitySize }
    private var hint: String {
        L(route.vertical ? "Swipe up or down to switch videos" : "Swipe left or right to switch files")
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            if visible {
                VStack(alignment: .trailing, spacing: 0) {
                    if playback.queueVisible {
                        queue
                    } else {
                        toolbar.protectedBar(atTop: true)
                        if hasMessage {
                            ViewThatFits(in: .vertical) {
                                messages.fixedSize(horizontal: false, vertical: true)
                                ScrollView { messages }
                            }
                        } else if route.queue.count > 1 && !type.isAccessibilitySize && verticalSize != .compact {
                            Text(verbatim: hint).font(.footnote).multilineTextAlignment(.trailing)
                                .frame(maxWidth: 224, alignment: .trailing)
                                .padding(.horizontal, 8).padding(.bottom, 10)
                        }
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .controlGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous),
                              tint: Color.black.opacity(playback.queueVisible ? 0.78 : 0.58))
                .environment(\.colorScheme, .dark)
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: visible)
    }

    private var toolbar: some View {
        HStack(spacing: 6) {
            TextAction(L(playback.fillsScreen ? "Fit video" : "Fill screen"), color: .white) {
                playback.fillsScreen.toggle()
                setFill(playback.fillsScreen)
                playback.scheduleHide()
            }.padding(.horizontal, 8)
            if route.queue.count > 1 {
                Button { playback.showQueue(true) } label: {
                    HStack(spacing: 8) {
                        if let position = route.queuePosition, !type.isAccessibilitySize {
                            Text(verbatim: position).font(.footnote.weight(.semibold)).monospacedDigit()
                        }
                        Glyph(name: "List", size: 20)
                    }
                    .padding(.horizontal, 8).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(BillowPress()).disabled(desk.busy)
                .accessibilityLabel(Text(verbatim: L("Play queue")))
                .accessibilityValue(Text(verbatim: route.queuePosition ?? ""))
                .accessibilityHint(Text(verbatim: hint))
            }
        }
    }

    private var messages: some View {
        VStack(alignment: .leading, spacing: 6) {
            if desk.busy {
                HStack(spacing: 10) {
                    LoadingGlyph(color: .white)
                    Text(verbatim: L("Opening file…"))
                }.accessibilityElement(children: .combine)
            } else if let notice = desk.notice {
                Text(verbatim: notice)
                TextAction(L("Done"), color: .white) { if desk.notice == notice { desk.notice = nil } }
            } else if let problem = playback.problem {
                Text(verbatim: problem)
                TextAction(L("Retry"), color: .white) { desk.retryVideo(route) }
            }
        }
        .font(.subheadline).fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 10).padding(.bottom, 10)
    }

    private var queue: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(verbatim: L("Play queue")).font(.subheadline.weight(.semibold))
                    .lineLimit(2).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                TextAction(L("Done"), color: .white, dismissQueue).layoutPriority(1)
            }.padding(.horizontal, 10).protectedBar(atTop: true)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(route.queue) { row in
                            queueRow(row).id(row.id)
                        }
                    }
                }
                .frame(idealWidth: 320, idealHeight: min(CGFloat(route.queue.count), 5) * rowHeight)
                .onAppear { proxy.scrollTo(route.originID, anchor: .center) }
            }
        }
        .padding(.bottom, 4)
        .accessibilityAction(.escape, dismissQueue)
    }

    private func dismissQueue() {
        playback.showQueue(false)
    }

    private func queueRow(_ row: Entry) -> some View {
        let current = row.id == route.originID
        return Button {
            guard !desk.busy, desk.media?.id == route.id else { return }
            dismissQueue()
            if !current { desk.open(row, queue: route.queue, parent: route.parent) }
        } label: {
            HStack(spacing: 10) {
                Glyph(name: "Play", size: 13).opacity(current ? 1 : 0)
                Text(verbatim: row.name).font(.subheadline.weight(current ? .semibold : .regular))
                    .lineLimit(type.isAccessibilitySize ? nil : 2).truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
            }
            .padding(.horizontal, 10).padding(.vertical, 6).frame(minHeight: rowHeight)
            .background(current ? Color.white.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .buttonStyle(BillowPress()).disabled(desk.busy)
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}
