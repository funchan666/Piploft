import AVKit
import ImageIO
import QuickLook
import SwiftUI

private final class PreviewProgress: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var lastPercent = -1
    let update: @MainActor (Double) -> Void
    init(update: @escaping @MainActor (Double) -> Void) { self.update = update }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten count: Int64, totalBytesExpectedToWrite total: Int64) {
        guard total > 0 else { return }
        let value = min(1, max(0, Double(count) / Double(total)))
        let percent = Int(value * 100)
        lock.lock()
        defer { lock.unlock() }
        guard percent > lastPercent else { return }
        lastPercent = percent
        Task { @MainActor in update(value) }
    }
}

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
    static func fetch(_ url: URL, name: String, scope: String, progress: @escaping @MainActor (Double) -> Void) async throws -> URL {
        if url.isFileURL { return url }
        let (temp, response) = try await URLSession.shared.download(from: url, delegate: PreviewProgress(update: progress))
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
    private var failedToFinish: NSObjectProtocol?
    private var hide: Task<Void, Never>?
    private var resumeTask: Task<Void, Never>?
    private var didSeek = false, started = false, sought = false
    // Measure actual playing time rather than playhead position (seeks, resume and buffering).
    private var playingSince: ContinuousClock.Instant?
    private(set) var played: Duration = .zero
    private func markPlaying(_ active: Bool) {
        if active {
            if playingSince == nil { playingSince = .now }
        } else if let start = playingSince {
            played += start.duration(to: .now)
            playingSince = nil
        }
    }
    var onFailure: (() -> Void)?
    var onEnd: (() -> Void)?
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
            problem = error.userMessage
            onFailure?()
            return
        }
        guard let item = player.currentItem else { return }
        status = item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in self?.itemChanged() }
        }
        transport = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.started else { return }
                let playing = self.player.timeControlStatus == .playing
                self.markPlaying(playing)
                if playing {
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
        // A stream can fail after the item became ready without another status transition.
        failedToFinish = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.failPlayback() }
        }
        end = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main)
        { [weak self] _ in
            Task { @MainActor in
                guard let self, self.started, self.problem == nil else { return }
                self.endedAt = self.player.currentTime().seconds
                self.checkpoint()
                if UserDefaults.standard.bool(forKey: "billow.loop") {
                    await self.player.seek(to: .zero)
                    if self.started { self.player.play() }
                } else {
                    self.toolsVisible = true
                    self.onEnd?()
                }
            }
        }
    }
    private func failPlayback() {
        guard started, problem == nil else { return }
        checkpoint()
        resumeTask?.cancel()
        hide?.cancel()
        player.pause()
        queueVisible = false
        problem = L("Playback failed. Check your connection or try an offline copy.")
        toolsVisible = true
        onFailure?()
    }
    private func itemChanged() {
        guard let item = player.currentItem, started, problem == nil else { return }
        if item.status == .failed {
            failPlayback()
            return
        }
        guard item.status == .readyToPlay, !sought else { return }
        sought = true
        let saved = drive.index.watched.first { $0.id == route.item.id }
        var position = saved?.isFinished == true ? 0 : (saved?.seconds ?? 0)
        if UserDefaults.standard.object(forKey: "billow.resume") as? Bool == false { position = 0 }
        let duration = item.duration.seconds
        if duration.isFinite, duration > 0, position >= duration - min(2, duration * 0.05) { position = 0 }
        let preferred = UserDefaults.standard.double(forKey: "billow.rate")
        player.defaultRate = [0.5, 0.75, 1, 1.25, 1.5, 2].contains(preferred) ? Float(preferred) : 1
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
        markPlaying(false)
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
        if let failedToFinish {
            NotificationCenter.default.removeObserver(failedToFinish)
            self.failedToFinish = nil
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
            if let scroll = view as? UIScrollView,
               scroll.isZooming || scroll.isZoomBouncing || scroll.zoomScale > scroll.minimumZoomScale + 0.01 {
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

// Quick Look can render in another process and never deliver pans to its host.
// Keep local touch handling for still-image queues, not animated or large originals.
private struct PhotoPage: UIViewRepresentable {
    let image: UIImage
    let step: (Int) -> Void

    static func load(_ file: URL) async -> UIImage? {
        await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                  CGImageSourceGetCount(source) == 1,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int,
                  width > 0, height > 0, width <= 16_000_000 / height else { return nil }
            return UIImage(contentsOfFile: file.path)?.preparingForDisplay()
        }.value
    }

    final class ZoomView: UIScrollView, UIScrollViewDelegate {
        let photo = UIImageView()
        var swipe: FileSwipe?
        private var viewport = CGSize.zero

        override func layoutSubviews() {
            super.layoutSubviews()
            guard viewport != bounds.size, !bounds.isEmpty, let size = photo.image?.size else { return }
            viewport = bounds.size
            zoomScale = 1
            let fit = min(1, viewport.width / size.width, viewport.height / size.height)
            photo.frame = CGRect(x: 0, y: 0, width: size.width * fit, height: size.height * fit)
            contentSize = photo.bounds.size
            scrollViewDidZoom(self)
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { photo }
        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            photo.center = CGPoint(x: max(bounds.width, contentSize.width) / 2,
                                   y: max(bounds.height, contentSize.height) / 2)
        }

        @objc func doubleTap(_ tap: UITapGestureRecognizer) {
            if zoomScale > 1 {
                setZoomScale(1, animated: true)
            } else {
                let p = tap.location(in: photo)
                zoom(to: CGRect(x: p.x - bounds.width / 4, y: p.y - bounds.height / 4,
                                width: bounds.width / 2, height: bounds.height / 2), animated: true)
            }
        }
    }

    func makeUIView(context: Context) -> ZoomView {
        let view = ZoomView()
        view.backgroundColor = .black
        view.contentInsetAdjustmentBehavior = .never
        view.showsVerticalScrollIndicator = false
        view.showsHorizontalScrollIndicator = false
        view.maximumZoomScale = 5
        view.delegate = view
        view.photo.image = image
        view.addSubview(view.photo)
        let swipe = FileSwipe(vertical: false, rightToLeft: context.environment.layoutDirection == .rightToLeft, move: step)
        swipe.install(on: view)
        view.swipe = swipe
        let tap = UITapGestureRecognizer(target: view, action: #selector(ZoomView.doubleTap(_:)))
        tap.numberOfTapsRequired = 2
        view.addGestureRecognizer(tap)
        return view
    }
    func updateUIView(_ view: ZoomView, context: Context) {}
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

private struct QueueSwipe: ViewModifier {
    let route: MediaRoute
    @EnvironmentObject private var desk: Desk
    @Environment(\.layoutDirection) private var direction
    func body(content: Content) -> some View {
        if route.queueIndex != nil {
            content
                .simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { gesture in
                    let distance = gesture.translation.width
                    guard abs(distance) > abs(gesture.translation.height) * 1.8,
                          abs(distance) > 65 || abs(gesture.predictedEndTranslation.width) > 110 else { return }
                    desk.step(route, by: (distance < 0) != (direction == .rightToLeft) ? 1 : -1)
                })
        } else { content }
    }
}

struct MediaScreen: View {
    let route: MediaRoute
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.verticalSizeClass) private var verticalSize
    @State private var local: URL?
    @State private var photo: UIImage?
    @State private var problem: String?
    @State private var unsupported = false
    @State private var progress: Double?
    @State private var showHint = true
    private var archive: Bool { ["zip", "rar", "7z", "tar", "gz"].contains((route.item.name as NSString).pathExtension.lowercased()) }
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
            if route.item.isAudio {
                AudioPreview(route: route, drive: drive)
            } else if let local {
                Group {
                    if let photo {
                        PhotoPage(image: photo, step: step)
                    } else {
                        QuickPreview(url: local, step: route.queueIndex == nil ? nil : step)
                    }
                }
                    .onAppear { desk.imageDisplayed(route) }
                    .ignoresSafeArea(.container, edges: .bottom)
                    .overlay(alignment: .bottom) {
                        if showHint && route.item.kind == .image {
                            Text(verbatim: L(route.queueIndex == nil ? "Pinch to zoom" : "Pinch to zoom or swipe to switch files"))
                                .font(.footnote).padding(12).background(.regularMaterial, in: Capsule()).padding()
                                .allowsHitTesting(false)
                        }
                    }.task {
                        do { try await Task.sleep(for: .seconds(3)) } catch { return }
                        showHint = false
                    }
            } else {
                VStack(spacing: 12) {
                    if unsupported || archive {
                        ErrorStateView(message: L("This file format cannot be previewed."),
                                       label: L(route.url.isFileURL ? "Open in another app" : route.item.node == nil ? "Save to my drive" : "Download for offline use")) {
                            desk.previewOptions(route, useFile: true)
                        }
                    } else if let problem {
                        if desk.busy {
                            ProgressMessage(line: L("Opening file…"), centered: true)
                        } else {
                            Problem(message: problem) { desk.retryPreview(route) }
                        }
                    } else {
                        ProgressMessage(line: L("Opening file…"), centered: true)
                        if let progress {
                            Meter(fraction: progress)
                            Text(verbatim: progress.formatted(.percent)).font(.caption).monospacedDigit()
                        }
                        TextAction(L("Cancel"), close)
                    }
                }.padding(20).frame(maxWidth: 440, maxHeight: .infinity)
            }
        }.background { Color.paper.ignoresSafeArea(.container) }
        .preferredColorScheme(route.item.kind == .image ? .dark : nil)
        .task(id: route.id) {
            guard local == nil, !route.item.isAudio, !archive else { return }
            progress = nil
            problem = nil
            do {
                let file = try await PreviewCache.fetch(
                    route.url, name: route.item.name, scope: drive.disk.scope) { progress = $0 }
                do {
                    try drive.api.check()
                    guard desk.media?.id == route.id else { throw CancellationError() }
                    guard QLPreviewController.canPreview(file as NSURL) else {
                        unsupported = true
                        throw Issue("This file format cannot be previewed.")
                    }
                    if route.queueIndex != nil, route.item.kind == .image,
                       ["jpg", "jpeg", "png", "heic", "heif", "webp"].contains(file.pathExtension.lowercased()) {
                        let loaded = await PhotoPage.load(file)
                        try Task.checkCancellation()
                        try drive.api.check()
                        guard desk.media?.id == route.id else { throw CancellationError() }
                        photo = loaded
                    }
                    local = file
                } catch {
                    if !route.url.isFileURL { try? FileManager.default.removeItem(at: file) }
                    throw error
                }
            } catch is CancellationError {} catch {
                if !Task.isCancelled { problem = error.userMessage }
            }
        }
        .onDisappear {
            guard desk.media?.id != route.id else { return }
            if !route.url.isFileURL, let local { try? FileManager.default.removeItem(at: local) }
            photo = nil
            local = nil
        }
        .accessibilityScrollAction { edge in
            if edge == .trailing { desk.step(route, by: 1) }
            if edge == .leading { desk.step(route, by: -1) }
        }
        .accessibilityAction(.escape, close)
    }

    private func close() {
        desk.closePreview(route)
    }
    private func step(_ offset: Int) { desk.step(route, by: offset) }

    private var header: some View {
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                BackAction(action: close)
                Text(verbatim: route.item.name).font(.headline)
                    .multilineTextAlignment(.center)
                    .lineLimit(verticalSize == .compact ? 1 : 2).truncationMode(.middle)
                    .frame(maxWidth: .infinity)
                    .accessibilityAddTraits(.isHeader)
                    .contentShape(Rectangle())
                    .modifier(QueueSwipe(route: route))
                if desk.busy {
                    LoadingGlyph(size: 18).frame(width: 44, height: 44)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Text(verbatim: L("Opening file…")))
                } else {
                    IconAction(glyph: "More", label: L("More"), color: .brand) { desk.previewOptions(route) }
                        .controlGlass(in: Circle(), interactive: true)
                }
            }
            if let index = route.queueIndex, let position = route.queuePosition {
                HStack(spacing: 6) {
                    stepButton(-1, index: index)
                    Text(verbatim: position).font(.caption.weight(.medium)).monospacedDigit()
                        .foregroundStyle(Color.secondaryInk).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    stepButton(1, index: index)
                }
                .controlGlass(in: Capsule())
                .accessibilityElement(children: .contain)
                .accessibilityHint(Text(verbatim: L("Swipe left or right to switch files")))
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 6).protectedBar(atTop: true)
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
private struct AudioPreview: View {
    let route: MediaRoute
    @EnvironmentObject private var desk: Desk
    @StateObject private var playback: Playback
    @State private var seek: Double?
    @State private var speed = 1.0
    init(route: MediaRoute, drive: Drive) {
        self.route = route
        _playback = StateObject(wrappedValue: Playback(route: route, drive: drive))
    }
    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                FileBadge(item: route.item, previewSize: CGSize(width: 202, height: 202))
                    .clipShape(RoundedRectangle(cornerRadius: 24))
                    .contentShape(Rectangle())
                    .modifier(QueueSwipe(route: route))
                Text(verbatim: route.item.name).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
                if let problem = playback.problem {
                    Problem(message: problem) { desk.retryPreview(route) }.disabled(desk.busy)
                } else {
                    TimelineView(.periodic(from: .now, by: 0.4)) { _ in
                        let player = playback.player
                        let seconds = player.currentTime().seconds
                        let duration = player.currentItem?.duration.seconds ?? 0
                        if duration.isFinite && duration > 0 {
                            Slider(value: Binding(get: { seek ?? (seconds.isFinite ? min(duration, max(0, seconds)) : 0) },
                                                  set: { seek = $0 }), in: 0...duration, onEditingChanged: { editing in
                                if !editing, let seek {
                                    player.seek(to: CMTime(seconds: seek, preferredTimescale: 600))
                                    self.seek = nil
                                }
                            }).tint(Color.brand).accessibilityLabel(Text(verbatim: L("Playback position")))
                            HStack {
                                Text(verbatim: playbackTime(seek ?? seconds))
                                Spacer()
                                Text(verbatim: playbackTime(duration))
                            }.monospacedDigit().font(.caption)
                        } else { ProgressMessage(line: L("Loading duration…")) }
                        HStack {
                            Button(L(player.rate > 0 ? "Pause" : "Play")) {
                                if player.rate > 0 { player.pause() }
                                else {
                                    if duration.isFinite && seconds >= duration { player.seek(to: .zero) }
                                    player.play()
                                }
                            }.buttonStyle(BillowButton(primary: true))
                            Button(String(format: "%g×", speed)) {
                                let rates = [0.5, 0.75, 1, 1.25, 1.5, 2]
                                speed = rates.first(where: { $0 > speed }) ?? 0.5
                                player.defaultRate = Float(speed)
                                if player.rate > 0 { player.rate = Float(speed) }
                            }.buttonStyle(BillowButton(compact: true)).accessibilityLabel(Text(verbatim: L("Playback speed")))
                        }
                    }
                }
            }.padding(22).billowFrost(radius: 28).frame(maxWidth: 460).padding()
        }
        .onAppear {
            speed = UserDefaults.standard.object(forKey: "billow.rate") as? Double ?? 1
            playback.onEnd = { [weak coordinator = desk, route] in coordinator?.advanceIfRequested(route) }
            playback.start()
        }
        .onDisappear { playback.stop() }
    }
}

// AVKit owns the fullscreen movie controls.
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
    private var anchorConstraints: [NSLayoutConstraint] = []
    private var accessoryHost: UIHostingController<AnyView>?
    private let movie = AVPlayerViewController()
    private weak var accessoryView: UIView?
    private var closing = false
    private var finished = false
    private var previousPlayback: Duration = .zero

    init(route: MediaRoute, desk: Desk) {
        self.route = route
        self.desk = desk
        self.playback = Playback(route: route, drive: desk.drive)
        super.init(nibName: nil, bundle: nil)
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
            host.view.trailingAnchor.constraint(lessThanOrEqualTo: safe.trailingAnchor, constant: -8),
            host.view.leadingAnchor.constraint(greaterThanOrEqualTo: safe.leadingAnchor, constant: 8),
            host.view.bottomAnchor.constraint(lessThanOrEqualTo: safe.bottomAnchor, constant: -8),
            host.view.heightAnchor.constraint(lessThanOrEqualTo: safe.heightAnchor, multiplier: 0.7),
            host.view.widthAnchor.constraint(lessThanOrEqualToConstant: 380)
        ])
        positionTools()
        movie.registerForTraitChanges([UITraitVerticalSizeClass.self]) { [weak self] (_: AVPlayerViewController, _: UITraitCollection) in
            guard let self else { return }
            self.positionTools(failed: self.playback.problem != nil)
        }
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

    private func positionTools(failed: Bool = false) {
        guard let view = accessoryHost?.view else { return }
        let safe = movie.view.safeAreaLayoutGuide
        NSLayoutConstraint.deactivate(anchorConstraints)
        // Reserve AVKit's own top row (close, PiP, AirPlay and volume).
        anchorConstraints = failed ? [
            view.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            view.centerYAnchor.constraint(equalTo: safe.centerYAnchor)
        ] : [
            view.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -12),
            view.topAnchor.constraint(equalTo: safe.topAnchor, constant: 60)
        ]
        // Keep a long queue scrollable on the trailing side of a landscape
        // player or above the transport controls in portrait.
        if !failed {
            let compact = movie.traitCollection.verticalSizeClass == .compact
            let clearance = compact
                ? view.widthAnchor.constraint(lessThanOrEqualTo: safe.widthAnchor, multiplier: 0.30)
                : view.bottomAnchor.constraint(lessThanOrEqualTo: safe.centerYAnchor, constant: -62)
            clearance.priority = .init(999)
            anchorConstraints.append(clearance)
        }
        NSLayoutConstraint.activate(anchorConstraints)
    }

    private func configureMovie() -> AnyView {
        playback.onFailure = { [weak self] in self?.positionTools(failed: true) }
        playback.onEnd = { [weak desk, route] in desk?.advanceIfRequested(route) }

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
        previousPlayback += playback.played
        route = next
        playback = Playback(route: next, drive: desk.drive)
        playback.fillsScreen = fillsScreen
        guard let accessoryHost else { return }
        movie.player = playback.player
        movie.videoGravity = fillsScreen ? .resizeAspectFill : .resizeAspect
        positionTools()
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
        desk.videoClosed(route, played: previousPlayback + playback.played)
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

    @State private var showHint = true
    private var hasMessage: Bool { desk.busy || playback.problem != nil || desk.notice != nil }
    private var visible: Bool { hasMessage || playback.toolsVisible || playback.queueVisible || voiceOver || type.isAccessibilitySize }
    private var hint: String {
        L(route.vertical ? "Swipe up or down to switch videos" : "Swipe left or right to switch files")
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            if visible {
                VStack(alignment: .trailing, spacing: 0) {
                    if let problem = playback.problem {
                        let failure = VStack(spacing: 12) {
                            Glyph(name: "CloudWarning", size: 28)
                            Text(verbatim: desk.notice ?? problem).multilineTextAlignment(.center)
                            Button(L("Retry")) { desk.notice = nil; desk.retryPreview(route) }
                                .buttonStyle(BillowButton(primary: true, isLoading: desk.busy)).disabled(desk.busy)
                        }.padding(16).frame(idealWidth: 280)
                        ViewThatFits(in: .vertical) {
                            failure.fixedSize(horizontal: false, vertical: true)
                            ScrollView { failure }
                        }
                    } else if playback.queueVisible {
                        queue
                    } else {
                        ViewThatFits(in: .horizontal) {
                            toolbar.fixedSize()
                            toolbar.fixedSize(horizontal: false, vertical: true)
                        }
                        .protectedBar(atTop: true)
                        if hasMessage {
                            ViewThatFits(in: .vertical) {
                                messages.fixedSize(horizontal: false, vertical: true)
                                ScrollView { messages }
                            }
                        } else if showHint && route.queue.count > 1 && !type.isAccessibilitySize && verticalSize != .compact {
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
        .task(id: route.id) {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            // Let the hosting controller measure the shorter toolbar immediately.
            // Animating its bounds clips the hint as the trailing edge moves.
            showHint = false
        }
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
                TextAction(L("Retry"), color: .white) { desk.retryPreview(route) }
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
                Glyph(name: row.canExportMedia ? "Play" : row.kind == .image ? "PhotoImport" : "Document", size: 16).opacity(current ? 1 : 0.7)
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

struct MediaExportRequest: Identifiable {
    let id = UUID()
    var item: Entry? = nil
}

private enum ExportFormat: String, CaseIterable {
    case mp4 = "MP4", audio = "M4A"
    var fileType: AVFileType { self == .mp4 ? .mp4 : .m4a }
}

private enum ExportSize: String, CaseIterable {
    case hd = "720p", full = "1080p", best = "Highest available"
    var preset: String {
        switch self {
        case .hd: AVAssetExportPreset1280x720
        case .full: AVAssetExportPreset1920x1080
        case .best: AVAssetExportPresetHighestQuality
        }
    }
}

@MainActor
private final class MediaConversion: ObservableObject {
    enum Phase { case setup, preparing, converting, finished, canceled, failed }
    @Published private(set) var phase: Phase = .setup
    @Published private(set) var progress = 0.0
    @Published private(set) var output: ExportFile?
    @Published private(set) var failure = ""
    private var work: Task<Void, Never>?
    private var legacy: AVAssetExportSession?
    var busy: Bool { phase == .preparing || phase == .converting }

    func resetSelection() {
        guard !busy else { return }
        output = nil
        phase = .setup
        failure = ""
        progress = 0
    }

    func stop() {
        work?.cancel()
        legacy?.cancelExport()
    }

    func run(_ entry: Entry, desk: Desk, format: ExportFormat, quality: ExportSize) {
        guard work == nil, entry.canExportMedia else { return }
        output = nil
        phase = .preparing
        progress = 0
        work = Task {
            defer { work = nil; legacy = nil }
            do {
                let url: URL
                if let file = desk.device.book.files.first(where: { $0.id == entry.id }) {
                    try desk.device.requireAvailable(file)
                    guard !file.package else { throw Issue("This stream has no exportable original.") }
                    url = desk.device.url(file)
                } else {
                    guard entry.node != nil, case .media(let node, let original) = try await desk.drive.access(entry, download: true),
                          node.original == original, node.kind == entry.kind, original.pathExtension.lowercased() != "m3u8" else {
                        throw Issue("This stream has no exportable original.")
                    }
                    url = original
                }
                try Task.checkCancellation()
                let asset = AVURLAsset(url: url)
                guard try await asset.load(.isExportable), !(try await asset.load(.hasProtectedContent)) else {
                    throw Issue("This file cannot be exported.")
                }
                let tracks = try await asset.loadTracks(withMediaType: format == .mp4 ? .video : .audio)
                guard !tracks.isEmpty else { throw Issue("The selected track is missing.") }
                let preset = format == .audio ? AVAssetExportPresetAppleM4A : quality.preset
                guard let session = AVAssetExportSession(asset: asset, presetName: preset),
                      session.supportedFileTypes.contains(format.fileType) else {
                    throw Issue("This format is unavailable for this file. Choose another format or quality.")
                }
                let ext = format.rawValue.lowercased()
                let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
                defer { try? FileManager.default.removeItem(at: file) }
                try Task.checkCancellation()
                phase = .converting
                if #available(iOS 18, *) {
                    let monitoring = Task {
                        for await state in session.states(updateInterval: 0.25) {
                            guard !Task.isCancelled else { break }
                            if case .exporting(let fraction) = state { progress = fraction.fractionCompleted }
                        }
                    }
                    defer { monitoring.cancel() }
                    try await session.export(to: file, as: format.fileType)
                } else {
                    legacy = session
                    session.outputURL = file
                    session.outputFileType = format.fileType
                    let monitoring = Task {
                        while !Task.isCancelled {
                            progress = Double(session.progress)
                            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                        }
                    }
                    defer { monitoring.cancel() }
                    await session.export()
                    try Task.checkCancellation()
                    guard session.status == .completed else { throw session.error ?? Issue("This file cannot be exported.") }
                }
                try Task.checkCancellation()
                try desk.drive.api.check()
                let name = (entry.name as NSString).deletingPathExtension + "." + ext
                output = try ExportFile(source: file, name: name)
                progress = 1
                phase = .finished
            } catch {
                failure = error.userMessage
                phase = Task.isCancelled || error is CancellationError ? .canceled : .failed
            }
        }
    }
}

struct MediaExportScreen: View {
    private var cloudMedia: [Entry] {
        guard let inventory = drive.inventory else { return [] }
        return inventory.nodes.values.filter { $0.canExportMedia && !drive.isLocked($0) }
            .sorted { ($0.node ?? 0) > ($1.node ?? 0) }
    }
    let request: MediaExportRequest
    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var drive: Drive
    @EnvironmentObject private var device: DeviceLibrary
    @StateObject private var job = MediaConversion()
    @State private var entry: Entry?
    @State private var format = ExportFormat.mp4
    @State private var size = ExportSize.best
    @State private var local = false
    @State private var confirmStop = false
    @State private var picker: ExportFile?
    @State private var didOpenRequest = false
    @State private var retry = 0
    @State private var refreshing = false

    private func chooseAnotherFile() {
        job.resetSelection()
        local = entry?.node == nil
        entry = nil
    }


    private func select(_ file: Entry) {
        job.resetSelection()
        confirmStop = false
        entry = file
        format = file.isAudio ? .audio : .mp4
    }

    var body: some View {
        Column(width: 560, header: HStack {
            Text(verbatim: L("Export media")).font(.title2.bold())
            Spacer()
            CloseControl {
                if job.busy { confirmStop = true } else { desk.exportRequest = nil }
            }
        }) {
            if let entry {
                HStack {
                    FileBadge(item: entry)
                    Text(verbatim: entry.name).lineLimit(3).truncationMode(.middle)
                }
                switch job.phase {
                case .setup, .failed, .canceled:
                    if job.phase == .failed {
                        Text(verbatim: job.failure).foregroundStyle(Color.ember)
                    } else if job.phase == .canceled {
                        Text(verbatim: L("Export canceled")).font(.headline)
                    }
                    if entry.isAudio { SectionLine(title: "M4A") }
                    else { ViewSwitcher(values: ExportFormat.allCases, selection: $format) { $0.rawValue } }
                    if format == .mp4 {
                        SectionLine(title: L("Video quality"))
                        ViewSwitcher(values: ExportSize.allCases, selection: $size) { L($0.rawValue) }
                    }
                    Button(L("Export")) { confirmStop = false; job.run(entry, desk: desk, format: format, quality: size) }
                        .buttonStyle(BillowButton(primary: true))
                    TextAction(L("Choose another file"), chooseAnotherFile)
                case .preparing, .converting:
                    ProgressMessage(line: L(job.phase == .preparing ? "Opening file…" : "Exporting…"))
                    if job.phase == .converting {
                        Meter(fraction: job.progress)
                        Text(verbatim: job.progress.formatted(.percent)).monospacedDigit()
                    }
                    if confirmStop {
                        Text(verbatim: L("Stop exporting? The unfinished copy will be discarded.")).font(.headline)
                        Button(L("Keep exporting")) { confirmStop = false }.buttonStyle(BillowButton(primary: true))
                        Button(L("Stop export")) { confirmStop = false; job.stop() }.buttonStyle(BillowButton(destructive: true))
                    } else {
                        TextAction(L("Stop export"), color: .ember) { confirmStop = true }
                    }
                case .finished:
                    TransferSuccessArt().frame(maxWidth: 156, maxHeight: 124).frame(maxWidth: .infinity)
                    SectionLine(title: L("Export complete"))
                    Text(verbatim: L("Save the copy to Files before closing.")).foregroundStyle(Color.secondaryInk)
                    Button(L("Export to Files")) { picker = job.output }.buttonStyle(BillowButton(primary: true))
                    TextAction(L("Choose another file"), chooseAnotherFile)
                }
            } else {
                ViewSwitcher(values: [false, true], selection: $local) { L($0 ? "On this device" : "My drive") }
                let media = local ? device.book.files.filter { !$0.package }.map(\.entry).filter(\.canExportMedia)
                    : cloudMedia
                let problem = local ? device.error : drive.error
                if refreshing {
                    ProgressMessage(line: L("Loading files…"))
                } else if let problem {
                    Problem(message: problem) { retry += 1 }
                } else if media.isEmpty {
                    if !local && drive.inventory == nil { ProgressMessage(line: L("Loading files…")) }
                    else { EmptyShelf("Play", title: L("No media available"), artwork: "WatchEmpty") }
                }
                LazyVStack(spacing: 0) {
                    ForEach(media) { file in EntryRow(item: file, open: { select(file) }) }
                }
                .task(id: retry) {
                    let source = local
                    refreshing = false
                    guard (retry > 0 && problem != nil) || (!source && drive.inventory == nil && drive.error == nil) else { return }
                    refreshing = true
                    if source { await device.reconnect() } else { await drive.refresh() }
                    if !Task.isCancelled { refreshing = false }
                }
                .id(local)
            }
        }
        .onAppear {
            guard !didOpenRequest else { return }
            didOpenRequest = true
            if let item = request.item { select(item) }
        }
        .onDisappear { if desk.exportRequest == nil || !desk.drive.api.active { job.stop() } }
        .interactiveDismissDisabled(job.busy)
        .sheet(item: $picker) { item in Exporter(file: item) { picker = nil } }
    }
}
