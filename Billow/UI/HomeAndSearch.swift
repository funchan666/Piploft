import SwiftUI

struct HomeScreen: View {
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        Column(spacing: 24, header: ShelfHeader(showsSearch: true)) {
            let unfinished = Array(drive.index.watched.lazy.filter { !$0.isFinished }.prefix(3))
            let shelf = unfinished.isEmpty ? Array(drive.index.watched.prefix(1)) : unfinished
            if !shelf.isEmpty {
                WatchShelf(stamps: shelf)
            } else {
                Button {
                    desk.tab = .files
                } label: {
                    VStack(alignment: .leading, spacing: 18) {
                        HStack(spacing: 8) {
                            Glyph(name: "BillowDrive", size: 18)
                            Text(verbatim: L("My drive")).font(.subheadline.weight(.semibold))
                            Spacer()
                            Glyph(name: "Back", size: 12, forward: true)
                        }
                        if let available = drive.remaining {
                            ViewThatFits(in: .horizontal) {
                                HStack(alignment: .lastTextBaseline, spacing: 8) { balance(available) }
                                    .fixedSize(horizontal: true, vertical: false)
                                VStack(alignment: .leading, spacing: 2) { balance(available) }
                            }
                            if let used = drive.inventory?.used, let capacity = drive.capacity, capacity > 0 {
                                Meter(fraction: Double(used) / Double(capacity), tint: .white, track: .white.opacity(0.35))
                            }
                        } else {
                            Text(verbatim: L("Browse files")).font(.title2.weight(.semibold))
                        }
                    }.padding(22).frame(maxWidth: .infinity, minHeight: 142, alignment: .leading)
                        .foregroundStyle(.white).billowCover(cornerRadius: 22)
                }.buttonStyle(.plain).accessibilityHint(Text(verbatim: L("Browse files")))
            }
            let pins = drive.index.pinnedLinks.prefix(3)
            VStack(alignment: .leading, spacing: 4) {
                SectionLine(title: L("Link inbox"), action: L("Add a link")) { desk.push(.addInboxLink) }
                VStack(alignment: .leading, spacing: 0) {
                    Button { desk.showLinkInbox() } label: {
                        HStack(spacing: 10) {
                            Glyph(name: "ShareLink", size: 19)
                            Text(verbatim: L("Open inbox")).font(.headline)
                            Spacer(minLength: 4)
                            if drive.journalReadable {
                                Text(verbatim: drive.index.inbox.count.formatted(.number.locale(appLocale)))
                                    .font(.headline).monospacedDigit()
                            }
                            Glyph(name: "Back", size: 11, forward: true)
                        }.foregroundStyle(Color.brand).padding(.horizontal, 16)
                            .padding(.top, 9).frame(minHeight: 56).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    if !pins.isEmpty {
                        Text(verbatim: L("Pinned to Home")).font(.caption.weight(.semibold))
                            .foregroundStyle(Color.secondaryInk).padding(.top, 6).padding(.horizontal, 16)
                        ForEach(pins) { link in
                            RuleButton(title: link.displayName, showsDivider: link.id != pins.last?.id) {
                                desk.push(.share(link.code, nil))
                            }.padding(.horizontal, 16)
                        }
                    }
                }.padding(.bottom, 5).background { IndexTabFace(color: .tintPaper) }
            }
            if drive.recentSaved.isEmpty, drive.index.watched.isEmpty, drive.inventory != nil, drive.error == nil {
                VStack(alignment: .leading, spacing: 8) {
                    SectionLine(title: L("Your activity"))
                    let layout = type.isAccessibilitySize
                        ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
                    layout {
                        historyButton(watch: false)
                        historyButton(watch: true)
                    }
                }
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
        }
    }
    @ViewBuilder private func balance(_ bytes: Int64) -> some View {
        Text(verbatim: formatBytes(bytes)).font(.largeTitle.weight(.semibold)).monospacedDigit().tracking(-1)
        Text(verbatim: L("Available")).font(.subheadline)
    }
    private func historyButton(watch: Bool) -> some View {
        Button { desk.push(.history(watch)) } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Glyph(name: watch ? "WatchHistory" : "Folder", size: 21).foregroundStyle(Color.brand)
                    Spacer()
                    Glyph(name: "Back", size: 10, forward: true).foregroundStyle(Color.secondaryInk)
                }
                Text(verbatim: L(watch ? "Watch history" : "Save history")).font(.headline)
                Text(verbatim: L(watch ? "No watch history yet" : "No saves yet"))
                    .font(.footnote).foregroundStyle(Color.secondaryInk)
            }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.surface, in: RoundedRectangle(cornerRadius: 16))
                .multilineTextAlignment(.leading).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}
private struct WatchShelf: View {
    let stamps: [WatchStamp]
    @EnvironmentObject private var desk: Desk
    @State private var selectedID: String?

    var body: some View {
        if let current = stamps.first(where: { $0.id == selectedID }) ?? stamps.first {
            VStack(alignment: .leading, spacing: 6) {
                SectionLine(title: L(current.isFinished ? "Watch again" : "Continue watching"), action: L("View all")) {
                    desk.push(.history(true))
                }
                ResumePanel(stamp: current) { desk.history(current) }
                if stamps.count > 1, let index = stamps.firstIndex(where: { $0.id == current.id }) {
                    let previous = stamps.prefix(index).last
                    let next = stamps.dropFirst(index + 1).first
                    HStack(spacing: 4) {
                        IconAction(glyph: "Back", label: L("Previous video"), color: .brand) { selectedID = previous?.id }
                            .disabled(previous == nil).opacity(previous == nil ? 0.4 : 1)
                        Text(verbatim: (index + 1).formatted(.number.locale(appLocale)) + " / " +
                                        stamps.count.formatted(.number.locale(appLocale)))
                            .font(.subheadline.weight(.semibold)).monospacedDigit()
                        Button { selectedID = next?.id } label: {
                            Glyph(name: "Back", size: 16, forward: true)
                                .frame(width: 44, height: 44).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel(Text(verbatim: L("Next video")))
                            .disabled(next == nil).opacity(next == nil ? 0.4 : 1)
                    }.foregroundStyle(Color.brand).controlGlass(in: Capsule())
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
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
        compact: compact, actionTitle: L(watch ? "Browse files" : "Search files")
    ) {
        if watch { desk.push(.cloud(0, L("My drive"))) } else { desk.push(.search) }
    }
}

struct HistoryScreen: View {
    let watch: Bool
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    private enum WatchFilter: CaseIterable, Hashable {
        case all, watching, finished

        func includes(_ stamp: WatchStamp) -> Bool {
            switch self {
            case .all: true
            case .watching: !stamp.isFinished
            case .finished: stamp.isFinished
            }
        }

        var title: String {
            switch self {
            case .all: L("All videos")
            case .watching: L("In progress")
            case .finished: L("Completed")
            }
        }
    }
    @State private var filter: WatchFilter = .all
    var body: some View {
        Column {
            PageHead(title: L(watch ? "Watch history" : "Save history"))
            if watch && !drive.index.watched.isEmpty {
                ViewSwitcher(values: WatchFilter.allCases, selection: $filter) { $0.title }
            }
            LazyVStack(alignment: .leading, spacing: 0) {
                if watch {
                    let rows = drive.index.watched.filter(filter.includes)
                    if drive.index.watched.isEmpty {
                        historyEmpty(watch: true, desk: desk)
                    } else if rows.isEmpty {
                        EmptyShelf("WatchHistory", title: L("No matches"), compact: true,
                                   actionTitle: L("All videos")) { filter = .all }
                    }
                    ForEach(rows) { row in
                        Button { desk.history(row) } label: {
                            HStack(spacing: 14) {
                                Glyph(name: "Play", size: 15).foregroundStyle(Color.brand)
                                    .frame(width: 40, height: 40).background(Color.tintPaper, in: Circle())
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(verbatim: row.name).font(.headline).fixedSize(horizontal: false, vertical: true)
                                    Text(verbatim: progressLabel(row)).font(.subheadline).foregroundStyle(Color.secondaryInk)
                                    if !row.isFinished && row.duration > 0 {
                                        Meter(fraction: row.seconds / row.duration)
                                    }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }.padding(.vertical, 12).multilineTextAlignment(.leading).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        Hairline().padding(.leading, 54)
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
            PageHead()
            HStack {
                Glyph(name: "Search", size: 18).foregroundStyle(Color.secondaryInk)
                TextField(L("Search files"), text: $query).focused($focus).textInputAutocapitalization(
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
                            detail: L("Start typing a file name."), compact: true)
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
                    RuleButton(title: L("Play video"), value: directURL.lastPathComponent) {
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
