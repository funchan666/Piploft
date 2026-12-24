import SwiftUI

struct HomeScreen: View {
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        Column(spacing: 24, header: ShelfHeader(showsSearch: true)) {
            let unfinished = Array(drive.index.watched.lazy.filter { !$0.isFinished }.prefix(3))
            let shelf = unfinished.isEmpty ? Array(drive.index.watched.prefix(1)) : unfinished
            let saved = drive.recentSaved
            if !shelf.isEmpty {
                WatchShelf(stamps: shelf)
            } else {
                Button {
                    desk.push(.cloud(0, L("My drive")))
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
                        } else if drive.inventory == nil && drive.error == nil {
                            HStack(spacing: 10) {
                                LoadingGlyph(color: .white)
                                Text(verbatim: L("Checking space")).font(.title3.weight(.medium))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        } else {
                            Text(verbatim: L("Browse files")).font(.title2.weight(.semibold))
                        }
                    }.padding(22).frame(maxWidth: .infinity, minHeight: 142, alignment: .leading)
                        .multilineTextAlignment(.leading)
                        .foregroundStyle(.white).billowCover(cornerRadius: 22)
                }.buttonStyle(BillowPress()).accessibilityHint(Text(verbatim: L("Browse files")))
            }
            let pins = drive.index.pinnedLinks.prefix(3)
            VStack(alignment: .leading, spacing: 4) {
                SectionLine(title: L("Link inbox"), action: L("Add a link")) { desk.push(.addInboxLink) }
                VStack(alignment: .leading, spacing: 0) {
                    Button { desk.showLinkInbox() } label: {
                        HStack(spacing: 10) {
                            Glyph(name: "ShareLink", size: 19)
                            Text(verbatim: L("Open inbox")).font(.headline).multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            if drive.journalReadable {
                                Text(verbatim: drive.index.inbox.count.formatted(.number.locale(appLocale)))
                                    .font(.headline).monospacedDigit().fixedSize()
                            }
                            Glyph(name: "Back", size: 11, forward: true)
                        }.foregroundStyle(Color.brand).padding(.horizontal, 16)
                            .padding(.top, 9).frame(minHeight: 56).contentShape(Rectangle())
                    }.buttonStyle(BillowPress())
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
            if saved.isEmpty, drive.index.watched.isEmpty, drive.inventory != nil, drive.error == nil {
                VStack(alignment: .leading, spacing: 8) {
                    SectionLine(title: L("Your activity"))
                    let layout = type.isAccessibilitySize
                        ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
                    layout {
                        historyButton(watch: false)
                        historyButton(watch: true)
                    }.fixedSize(horizontal: false, vertical: true)
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    SectionLine(title: L("Recently saved"), action: saved.isEmpty ? nil : L("View all")) {
                        desk.push(.history(false))
                    }
                    ForEach(saved.prefix(5)) { row in savedRow(row, drive: drive, desk: desk) }
                    SavedListStatus(empty: saved.isEmpty, compact: true)
                }
                if drive.index.watched.isEmpty && !saved.isEmpty && drive.journalReadable {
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
            }.padding(14).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color.surface, in: RoundedRectangle(cornerRadius: 16))
                .multilineTextAlignment(.leading).contentShape(Rectangle())
        }.buttonStyle(BillowPress())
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
                        }.buttonStyle(BillowPress()).accessibilityLabel(Text(verbatim: L("Next video")))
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
                let layout = type.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                    : AnyLayout(HStackLayout(spacing: 12))
                layout {
                    FileBadge(item: stamp.thumbnail)
                    Text(verbatim: stamp.name).font(.title2.weight(.semibold)).tracking(-0.5)
                        .lineLimit(type.isAccessibilitySize ? nil : 2).multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                layout {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .lastTextBaseline, spacing: 6) { timing }.fixedSize()
                        VStack(alignment: .leading, spacing: 2) { timing }.multilineTextAlignment(.leading)
                    }
                    if !type.isAccessibilitySize { Spacer(minLength: 0) }
                    Glyph(name: "Play", size: 17).foregroundStyle(Color.feature)
                        .frame(width: 44, height: 44).background(Color.white, in: Circle())
                }
                if stamp.duration > 0 {
                    Meter(fraction: stamp.seconds / stamp.duration, tint: .white, track: .white.opacity(0.25))
                }
            }.padding(24).frame(maxWidth: .infinity, minHeight: 156, alignment: .leading).foregroundStyle(.white)
                .billowCover(cornerRadius: 24)
        }.buttonStyle(BillowPress()).accessibilityLabel(Text(verbatim: stamp.name)).accessibilityValue(
            Text(verbatim: progressLabel(stamp)))
    }
    @ViewBuilder private var timing: some View {
        if stamp.isFinished {
            Text(verbatim: L("Watch again")).font(.title3.weight(.semibold))
        } else {
            Text(verbatim: clockLabel(stamp.seconds)).font(.largeTitle.weight(.semibold)).monospacedDigit().tracking(
                -1.1).lineLimit(1).minimumScaleFactor(0.6)
            if stamp.duration > 0 {
                Text(verbatim: "/ " + clockLabel(stamp.duration)).font(.subheadline.weight(.medium)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.75).foregroundStyle(.white.opacity(0.87))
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

private struct FileRetry: View {
    let message: String?
    let retry: @MainActor () async -> Void
    @Environment(\.dynamicTypeSize) private var type
    @State private var retrying = false

    var body: some View {
        if let message, !retrying {
            Problem(message: message, retry: refresh)
        } else {
            let layout = type.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
                : AnyLayout(HStackLayout(spacing: 8))
            layout {
                ProgressMessage(line: L("Loading files…"))
                if !retrying { TextAction(L("Refresh"), refresh).layoutPriority(1) }
            }
        }
    }

    private func refresh() {
        guard !retrying else { return }
        retrying = true
        Task {
            await retry()
            retrying = false
        }
    }
}

private struct SavedListStatus: View {
    @EnvironmentObject private var desk: Desk
    @EnvironmentObject private var drive: Drive
    let empty: Bool
    let compact: Bool

    var body: some View {
        if drive.error != nil || drive.inventory == nil {
            FileRetry(message: drive.error) { await drive.refresh() }
        } else if empty {
            historyEmpty(watch: false, compact: compact, desk: desk)
        }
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
                    if !drive.journalReadable, let error = drive.error {
                        FileRetry(message: error) { await drive.refresh() }
                    } else if drive.index.watched.isEmpty {
                        historyEmpty(watch: true, desk: desk)
                    } else if rows.isEmpty {
                        EmptyShelf("WatchHistory", title: L("No matches"), compact: true,
                                   actionTitle: L("All videos")) { filter = .all }
                    }
                    ForEach(rows) { row in
                        Button { desk.history(row, rows: rows) } label: {
                            HStack(spacing: 14) {
                                FileBadge(item: row.thumbnail)
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(verbatim: row.name).font(.headline).fixedSize(horizontal: false, vertical: true)
                                    Text(verbatim: progressLabel(row)).font(.subheadline).foregroundStyle(Color.secondaryInk)
                                    if !row.isFinished && row.duration > 0 {
                                        Meter(fraction: row.seconds / row.duration)
                                    }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }.padding(.vertical, 12).multilineTextAlignment(.leading).contentShape(Rectangle())
                        }.buttonStyle(BillowPress())
                        Hairline().padding(.leading, 54)
                    }
                } else {
                    let saved = drive.recentSaved
                    SavedListStatus(empty: saved.isEmpty, compact: false)
                    ForEach(saved) { stamp in savedRow(stamp, drive: drive, desk: desk) }
                }
            }
        }
    }
}

struct SearchScreen: View {
    @EnvironmentObject var desk: Desk
    @EnvironmentObject var drive: Drive
    @EnvironmentObject var device: DeviceLibrary
    @Environment(\.dynamicTypeSize) private var type
    @FocusState private var focus: Bool
    @State private var query = ""
    @State private var submitted = ""
    @State private var cloud: [Entry] = []
    @State private var shared: [Entry] = []
    @State private var cursor: String?
    @State private var usedCursors = Set<String>()
    @State private var feed: String?
    @State private var sharedError: String?
    @State private var loading = false
    @State private var paging = false
    @State private var request = UUID()
    private var trim: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    var body: some View {
        Column(dismissKeyboard: { focus = false }) {
            PageHead(title: L("Search"), backRowAction: L("Paste")) {
                guard let text = UIPasteboard.general.string else { return }
                query = text
                submit(text)
            }
            searchField
            if trim.isEmpty {
                recentSearches
            } else if submitted != query {
                Button(L("Search files")) { submit() }.buttonStyle(BillowButton(primary: true))
            } else {
                matches
            }
        }
        .onAppear { if submitted.isEmpty { focus = true } }
        .onChange(of: query) { _, next in
            if !submitted.isEmpty && next != submitted { reset() }
        }
        .onReceive(drive.$inventory) { inventory in
            // The initial inventory may arrive after the remote results.
            if !submitted.isEmpty && query == submitted { matchInventory(inventory) }
        }
        .task(id: request) {
            guard !Task.isCancelled, submitted == query, !submitted.isEmpty, loading || paging else { return }
            await loadResults(id: request, text: submitted, next: paging ? cursor : nil)
        }
    }

    private var searchField: some View {
        let layout = type.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            HStack(spacing: 10) {
                Glyph(name: "Search", size: 18).foregroundStyle(Color.secondaryInk)
                TextField(L("Search files"), text: $query).focused($focus)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .submitLabel(.search).onSubmit { submit() }.frame(minHeight: 44)
            }
            if !query.isEmpty {
                TextAction(L("Clear"), clearQuery)
                    .accessibilityLabel(Text(verbatim: L("Clear search"))).layoutPriority(1)
            }
        }.fieldSurface(focused: focus)
    }

    private var recentSearches: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLine(title: L("Recent searches"), action: drive.index.searches.isEmpty ? nil : L("Clear")) {
                do { try drive.editIndex { $0.searches.removeAll() } } catch {
                    desk.notice = error.localizedDescription
                }
            }
            if !drive.journalReadable, let error = drive.error {
                FileRetry(message: error) { await drive.refresh() }
            } else if drive.index.searches.isEmpty {
                EmptyShelf("Search", title: L("No recent searches"),
                           detail: L("Start typing a file name."), compact: true)
            }
            ForEach(drive.index.searches, id: \.self) { value in
                RuleButton(title: value) {
                    query = value
                    submit(value)
                }
            }
        }
    }

    @ViewBuilder private var matches: some View {
        let local = device.book.files.map(\.entry).filter { $0.name.localizedCaseInsensitiveContains(trim) }
        if !loading, drive.inventory != nil, cloud.isEmpty, local.isEmpty, shared.isEmpty, cursor == nil,
           sharedError == nil, device.error == nil {
            EmptyShelf("Search", title: L("No matches"), detail: L("Try another file name or a shorter keyword."),
                       actionTitle: L("Clear search"), action: clearQuery)
        } else {
            if !cloud.isEmpty || drive.inventory == nil {
                LazyVStack(alignment: .leading, spacing: 0) {
                    SectionLine(title: L("My drive"))
                    if drive.inventory == nil {
                        SavedListStatus(empty: false, compact: true)
                    } else {
                        results(cloud, source: "cloud")
                    }
                }
            }
            if !local.isEmpty || device.error != nil {
                LazyVStack(alignment: .leading, spacing: 0) {
                    SectionLine(title: L("On this device"))
                    if let issue = device.error {
                        FileRetry(message: issue) { await device.reconnect() }
                    }
                    results(local, source: "local")
                }
            }
            if loading || !shared.isEmpty || sharedError != nil || cursor != nil {
                LazyVStack(alignment: .leading, spacing: 0) {
                    SectionLine(title: L("Shared files"))
                    results(shared, source: "shared")
                    if loading || paging {
                        ProgressMessage(line: L(loading ? "Searching…" : "Loading…"))
                    } else if let sharedError {
                        Problem(message: sharedError) {
                            if cursor != nil { page() }
                            else { submit() }
                        }
                    } else if cursor != nil {
                        Button(L("Load more")) { page() }.buttonStyle(BillowButton()).padding(.top, 12)
                    }
                }
            }
        }
    }

    @ViewBuilder private func results(_ items: [Entry], source: String) -> some View {
        ForEach(items) { item in
            let sharedLink = source == "shared" ? item.source : nil
            let preview = sharedLink != nil && item.kind != .folder && drive.member == true
            EntryRow(
                item: item,
                open: {
                    if let sharedLink, !preview {
                        desk.push(.share(sharedLink, nil))
                    } else if let node = item.node, item.kind == .folder {
                        desk.push(.cloud(node, item.name))
                    } else {
                        desk.open(item, queue: items.filter { $0.kind != .folder })
                    }
                },
                trailing: preview ? {
                    if let sharedLink { desk.push(.share(sharedLink, nil)) }
                } : nil,
                optionsLabel: L("Open share"))
        }
    }

    private func clearQuery() {
        query = ""
        reset()
        focus = true
    }

    private func reset() {
        request = UUID()
        submitted = ""
        cloud = []
        shared = []
        cursor = nil
        usedCursors.removeAll()
        feed = nil
        loading = false
        paging = false
        sharedError = nil
    }
    private func submit(_ input: String? = nil) {
        let text = input ?? query
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        focus = false
        guard text != submitted || (!loading && !paging) else { return }
        do { try drive.recordSearch(text) } catch { desk.notice = error.localizedDescription }
        reset()
        submitted = text
        loading = true
        matchInventory(drive.inventory)
    }

    private func matchInventory(_ inventory: Inventory?) {
        let keyword = submitted.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = (inventory?.nodes.values.filter { $0.name.localizedCaseInsensitiveContains(keyword) } ?? [])
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if cloud != matches { cloud = matches }
    }

    private func page() {
        guard cursor != nil, !loading, !paging, query == submitted else { return }
        sharedError = nil
        paging = true
        request = UUID()
    }

    private func loadResults(id: UUID, text: String, next: String?) async {
        // Keep the original query intact for search-check, including any whitespace.
        do {
            let result = try await drive.reader.search(text, cursor: next, feed: feed)
            guard !Task.isCancelled, request == id, query == text else { return }
            if let next {
                var seen = Set(shared.map(\.id))
                shared += result.hits.filter { seen.insert($0.id).inserted }
                usedCursors.insert(next)
            } else {
                shared = result.hits
            }
            cursor = result.cursor.flatMap { usedCursors.contains($0) ? nil : $0 }
            feed = result.feed
        } catch {
            guard !Task.isCancelled, request == id, query == text else { return }
            sharedError = error.localizedDescription
        }
        loading = false
        paging = false
    }
}
