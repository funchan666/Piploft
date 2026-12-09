import SwiftUI

struct HomeScreen: View {
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    @State private var collections: [Entry] = []
    @State private var collectionProblem: String?

    var body: some View {
        Column(spacing: 22) {
            PageHead(title: L("Home"), plus: true)
            if let first = drive.index.watched.first(where: { !$0.isFinished }) ?? drive.index.watched.first {
                VStack(alignment: .leading, spacing: 8) {
                    SectionLine(title: L(first.isFinished ? "Watch again" : "Continue watching"), action: L("View all")) {
                        desk.push(.history(true))
                    }
                    ResumePanel(stamp: first) { desk.history(first) }
                }
            } else {
                Button {
                    desk.tab = .files
                } label: {
                    VStack(alignment: .leading, spacing: 15) {
                        HStack {
                            Text(verbatim: L("My drive")).font(.headline)
                            Spacer()
                            Glyph(name: "Back", size: 15, forward: true)
                        }
                        if let available = drive.remaining {
                            Text(verbatim: formatBytes(available)).font(.largeTitle.weight(.semibold)).monospacedDigit()
                                .tracking(-1)
                            Text(verbatim: L("Available")).font(.subheadline)
                        } else {
                            Text(verbatim: L("Browse files")).font(.title2.weight(.semibold))
                        }
                    }.padding(24).frame(maxWidth: .infinity, minHeight: 156, alignment: .leading)
                        .foregroundStyle(.white).billowCover(cornerRadius: 24)
                }.buttonStyle(.plain)
            }
            Button {
                desk.push(.search)
            } label: {
                HStack(spacing: 12) {
                    Glyph(name: "Search", size: 19).foregroundStyle(Color.brand)
                    Text(verbatim: L("Search files or open a link")).font(.body).multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }.padding(.horizontal, 17).padding(.vertical, 10).frame(minHeight: 52)
                    .foregroundStyle(Color.secondaryInk).controlGlass(in: Capsule(), interactive: true)
            }.buttonStyle(.plain)
            if drive.recentSaved.isEmpty, drive.index.watched.isEmpty, drive.inventory != nil, drive.error == nil {
                EmptyShelf(
                    "ShareLink", title: L("Save your first file"),
                    detail: L("Save files from a share link. Return here to resume videos."),
                    compact: true, actionTitle: L("Open a share link")
                ) { desk.push(.search) }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    SectionLine(title: L("Recently saved"), action: drive.recentSaved.isEmpty ? nil : L("View all")) {
                        desk.push(.history(false))
                    }
                    if drive.recentSaved.isEmpty {
                        if drive.error == nil {
                            if drive.inventory == nil {
                                ProgressMessage(line: L("Loading files…"))
                            } else {
                                historyEmpty(watch: false, compact: true, desk: desk)
                            }
                        }
                    } else {
                        ForEach(drive.recentSaved.prefix(5)) { row in savedRow(row, drive: drive, desk: desk) }
                    }
                    if let error = drive.error { Problem(message: error) { Task { await drive.refresh() } } }
                }
                if drive.index.watched.isEmpty && !drive.recentSaved.isEmpty {
                    historyEmpty(watch: true, compact: true, desk: desk)
                }
            }
            if !collections.isEmpty || collectionProblem != nil {
                VStack(alignment: .leading, spacing: 0) {
                    SectionLine(title: L("Shared collections"))
                    ForEach(collections) { row in
                        EntryRow(item: row, open: { if let code = row.source { desk.push(.share(code, row)) } })
                    }
                    if let collectionProblem {
                        Problem(message: collectionProblem) { Task { await loadCollections() } }
                    }
                }
            }
        }.task(id: drive.channels) { await loadCollections() }
    }
    func loadCollections() async {
        let codes = drive.channels
        do {
            let matches = try await drive.reader.details(for: codes)
            try Task.checkCancellation()
            guard drive.api.active, drive.channels == codes else { return }
            var seen = Set<String>()
            collections = codes.compactMap { matches[$0] }.filter { seen.insert($0.id).inserted }
            collectionProblem = nil
        } catch {
            if drive.api.active && !Task.isCancelled && drive.channels == codes { collectionProblem = error.localizedDescription }
        }
    }
}
private struct ResumePanel: View {
    let stamp: WatchStamp
    let open: () -> Void
    @Environment(\.dynamicTypeSize) private var type
    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 20) {
                Text(verbatim: stamp.name).font(.title2.weight(.semibold)).tracking(-0.5)
                    .lineLimit(type.isAccessibilitySize ? nil : 2).multilineTextAlignment(.leading)
                HStack(alignment: .bottom, spacing: 12) {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .lastTextBaseline, spacing: 6) { timing }
                        VStack(alignment: .leading, spacing: 2) { timing }
                    }
                    Spacer(minLength: 0)
                    Glyph(name: "Play", size: 17).foregroundStyle(Color.feature)
                        .frame(width: 44, height: 44).background(Color.white, in: Circle())
                }
                if stamp.duration > 0 {
                    Meter(fraction: stamp.seconds / stamp.duration, tint: .white, track: .white.opacity(0.25))
                }
            }.padding(24).frame(maxWidth: .infinity, minHeight: 156, alignment: .leading).foregroundStyle(.white)
                .billowCover(cornerRadius: 24)
        }.buttonStyle(.plain).accessibilityLabel(Text(verbatim: stamp.name)).accessibilityValue(
            Text(verbatim: progressLabel(stamp)))
    }
    @ViewBuilder private var timing: some View {
        if stamp.isFinished {
            Text(verbatim: L("Watch again")).font(.title3.weight(.semibold))
        } else {
            Text(verbatim: clockLabel(stamp.seconds)).font(.largeTitle.weight(.semibold)).monospacedDigit().tracking(
                -1.1)
            if stamp.duration > 0 {
                Text(verbatim: "/ " + clockLabel(stamp.duration)).font(.subheadline.weight(.medium)).monospacedDigit()
                    .foregroundStyle(.white.opacity(0.87))
            }
        }
    }
}
private func progressLabel(_ stamp: WatchStamp) -> String {
    let seconds = stamp.seconds
    if stamp.isFinished { return L("Watch again") }
    return L("Resume at") + " " + clockLabel(seconds)
}
func clockLabel(_ value: Double) -> String {
    let s = Int(min(Double(Int32.max), max(0, value.isFinite ? value : 0)))
    return s >= 3600
        ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
}
@MainActor private func savedRow(_ stamp: SaveStamp, drive: Drive, desk: Desk) -> some View {
    let row =
        drive.inventory?.nodes[stamp.node]
        ?? Entry(
            id: "c\(stamp.node)", name: stamp.name, kind: .resolve(stamp.name), size: stamp.bytes, node: stamp.node)
    var details: [String] = []
    if let size = row.size ?? stamp.bytes { details.append(formatBytes(size)) }
    if stamp.date != .distantPast {
        let format = Date.FormatStyle.dateTime.locale(appLocale).month(.abbreviated).day()
        let sameYear = Calendar.current.isDate(stamp.date, equalTo: Date(), toGranularity: .year)
        details.append(stamp.date.formatted(sameYear ? format : format.year()))
    }
    return EntryRow(
        item: row, subtitle: details.isEmpty ? row.displaySize : details.joined(separator: " · "),
        open: { desk.saved(stamp) })
}
@MainActor private func historyEmpty(watch: Bool, compact: Bool = false, desk: Desk) -> some View {
    EmptyShelf(
        watch ? "WatchHistory" : "ShareLink", title: L(watch ? "No watch history yet" : "No saves yet"),
        detail: L(watch ? "Open a saved video to resume it here." : "Save a shared file and it will appear here."),
        compact: compact, actionTitle: L(watch ? "Browse files" : "Open a share link")
    ) {
        if watch { desk.push(.cloud(0, L("My drive"))) } else { desk.push(.search) }
    }
}

struct HistoryScreen: View {
    let watch: Bool
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    var body: some View {
        Column {
            PageHead(title: L(watch ? "Watch history" : "Save history"), back: true)
            LazyVStack(alignment: .leading, spacing: 0) {
                if watch {
                    if drive.index.watched.isEmpty { historyEmpty(watch: true, desk: desk) }
                    ForEach(drive.index.watched) { row in
                        EntryRow(
                            item: Entry(id: row.id, name: row.name, kind: .video), subtitle: progressLabel(row),
                            open: { desk.history(row) })
                    }
                } else {
                    if drive.recentSaved.isEmpty {
                        if let error = drive.error {
                            Problem(message: error) { Task { await drive.refresh() } }
                        } else if drive.inventory == nil {
                            ProgressMessage(line: L("Loading files…"))
                        } else {
                            historyEmpty(watch: false, desk: desk)
                        }
                    }
                    ForEach(drive.recentSaved) { stamp in savedRow(stamp, drive: drive, desk: desk) }
                }
            }
        }
    }
}

struct SearchScreen: View {
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    @EnvironmentObject var device: DeviceLibrary
    @FocusState private var focus: Bool
    @State private var query = ""
    @State private var submitted = ""
    @State private var cloud: [Entry] = []
    @State private var shared: [Entry] = []
    @State private var cursor: String?
    @State private var feed: String?
    @State private var cloudError: String?
    @State private var sharedError: String?
    @State private var loading = false
    @State private var paging = false
    @State private var request = UUID()
    private var trim: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var directURL: URL? {
        guard let url = Wire.url(trim), FileKind.resolve(url.lastPathComponent) == .video else { return nil }
        return url
    }
    var body: some View {
        Column(dismissKeyboard: { focus = false }) {
            PageHead(title: L("Search"), back: true)
            HStack {
                Glyph(name: "Search", size: 18).foregroundStyle(Color.secondaryInk)
                TextField(L("File name or share link"), text: $query).focused($focus).textInputAutocapitalization(
                    .never
                )
                .autocorrectionDisabled().submitLabel(.search).onSubmit { submit() }
                TextAction(L("Paste")) {
                    if let text = UIPasteboard.general.string {
                        query = text
                        if let url = Wire.url(text), FileKind.resolve(url.lastPathComponent) == .video {
                            try? drive.recordSearch(text)
                            focus = false
                            desk.direct(url)
                        } else if let code = Links.code(text) {
                            try? drive.recordSearch(text)
                            focus = false
                            desk.push(.share(code, nil))
                        } else {
                            submit()
                        }
                    }
                }
            }.fieldSurface(focused: focus)
            if trim.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    SectionLine(title: L("Recent searches"), action: drive.index.searches.isEmpty ? nil : L("Clear")) {
                        do { try drive.editIndex { $0.searches.removeAll() } } catch {
                            desk.notice = error.localizedDescription
                        }
                    }
                    if drive.index.searches.isEmpty {
                        EmptyShelf(
                            "Search", title: L("No recent searches"),
                            detail: L("Search by file name or paste a share link."), compact: true)
                    }
                    ForEach(drive.index.searches, id: \.self) { value in
                        RuleButton(title: value) {
                            query = value
                            submit()
                        }
                    }
                }
            } else {
                if let directURL {
                    RuleButton(title: L("Open video link"), value: directURL.lastPathComponent) {
                        try? drive.recordSearch(trim)
                        focus = false
                        desk.direct(directURL)
                    }
                } else if let code = Links.code(trim) {
                    RuleButton(title: L("Open share"), value: code) {
                        try? drive.recordSearch(trim)
                        focus = false
                        desk.push(.share(code, nil))
                    }
                }
                if submitted == trim {
                    let local = device.book.files.map(\.entry).filter { $0.name.localizedCaseInsensitiveContains(trim) }
                    if loading { ProgressMessage(line: L("Searching…")) }
                    if !loading, cloud.isEmpty, local.isEmpty, shared.isEmpty, cursor == nil,
                        cloudError == nil, sharedError == nil, device.error == nil
                    {
                        EmptyShelf(
                            "Search", title: L("No matches"), detail: L("Try another file name or a shorter keyword."),
                            actionTitle: L("Clear search")
                        ) {
                            query = ""
                            reset()
                            focus = true
                        }
                    } else {
                        if !cloud.isEmpty || cloudError != nil {
                            VStack(alignment: .leading, spacing: 0) {
                                SectionLine(title: L("My drive"))
                                results(cloud, problem: cloudError, source: "cloud")
                            }
                        }
                        if !local.isEmpty || device.error != nil {
                            VStack(alignment: .leading, spacing: 0) {
                                SectionLine(title: L("On this device"))
                                if let issue = device.error {
                                    Text(verbatim: issue).font(.subheadline).foregroundStyle(Color.ember)
                                }
                                results(local, problem: nil, source: "local")
                            }
                        }
                        if !shared.isEmpty || sharedError != nil || cursor != nil {
                            VStack(alignment: .leading, spacing: 0) {
                                SectionLine(title: L("Shared files"))
                                results(shared, problem: sharedError, source: "shared")
                                if cursor != nil {
                                    TextAction(L(paging ? "Loading…" : "Load more")) { page() }.disabled(paging)
                                }
                            }
                        }
                    }
                }
            }
        }.onAppear { focus = true }
            .task(id: trim) {
                let text = trim
                guard !text.isEmpty else {
                    reset()
                    return
                }
                do {
                    try await Task.sleep(for: .milliseconds(350))
                    try Task.checkCancellation()
                } catch { return }
                if submitted != text, directURL == nil, !text.contains("://") { await search(text) }
            }
    }
    @ViewBuilder func results(_ items: [Entry], problem: String?, source: String) -> some View {
        if let problem {
            Problem(message: problem) { Task { await search(trim) } }
        }
        ForEach(items) { item in
            EntryRow(
                item: item,
                open: {
                    if source == "shared", let code = item.source {
                        desk.push(.share(code, nil))
                    } else if let node = item.node, item.kind == .folder {
                        desk.push(.cloud(node, item.name))
                    } else {
                        desk.open(item, queue: items.filter { $0.kind == .video })
                    }
                })
        }
    }
    func reset() {
        request = UUID()
        submitted = ""
        cloud = []
        shared = []
        cursor = nil
        feed = nil
        loading = false
        paging = false
        cloudError = nil
        sharedError = nil
    }
    func submit() {
        guard !trim.isEmpty else { return }
        let text = trim
        focus = false
        do { try drive.recordSearch(text) } catch { desk.notice = error.localizedDescription }
        if let directURL {
            desk.direct(directURL)
            return
        }
        if text.contains("://"), let code = Links.code(text) {
            desk.push(.share(code, nil))
            return
        }
        Task { await search(text) }
    }
    func search(_ text: String) async {
        reset()
        let id = request
        submitted = text
        loading = true
        async let cloudResult = captured { try await drive.reader.tree(keyword: text) }
        async let shareResult = captured { try await drive.reader.search(text) }
        let result = await (cloudResult, shareResult)
        guard id == request else { return }
        guard !Task.isCancelled, trim == text else {
            reset()
            return
        }
        loading = false
        switch result.0 {
        case .success(let list): cloud = list
        case .failure(let err): cloudError = err.localizedDescription
        }
        switch result.1 {
        case .success(let hits):
            shared = hits.hits
            cursor = hits.cursor
            feed = hits.feed
        case .failure(let err): sharedError = err.localizedDescription
        }
    }
    @MainActor func captured<T>(_ work: () async throws -> T) async -> Result<T, Error> {
        do { return .success(try await work()) } catch { return .failure(error) }
    }
    func page() {
        guard let cursor, !paging else { return }
        let text = submitted
        let id = request
        paging = true
        Task {
            defer { if id == request { paging = false } }
            do {
                let result = try await drive.reader.search(text, cursor: cursor, feed: feed)
                guard id == request, trim == text else { return }
                var seen = Set(shared.map(\.id))
                shared += result.hits.filter { seen.insert($0.id).inserted }
                self.cursor = result.cursor
                feed = result.feed
            } catch { if id == request { sharedError = error.localizedDescription } }
        }
    }
}
